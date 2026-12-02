// Sender-side system audio capture, PCM conversion, and TCP side-channel
// transport (PROTOCOL.md 6.8). Kept separate from `MacSender.swift` so audio
// runs on its own interactive queue without contending with 4K/5K video encode.

import CoreAudio
import CoreMedia
import Foundation
import Network
import ScreenCaptureKit

@available(macOS 14.0, *)
final class AudioSender: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "sender.audio", qos: .userInteractive)

    /// Fired on the main thread when end-to-end confirmed audio streaming
    /// (`audioAck` received) transitions on or off.
    var onActiveStateChanged: (@Sendable (Bool) -> Void)?

    private var enabled = false
    private var stopped = false
    private var desiredHost: NWEndpoint.Host?
    private var desiredPort: UInt16?
    private var desiredToken: String?

    private var connection: NWConnection?
    private var connectionReady = false
    private var confirmed = false
    private var dialGeneration: UInt64 = 0
    private var sequence: UInt64 = 0
    private var pendingSends = 0
    private let maxPendingSends = 8
    private var receiveBuffer = Data()

    // Reused conversion scratch buffers on `queue` to avoid per-callback heap churn.
    private var pcmScratch: [Int16] = []
    private var ablRawStorage: UnsafeMutableRawPointer?
    private var ablRawCapacity = 0

    deinit {
        ablRawStorage?.deallocate()
    }

    func setEnabled(_ isEnabled: Bool) {
        queue.async { [weak self] in
            guard let self, self.enabled != isEnabled else { return }
            self.enabled = isEnabled
            self.reconcileConnection()
        }
    }

    func configure(host: NWEndpoint.Host?, port: Int?, token: String?, enabled: Bool) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            let validPort: UInt16? = if let port, port > 0, port <= Int(UInt16.max) {
                UInt16(port)
            } else {
                nil
            }
            let validToken = (token?.isEmpty == false) ? token : nil
            self.enabled = enabled
            self.desiredHost = host
            self.desiredPort = validPort
            self.desiredToken = validToken
            self.reconcileConnection()
        }
    }

    /// Close the active audio socket (e.g. during transport migration or redial)
    /// while preserving `enabled` for the next `configure(...)`.
    func resetConnection() {
        queue.async { [weak self] in
            guard let self else { return }
            self.desiredHost = nil
            self.desiredPort = nil
            self.desiredToken = nil
            self.closeConnection()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopped = true
            self.enabled = false
            self.desiredHost = nil
            self.desiredPort = nil
            self.desiredToken = nil
            self.closeConnection()
        }
    }

    // MARK: - SCStreamOutput (.audio)

    func stream(_ stream: SCStream,
                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of outputType: SCStreamOutputType) {
        guard outputType == .audio,
              !stopped,
              enabled,
              connectionReady,
              CMSampleBufferIsValid(sampleBuffer) else { return }

        let frameCount = extractInterleavedS16LE(from: sampleBuffer, into: &pcmScratch)
        guard frameCount > 0 else { return }

        let captureMs = Int64(Date().timeIntervalSince1970 * 1000)
        var offsetFrames = 0
        while offsetFrames < frameCount {
            let chunkFrames = min(AudioWire.maxFramesPerPacket, frameCount - offsetFrames)
            guard pendingSends < maxPendingSends else {
                // Bounded latency: drop excess chunks at the sender door rather
                // than building multi-second queues inside a stalled Wi-Fi socket.
                break
            }
            sequence &+= 1
            let sampleIndex = offsetFrames * AudioWire.channels
            let byteCount = chunkFrames * AudioWire.bytesPerFrame
            let packet: Data? = pcmScratch.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return nil }
                let slice = UnsafeRawBufferPointer(
                    start: base.advanced(by: sampleIndex * MemoryLayout<Int16>.size),
                    count: byteCount)
                return AudioWire.encodeAudioPacket(
                    sequence: sequence,
                    captureMs: captureMs,
                    frameCount: chunkFrames,
                    pcmS16LE: slice)
            }
            if let packet, let conn = connection {
                pendingSends += 1
                conn.send(content: packet, completion: .contentProcessed { [weak self] _ in
                    self?.queue.async {
                        guard let self else { return }
                        self.pendingSends = max(0, self.pendingSends - 1)
                    }
                })
            }
            offsetFrames += chunkFrames
        }
    }

    // MARK: - Connection lifecycle (confined to `queue`)

    private var activeHost: NWEndpoint.Host?
    private var activePort: UInt16?
    private var activeToken: String?

    private func reconcileConnection() {
        guard !stopped, enabled,
              let host = desiredHost,
              let port = desiredPort,
              let token = desiredToken,
              let nwPort = NWEndpoint.Port(rawValue: port) else {
            closeConnection()
            return
        }

        if let existing = connection,
           activeHost == host,
           activePort == port,
           activeToken == token {
            switch existing.state {
            case .failed, .cancelled:
                break
            default:
                return
            }
        }

        closeConnection()
        dialGeneration &+= 1
        let gen = dialGeneration
        activeHost = host
        activePort = port
        activeToken = token

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.preferNoProxies = true
        params.serviceClass = .interactiveVoice

        let conn = NWConnection(host: host, port: nwPort, using: params)
        connection = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.connection === conn, self.dialGeneration == gen else { return }
            switch state {
            case .ready:
                self.connectionReady = true
                self.sequence = 0
                self.pendingSends = 0
                self.receiveBuffer.removeAll(keepingCapacity: true)
                self.sendHandshake(token: token, on: conn, generation: gen)
                self.receiveAck(on: conn, generation: gen)
            case .failed(let error):
                Log.info("audio sender channel failed: \(error)")
                self.scheduleRetry(generation: gen)
            case .waiting(let error):
                Log.info("audio sender channel waiting: \(error)")
            case .cancelled:
                self.connectionReady = false
                self.setConfirmed(false)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func sendHandshake(token: String, on conn: NWConnection, generation: UInt64) {
        let hello = AudioWire.Handshake(token: token)
        guard let payload = try? JSONEncoder().encode(hello) else { return }
        conn.send(content: AudioWire.encodeLengthPrefixed(payload),
                  completion: .contentProcessed { [weak self] error in
            if let error {
                self?.queue.async {
                    guard let self, self.dialGeneration == generation else { return }
                    Log.info("audio handshake send failed: \(error)")
                    self.scheduleRetry(generation: generation)
                }
            }
        })

        // Require `audioAck` within 3s so a silently firewalled port never
        // marks audio active (or mutes local speakers).
        queue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self, self.dialGeneration == generation,
                  self.connection === conn, !self.confirmed else { return }
            Log.info("audio channel: no ack after 3s — retrying")
            self.scheduleRetry(generation: generation)
        }
    }

    private func receiveAck(on conn: NWConnection, generation: UInt64) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4_096) {
            [weak self] data, _, isComplete, error in
            guard let self, self.connection === conn, self.dialGeneration == generation else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                self.drainControlFrames()
            }
            if error != nil || isComplete {
                self.scheduleRetry(generation: generation)
                return
            }
            self.receiveAck(on: conn, generation: generation)
        }
    }

    private func drainControlFrames() {
        var cursor = receiveBuffer.startIndex
        while receiveBuffer.distance(from: cursor, to: receiveBuffer.endIndex) >= 4 {
            let len = receiveBuffer[cursor..<receiveBuffer.index(cursor, offsetBy: 4)]
                .withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard len > 0, len <= 4_096 else {
                receiveBuffer.removeAll()
                return
            }
            guard receiveBuffer.distance(from: cursor, to: receiveBuffer.endIndex) >= 4 + len else { break }
            let start = receiveBuffer.index(cursor, offsetBy: 4)
            let end = receiveBuffer.index(start, offsetBy: len)
            let body = Data(receiveBuffer[start..<end])
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               obj["type"] as? String == AudioWire.ackType {
                if !confirmed {
                    Log.info("audio channel confirmed by receiver")
                    setConfirmed(true)
                }
            }
            cursor = end
        }
        if cursor > receiveBuffer.startIndex {
            receiveBuffer.removeSubrange(receiveBuffer.startIndex..<cursor)
        }
    }

    private func scheduleRetry(generation: UInt64) {
        guard dialGeneration == generation else { return }
        closeConnection()
        guard !stopped, enabled, desiredHost != nil, desiredPort != nil, desiredToken != nil else { return }
        let retryGen = dialGeneration
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.dialGeneration == retryGen, !self.stopped else { return }
            self.reconcileConnection()
        }
    }

    private func closeConnection() {
        dialGeneration &+= 1
        let old = connection
        connection = nil
        connectionReady = false
        pendingSends = 0
        activeHost = nil
        activePort = nil
        activeToken = nil
        receiveBuffer.removeAll(keepingCapacity: true)
        setConfirmed(false)
        old?.cancel()
    }

    private func setConfirmed(_ value: Bool) {
        guard confirmed != value else { return }
        confirmed = value
        let callback = onActiveStateChanged
        DispatchQueue.main.async {
            callback?(value)
        }
    }

    // MARK: - CMSampleBuffer extraction

    private func extractInterleavedS16LE(from sampleBuffer: CMSampleBuffer,
                                         into output: inout [Int16]) -> Int {
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numSamples > 0,
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return 0
        }
        let asbd = asbdPtr.pointee

        var sizeNeeded = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &sizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: nil)
        guard sizeStatus == noErr, sizeNeeded >= MemoryLayout<AudioBufferList>.size else {
            return 0
        }

        if ablRawCapacity < sizeNeeded || ablRawStorage == nil {
            ablRawStorage?.deallocate()
            ablRawStorage = UnsafeMutableRawPointer.allocate(
                byteCount: sizeNeeded,
                alignment: MemoryLayout<AudioBufferList>.alignment)
            ablRawCapacity = sizeNeeded
        }
        guard let rawABL = ablRawStorage else { return 0 }
        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: sizeNeeded,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer)
        guard status == noErr else { return 0 }

        return withExtendedLifetime(blockBuffer) {
            let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
            var slices: [UnsafeRawBufferPointer] = []
            slices.reserveCapacity(abl.count)
            for buf in abl {
                slices.append(UnsafeRawBufferPointer(start: buf.mData, count: Int(buf.mDataByteSize)))
            }
            return AudioSampleConverter.convertToInterleavedS16LE(
                asbd: asbd,
                buffers: slices,
                frameCount: numSamples,
                into: &output)
        }
    }
}

