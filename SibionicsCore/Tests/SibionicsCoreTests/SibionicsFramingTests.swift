import XCTest
@testable import SibionicsCore

/// Ported one-for-one from `SiBionicsChecksumTests` in
/// `iglucco/Tests/SiBionicsProtocolTests.swift`, with the checksum carried by
/// the AA55 header instead of the legacy length-prefixed frame.
final class SibionicsFramingTests: XCTestCase {
    /// Two's complement of 0 is 0
    func testEmptySum() {
        XCTAssertEqual(SibionicsFraming.checksum([]), 0)
    }

    /// Single byte: checksum = two's complement of that byte
    func testSingleByte() {
        // 256 - 0x42 = 0xBE
        XCTAssertEqual(SibionicsFraming.checksum([0x42]), 0xBE)
    }

    /// Sum of all bytes + checksum == 0 (mod 256)
    func testChecksumVerification() {
        let data: [UInt8] = [0x19, 0x01, 0x00, 0xAA, 0xBB, 0xCC]
        let checksum = SibionicsFraming.checksum(data)
        var total: UInt8 = 0
        for byte in data { total = total &+ byte }
        total = total &+ checksum
        XCTAssertEqual(total, 0)
    }

    /// Valid frame: header, command and payload verify and parse back.
    func testVerifyChecksumValid() {
        let frame = SibionicsFraming.aa55(command: 0x10, payload: [0x00])
        guard let parsed = SibionicsFraming.parse(frame) else {
            return XCTFail("Expected a valid AA55 frame")
        }
        XCTAssertEqual(parsed.command, 0x10)
        XCTAssertEqual(parsed.payload, [0x00])
    }

    /// Corrupted frame: wrong trailing checksum is rejected.
    func testVerifyChecksumInvalid() {
        var frame = SibionicsFraming.aa55(command: 0x10, payload: [0x00])
        frame[frame.count - 1] = 0xFF
        XCTAssertNil(SibionicsFraming.parse(frame))
    }

    /// Frames shorter than header + command + checksum are rejected.
    func testVerifyChecksumTooShort() {
        XCTAssertNil(SibionicsFraming.parse([]))
        XCTAssertNil(SibionicsFraming.parse([0x01]))
        XCTAssertNil(SibionicsFraming.parse([0xAA, 0x55]))
        XCTAssertNil(SibionicsFraming.parse([0xAA, 0x55, 0x10]))
    }

    /// A frame whose remaining bytes cannot satisfy the trailing checksum, or
    /// that does not start with AA55, is rejected instead of misread.
    func testVerifyChecksumLengthOutOfBounds() {
        // Ported input: three bytes that cannot hold an AA55 frame.
        XCTAssertNil(SibionicsFraming.parse([0xFF, 0x01, 0x02]))

        // AA55 header, command and a payload byte, but the final byte is the
        // command rather than a checksum.
        XCTAssertNil(SibionicsFraming.parse([0xAA, 0x55, 0x09, 0x01]))
    }

    /// The Kotlin `buildChineseResetPacket` constant is the framing identity
    /// vector: AA 55 10 + checksum(AA 55 10) = F1.
    func testAA55ResetFrameMatchesKotlin() {
        XCTAssertEqual(SibionicsFraming.aa55(command: 0x10, payload: []), [0xAA, 0x55, 0x10, 0xF1])
    }

    /// The Kotlin `buildChineseDataRequest` known-good packet (index 0, zero
    /// MAC) is reproduced byte for byte by the framing helper.
    func testAA55DataRequestFrameMatchesKotlin() {
        let payload = [UInt8](repeating: 0, count: 16)
        let expected: [UInt8] = [0xAA, 0x55, 0x07]
            + payload
            + [0xFA] // checksum of AA + 55 + 07
        XCTAssertEqual(SibionicsFraming.aa55(command: 0x07, payload: payload), expected)
    }

    /// Parser strips exactly the header, command and checksum.
    func testParseRoundTripsPayload() {
        let payload: [UInt8] = [0x34, 0x12, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11]
        let frame = SibionicsFraming.aa55(command: 0x07, payload: payload)
        XCTAssertEqual(frame.count, payload.count + 4)
        guard let parsed = SibionicsFraming.parse(frame) else {
            return XCTFail("Expected a valid AA55 frame")
        }
        XCTAssertEqual(parsed.command, 0x07)
        XCTAssertEqual(parsed.payload, payload)
    }
}
