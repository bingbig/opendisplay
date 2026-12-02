// Compiled into BOTH the Mac and iOS targets (see project.yml `sources`).
// Real-time safe stereo ring buffer with prebuffering, bounded latency
// trim-oldest resync, and short linear ramps to prevent audible clicks/pops.

import Foundation
import os.lock

final class AudioRingBuffer: @unchecked Sendable {
    struct Stats: Equatable {
        var bufferedFrames: Int
        var primed: Bool
        var packetsWritten: UInt64
        var underruns: UInt64
        var trimEvents: UInt64
        var trimmedFrames: UInt64
    }

    let capacityFrames: Int
    let prebufferFrames: Int
    let maxBufferedFrames: Int
    let trimTargetFrames: Int
    let fadeFrames: Int

    private let lockPtr: UnsafeMutablePointer<os_unfair_lock_s>
    /// Interleaved stereo `[L0, R0, L1, R1, ...]` pre-allocated once.
    private var samples: [Float]
    /// Scratch tail saved before a trim-oldest jump for click-free crossfading.
    private var crossfadeOld: [Float]
    private var readFrame = 0
    private var writeFrame = 0
    private var countFrames = 0
    private var primed = false
    private var fadeInTotal = 0
    private var fadeInRemaining = 0

    private var packetsWritten: UInt64 = 0
    private var underruns: UInt64 = 0
    private var trimEvents: UInt64 = 0
    private var trimmedFrames: UInt64 = 0

    /// Defaults tuned for 48 kHz stereo over LAN / Wi-Fi:
    /// - 40 ms prebuffer (`1920` frames) aligns closely with ~38 ms video e2e.
    /// - 100 ms ceiling (`4800` frames) absorbs Wi-Fi bursts; exceeding it trims
    ///   smoothly back to 50 ms (`2400` frames) with a 2 ms (`96` frames) crossfade.
    init(capacityFrames: Int = 9_600,
         prebufferFrames: Int = 1_920,
         maxBufferedFrames: Int = 4_800,
         trimTargetFrames: Int = 2_400,
         fadeFrames: Int = 96) {
        let cap = max(256, capacityFrames)
        let maxBuf = min(cap, max(64, maxBufferedFrames))
        let trimTarget = min(maxBuf, max(32, trimTargetFrames))
        let prebuf = min(trimTarget, max(16, prebufferFrames))
        let fade = min(prebuf, max(1, fadeFrames))

        self.capacityFrames = cap
        self.prebufferFrames = prebuf
        self.maxBufferedFrames = maxBuf
        self.trimTargetFrames = trimTarget
        self.fadeFrames = fade
        self.samples = [Float](repeating: 0, count: cap * 2)
        self.crossfadeOld = [Float](repeating: 0, count: fade * 2)

        self.lockPtr = .allocate(capacity: 1)
        self.lockPtr.initialize(to: os_unfair_lock_s())
    }

    deinit {
        lockPtr.deinitialize(count: 1)
        lockPtr.deallocate()
    }

    func reset() {
        os_unfair_lock_lock(lockPtr)
        readFrame = 0
        writeFrame = 0
        countFrames = 0
        primed = false
        fadeInTotal = 0
        fadeInRemaining = 0
        os_unfair_lock_unlock(lockPtr)
    }

    func stats() -> Stats {
        os_unfair_lock_lock(lockPtr)
        let s = Stats(bufferedFrames: countFrames,
                      primed: primed,
                      packetsWritten: packetsWritten,
                      underruns: underruns,
                      trimEvents: trimEvents,
                      trimmedFrames: trimmedFrames)
        os_unfair_lock_unlock(lockPtr)
        return s
    }

    /// Push interleaved signed 16-bit little-endian stereo frames from the
    /// network queue.
    func writeS16LE(_ raw: UnsafeRawBufferPointer, frameCount: Int) {
        guard frameCount > 0, raw.count >= frameCount * 4,
              let base = raw.baseAddress else { return }

        // If a single write somehow exceeds capacity, keep only its newest tail.
        let framesToWrite = min(frameCount, capacityFrames)
        let skipInputFrames = frameCount - framesToWrite
        let scale: Float = 1.0 / 32768.0

        os_unfair_lock_lock(lockPtr)
        defer { os_unfair_lock_unlock(lockPtr) }

        packetsWritten &+= 1

        // Ensure raw ring capacity first, and enforce the bounded latency ceiling.
        let projected = countFrames + framesToWrite
        if projected > maxBufferedFrames {
            let desiredAfterWrite = max(trimTargetFrames, framesToWrite)
            let dropCount = min(countFrames, projected - desiredAfterWrite)
            if dropCount > 0 {
                trimOldestLocked(dropFrames: dropCount)
            }
        }

        // Write converted Float32 samples into circular storage.
        var inByteOffset = skipInputFrames * 4
        var dstFrame = writeFrame
        for _ in 0..<framesToWrite {
            let sL = Int16(littleEndian: base.loadUnaligned(fromByteOffset: inByteOffset, as: Int16.self))
            let sR = Int16(littleEndian: base.loadUnaligned(fromByteOffset: inByteOffset + 2, as: Int16.self))
            samples[dstFrame * 2] = Float(sL) * scale
            samples[dstFrame * 2 + 1] = Float(sR) * scale
            inByteOffset += 4
            dstFrame += 1
            if dstFrame == capacityFrames { dstFrame = 0 }
        }
        writeFrame = dstFrame
        countFrames += framesToWrite

        if !primed, countFrames >= prebufferFrames {
            primed = true
            fadeInTotal = fadeFrames
            fadeInRemaining = fadeFrames
        }
    }