// MARK: - Pure format conversion (unit-tested in MacTests)

enum AudioSampleConverter {
    /// Convert arbitrary Linear PCM `AudioBufferList` slices (non-interleaved or
    /// interleaved, Float32 / Int16 / Int32, mono or multi-channel, any sample
    /// rate) into 48 kHz stereo interleaved S16LE samples in `output`.
    /// Returns the number of 48 kHz stereo frames written.
    @discardableResult
    static func convertToInterleavedS16LE(asbd: AudioStreamBasicDescription,
                                          buffers: [UnsafeRawBufferPointer],
                                          frameCount: Int,
                                          into output: inout [Int16]) -> Int {
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              frameCount > 0,
              asbd.mChannelsPerFrame >= 1,
              !buffers.isEmpty else {
            return 0
        }

        let flags = asbd.mFormatFlags
        let isFloat = (flags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (flags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (flags & kAudioFormatFlagIsNonInterleaved) != 0
        let isBigEndian = (flags & kAudioFormatFlagIsBigEndian) != 0
        let bits = Int(asbd.mBitsPerChannel)
        let channels = Int(asbd.mChannelsPerFrame)

        guard (isFloat && bits == 32) || (isSignedInt && (bits == 16 || bits == 32)) else {
            return 0
        }
        let bytesPerSample = bits / 8

        if isNonInterleaved {
            guard buffers[0].count >= frameCount * bytesPerSample else { return 0 }
            if channels >= 2, buffers.count >= 2 {
                guard buffers[1].count >= frameCount * bytesPerSample else { return 0 }
            }
        } else {
            guard buffers[0].count >= frameCount * channels * bytesPerSample else { return 0 }
        }

        func sampleAt(channel: Int, frame: Int) -> Float {
            let effectiveChannel: Int
            let rawBuf: UnsafeRawBufferPointer
            let byteOffset: Int
            if isNonInterleaved {
                effectiveChannel = min(channel, buffers.count - 1)
                rawBuf = buffers[effectiveChannel]
                byteOffset = frame * bytesPerSample
            } else {
                effectiveChannel = min(channel, channels - 1)
                rawBuf = buffers[0]
                byteOffset = (frame * channels + effectiveChannel) * bytesPerSample
            }
            guard let base = rawBuf.baseAddress else { return 0 }
            if isFloat {
                let rawBits = base.loadUnaligned(fromByteOffset: byteOffset, as: UInt32.self)
                let hostBits = isBigEndian ? UInt32(bigEndian: rawBits) : UInt32(littleEndian: rawBits)
                let v = Float(bitPattern: hostBits)
                return v.isFinite ? v : 0
            } else if bits == 16 {
                let rawInt = base.loadUnaligned(fromByteOffset: byteOffset, as: Int16.self)
                let v = isBigEndian ? Int16(bigEndian: rawInt) : Int16(littleEndian: rawInt)
                return Float(v) * (1.0 / 32768.0)
            } else {
                let rawInt = base.loadUnaligned(fromByteOffset: byteOffset, as: Int32.self)
                let v = isBigEndian ? Int32(bigEndian: rawInt) : Int32(littleEndian: rawInt)
                return Float(v) * (1.0 / 2147483648.0)
            }
        }

        func quantize(_ sample: Float) -> Int16 {
            let clamped = min(1.0, max(-1.0, sample))
            let scaled = (clamped * 32767.0).rounded()
            return Int16(clamping: Int32(scaled)).littleEndian
        }

        let inputRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : Double(AudioWire.sampleRate)
        let targetRate = Double(AudioWire.sampleRate)

        if abs(inputRate - targetRate) < 0.5 {
            let needed = frameCount * 2
            if output.count < needed { output = [Int16](repeating: 0, count: needed) }
            let rightChannel = channels >= 2 ? 1 : 0
            for f in 0..<frameCount {
                let l = sampleAt(channel: 0, frame: f)
                let r = rightChannel == 0 ? l : sampleAt(channel: 1, frame: f)
                output[f * 2] = quantize(l)
                output[f * 2 + 1] = quantize(r)
            }
            return frameCount
        }

        // Linear-interpolation fallback when input sample rate differs from 48 kHz.
        let outFrames = max(1, Int((Double(frameCount) * targetRate / inputRate).rounded()))
        let needed = outFrames * 2
        if output.count < needed { output = [Int16](repeating: 0, count: needed) }
        let ratio = inputRate / targetRate
        let rightChannel = channels >= 2 ? 1 : 0
        for outIdx in 0..<outFrames {
            let srcPos = Double(outIdx) * ratio
            let i0 = min(frameCount - 1, Int(srcPos))
            let i1 = min(frameCount - 1, i0 + 1)
            let frac = Float(srcPos - Double(i0))
            let l0 = sampleAt(channel: 0, frame: i0)
            let l1 = sampleAt(channel: 0, frame: i1)
            let l = l0 + (l1 - l0) * frac
            let r: Float
            if rightChannel == 0 {
                r = l
            } else {
                let r0 = sampleAt(channel: 1, frame: i0)
                let r1 = sampleAt(channel: 1, frame: i1)
                r = r0 + (r1 - r0) * frac
            }
            output[outIdx * 2] = quantize(l)
            output[outIdx * 2 + 1] = quantize(r)
        }
        return outFrames
    }
}
