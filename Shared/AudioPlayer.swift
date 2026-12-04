// Compiled into BOTH the Mac and iOS targets (see project.yml `sources`).
// Pull-based real-time audio output backed by `AudioRingBuffer` and
// `AVAudioEngine` + `AVAudioSourceNode`. Follows the host OS's default output
// device, hardware sample rate, system volume, and mute state automatically.

import AVFoundation
import Foundation

final class AudioPlayer {
    let ringBuffer: AudioRingBuffer

    private let controlQueue = DispatchQueue(label: "receiver.audio.engine")
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var configObserver: NSObjectProtocol?
    private var desiredRunning = false
    private var softwareGain: Float = 1.0

    init(ringBuffer: AudioRingBuffer = AudioRingBuffer()) {
        self.ringBuffer = ringBuffer
    }

    /// Adjust the player's mixer output gain (used as a fallback when a
    /// receiver's output hardware does not expose CoreAudio volume controls).
    func setSoftwareGain(volume: Float, muted: Bool) {
        let clamped = min(max(volume.isFinite ? volume : 0, 0), 1)
        let target: Float = muted ? 0 : clamped
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.softwareGain = target
            self.engine?.mainMixerNode.outputVolume = target
        }
    }

    deinit {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        engine?.stop()
    }

    func start() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.desiredRunning = true
            self.ensureEngineRunning()
        }
    }

    func stop() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.desiredRunning = false
            self.teardownEngine()
            self.ringBuffer.reset()
        }
    }

    func resetBuffer() {
        ringBuffer.reset()
    }

    func enqueueS16LE(_ data: Data, pcmOffset: Int, pcmByteCount: Int, frameCount: Int) {
        guard frameCount > 0, pcmOffset >= data.startIndex,
              pcmOffset + pcmByteCount <= data.endIndex else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let slice = UnsafeRawBufferPointer(
                start: base.advanced(by: pcmOffset - data.startIndex),
                count: pcmByteCount)
            ringBuffer.writeS16LE(slice, frameCount: frameCount)
        }
    }

    private func ensureEngineRunning() {
        if let engine, engine.isRunning { return }
        teardownEngine()

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(AudioWire.sampleRate),
            channels: AVAudioChannelCount(AudioWire.channels),
            interleaved: false
        ) else {
            Log.info("audio player: failed to create 48kHz stereo format")
            return
        }

        let rb = ringBuffer
        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let frames = Int(frameCount)
            if abl.count >= 2,
               let left = abl[0].mData?.assumingMemoryBound(to: Float.self),
               let right = abl[1].mData?.assumingMemoryBound(to: Float.self) {
                rb.readPlanar(left: left, right: right, frameCount: frames)
                abl[0].mDataByteSize = UInt32(frames * MemoryLayout<Float>.size)
                abl[1].mDataByteSize = UInt32(frames * MemoryLayout<Float>.size)
            } else {
                for i in 0..<abl.count {
                    if let ptr = abl[i].mData {
                        memset(ptr, 0, Int(abl[i].mDataByteSize))
                    }
                }
            }
            return noErr
        }

        let eng = AVAudioEngine()
        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: format)
        eng.mainMixerNode.outputVolume = softwareGain
        eng.prepare()

        do {
            try eng.start()
            engine = eng
            sourceNode = node
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: eng,
                queue: nil
            ) { [weak self] _ in
                self?.controlQueue.async {
                    guard let self, self.desiredRunning else { return }
                    Log.info("audio output configuration changed — restarting AVAudioEngine")
                    self.teardownEngine()
                    self.ensureEngineRunning()
                }
            }
            Log.info("audio player started (48kHz stereo pull ring buffer)")
        } catch {
            Log.info("audio player failed to start AVAudioEngine: \(error)")
            eng.detach(node)
        }
    }

    private func teardownEngine() {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }
        if let eng = engine {
            eng.stop()
            if let node = sourceNode {
                eng.detach(node)
            }
        }
        sourceNode = nil
        engine = nil
    }
}
