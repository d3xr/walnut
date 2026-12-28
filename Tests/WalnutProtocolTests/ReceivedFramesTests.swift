// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import XCTest
@testable import WalnutProtocol

final class ReceivedFramesTests: XCTestCase {
    // Synthetic envelope helper; never a captured device identity or treatment command.
    private func frame(command: UInt8 = 0xA3, payload: [UInt8]) -> [UInt8] {
        let length = 6 + payload.count
        var bytes: [UInt8] = [0x35, UInt8(command == 0xA5 ? length - 2 : length), 0, command] + payload
        let crc = ModbusCRC.checksum(bytes)
        bytes += [UInt8(crc & 0xFF), UInt8(crc >> 8)]
        return bytes
    }

    func testPublishedCRCCheckValue() {
        XCTAssertEqual(ModbusCRC.checksum(Array("123456789".utf8)), 0x4B37)
    }

    func testSplitAndConcatenatedPackets() throws {
        let first = frame(payload: [0x31, 1, 2])
        let second = frame(payload: [0x00, 3, 4])
        var decoder = ReceivedFrameDecoder()
        XCTAssertTrue(try decoder.append(Array(first.prefix(5))).isEmpty)
        let decoded = try decoder.append(Array(first.dropFirst(5)) + second)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].payload, [0x31, 1, 2])
        XCTAssertEqual(decoded[1].payload, [0x00, 3, 4])
    }

    func testA5LengthConvention() throws {
        var decoder = ReceivedFrameDecoder()
        let decoded = try decoder.append(frame(command: 0xA5, payload: [0x31, 9]))
        XCTAssertEqual(decoded.first?.payload, [0x31, 9])
    }

    func testCorruptionIsRejectedAndNotSilentlyResynchronized() throws {
        var bytes = frame(payload: [0x31, 1, 2])
        bytes[4] ^= 1
        var decoder = ReceivedFrameDecoder()
        XCTAssertThrowsError(try decoder.append(bytes)) { XCTAssertEqual($0 as? FrameError, .crcMismatch) }
        XCTAssertEqual(try decoder.append(frame(payload: [0x31])).count, 1)
    }

    func testMalformedLengthAndOversizedInput() {
        var decoder = ReceivedFrameDecoder()
        XCTAssertThrowsError(try decoder.append([0x35, 1, 0, 0xA3]))
        XCTAssertThrowsError(try decoder.append(Array(repeating: 0, count: 4097)))
    }

    func testUnknownVersionDoesNotBecomeCompatible() throws {
        var object: [UInt8] = [0x31, 0, 0, 0, 0, 0, 1, 1, 4, 12]
        XCTAssertEqual(try ObservedVersion.decode(object).exchangeMinor, 12)
        object[9] = 99
        XCTAssertThrowsError(try ObservedVersion.decode(object))
        XCTAssertThrowsError(try ObservedVersion.decode([0x31]))
    }
}
