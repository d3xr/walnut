// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import Foundation
import XCTest
@testable import WalnutProtocol

final class WalnutIncomingStreamTests: XCTestCase {
    // Published regression vectors, not recordings from the user's pump.
    // Source: aaps-walnut-driver a09dc607, Atc3BolusRecordTest (AGPL-3.0).
    private let firstBolus: [UInt8] = [
        0xAA, 0x16, 0x02, 0xA3, 0x21, 0x00, 0x1A, 0x08, 0x14, 0x0D, 0x20,
        0x3B, 0x90, 0x01, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x00, 0xA9, 0x55
    ]
    private let secondBolus: [UInt8] = [
        0xAA, 0x16, 0x02, 0xA3, 0x21, 0x01, 0x1A, 0x08, 0x0F, 0x0D, 0x27,
        0x3B, 0x2E, 0x00, 0x2E, 0x00, 0x00, 0x00, 0x00, 0x00, 0x61, 0x11
    ]

    func testPublishedPacketsKeepCountSeparateFromLengthAndRecordIndex() throws {
        var decoder = ReceivedFrameDecoder()
        let records = try decoder.append(firstBolus + secondBolus)
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.map(\.recordCount), [2, 2])
        XCTAssertEqual(records.map { $0.payload[1] }, [0, 1])
        XCTAssertEqual(records[0].payload.count, 16, "CRC must not leak into the object data")
        XCTAssertEqual(records[0].type, 0xAA)
        XCTAssertEqual(records[0].commandID, 0xA3)
    }

    func testEveryPossibleTwoPartSplitPreservesBothRecords() throws {
        let packet = firstBolus + secondBolus
        for split in 0...packet.count {
            var decoder = ReceivedFrameDecoder()
            let head = try decoder.append(Array(packet.prefix(split)))
            let tail = try decoder.append(Array(packet.dropFirst(split)))
            XCTAssertEqual((head + tail).map { $0.payload[1] }, [0, 1], "Split at byte \(split)")
        }
    }

    func testSingleByteNotificationsAndEmptyNotifications() throws {
        var decoder = ReceivedFrameDecoder()
        var records: [ReceivedFrame] = []
        for byte in firstBolus + secondBolus {
            XCTAssertTrue(try decoder.append([]).isEmpty)
            records += try decoder.append([byte])
        }
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.map(\.recordCount), [2, 2])
    }

    func testCorruptSecondFrameDoesNotReappearAfterTheBufferIsDiscarded() throws {
        var corrupt = secondBolus
        corrupt[corrupt.count - 1] ^= 1
        var decoder = ReceivedFrameDecoder()
        XCTAssertThrowsError(try decoder.append(firstBolus + corrupt)) { error in
            XCTAssertEqual(error as? FrameError, .crcMismatch)
        }
        let retry = try decoder.append(firstBolus)
        XCTAssertEqual(retry.count, 1)
        XCTAssertEqual(retry[0].payload[1], 0)
    }

    func testTruncatedFrameIsNotPublishedUntilBothCRCBytesArrive() throws {
        var decoder = ReceivedFrameDecoder()
        XCTAssertTrue(try decoder.append(Array(firstBolus.dropLast(2))).isEmpty)
        XCTAssertTrue(try decoder.append([firstBolus[firstBolus.count - 2]]).isEmpty)
        XCTAssertEqual(try decoder.append([firstBolus.last!]).count, 1)
    }

    func testPartialNextFrameRemainsVisibleToTheBurstCompletionGate() throws {
        var decoder = ReceivedFrameDecoder()
        let complete = try decoder.append(firstBolus + Array(secondBolus.prefix(10)))
        XCTAssertEqual(complete.count, 1)
        XCTAssertTrue(decoder.hasPendingBytes, "Quiet time alone must not truncate a partly received record")
        XCTAssertEqual(try decoder.append(Array(secondBolus.dropFirst(10))).count, 1)
        XCTAssertFalse(decoder.hasPendingBytes)
    }
}
