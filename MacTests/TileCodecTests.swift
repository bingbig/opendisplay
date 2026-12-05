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

    func testMultiSlotRingCatchupAcrossEightFrames() throws {
        let w = 256, h = 256
        let config = try VideoStreamConfiguration.make(
            source: PixelSize(width: w, height: h),
            quality: .best,
            codec: VideoStreamConfiguration.lz4TilesCodec,
            receiverCapabilities: [VideoCapability(codec: "lz4tiles", maxWidth: w, maxHeight: h, maxFrameRate: 60)]
        )
        let q = DispatchQueue(label: "test.tile.ring")
        let encoder = TileEncoder(configuration: config, tileSize: 64, outputQueue: q)
        defer { encoder.invalidate() }
        let decoder = TileDecoder()

        let buf = makeBGRA(width: w, height: h) { _, _ in (10, 20, 30, 255) }
        func step() -> CVPixelBuffer {
            let exp = expectation(description: "encode")
            var out: TileEncoder.EncodedFrame?
            encoder.encode(buf) { f in out = f; exp.fulfill() }
            wait(for: [exp], timeout: 5.0)
            let dec = decoder.decode(out!.data)!
            return CMSampleBufferGetImageBuffer(dec.sampleBuffer)!
        }

        // Frame 0: keyframe (4x4 = 16 tiles).
        assertBuffersPixelEqual(buf, step())

        // Frames 1..8: mutate a different tile each frame across >4 ring slots
        // and verify EVERY pixel in the entire frame survives catchup intact.
        for f in 1...8 {
            let tx = (f - 1) % 4
            let ty = ((f - 1) / 4) % 4
            let r = UInt8(40 + f * 20)
            let g = UInt8(20 + f * 15)
            let b = UInt8(200 - f * 15)
            CVPixelBufferLockBaseAddress(buf, [])
            let base = CVPixelBufferGetBaseAddress(buf)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buf)
            for y in (ty * 64)..<((ty + 1) * 64) {
                let row = base.advanced(by: y * stride)
                for x in (tx * 64)..<((tx + 1) * 64) {
                    let off = x * 4
                    row[off] = b
                    row[off + 1] = g
                    row[off + 2] = r
                    row[off + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            assertBuffersPixelEqual(buf, step())
        }
    }
}


final class WiredCodecAdapterTests: XCTestCase {
    func testDesktopTrafficAndSingleSpikesStayOnLZ4Tiles() {
        var adapter = WiredCodecAdapter()
        var t = 10.0
        for _ in 0..<60 {
            XCTAssertNil(adapter.recordTileFrame(bytes: 120_000, now: t))
            t += 0.017
        }
        // Scrolling dense webpages (~5 MB/frame) stays on lz4tiles without flashing.
        for _ in 0..<25 {
            XCTAssertNil(adapter.recordTileFrame(bytes: 5_000_000, now: t))
            t += 0.025
        }
        // Brief spike (opening a fullscreen photo) decays back without switching.
        for _ in 0..<8 {
            XCTAssertNil(adapter.recordTileFrame(bytes: 12_000_000, now: t))
            t += 0.03
        }
        for _ in 0..<15 {
            XCTAssertNil(adapter.recordTileFrame(bytes: 80_000, now: t))
            t += 0.017
        }
        XCTAssertEqual(adapter.mode, .lz4Tiles)
    }

    func testSustainedFullscreenVideoSwitchesToHEVCAndReturnsOnLowBitrateOrIdle() {
        var adapter = WiredCodecAdapter()
        var t = 10.0
        var switched: WiredCodecAdapter.Action?
        for _ in 0..<18 {
            switched = adapter.recordTileFrame(bytes: 15_000_000, now: t)
            t += 0.04
        }
        XCTAssertEqual(switched, .switchToHEVC)
        XCTAssertTrue(adapter.prefersHEVC)

        // Active video at ~24 Mbps (100 KB @ 30 fps) stays on HEVC past hold window.
        for _ in 0..<350 {
            XCTAssertNil(adapter.recordHEVCFrame(bytes: 100_000, now: t))
            t += 1.0 / 30.0
        }
        XCTAssertEqual(adapter.mode, .hevcFallback)

        // Video exits to normal desktop (~1.6 Mbps = 10 KB @ 20 fps) -> returns to lz4tiles.
        var returned: WiredCodecAdapter.Action?
        for _ in 0..<120 {
            if let action = adapter.recordHEVCFrame(bytes: 10_000, now: t) {
                returned = action
                break
            }
            t += 0.05
        }
        XCTAssertEqual(returned, .switchToLZ4Tiles)
        XCTAssertFalse(adapter.prefersHEVC)

        // Switch to HEVC again after cooldown, then pause/idle -> tick returns to lz4tiles.
        t += 6.0
        for _ in 0..<18 {
            _ = adapter.recordTileFrame(bytes: 15_000_000, now: t)
            t += 0.04
        }
        XCTAssertEqual(adapter.mode, .hevcFallback)
        t += 9.0
        XCTAssertEqual(adapter.tick(now: t, secondsSinceLastCapture: 3.5), .switchToLZ4Tiles)
        XCTAssertEqual(adapter.mode, .lz4Tiles)
    }
}

final class CursorChannelAckTests: XCTestCase {
    override func setUp() {
        super.setUp()
        Log.captureForTesting { _ in }
    }

    override func tearDown() {
        Log.captureForTesting(nil)
        super.tearDown()
    }

    /// Regression test: when TCP delivers cursor sequence `s=1` before the UDP
    /// probe with the same `s=1` arrives (the common case on a 1 ms Thunderbolt
    /// link), the receiver must STILL reply `cursorAck` so UDP takes over.
    func testUDPCursorAckSentEvenWhenTCPDeliveredSameSequenceFirst() {
        let port = UInt16.random(in: 35000...43000)
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(),
                                      deviceKind: "Mac",
                                      fallbackServiceName: "CursorAckTest")
        receiver.setAudioEnabled(false)
        receiver.start(port: port)
        defer { receiver.stop() }

        Thread.sleep(forTimeInterval: 0.25)

        let queue = DispatchQueue(label: "test.cursor.ack")
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let tcpConn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                                   using: NWParameters(tls: nil, tcp: tcp))
        defer { tcpConn.cancel() }

        let helloExp = expectation(description: "received hello with cursorPort")
        let ackExp = expectation(description: "received cursorAck over TCP")
        var cursorPort: UInt16 = 0
        var recvBuf = Data()
        var sawHello = false
        var sawAck = false

        func sendTCPJSON(_ text: String) {
            let payload = Data(text.utf8)
            var lenBE = UInt32(payload.count).bigEndian
            var frame = Data(bytes: &lenBE, count: 4)
            frame.append(payload)
            tcpConn.send(content: frame, completion: .contentProcessed { _ in })
        }

        func pumpTCP() {
            tcpConn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                guard error == nil, let data, !data.isEmpty else { return }
                recvBuf.append(data)
                while recvBuf.count >= 4 {
                    let len = recvBuf.prefix(4).withUnsafeBytes {
                        Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)))
                    }
                    guard recvBuf.count >= 4 + len else { break }
                    let payload = Data(recvBuf.dropFirst(4).prefix(len))
                    recvBuf.removeFirst(4 + len)
                    if let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                       let type = obj["type"] as? String {
                        if type == "hello", let cp = obj["cursorPort"] as? Int, !sawHello {
                            sawHello = true
                            cursorPort = UInt16(cp)
                            helloExp.fulfill()
                        } else if type == "cursorAck", !sawAck {
                            sawAck = true
                            ackExp.fulfill()
                        }
                    }
                }
                pumpTCP()
            }
        }

        tcpConn.stateUpdateHandler = { state in
            if case .ready = state { pumpTCP() }
        }
        tcpConn.start(queue: queue)

        wait(for: [helloExp], timeout: 5.0)
        XCTAssertTrue(cursorPort > 0)

        // 1. Send s=1 over TCP first so receiver advances lastCursorSeq to 1.
        let cursorMsg = "{\"type\":\"cursor\",\"x\":0.5000,\"y\":0.5000,\"v\":1,\"s\":1}"
        sendTCPJSON(cursorMsg)
        Thread.sleep(forTimeInterval: 0.15)

        // 2. Now send the exact same s=1 probe over UDP -> receiver must still ack!
        let udpConn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: cursorPort)!,
                                   using: .udp)
        defer { udpConn.cancel() }
        udpConn.stateUpdateHandler = { state in
            if case .ready = state {
                udpConn.send(content: Data(cursorMsg.utf8), completion: .contentProcessed { _ in })
            }
        }
        udpConn.start(queue: queue)

        wait(for: [ackExp], timeout: 5.0)
    }
}

