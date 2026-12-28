// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import XCTest
@testable import WalnutProtocol

final class WalnutHeartbeatTests: XCTestCase {
    // Pinned atc3 a09dc607 Atc3AlarmTest vector: header length excludes the two CRC bytes for A5.
    private let notification: [UInt8] = [0xAA,0x06,0x00,0xA5,0x03,0x00,0x80,0xC2]

    func testDonorNotificationDecodesWithItsConfiguredPeriod() throws {
        var decoder = ReceivedFrameDecoder()
        let frames = try decoder.append(notification)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(try XCTUnwrap(WalnutHeartbeat.decode(XCTUnwrap(frames.first))).periodMinutes, 3)
        XCTAssertFalse(decoder.hasPendingBytes)
    }

    func testEverySplitOfTheHeartbeatWaitsForTheCompleteCRCCheckedFrame() throws {
        for split in 1..<notification.count {
            var decoder = ReceivedFrameDecoder()
            XCTAssertTrue(try decoder.append(Array(notification.prefix(split))).isEmpty)
            XCTAssertTrue(decoder.hasPendingBytes)
            let frames = try decoder.append(Array(notification.dropFirst(split)))
            XCTAssertEqual(frames.count, 1)
            XCTAssertEqual(try XCTUnwrap(WalnutHeartbeat.decode(XCTUnwrap(frames.first))).periodMinutes, 3)
            XCTAssertFalse(decoder.hasPendingBytes)
        }
    }

    func testCorruptedHeartbeatCannotReachTheHeartbeatCallback() throws {
        var bytes = notification
        bytes[4] ^= 1
        var decoder = ReceivedFrameDecoder()
        XCTAssertThrowsError(try decoder.append(bytes))
    }

    func testHeartbeatDoesNotConfuseRejectedCommandsOrLongA5MessagesAndDoesNotHardcodeThreeMinutes() {
        let invalid = [
            ReceivedFrame(type: 0xAA, commandID: 0xA1, payload: [0xA5,0]),
            ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: [3,0]),
            ReceivedFrame(type: 0x35, commandID: 0xA5, payload: [3,0]),
            ReceivedFrame(type: 0xAA, commandID: 0xA5, payload: []),
            ReceivedFrame(type: 0xAA, commandID: 0xA5, payload: [3]),
            ReceivedFrame(type: 0xAA, commandID: 0xA5, payload: [3,0,0,0])
        ]
        for frame in invalid { XCTAssertNil(WalnutHeartbeat.decode(frame)) }
        for period: UInt8 in [0,1,2,15,255] {
            XCTAssertEqual(WalnutHeartbeat.decode(ReceivedFrame(type: 0xAA, commandID: 0xA5,
                                                              payload: [period,0]))?.periodMinutes, period)
        }
    }
}
