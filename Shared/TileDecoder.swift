// Compiled into MacReceiver, MacSender, iOS, and MacTests.

import Compression
import CoreMedia
import CoreVideo
import Foundation
import IOSurface

/// Multi-buffered IOSurface-backed dirty-tile LZ4 BGRA decoder.
///
/// Maintains a ring of `32BGRA` `CVPixelBuffer`s (starting at 4, growing up to
/// 6 if WindowServer momentarily holds more) and checks `IOSurfaceIsInUse`
/// before writing so we never mutate an `IOSurface` while the GPU / compositor
/// is scanning it out to the display. Each tile tracks the frame generation it
/// was last updated at, so catching a reused buffer up from the latest frame
/// copies only tiles changed since that buffer was last presented.
final class TileDecoder {
    struct DecodedFrame {
        let sampleBuffer: CMSampleBuffer
        let header: TileWire.Header
        let decodeMs: Double
        let sizeChanged: Bool
    }

    private static let initialRingCount = 4
    private static let maxRingCount = 6

    private var buffers: [CVPixelBuffer] = []
    private var slotGenerations: [UInt64] = []
    private var tileGenerations: [UInt64] = []
    private var currentGeneration: UInt64 = 0
    private var lastPresentedIndex = -1
    private var formatDesc: CMVideoFormatDescription?
    private var width = 0
    private var height = 0
    private var tileSize = 0
    private var hasCompleteFrame = false

    func reset() {
        buffers.removeAll()
        slotGenerations.removeAll()
        tileGenerations.removeAll()
        currentGeneration = 0
        lastPresentedIndex = -1
        formatDesc = nil
        width = 0
        height = 0
        tileSize = 0
        hasCompleteFrame = false
    }

