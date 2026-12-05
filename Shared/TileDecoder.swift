// Compiled into MacReceiver, MacSender, iOS, and MacTests.

import Compression
import CoreMedia
import CoreVideo
import Foundation

/// Double-buffered IOSurface-backed dirty-tile LZ4 BGRA decoder.
///
/// Maintains two `32BGRA` `CVPixelBuffer`s so the display layer never reads a
/// buffer while the next frame's tiles are being written. On frame `k`, only
/// tiles written on frame `k - 1` (and not overwritten on frame `k`) are synced
/// from the previous buffer, keeping per-frame work strictly proportional to
/// dirty tiles.
final class TileDecoder {
    struct DecodedFrame {
        let sampleBuffer: CMSampleBuffer
        let header: TileWire.Header
        let decodeMs: Double
        let sizeChanged: Bool
    }

    private var buffers: [CVPixelBuffer] = []
    private var formatDesc: CMVideoFormatDescription?
    private var width = 0
    private var height = 0
    private var tileSize = 0
    private var activeIndex = 0
    private var prevDirtyTiles: [Int] = []
    private var hasCompleteFrame = false

    func reset() {
        buffers.removeAll()
        formatDesc = nil
        width = 0
        height = 0
        tileSize = 0
        activeIndex = 0
        prevDirtyTiles.removeAll()
        hasCompleteFrame = false
    }

    func decode(_ data: Data) -> DecodedFrame? {
        let startUptime = ProcessInfo.processInfo.systemUptime
        guard let parsed = TileWire.parseFrame(data) else { return nil }
        let header = parsed.header

        var sizeChanged = false
        if buffers.count != 2 || width != header.width || height != header.height || tileSize != header.tileSize {
            guard allocateBuffers(width: header.width, height: header.height) else { return nil }
            width = header.width
            height = header.height
            tileSize = header.tileSize
            activeIndex = 0
            prevDirtyTiles.removeAll()
            hasCompleteFrame = false
            sizeChanged = true
        }
        guard let formatDesc else { return nil }

        // Ignore delta frames arriving before the first keyframe after reset.
        if !hasCompleteFrame && !header.isKeyframe {
            return nil
        }

        let dstBuffer = buffers[activeIndex]
        let srcBuffer = buffers[1 - activeIndex]

        guard CVPixelBufferLockBaseAddress(dstBuffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(dstBuffer, []) }
        guard CVPixelBufferLockBaseAddress(srcBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(srcBuffer, .readOnly) }

        guard let dstRaw = CVPixelBufferGetBaseAddress(dstBuffer),
              let srcRaw = CVPixelBufferGetBaseAddress(srcBuffer) else { return nil }
        let dstBase = dstRaw.assumingMemoryBound(to: UInt8.self)
        let srcBase = srcRaw.assumingMemoryBound(to: UInt8.self)
        let dstStride = CVPixelBufferGetBytesPerRow(dstBuffer)
        let srcStride = CVPixelBufferGetBytesPerRow(srcBuffer)

        let cols = header.cols
        let totalTiles = cols * header.rows
        var currDirtyMask = [Bool](repeating: false, count: totalTiles)
        var currDirtyIndices: [Int] = []
        currDirtyIndices.reserveCapacity(parsed.tiles.count)
        for tile in parsed.tiles {
            let idx = tile.ty * cols + tile.tx
            currDirtyMask[idx] = true
            currDirtyIndices.append(idx)
        }

        // Sync tiles modified on frame N-1 (but not N) from srcBuffer -> dstBuffer.
        if !header.isKeyframe && !prevDirtyTiles.isEmpty {
            let syncTiles = prevDirtyTiles.filter { idx in
                idx < totalTiles && !currDirtyMask[idx]
            }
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

        hasCompleteFrame = true
        prevDirtyTiles = currDirtyIndices
        activeIndex = 1 - activeIndex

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

    private func allocateBuffers(width: Int, height: Int) -> Bool {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var created: [CVPixelBuffer] = []
        for _ in 0..<2 {
            var pb: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault, width, height,
                kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb
            )
            guard status == kCVReturnSuccess, let pb else { return false }
            CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey,
                                  kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey,
                                  kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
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
