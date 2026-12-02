// Compiled into BOTH the Mac and iOS targets (see project.yml `sources`).
// Keep this Foundation-only so it stays platform-neutral.

import Foundation

/// Wire constants and framing helpers for the optional system-audio side
/// channel (PROTOCOL.md 6.8). Audio travels on its own receiver-listened TCP
/// socket so multi-hundred-KB video keyframes cannot stall real-time audio and
/// pv <= 3 video/JSON demux heuristics remain untouched.
enum AudioWire {
    static let codec = "pcm_s16le"
    static let sampleRate = 48_000
    static let channels = 2
    static let bytesPerSample = 2
    static let bytesPerFrame = channels * bytesPerSample

    /// 20 ms at 48 kHz: bounds each wire write to ~3.8 KB so socket buffers
    /// stay shallow and loss/retransmit recovery stays granular.
    static let maxFramesPerPacket = 960
    /// Hard sanity ceiling on a received packet (100 ms at 48 kHz).
    static let maxAcceptedFramesPerPacket = 4_800
    /// `[seq: u64 BE][captureMs: i64 BE][frameCount: u16 BE][flags: u16 BE]`
    static let packetHeaderBytes = 20

    static let helloType = "audioHello"
    static let ackType = "audioAck"

    struct Handshake: Codable, Equatable {
        let type: String
        let token: String
        let codec: String
        let sampleRate: Int
        let channels: Int

        init(token: String,
             codec: String = AudioWire.codec,
             sampleRate: Int = AudioWire.sampleRate,
             channels: Int = AudioWire.channels) {
            self.type = AudioWire.helloType
            self.token = token
            self.codec = codec
            self.sampleRate = sampleRate
            self.channels = channels
        }

        var isValidFormat: Bool {
            type == AudioWire.helloType
                && !token.isEmpty
                && codec == AudioWire.codec
                && sampleRate == AudioWire.sampleRate
                && channels == AudioWire.channels
        }
    }

    struct PacketHeader: Equatable {
        let sequence: UInt64
        let captureMs: Int64
        let frameCount: Int
        let flags: UInt16
    }

    /// Per-session random 128-bit hex token advertised in `hello.audioToken`.
    /// Prevents a stray local connection from attaching to the active session.
    static func makeToken() -> String {
        var rng = SystemRandomNumberGenerator()
        let hi = rng.next()
        let lo = rng.next()
        return String(format: "%016llx%016llx", hi, lo)
    }

    /// Length-prefix an arbitrary payload (`[4-byte big-endian length][payload]`).
    static func encodeLengthPrefixed(_ payload: Data) -> Data {
        var lengthBE = UInt32(payload.count).bigEndian
        var framed = Data(capacity: 4 + payload.count)
        withUnsafeBytes(of: &lengthBE) { framed.append(contentsOf: $0) }
        framed.append(payload)
        return framed
    }

    /// Build a complete length-prefixed audio wire frame in one allocation:
    /// `[4-byte length][20-byte PacketHeader][interleaved S16LE PCM]`.
    static func encodeAudioPacket(sequence: UInt64,
                                  captureMs: Int64,
                                  frameCount: Int,
                                  flags: UInt16 = 0,
                                  pcmS16LE: UnsafeRawBufferPointer) -> Data? {
        let expectedPCMBytes = frameCount * bytesPerFrame
        guard frameCount > 0,
              frameCount <= Int(UInt16.max),
              pcmS16LE.count == expectedPCMBytes else {
            return nil
        }
        let payloadLength = packetHeaderBytes + expectedPCMBytes
        var out = Data(count: 4 + payloadLength)
        out.withUnsafeMutableBytes { dst in
            guard let base = dst.baseAddress else { return }
            base.storeBytes(of: UInt32(payloadLength).bigEndian, toByteOffset: 0, as: UInt32.self)
            base.storeBytes(of: sequence.bigEndian, toByteOffset: 4, as: UInt64.self)
            base.storeBytes(of: captureMs.bigEndian, toByteOffset: 12, as: Int64.self)
            base.storeBytes(of: UInt16(frameCount).bigEndian, toByteOffset: 20, as: UInt16.self)
            base.storeBytes(of: flags.bigEndian, toByteOffset: 22, as: UInt16.self)
            if let src = pcmS16LE.baseAddress, expectedPCMBytes > 0 {
                memcpy(base.advanced(by: 4 + packetHeaderBytes), src, expectedPCMBytes)
            }
        }
        return out
    }

    /// Validate and unpack one deframed audio packet payload (without the outer
    /// 4-byte length prefix). Returns the parsed header and byte range of the
    /// interleaved S16LE PCM samples within `payload`.
    static func decodeAudioPacket(_ payload: Data) -> (header: PacketHeader, pcmOffset: Int, pcmByteCount: Int)? {
        guard payload.count > packetHeaderBytes else { return nil }
        let header: PacketHeader = payload.withUnsafeBytes { raw in
            let s = payload.startIndex
            let seq = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self))
            let cap = Int64(bigEndian: raw.loadUnaligned(fromByteOffset: 8, as: Int64.self))
            let frames = Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt16.self)))
            let flg = UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 18, as: UInt16.self))
            _ = s
            return PacketHeader(sequence: seq, captureMs: cap, frameCount: frames, flags: flg)
        }
        guard header.frameCount > 0,
              header.frameCount <= maxAcceptedFramesPerPacket else {
            return nil
        }
        let pcmBytes = header.frameCount * bytesPerFrame
        guard payload.count == packetHeaderBytes + pcmBytes else { return nil }
        return (header, payload.startIndex + packetHeaderBytes, pcmBytes)
    }
}
