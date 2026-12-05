import Compression
import CoreVideo
import Foundation

/// Multi-core dirty-tile LZ4 BGRA encoder for high-bandwidth wired links
/// (Thunderbolt Bridge / Ethernet).
///
/// Keeps a copy of the exact last transmitted 4:4:4 BGRA framebuffer so any
/// frame dropped under backpressure leaves the delta state intact — the next
/// admitted frame still transmits every changed tile cleanly.
final class TileEncoder {
    enum Submission: Equatable {
        case submitted
        case busy
        case invalidated
    }

    struct EncodedFrame {
        let data: Data
        let tileCount: Int
        let totalTiles: Int
        let isKeyframe: Bool
        let submittedAt: Date
        let emittedAt: Date
    }

    /// Thread-safe holder mirroring `VideoEncoder.Reference`.
    final class Reference {
        private let lock = NSLock()
        private var encoder: TileEncoder?

        var current: TileEncoder? {
            lock.lock()
            defer { lock.unlock() }
            return encoder
        }

        func replace(with new: TileEncoder?) {
            let previous: TileEncoder?
            lock.lock()
            previous = encoder
            encoder = new
            lock.unlock()
            previous?.invalidate()
        }

        func invalidate(ifCurrent target: TileEncoder) {
            var shouldInvalidate = false
            lock.lock()
            if encoder === target {
                encoder = nil
                shouldInvalidate = true
            }
            lock.unlock()
            if shouldInvalidate { target.invalidate() }
        }
    }

    let configuration: VideoStreamConfiguration
    let tileSize: Int
    let maxInFlight: Int

    private let outputQueue: DispatchQueue
    private let workQueue = DispatchQueue(label: "sender.tile.encode", qos: .userInteractive)
    private let lock = NSLock()
    private var isInvalidated = false
    private var inFlightCount = 0

    // Owned exclusively by `workQueue` until `invalidate()` / `deinit`.
    private var prevFrame: UnsafeMutablePointer<UInt8>?
    private var prevWidth = 0
    private var prevHeight = 0
    private var prevValid = false

    var inFlight: Int {
        lock.lock()
        defer { lock.unlock() }
        return inFlightCount
    }

    init(configuration: VideoStreamConfiguration,
         tileSize: Int = TileWire.defaultTileSize,
         maxInFlight: Int = 1,
         outputQueue: DispatchQueue) {
        self.configuration = configuration
        self.tileSize = tileSize
        self.maxInFlight = max(1, maxInFlight)
        self.outputQueue = outputQueue
    }

    deinit {
        if let prevFrame { prevFrame.deallocate() }
    }

    /// Reconnect / transport reset: force the next admitted frame to refresh
    /// the full canvas.
    func forgetInFlight() {
        workQueue.async { [weak self] in
            self?.prevValid = false
        }
    }

    func invalidate() {
        lock.lock()
        guard !isInvalidated else {
            lock.unlock()
            return
        }
        isInvalidated = true
        lock.unlock()
        workQueue.async { [weak self] in
            guard let self else { return }
            if let prev = self.prevFrame {
                prev.deallocate()
                self.prevFrame = nil
            }
            self.prevWidth = 0
            self.prevHeight = 0
            self.prevValid = false
        }
    }

