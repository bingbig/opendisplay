// Compiled into MacSender, MacReceiver, iOS, and MacTests.
// Foundation + Apple Compression framework only.

import Compression
import Foundation

/// Wire format and LZ4 helpers for the high-bandwidth `lz4tiles` video codec.
///
/// Frames travel inside the existing `[4-byte BE length][payload]` video channel
/// framing, distinguished from JSON control messages and Annex B NALUs by the
/// 4-byte ASCII magic `"ODTL"` (`0x4F44544C`).
///
/// Header layout (32 bytes, big-endian):
///   [0..<4]   magic       "ODTL" (0x4F44544C)
///   [4..<6]   width       UInt16
///   [6..<8]   height      UInt16
///   [8..<10]  tileSize    UInt16 (default 128)
///   [10..<12] flags       UInt16 (bit 0 = keyframe / full refresh)
///   [12..<14] tileCount   UInt16
///   [14..<16] reserved    UInt16 (0)
///   [16..<24] captureMs   Double (IEEE 754 bitPattern, BE)
///   [24..<32] sendMs      Double (IEEE 754 bitPattern, BE)
///
/// Followed by `tileCount` tile records, each:
///   [0..<2]   tx          UInt16 (tile column)
///   [2..<4]   ty          UInt16 (tile row)
///   [4]       codec       UInt8  (0 = raw BGRA, 1 = LZ4_RAW)
///   [5]       reserved    UInt8  (0)
///   [6..<10]  payloadLen  UInt32 (BE)
///   [10...]   payload     [payloadLen bytes]
enum TileWire {
    static let codecName = "lz4tiles"
    static let magic: UInt32 = 0x4F44_544C // "ODTL"
    static let headerSize = 32
    static let tileHeaderSize = 10
    static let defaultTileSize = 128

    static let flagKeyframe: UInt16 = 1 << 0
    static let tileCodecRaw: UInt8 = 0
    static let tileCodecLZ4: UInt8 = 1

    struct Header: Equatable {
        let width: Int
        let height: Int
        let tileSize: Int
        let flags: UInt16
        let tileCount: Int
        let captureMs: Double
        let sendMs: Double

        var isKeyframe: Bool { (flags & TileWire.flagKeyframe) != 0 }
        var cols: Int { (width + tileSize - 1) / tileSize }
        var rows: Int { (height + tileSize - 1) / tileSize }
    }

    struct TileRecord: Equatable {
        let tx: Int
        let ty: Int
        let codec: UInt8
        let payloadOffset: Int
        let payloadLength: Int
    }

    struct ParsedFrame {
        let header: Header
        let tiles: [TileRecord]
    }

