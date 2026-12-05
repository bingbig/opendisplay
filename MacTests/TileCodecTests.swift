import AVFoundation
import CoreMedia
import CoreVideo
import Network
import XCTest

final class TileCodecTests: XCTestCase {
    private func makeBGRA(width: Int, height: Int, fill: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary,
            &pb
        )
        precondition(status == kCVReturnSuccess && pb != nil)
        let buffer = pb!
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride)
            for x in 0..<width {
                let (b, g, r, a) = fill(x, y)
                let off = x * 4
                row[off] = b
                row[off + 1] = g
                row[off + 2] = r
                row[off + 3] = a
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private func assertBuffersPixelEqual(_ a: CVPixelBuffer, _ b: CVPixelBuffer,
                                         file: StaticString = #file, line: UInt = #line) {
        let w = CVPixelBufferGetWidth(a)
        let h = CVPixelBufferGetHeight(a)
        XCTAssertEqual(w, CVPixelBufferGetWidth(b), file: file, line: line)
        XCTAssertEqual(h, CVPixelBufferGetHeight(b), file: file, line: line)
        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(a, .readOnly)
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
        }
        let baseA = CVPixelBufferGetBaseAddress(a)!.assumingMemoryBound(to: UInt8.self)
        let baseB = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
        let strideA = CVPixelBufferGetBytesPerRow(a)
        let strideB = CVPixelBufferGetBytesPerRow(b)
        let rowBytes = w * 4
        for y in 0..<h {
            if memcmp(baseA.advanced(by: y * strideA), baseB.advanced(by: y * strideB), rowBytes) != 0 {
                XCTAssertTrue(false, "pixel mismatch at row \(y)", file: file, line: line)
                return
            }
        }
    }

    func testPreferredCodecSelectsLZ4TilesOnlyWhenWiredAndAdvertised() {
        let caps = [
            VideoCapability(codec: "h264", maxWidth: 4096, maxHeight: 2304, maxFrameRate: 60),
            VideoCapability(codec: "hevc", maxWidth: 5120, maxHeight: 2880, maxFrameRate: 60),
            VideoCapability(codec: "lz4tiles", maxWidth: 5120, maxHeight: 2880, maxFrameRate: 60),
        ]
        XCTAssertEqual(
            VideoStreamConfiguration.preferredCodec(receiverCapabilities: caps,
                                                    senderEncodesHEVC: true,
                                                    preferLZ4Tiles: true),
            "lz4tiles"
        )
        XCTAssertEqual(
            VideoStreamConfiguration.preferredCodec(receiverCapabilities: caps,
                                                    senderEncodesHEVC: true,
                                                    preferLZ4Tiles: false),
            "hevc"
        )
        let legacyCaps = [
            VideoCapability(codec: "h264", maxWidth: 4096, maxHeight: 2304, maxFrameRate: 60),
            VideoCapability(codec: "hevc", maxWidth: 5120, maxHeight: 2880, maxFrameRate: 60),
        ]
        XCTAssertEqual(
            VideoStreamConfiguration.preferredCodec(receiverCapabilities: legacyCaps,
                                                    senderEncodesHEVC: true,
                                                    preferLZ4Tiles: true),
            "hevc"
        )
    }

    func testMalformedPacketsAreRejectedSafely() {
        XCTAssertFalse(TileWire.isTileFrame(Data()))
        XCTAssertFalse(TileWire.isTileFrame(Data("{\"type\":\"ping\"}".utf8)))
        XCTAssertNil(TileWire.parseFrame(Data(repeating: 0, count: 16)))
        var bad = Data(count: 32)
        bad[0] = 0x4F; bad[1] = 0x44; bad[2] = 0x54; bad[3] = 0x4C
        XCTAssertNil(TileWire.parseFrame(bad)) // width/height = 0
    }

    func testLosslessRoundTripWithPartialTilesAndDoubleBufferSync() {
        // Non-multiple of 128 in both dimensions: 600x350 -> 5x3 tiles with partial right/bottom edges.
        let w = 600, h = 350
        let queue = DispatchQueue(label: "test.tile.out")
        let cfg = VideoStreamConfiguration(codec: TileWire.codecName,
                                           encodedSize: PixelSize(width: w, height: h),
                                           bitrate: 18_000_000, framesPerSecond: 60)
        let encoder = TileEncoder(configuration: cfg, tileSize: 128, outputQueue: queue)
        defer { encoder.invalidate() }
        let decoder = TileDecoder()

        func encodeSync(_ pb: CVPixelBuffer, keyframe: Bool = false) -> TileEncoder.EncodedFrame {
            let exp = expectation(description: "tile encode")
            var result: TileEncoder.EncodedFrame!
            let sub = encoder.encode(pb, forceKeyframe: keyframe) { frame in
                result = frame
                exp.fulfill()
            }
            XCTAssertEqual(sub, .submitted)
            wait(for: [exp], timeout: 5.0)
            return result
        }

        // Frame 0: full gradient keyframe.
        let f0 = makeBGRA(width: w, height: h) { x, y in
            (UInt8(x & 0xFF), UInt8(y & 0xFF), UInt8((x ^ y) & 0xFF), 255)
        }
        let e0 = encodeSync(f0, keyframe: true)
        XCTAssertTrue(e0.isKeyframe)
        XCTAssertEqual(e0.tileCount, 15) // 5 x 3
        let d0 = decoder.decode(e0.data)
        XCTAssertTrue(d0 != nil)
        XCTAssertTrue(d0!.sizeChanged)
        assertBuffersPixelEqual(f0, CMSampleBufferGetImageBuffer(d0!.sampleBuffer)!)

        // Frame 1: modify ONLY a small rect inside tile (1, 1).
        let f1 = makeBGRA(width: w, height: h) { x, y in
            if x >= 150 && x < 220 && y >= 140 && y < 210 {
                return (10, 200, 250, 255)
            }
            return (UInt8(x & 0xFF), UInt8(y & 0xFF), UInt8((x ^ y) & 0xFF), 255)
        }
        let e1 = encodeSync(f1)
        XCTAssertFalse(e1.isKeyframe)
        XCTAssertEqual(e1.tileCount, 1)
        let d1 = decoder.decode(e1.data)!
        XCTAssertFalse(d1.sizeChanged)
        assertBuffersPixelEqual(f1, CMSampleBufferGetImageBuffer(d1.sampleBuffer)!)

        // Frame 2: identical frame -> 0 dirty tiles.
        let e2 = encodeSync(f1)
        XCTAssertEqual(e2.tileCount, 0)

        // Frame 3: modify ONLY bottom-right partial edge tile (4, 2) while keeping tile (1, 1) from f1.
        // Verifies double-buffer sync carried tile (1, 1) from buf[1] into buf[0]!
        let f3 = makeBGRA(width: w, height: h) { x, y in
            if x >= 540 && y >= 290 {
                return (255, 80, 40, 255)
            }
            if x >= 150 && x < 220 && y >= 140 && y < 210 {
                return (10, 200, 250, 255)
            }
            return (UInt8(x & 0xFF), UInt8(y & 0xFF), UInt8((x ^ y) & 0xFF), 255)
        }
        let e3 = encodeSync(f3)
        XCTAssertEqual(e3.tileCount, 1)
        let d3 = decoder.decode(e3.data)!
        assertBuffersPixelEqual(f3, CMSampleBufferGetImageBuffer(d3.sampleBuffer)!)
    }

    func test5KThroughputBenchmark() {
        let w = 5120, h = 2880
        let queue = DispatchQueue(label: "test.tile.bench")
        let cfg = VideoStreamConfiguration(codec: TileWire.codecName,
                                           encodedSize: PixelSize(width: w, height: h),
                                           bitrate: 18_000_000, framesPerSecond: 60)
        let encoder = TileEncoder(configuration: cfg, tileSize: 128, outputQueue: queue)
        defer { encoder.invalidate() }
        let decoder = TileDecoder()

        // Create a realistic desktop-like 5K BGRA buffer (solid panels + text-like high-contrast stripes).
        var pbA: CVPixelBuffer?
        var pbB: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs, &pbA)
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs, &pbB)
        let bufA = pbA!, bufB = pbB!

        func fillDesktop(_ pb: CVPixelBuffer, scrollOffset: Int) {
            CVPixelBufferLockBaseAddress(pb, [])
            let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<h {
                let row = base.advanced(by: y * stride)
                let val: UInt8 = ((y + scrollOffset) % 32 < 4) ? 235 : 30
                memset(row, Int32(val), w * 4)
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
        }
        fillDesktop(bufA, scrollOffset: 0)
        fillDesktop(bufB, scrollOffset: 0)

        func encodeSync(_ pb: CVPixelBuffer, keyframe: Bool = false) -> (TileEncoder.EncodedFrame, Double) {
            let exp = expectation(description: "bench encode")
            var out: TileEncoder.EncodedFrame!
            encoder.encode(pb, forceKeyframe: keyframe) { f in out = f; exp.fulfill() }
            wait(for: [exp], timeout: 5.0)
            return (out, out.emittedAt.timeIntervalSince(out.submittedAt) * 1000.0)
        }

        // 1. 5K full keyframe (920 tiles)
        let (kf, kfEncMs) = encodeSync(bufA, keyframe: true)
        let kfDec = decoder.decode(kf.data)!
        print(String(format: "  [5K BENCH] Keyframe (100%%, %d tiles): enc=%.2fms dec=%.2fms size=%.2fMB",
                     kf.tileCount, kfEncMs, kfDec.decodeMs, Double(kf.data.count) / 1_048_576.0))
        XCTAssertEqual(kf.tileCount, 920)

        // 2. 5K ~10% dirty desktop update (modify a 1600x900 window region)
        CVPixelBufferLockBaseAddress(bufB, [])
        let baseB = CVPixelBufferGetBaseAddress(bufB)!.assumingMemoryBound(to: UInt8.self)
        let strideB = CVPixelBufferGetBytesPerRow(bufB)
        for y in 400..<1300 {
            memset(baseB.advanced(by: y * strideB + 1000 * 4), 180, 1600 * 4)
        }
        CVPixelBufferUnlockBaseAddress(bufB, [])

        let (d10, d10EncMs) = encodeSync(bufB)
        let d10Dec = decoder.decode(d10.data)!
        print(String(format: "  [5K BENCH] 10%% dirty (%d tiles): enc=%.2fms dec=%.2fms size=%.1fKB",
                     d10.tileCount, d10EncMs, d10Dec.decodeMs, Double(d10.data.count) / 1024.0))
        XCTAssertTrue(d10.tileCount > 80 && d10.tileCount < 150)

        // 3. 5K steady-state 10% dirty (after buf[1] is warmed up)
        CVPixelBufferLockBaseAddress(bufA, [])
        let baseA = CVPixelBufferGetBaseAddress(bufA)!.assumingMemoryBound(to: UInt8.self)
        let strideA = CVPixelBufferGetBytesPerRow(bufA)
        for y in 400..<1300 {
            memset(baseA.advanced(by: y * strideA + 1000 * 4), 210, 1600 * 4)
        }
        CVPixelBufferUnlockBaseAddress(bufA, [])
        let (d10Steady, d10SteadyEncMs) = encodeSync(bufA)
        let d10SteadyDec = decoder.decode(d10Steady.data)!
        print(String(format: "  [5K BENCH] 10%% steady (%d tiles): enc=%.2fms dec=%.2fms size=%.1fKB",
                     d10Steady.tileCount, d10SteadyEncMs, d10SteadyDec.decodeMs, Double(d10Steady.data.count) / 1024.0))

        // 4. 5K 0% dirty (static)
        let (d0, d0EncMs) = encodeSync(bufA)
        print(String(format: "  [5K BENCH] 0%% static (%d tiles): enc=%.2fms", d0.tileCount, d0EncMs))
        XCTAssertEqual(d0.tileCount, 0)
        // Must comfortably fit inside 16.6ms 60fps frame budget on Apple Silicon!
        XCTAssertTrue(d10SteadyEncMs < 15.0, "10% 5K encode took \(d10SteadyEncMs)ms")
        XCTAssertTrue(d10SteadyDec.decodeMs < 15.0, "10% 5K decode took \(d10SteadyDec.decodeMs)ms")
    }
}
