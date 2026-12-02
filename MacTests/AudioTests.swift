import CoreAudio
import Foundation
import XCTest

final class AudioTests: XCTestCase {
    func testPhoneInfoDecodesOptionalAudioOffer() throws {
        let legacyOnly = try JSONDecoder().decode(
            PhoneInfo.self,
            from: Data(#"{"pixelsWide":5120,"pixelsHigh":2880,"scale":2}"#.utf8))
        XCTAssertNil(legacyOnly.audioPort)
        XCTAssertNil(legacyOnly.audioToken)

        let withAudio = try JSONDecoder().decode(
            PhoneInfo.self,
            from: Data(#"{"pixelsWide":5120,"pixelsHigh":2880,"scale":2,"audioPort":9002,"audioToken":"deadbeefcafebabe"}"#.utf8))
        XCTAssertEqual(withAudio.audioPort, 9002)
        XCTAssertEqual(withAudio.audioToken, "deadbeefcafebabe")
    }

    func testAudioWirePacketRoundTripAndRejection() throws {
        let samples: [Int16] = [1000, -1000, 16384, -16384, 32767, -32768]
        let framed: Data? = samples.withUnsafeBytes { raw in
            AudioWire.encodeAudioPacket(sequence: 42, captureMs: 1_700_000_123_456,
                                        frameCount: 3, pcmS16LE: raw)
        }
        let wireFrame = try XCTUnwrap(framed)
        XCTAssertEqual(wireFrame.count, 4 + AudioWire.packetHeaderBytes + 3 * AudioWire.bytesPerFrame)

        let len = wireFrame.prefix(4).withUnsafeBytes {
            Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)))
        }
        XCTAssertEqual(len, wireFrame.count - 4)

        let payload = Data(wireFrame.dropFirst(4))
        let decoded = try XCTUnwrap(AudioWire.decodeAudioPacket(payload))
        XCTAssertEqual(decoded.header.sequence, 42)
        XCTAssertEqual(decoded.header.captureMs, 1_700_000_123_456)
        XCTAssertEqual(decoded.header.frameCount, 3)
        XCTAssertEqual(decoded.pcmByteCount, 12)

        // Truncated payload must be rejected cleanly.
        XCTAssertNil(AudioWire.decodeAudioPacket(Data(payload.dropLast(2))))
        // Zero-frame header must be rejected.
        XCTAssertNil(AudioWire.decodeAudioPacket(Data(repeating: 0, count: 20)))
    }

    func testRingBufferPrebuffersTrimsOldestAndRecoversFromUnderrun() {
        let rb = AudioRingBuffer(capacityFrames: 512,
                                 prebufferFrames: 64,
                                 maxBufferedFrames: 160,
                                 trimTargetFrames: 96,
                                 fadeFrames: 8)
        var outL = [Float](repeating: -1, count: 32)
        var outR = [Float](repeating: -1, count: 32)

        // Below prebuffer threshold (32 < 64): pull returns silence and stays unprimed.
        let batch32 = [Int16](repeating: 16384, count: 32 * 2)
        batch32.withUnsafeBytes { rb.writeS16LE($0, frameCount: 32) }
        XCTAssertFalse(rb.stats().primed)
        let readBeforePrime = rb.readPlanar(left: &outL, right: &outR, frameCount: 32)
        XCTAssertEqual(readBeforePrime, 0)
        XCTAssertTrue(outL.allSatisfy { $0 == 0 })

        // Reach prebuffer (64 frames): now primed, first read fades in smoothly.
        batch32.withUnsafeBytes { rb.writeS16LE($0, frameCount: 32) }
        XCTAssertTrue(rb.stats().primed)
        let readAfterPrime = rb.readPlanar(left: &outL, right: &outR, frameCount: 32)
        XCTAssertEqual(readAfterPrime, 32)
        XCTAssertGreaterThan(outL[0], 0)
        XCTAssertLessThan(outL[0], outL[15])
        XCTAssertEqual(outL[31], 0.5, accuracy: 0.01)

        // Overflow bounded latency ceiling (>160 frames): trims oldest down to trimTarget (96).
        let burst180 = [Int16](repeating: 8192, count: 180 * 2)
        burst180.withUnsafeBytes { rb.writeS16LE($0, frameCount: 180) }
        let afterBurst = rb.stats()
        XCTAssertEqual(afterBurst.trimEvents, 1)
        XCTAssertLessThanOrEqual(afterBurst.bufferedFrames, 180)

        // Drain past empty to trigger underrun and verify re-prime requirement.
        var bigL = [Float](repeating: 1, count: 256)
        var bigR = [Float](repeating: 1, count: 256)
        let drained = rb.readPlanar(left: &bigL, right: &bigR, frameCount: 256)
        XCTAssertLessThan(drained, 256)
        XCTAssertEqual(bigL[255], 0)
        XCTAssertFalse(rb.stats().primed)
        XCTAssertEqual(rb.stats().underruns, 1)
    }

    func testSampleConverterHandlesNonInterleavedFloat32AndMonoAndResampling() {
        let asbdPlanar = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0)

        let leftFloats: [Float] = [0.0, 0.5, 1.5, -1.5]
        let rightFloats: [Float] = [0.25, -0.5, -1.0, 1.0]
        var out: [Int16] = []

        let written = leftFloats.withUnsafeBytes { lRaw in
            rightFloats.withUnsafeBytes { rRaw in
                AudioSampleConverter.convertToInterleavedS16LE(
                    asbd: asbdPlanar,
                    buffers: [lRaw, rRaw],
                    frameCount: 4,
                    into: &out)
            }
        }
        XCTAssertEqual(written, 4)
        XCTAssertEqual(Int16(littleEndian: out[0]), 0)
        XCTAssertEqual(Int16(littleEndian: out[1]), 8192, accuracy: 2)
        XCTAssertEqual(Int16(littleEndian: out[2]), 16384, accuracy: 2)
        XCTAssertEqual(Int16(littleEndian: out[3]), -16384, accuracy: 2)
        // Clamped >1.0 and <-1.0 without wraparound.
        XCTAssertEqual(Int16(littleEndian: out[4]), 32767)
        XCTAssertEqual(Int16(littleEndian: out[5]), -32767)

        // 24 kHz mono upsampled to 48 kHz stereo duplicates channel and doubles frame count.
        let asbdMono24k = AudioStreamBasicDescription(
            mSampleRate: 24_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0)
        let mono: [Float] = [0.5, 0.5, 0.5, 0.5]
        let upsampled = mono.withUnsafeBytes { mRaw in
            AudioSampleConverter.convertToInterleavedS16LE(
                asbd: asbdMono24k,
                buffers: [mRaw],
                frameCount: 4,
                into: &out)
        }
        XCTAssertEqual(upsampled, 8)
        XCTAssertEqual(Int16(littleEndian: out[0]), Int16(littleEndian: out[1]))
    }
}