    @inline(__always)
    static func isTileFrame(_ data: Data) -> Bool {
        guard data.count >= headerSize else { return false }
        return data.withUnsafeBytes { raw in
            UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self)) == magic
        }
    }

    static func writeHeader(_ header: Header, into buffer: UnsafeMutableRawPointer) {
        buffer.storeBytes(of: magic.bigEndian, toByteOffset: 0, as: UInt32.self)
        buffer.storeBytes(of: UInt16(header.width).bigEndian, toByteOffset: 4, as: UInt16.self)
        buffer.storeBytes(of: UInt16(header.height).bigEndian, toByteOffset: 6, as: UInt16.self)
        buffer.storeBytes(of: UInt16(header.tileSize).bigEndian, toByteOffset: 8, as: UInt16.self)
        buffer.storeBytes(of: header.flags.bigEndian, toByteOffset: 10, as: UInt16.self)
        buffer.storeBytes(of: UInt16(header.tileCount).bigEndian, toByteOffset: 12, as: UInt16.self)
        buffer.storeBytes(of: UInt16(0), toByteOffset: 14, as: UInt16.self)
        buffer.storeBytes(of: header.captureMs.bitPattern.bigEndian, toByteOffset: 16, as: UInt64.self)
        buffer.storeBytes(of: header.sendMs.bitPattern.bigEndian, toByteOffset: 24, as: UInt64.self)
    }

    static func appendTileHeader(tx: Int, ty: Int, codec: UInt8, payloadLength: Int,
                                 into out: inout [UInt8]) {
        let txBE = UInt16(tx).bigEndian
        let tyBE = UInt16(ty).bigEndian
        let lenBE = UInt32(payloadLength).bigEndian
        withUnsafeBytes(of: txBE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: tyBE) { out.append(contentsOf: $0) }
        out.append(codec)
        out.append(0)
        withUnsafeBytes(of: lenBE) { out.append(contentsOf: $0) }
    }

    static func parseFrame(_ data: Data) -> ParsedFrame? {
        guard data.count >= headerSize else { return nil }
        return data.withUnsafeBytes { raw -> ParsedFrame? in
            let foundMagic = UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            guard foundMagic == magic else { return nil }
            let width = Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt16.self)))
            let height = Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 6, as: UInt16.self)))
            let tileSize = Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt16.self)))
            let flags = UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 10, as: UInt16.self))
            let tileCount = Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 12, as: UInt16.self)))
            let capBits = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
            let sndBits = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 24, as: UInt64.self))

            guard width > 0, height > 0, tileSize >= 16, tileSize <= 1024 else { return nil }
            let header = Header(
                width: width,
                height: height,
                tileSize: tileSize,
                flags: flags,
                tileCount: tileCount,
                captureMs: Double(bitPattern: capBits),
                sendMs: Double(bitPattern: sndBits)
            )

            let cols = header.cols
            let rows = header.rows
            guard tileCount <= cols * rows else { return nil }

            var tiles: [TileRecord] = []
            tiles.reserveCapacity(tileCount)
            var offset = headerSize
            for _ in 0..<tileCount {
                guard offset + tileHeaderSize <= raw.count else { return nil }
                let tx = Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self)))
                let ty = Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: offset + 2, as: UInt16.self)))
                let codec = raw.load(fromByteOffset: offset + 4, as: UInt8.self)
                let payloadLen = Int(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: offset + 6, as: UInt32.self)))
                offset += tileHeaderSize
                guard tx < cols, ty < rows,
                      codec == tileCodecRaw || codec == tileCodecLZ4,
                      offset + payloadLen <= raw.count else { return nil }
                tiles.append(TileRecord(tx: tx, ty: ty, codec: codec,
                                        payloadOffset: offset, payloadLength: payloadLen))
                offset += payloadLen
            }
            return ParsedFrame(header: header, tiles: tiles)
        }
    }

    @inline(__always)
    static func tileDimensions(tx: Int, ty: Int, width: Int, height: Int, tileSize: Int) -> (w: Int, h: Int) {
        let x0 = tx * tileSize
        let y0 = ty * tileSize
        return (min(tileSize, width - x0), min(tileSize, height - y0))
    }

    /// Compress tightly-packed BGRA tile bytes with `COMPRESSION_LZ4_RAW`.
    /// Falls back to raw bytes whenever LZ4 does not shrink the tile.
    static func compressTile(src: UnsafePointer<UInt8>, srcCount: Int,
                             dst: UnsafeMutablePointer<UInt8>, dstCapacity: Int,
                             scratch: UnsafeMutableRawPointer?) -> (codec: UInt8, count: Int) {
        let written = compression_encode_buffer(dst, dstCapacity, src, srcCount, scratch, COMPRESSION_LZ4_RAW)
        if written > 0 && written < srcCount {
            return (tileCodecLZ4, written)
        }
        memcpy(dst, src, srcCount)
        return (tileCodecRaw, srcCount)
    }

    /// Decompress one tile into tightly-packed BGRA bytes (`dstCount` exact).
    static func decompressTile(src: UnsafePointer<UInt8>, srcCount: Int,
                               codec: UInt8,
                               dst: UnsafeMutablePointer<UInt8>, dstCount: Int,
                               scratch: UnsafeMutableRawPointer?) -> Bool {
        switch codec {
        case tileCodecRaw:
            guard srcCount == dstCount else { return false }
            memcpy(dst, src, dstCount)
            return true
        case tileCodecLZ4:
            let decoded = compression_decode_buffer(dst, dstCount, src, srcCount, scratch, COMPRESSION_LZ4_RAW)
            return decoded == dstCount
        default:
            return false
        }
    }
}