    func decode(_ data: Data) -> DecodedFrame? {
        let startUptime = ProcessInfo.processInfo.systemUptime
        guard let parsed = TileWire.parseFrame(data) else { return nil }
        let header = parsed.header
        let cols = header.cols
        let totalTiles = cols * header.rows

        var sizeChanged = false
        if buffers.isEmpty || width != header.width || height != header.height || tileSize != header.tileSize {
            guard allocateBuffers(width: header.width, height: header.height) else { return nil }
            width = header.width
            height = header.height
            tileSize = header.tileSize
            slotGenerations = [UInt64](repeating: 0, count: buffers.count)
            tileGenerations = [UInt64](repeating: 0, count: totalTiles)
            currentGeneration = 0
            lastPresentedIndex = -1
            hasCompleteFrame = false
            sizeChanged = true
        }
        guard let formatDesc else { return nil }

        // Ignore delta frames arriving before the first keyframe after reset.
        if !hasCompleteFrame && !header.isKeyframe {
            return nil
        }

        guard let dstIndex = acquireWritableSlot() else { return nil }
        let dstBuffer = buffers[dstIndex]
        let dstSlotGen = slotGenerations[dstIndex]
        let srcBuffer: CVPixelBuffer? = (lastPresentedIndex >= 0 && lastPresentedIndex != dstIndex)
            ? buffers[lastPresentedIndex]
            : nil

        guard CVPixelBufferLockBaseAddress(dstBuffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(dstBuffer, []) }
        var lockedSrc = false
        if let srcBuffer {
            guard CVPixelBufferLockBaseAddress(srcBuffer, .readOnly) == kCVReturnSuccess else { return nil }
            lockedSrc = true
        }
        defer {
            if lockedSrc, let srcBuffer {
                CVPixelBufferUnlockBaseAddress(srcBuffer, .readOnly)
            }
        }

        guard let dstRaw = CVPixelBufferGetBaseAddress(dstBuffer) else { return nil }
        let dstBase = dstRaw.assumingMemoryBound(to: UInt8.self)
        let dstStride = CVPixelBufferGetBytesPerRow(dstBuffer)

        var currDirtyMask = [Bool](repeating: false, count: totalTiles)
        var currDirtyIndices: [Int] = []
        currDirtyIndices.reserveCapacity(parsed.tiles.count)
        for tile in parsed.tiles {
            let idx = tile.ty * cols + tile.tx
            currDirtyMask[idx] = true
            currDirtyIndices.append(idx)
        }

        // Catch dstBuffer up from the latest presented frame: only tiles whose
        // generation is newer than dstBuffer's last generation (and not being
        // overwritten by this frame) need to be copied.
        if !header.isKeyframe, let srcBuffer, let srcRaw = CVPixelBufferGetBaseAddress(srcBuffer) {
            let srcBase = srcRaw.assumingMemoryBound(to: UInt8.self)
            let srcStride = CVPixelBufferGetBytesPerRow(srcBuffer)
            var syncTiles: [Int] = []
            for idx in 0..<totalTiles where !currDirtyMask[idx] && tileGenerations[idx] > dstSlotGen {
                syncTiles.append(idx)
            }
            if !syncTiles.isEmpty {
                let copyTile: (Int) -> Void = { i in
                    let idx = syncTiles[i]
                    let ty = idx / cols
                    let tx = idx % cols
                    let (tw, th) = TileWire.tileDimensions(tx: tx, ty: ty,
                                                           width: header.width, height: header.height,
                                                           tileSize: header.tileSize)
                    let x0 = tx * header.tileSize
                    let y0 = ty * header.tileSize
                    let rowBytes = tw * 4
                    let sOrigin = srcBase.advanced(by: y0 * srcStride + x0 * 4)
                    let dOrigin = dstBase.advanced(by: y0 * dstStride + x0 * 4)
                    for row in 0..<th {
                        memcpy(dOrigin.advanced(by: row * dstStride),
                               sOrigin.advanced(by: row * srcStride),
                               rowBytes)
                    }
                }
                if syncTiles.count > 8 {
                    DispatchQueue.concurrentPerform(iterations: syncTiles.count, execute: copyTile)
                } else {
                    for i in 0..<syncTiles.count { copyTile(i) }
                }
            }
        }

        // Decompress dirty tiles directly into dstBuffer.
        let maxTileBytes = header.tileSize * header.tileSize * 4
        let scratchSize = compression_decode_scratch_buffer_size(COMPRESSION_LZ4_RAW)
        var decodeFailed = false
        let failLock = NSLock()

        data.withUnsafeBytes { raw in
            guard let pktBase = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let tileCount = parsed.tiles.count
            guard tileCount > 0 else { return }
            let workers = tileCount > 8
                ? min(tileCount, max(1, ProcessInfo.processInfo.activeProcessorCount))
                : 1

            let runChunk: (Int) -> Void = { workerIdx in
                let start = (tileCount * workerIdx) / workers
                let end = (tileCount * (workerIdx + 1)) / workers
                guard start < end else { return }

                let unpackBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: maxTileBytes)
                let scratch: UnsafeMutableRawPointer? = scratchSize > 0
                    ? UnsafeMutableRawPointer.allocate(byteCount: scratchSize, alignment: 16)
                    : nil
                defer {
                    unpackBuf.deallocate()
                    scratch?.deallocate()
                }

                for i in start..<end {
                    let tile = parsed.tiles[i]
                    let (tw, th) = TileWire.tileDimensions(tx: tile.tx, ty: tile.ty,
                                                           width: header.width, height: header.height,
                                                           tileSize: header.tileSize)
                    let rowBytes = tw * 4
                    let expectedBytes = rowBytes * th
                    let x0 = tile.tx * header.tileSize
                    let y0 = tile.ty * header.tileSize
                    let dOrigin = dstBase.advanced(by: y0 * dstStride + x0 * 4)
                    let payloadPtr = pktBase.advanced(by: tile.payloadOffset)

                    if tile.codec == TileWire.tileCodecRaw {
                        guard tile.payloadLength == expectedBytes else {
                            failLock.lock(); decodeFailed = true; failLock.unlock()
                            return
                        }
                        for row in 0..<th {
                            memcpy(dOrigin.advanced(by: row * dstStride),
                                   payloadPtr.advanced(by: row * rowBytes),
                                   rowBytes)
                        }
                        continue
                    }

                    let ok = TileWire.decompressTile(
                        src: payloadPtr, srcCount: tile.payloadLength,
                        codec: tile.codec,
                        dst: unpackBuf, dstCount: expectedBytes,
                        scratch: scratch
                    )
                    guard ok else {
                        failLock.lock(); decodeFailed = true; failLock.unlock()
                        return
                    }
                    for row in 0..<th {
                        memcpy(dOrigin.advanced(by: row * dstStride),
                               unpackBuf.advanced(by: row * rowBytes),
                               rowBytes)
                    }
                }
            }

            if workers > 1 {
                DispatchQueue.concurrentPerform(iterations: workers, execute: runChunk)
            } else {
                runChunk(0)
            }
        }