    @discardableResult
    func encode(_ pixelBuffer: CVPixelBuffer,
                forceKeyframe: Bool = false,
                completion: @escaping (EncodedFrame) -> Void) -> Submission {
        lock.lock()
        guard !isInvalidated else {
            lock.unlock()
            return .invalidated
        }
        guard inFlightCount < maxInFlight else {
            lock.unlock()
            return .busy
        }
        inFlightCount += 1
        lock.unlock()

        let submittedAt = Date()
        workQueue.async { [weak self] in
            guard let self else { return }
            let encoded = self.encodeOnWorkQueue(pixelBuffer,
                                                 forceKeyframe: forceKeyframe,
                                                 submittedAt: submittedAt)
            self.outputQueue.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let stillLive = !self.isInvalidated
                if self.inFlightCount > 0 { self.inFlightCount -= 1 }
                self.lock.unlock()
                guard stillLive, let encoded else { return }
                completion(encoded)
            }
        }
        return .submitted
    }

    private func encodeOnWorkQueue(_ pixelBuffer: CVPixelBuffer,
                                   forceKeyframe: Bool,
                                   submittedAt: Date) -> EncodedFrame? {
        lock.lock()
        let invalidatedNow = isInvalidated
        lock.unlock()
        guard !invalidatedNow else { return nil }

        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return nil
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return nil }

        let prevStride = width * 4
        let frameByteCount = prevStride * height
        var isKeyframe = forceKeyframe || !prevValid || prevWidth != width || prevHeight != height

        if prevFrame == nil || prevWidth != width || prevHeight != height {
            if let old = prevFrame { old.deallocate() }
            prevFrame = UnsafeMutablePointer<UInt8>.allocate(capacity: frameByteCount)
            prevWidth = width
            prevHeight = height
            isKeyframe = true
        }
        guard let prevBase = prevFrame else { return nil }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let rawSrc = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let srcBase = rawSrc.assumingMemoryBound(to: UInt8.self)
        let srcStride = CVPixelBufferGetBytesPerRow(pixelBuffer)

        let tileSize = self.tileSize
        let cols = (width + tileSize - 1) / tileSize
        let rows = (height + tileSize - 1) / tileSize
        let totalTiles = cols * rows
        let maxTileBytes = tileSize * tileSize * 4
        let scratchSize = compression_encode_scratch_buffer_size(COMPRESSION_LZ4_RAW)
        let workers = min(rows, max(1, ProcessInfo.processInfo.activeProcessorCount))

        let workerOutputs = UnsafeMutablePointer<[UInt8]>.allocate(capacity: workers)
        let workerCounts = UnsafeMutablePointer<Int>.allocate(capacity: workers)
        workerOutputs.initialize(repeating: [], count: workers)
        workerCounts.initialize(repeating: 0, count: workers)
        defer {
            workerOutputs.deinitialize(count: workers)
            workerOutputs.deallocate()
            workerCounts.deinitialize(count: workers)
            workerCounts.deallocate()
        }

        let fullRowBytes = width * 4
        let tileRowBytes = tileSize * 4

        DispatchQueue.concurrentPerform(iterations: workers) { workerIdx in
            let rowStart = (rows * workerIdx) / workers
            let rowEnd = (rows * (workerIdx + 1)) / workers
            guard rowStart < rowEnd else { return }

            // Allocate tile compression scratch lazily — clean workers touch
            // zero heap memory.
            var packBuf: UnsafeMutablePointer<UInt8>? = nil
            var compBuf: UnsafeMutablePointer<UInt8>? = nil
            var scratch: UnsafeMutableRawPointer? = nil
            defer {
                packBuf?.deallocate()
                compBuf?.deallocate()
                scratch?.deallocate()
            }

            var out: [UInt8] = []
            var dirtyTotal = 0
            var dirtyCols = [Bool](repeating: false, count: cols)

            for ty in rowStart..<rowEnd {
                let y0 = ty * tileSize
                let tileH = min(tileSize, height - y0)
                var rowHasDirty = isKeyframe

                if isKeyframe {
                    for tx in 0..<cols { dirtyCols[tx] = true }
                } else {
                    for tx in 0..<cols { dirtyCols[tx] = false }
                    // Sequential scanline pass: streams contiguously through
                    // RAM at full memory bandwidth instead of jumping 20 KB per
                    // tile row.
                    for row in 0..<tileH {
                        let sLine = srcBase.advanced(by: (y0 + row) * srcStride)
                        let pLine = prevBase.advanced(by: (y0 + row) * prevStride)
                        // Fast full-scanline skip: if the entire 20 KB scanline
                        // is unchanged, skip all 40 tile columns at once.
                        if memcmp(sLine, pLine, fullRowBytes) == 0 { continue }
                        rowHasDirty = true
                        for tx in 0..<cols where !dirtyCols[tx] {
                            let xOff = tx * tileRowBytes
                            let len = min(tileRowBytes, fullRowBytes - xOff)
                            if memcmp(sLine.advanced(by: xOff), pLine.advanced(by: xOff), len) != 0 {
                                dirtyCols[tx] = true
                            }
                        }
                    }
                }

                guard rowHasDirty else { continue }

                if packBuf == nil {
                    packBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: maxTileBytes)
                    compBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: maxTileBytes)
                    if scratchSize > 0 {
                        scratch = UnsafeMutableRawPointer.allocate(byteCount: scratchSize, alignment: 16)
                    }
                }
                let pack = packBuf!
                let comp = compBuf!

                for tx in 0..<cols where dirtyCols[tx] {
                    let x0 = tx * tileSize
                    let tileW = min(tileSize, width - x0)
                    let rowBytes = tileW * 4
                    let srcTileOrigin = srcBase.advanced(by: y0 * srcStride + x0 * 4)
                    let prevTileOrigin = prevBase.advanced(by: y0 * prevStride + x0 * 4)

                    for row in 0..<tileH {
                        let s = srcTileOrigin.advanced(by: row * srcStride)
                        let p = prevTileOrigin.advanced(by: row * prevStride)
                        let d = pack.advanced(by: row * rowBytes)
                        memcpy(p, s, rowBytes)
                        memcpy(d, s, rowBytes)
                    }

                    let rawCount = rowBytes * tileH
                    let (codec, compCount) = TileWire.compressTile(
                        src: pack, srcCount: rawCount,
                        dst: comp, dstCapacity: maxTileBytes,
                        scratch: scratch
                    )
                    if out.isEmpty {
                        out.reserveCapacity(min(cols * 8192, 512_000))
                    }
                    TileWire.appendTileHeader(tx: tx, ty: ty, codec: codec,
                                              payloadLength: compCount, into: &out)
                    out.append(contentsOf: UnsafeBufferPointer(start: comp, count: compCount))
                    dirtyTotal += 1
                }
            }

            workerOutputs[workerIdx] = out
            workerCounts[workerIdx] = dirtyTotal
        }

        prevValid = true

        var totalDirty = 0
        var payloadBytes = 0
        for w in 0..<workers {
            totalDirty += workerCounts[w]
            payloadBytes += workerOutputs[w].count
        }

        let emittedAt = Date()
        if totalDirty == 0 && !isKeyframe {
            return EncodedFrame(data: Data(), tileCount: 0, totalTiles: totalTiles,
                                isKeyframe: false, submittedAt: submittedAt, emittedAt: emittedAt)
        }

        let header = TileWire.Header(
            width: width,
            height: height,
            tileSize: tileSize,
            flags: isKeyframe ? TileWire.flagKeyframe : 0,
            tileCount: totalDirty,
            captureMs: submittedAt.timeIntervalSince1970 * 1000.0,
            sendMs: emittedAt.timeIntervalSince1970 * 1000.0
        )

        var packet = Data(count: TileWire.headerSize + payloadBytes)
        packet.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            TileWire.writeHeader(header, into: base)
            var cursor = TileWire.headerSize
            for w in 0..<workers {
                let slice = workerOutputs[w]
                guard !slice.isEmpty else { continue }
                slice.withUnsafeBytes { sRaw in
                    if let sBase = sRaw.baseAddress {
                        memcpy(base.advanced(by: cursor), sBase, sRaw.count)
                    }
                }
                cursor += slice.count
            }
        }

        return EncodedFrame(data: packet, tileCount: totalDirty, totalTiles: totalTiles,
                            isKeyframe: isKeyframe, submittedAt: submittedAt, emittedAt: emittedAt)
    }
}