final class ThunderboltBridgeConfigTests: XCTestCase {
    func testDeterministicIPStaysInSubnetAndDiffersAcrossMachines() {
        let ipA = ThunderboltBridgeConfig.deterministicIP(forSeed: "11111111-2222-3333-4444-555555555555")
        let ipA2 = ThunderboltBridgeConfig.deterministicIP(forSeed: "11111111-2222-3333-4444-555555555555")
        let ipB = ThunderboltBridgeConfig.deterministicIP(forSeed: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
        XCTAssertEqual(ipA, ipA2)
        XCTAssertTrue(ipA != ipB)
        for ip in [ipA, ipB] {
            XCTAssertTrue(ip.hasPrefix("10.254."))
            let parts = ip.split(separator: ".").compactMap { Int($0) }
            XCTAssertEqual(parts.count, 4)
            XCTAssertTrue((1...254).contains(parts[2]))
            XCTAssertTrue((1...254).contains(parts[3]))
        }
    }

    func testParsesServiceNameAndModesAcrossLocales() {
        let enOrder = """
        An asterisk (*) denotes that a network service is disabled.
        (1) Thunderbolt Bridge
        (Hardware Port: Thunderbolt Bridge, Device: bridge0)

        (2) Wi-Fi
        (Hardware Port: Wi-Fi, Device: en0)
        """
        XCTAssertEqual(ThunderboltBridgeConfig.parseThunderboltServiceName(fromServiceOrder: enOrder),
                       "Thunderbolt Bridge")

        let zhOrder = """
        (*) 禁用雷雳网桥
        (Hardware Port: Thunderbolt Bridge, Device: bridge0)

        (1) 雷雳网桥
        (Hardware Port: 雷雳网桥, Device: bridge0)
        """
        XCTAssertEqual(ThunderboltBridgeConfig.parseThunderboltServiceName(fromServiceOrder: zhOrder),
                       "雷雳网桥")

        let dhcpInfo = """
        DHCP Configuration
        IP address: 169.254.233.253
        Subnet mask: 255.255.0.0
        Router: (null)
        """
        XCTAssertEqual(ThunderboltBridgeConfig.parseServiceInfo(dhcpInfo, serviceName: "Thunderbolt Bridge"),
                       .dhcp(serviceName: "Thunderbolt Bridge", currentIP: "169.254.233.253"))

        let optimizedInfo = """
        Manual Configuration
        IP address: 10.254.42.17
        Subnet mask: 255.255.0.0
        Router: (null)
        """
        XCTAssertEqual(ThunderboltBridgeConfig.parseServiceInfo(optimizedInfo, serviceName: "Thunderbolt Bridge"),
                       .optimized(serviceName: "Thunderbolt Bridge", ip: "10.254.42.17"))

        let customInfo = """
        Manual Configuration
        IP address: 192.168.100.5
        Subnet mask: 255.255.255.0
        """
        XCTAssertEqual(ThunderboltBridgeConfig.parseServiceInfo(customInfo, serviceName: "Thunderbolt Bridge"),
                       .customStatic(serviceName: "Thunderbolt Bridge", ip: "192.168.100.5"))
    }
}

final class AppRoleTests: XCTestCase {
    func testRolePersistenceAndMacOS12Fallback() {
        let suiteName = "AppRoleTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertNil(AppRole.loadSaved(from: defaults))
        AppRole.save(.receiver, to: defaults)
        XCTAssertEqual(AppRole.loadSaved(from: defaults), .receiver)
        AppRole.save(.sender, to: defaults)
        XCTAssertEqual(AppRole.loadSaved(from: defaults), .sender)

        // macOS 12/13 clamp: saved sender clamps safely to receiver.
        XCTAssertEqual(AppRole.effectiveRole(.sender, senderSupported: false), .receiver)
        XCTAssertEqual(AppRole.effectiveRole(.receiver, senderSupported: false), .receiver)
        XCTAssertEqual(AppRole.effectiveRole(.sender, senderSupported: true), .sender)
    }
}