        guard !decodeFailed else { return nil }

        currentGeneration &+= 1
        if header.isKeyframe {
            for idx in 0..<totalTiles { tileGenerations[idx] = currentGeneration }
        } else {
            for idx in currDirtyIndices { tileGenerations[idx] = currentGeneration }
        }
        slotGenerations[dstIndex] = currentGeneration
        lastPresentedIndex = dstIndex
        hasCompleteFrame = true

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: dstBuffer,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        )
        guard status == noErr, let sample else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        let decodeMs = (ProcessInfo.processInfo.systemUptime - startUptime) * 1000.0
        return DecodedFrame(sampleBuffer: sample, header: header, decodeMs: decodeMs, sizeChanged: sizeChanged)
    }

    private func isBufferInUse(_ pb: CVPixelBuffer) -> Bool {
        guard let surfaceRef = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else {
            return false
        }
        return IOSurfaceIsInUse(surfaceRef)
    }

    /// Pick a ring slot that is neither the most recently presented frame nor
    /// currently held by WindowServer / CoreAnimation for GPU scanout.
    private func acquireWritableSlot() -> Int? {
        let count = buffers.count
        guard count > 0 else { return nil }
        let start = (lastPresentedIndex + 1) % count
        // Prefer the freshest idle slot (highest generation) so catchup copies
        // the fewest dirty tiles.
        var bestIdle: Int? = nil
        var bestGen: UInt64 = 0
        for offset in 0..<count {
            let idx = (start + offset) % count
            if idx == lastPresentedIndex { continue }
            if !isBufferInUse(buffers[idx]) {
                let gen = slotGenerations[idx]
                if bestIdle == nil || gen > bestGen {
                    bestIdle = idx
                    bestGen = gen
                }
            }
        }
        if let bestIdle { return bestIdle }
        if buffers.count < Self.maxRingCount, let extra = createPixelBuffer(width: width, height: height) {
            buffers.append(extra)
            slotGenerations.append(0)
            return buffers.count - 1
        }
        // Fallback if WindowServer holds every buffer simultaneously: pick the
        // oldest slot other than lastPresentedIndex.
        var oldestIdx = start == lastPresentedIndex ? (start + 1) % count : start
        for idx in 0..<count where idx != lastPresentedIndex {
            if slotGenerations[idx] < slotGenerations[oldestIdx] {
                oldestIdx = idx
            }
        }
        return oldestIdx
    }

    private func createPixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb
        )
        guard status == kCVReturnSuccess, let pb else { return nil }
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        return pb
    }

    private func allocateBuffers(width: Int, height: Int) -> Bool {
        var created: [CVPixelBuffer] = []
        created.reserveCapacity(Self.initialRingCount)
        for _ in 0..<Self.initialRingCount {
            guard let pb = createPixelBuffer(width: width, height: height) else { return false }
            created.append(pb)
        }
        var desc: CMVideoFormatDescription?
        let descStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: created[0], formatDescriptionOut: &desc
        )
        guard descStatus == noErr, let desc else { return false }
        self.buffers = created
        self.formatDesc = desc
        return true
    }
}