    /// Pull planar Float32 stereo frames on the real-time CoreAudio render thread.
    /// Zero allocations, zero blocking I/O.
    @discardableResult
    func readPlanar(left: UnsafeMutablePointer<Float>,
                    right: UnsafeMutablePointer<Float>,
                    frameCount: Int) -> Int {
        guard frameCount > 0 else { return 0 }

        os_unfair_lock_lock(lockPtr)
        guard primed, countFrames > 0 else {
            if primed {
                primed = false
                underruns &+= 1
            }
            os_unfair_lock_unlock(lockPtr)
            memset(left, 0, frameCount * MemoryLayout<Float>.size)
            memset(right, 0, frameCount * MemoryLayout<Float>.size)
            return 0
        }

        let toRead = min(frameCount, countFrames)
        let underran = toRead < frameCount
        var srcFrame = readFrame

        for i in 0..<toRead {
            var l = samples[srcFrame * 2]
            var r = samples[srcFrame * 2 + 1]

            if fadeInRemaining > 0, fadeInTotal > 0 {
                let progressed = fadeInTotal - fadeInRemaining + 1
                let gain = Float(progressed) / Float(fadeInTotal)
                l *= gain
                r *= gain
                fadeInRemaining -= 1
            }

            left[i] = l
            right[i] = r
            srcFrame += 1
            if srcFrame == capacityFrames { srcFrame = 0 }
        }

        readFrame = srcFrame
        countFrames -= toRead

        if underran {
            // Smoothly ramp the tail of available samples to zero to prevent an
            // audible click before re-entering the prebuffer state.
            let ramp = min(toRead, fadeFrames)
            if ramp > 0 {
                let start = toRead - ramp
                for k in 0..<ramp {
                    let gain = Float(ramp - 1 - k) / Float(ramp)
                    left[start + k] *= gain
                    right[start + k] *= gain
                }
            }
            primed = false
            fadeInRemaining = 0
            underruns &+= 1
        }
        os_unfair_lock_unlock(lockPtr)

        if toRead < frameCount {
            let rem = frameCount - toRead
            memset(left.advanced(by: toRead), 0, rem * MemoryLayout<Float>.size)
            memset(right.advanced(by: toRead), 0, rem * MemoryLayout<Float>.size)
        }
        return toRead
    }

    /// Must be called with `lockPtr` held. Advances `readFrame` by `dropFrames`
    /// and crossfades the old read head into the new read head over up to
    /// `fadeFrames` frames so trimming Wi-Fi burst backlog produces no click.
    private func trimOldestLocked(dropFrames: Int) {
        guard dropFrames > 0, dropFrames <= countFrames else { return }
        let remainingAfterDrop = countFrames - dropFrames
        let overlap = min(fadeFrames, min(dropFrames, remainingAfterDrop))

        if overlap > 0 {
            var oldIdx = readFrame
            for i in 0..<overlap {
                crossfadeOld[i * 2] = samples[oldIdx * 2]
                crossfadeOld[i * 2 + 1] = samples[oldIdx * 2 + 1]
                oldIdx += 1
                if oldIdx == capacityFrames { oldIdx = 0 }
            }
        }

        readFrame = (readFrame + dropFrames) % capacityFrames
        countFrames = remainingAfterDrop
        trimEvents &+= 1
        trimmedFrames &+= UInt64(dropFrames)

        if overlap > 0 {
            var newIdx = readFrame
            for i in 0..<overlap {
                let t = Float(i + 1) / Float(overlap + 1)
                let omt = 1.0 - t
                samples[newIdx * 2] = crossfadeOld[i * 2] * omt + samples[newIdx * 2] * t
                samples[newIdx * 2 + 1] = crossfadeOld[i * 2 + 1] * omt + samples[newIdx * 2 + 1] * t
                newIdx += 1
                if newIdx == capacityFrames { newIdx = 0 }
            }
        }
    }
}
