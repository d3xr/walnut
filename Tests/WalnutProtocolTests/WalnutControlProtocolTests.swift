// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import Foundation
import XCTest
@testable import WalnutProtocol

final class WalnutControlProtocolTests: XCTestCase {
    // Synthetic vectors, independently fixed from the pinned ApexKit/atc3 packet layouts.
    // The serial is a placeholder. These packets have not been sent to hardware.
    private let serial = "12345678"
    private func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02X", $0) }.joined() }

    func testBolusMatchesCompleteWireVectorsWithoutTruncatingFloatingPointSteps() throws {
        XCTAssertEqual(hex(try WalnutCommand.bolus(units: 0.025).packet(serialNumber: serial)),
                       "351700A112AA415045583132333435363738010000FEA9")
        XCTAssertEqual(hex(try WalnutCommand.bolus(units: 1.15).packet(serialNumber: serial)),
                       "351700A112AA4150455831323334353637382E0000CF60")
    }

    func testCancelBolusUsesSeparateCommandGroup() throws {
        XCTAssertEqual(hex(try WalnutCommand.cancelBolus.packet(serialNumber: serial)),
                       "551600A102AA41504558313233343536373800002537")
    }

    func testTemporaryBasalVectorsKeepRateAndQuarterHourDurationDistinct() throws {
        XCTAssertEqual(hex(try WalnutCommand.tempBasal(unitsPerHour: 0, duration: 900).packet(serialNumber: serial)),
                       "351800A102AA41504558313233343536373801010000827A")
        XCTAssertEqual(hex(try WalnutCommand.tempBasal(unitsPerHour: 1, duration: 1800).packet(serialNumber: serial)),
                       "351800A102AA415045583132333435363738010228006C7A")
    }

    func testZeroDurationIsCancellationRatherThanAZeroRateTemporaryBasal() throws {
        let expected = "351400A105AA4150455831323334353637383432"
        XCTAssertEqual(hex(try WalnutCommand.cancelTempBasal.packet(serialNumber: serial)), expected)
        XCTAssertEqual(hex(try WalnutCommand.tempBasal(unitsPerHour: 0, duration: 0).packet(serialNumber: serial)), expected)
        XCTAssertEqual(hex(try WalnutCommand.tempBasal(unitsPerHour: 2, duration: 0).packet(serialNumber: serial)), expected)
    }

    func testSuspendAndResumeHaveOppositePayloadsAndValidCRCs() throws {
        XCTAssertEqual(hex(try WalnutCommand.suspend.packet(serialNumber: serial)),
                       "351500A121AA4150455831323334353637380187F0")
        XCTAssertEqual(hex(try WalnutCommand.resume.packet(serialNumber: serial)),
                       "351500A121AA415045583132333435363738004630")
    }

    func testProfileContainsAll48SlotsAndDoesNotOmitTheFinalRate() throws {
        let rates = Array(repeating: 1.0, count: 47) + [1.15]
        let packet = try WalnutCommand.writeProfile(rates: rates).packet(serialNumber: serial)
        XCTAssertEqual(packet.count, 116)
        XCTAssertEqual(hex(packet),
                       "357400A100AA415045583132333435363738280028002800280028002800280028002800280028002800280028002800280028002800280028002800280028002800280028002800280028002800280028002800280028002800280028002800280028002800280028002800280028002E00431A")
    }

    func testProfileSelectionUsesASeparateCommand() throws {
        XCTAssertEqual(hex(try WalnutCommand.selectProfile(index: 3).packet(serialNumber: serial)),
                       "351500A104AA41504558313233343536373803E32A")
        XCTAssertNoThrow(try WalnutCommand.selectProfile(index: 0).packet(serialNumber: serial))
        XCTAssertNoThrow(try WalnutCommand.selectProfile(index: 7).packet(serialNumber: serial))
        for index in [-1, 8, Int.max] {
            XCTAssertThrowsError(try WalnutCommand.selectProfile(index: index).packet(serialNumber: serial))
        }
    }

    func testClockUsesExplicitTimeZoneAndBinaryCalendarFields() throws {
        let zone = TimeZone(secondsFromGMT: 3 * 3600)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 10, hour: 0, minute: 12, second: 34)))
        XCTAssertEqual(hex(try WalnutCommand.clock(date: date, timeZone: zone).packet(serialNumber: serial)),
                       "351A00A131AA4150455831323334353637381A0B0A000C2264D6")
        let utc = Array(try WalnutCommand.clock(date: date, timeZone: TimeZone(secondsFromGMT: 0)!).packet(serialNumber: serial))
        XCTAssertEqual(Array(utc[18..<24]), [26,11,9,21,12,34], "Changing timezone must change the actual clock fields")
    }

    func testHeartbeatIsAnExplicitCommandInsteadOfASideEffectOfEveryConnection() throws {
        XCTAssertEqual(hex(try WalnutCommand.heartbeat(minutes: 2).packet(serialNumber: serial)),
                       "351600A133AA4150455831323334353637380200787B")
        XCTAssertEqual(Array(try WalnutCommand.heartbeat(minutes: 255).packet(serialNumber: serial))[18...19], [255,0])
        XCTAssertNoThrow(try WalnutCommand.heartbeat(minutes: 0).packet(serialNumber: serial))
        for invalid in [-1,256,Int.max] {
            XCTAssertThrowsError(try WalnutCommand.heartbeat(minutes: invalid).packet(serialNumber: serial))
        }
    }

    func testClockDoesNotWrapCenturyOrOutOfRangeYear() throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        for (year, expectedByte): (Int, UInt8) in [(2000,0),(2101,101),(2255,255)] {
            let date = try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: 1, day: 1)))
            XCTAssertEqual(Array(try WalnutCommand.clock(date: date, timeZone: zone).packet(serialNumber: serial))[18], expectedByte)
        }
        for year in [1999,2256] {
            let date = try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: 1, day: 1)))
            XCTAssertThrowsError(try WalnutCommand.clock(date: date, timeZone: zone).packet(serialNumber: serial))
        }
        XCTAssertThrowsError(try WalnutCommand.clock(date: Date(timeIntervalSince1970: .nan), timeZone: zone).packet(serialNumber: serial))
        XCTAssertThrowsError(try WalnutCommand.clock(date: Date(timeIntervalSince1970: .infinity), timeZone: zone).packet(serialNumber: serial))
    }

    func testInvalidBolusAmountsAreRejectedBeforeIntegerConversion() {
        for units in [Double.nan, Double.infinity, -Double.infinity, -1, 0, 0.01, 1.151, 1638.4, Double.greatestFiniteMagnitude] {
            XCTAssertThrowsError(try WalnutCommand.bolus(units: units).packet(serialNumber: serial), "Unexpectedly encoded \(units)")
        }
        XCTAssertNoThrow(try WalnutCommand.bolus(units: 1638.375).packet(serialNumber: serial))
    }

    func testTemporaryBasalValidatesRateAndDurationWithoutWrappingEitherField() throws {
        for rate in [Double.nan, Double.infinity, -Double.infinity, -0.025, 0.01, 1638.4, Double.greatestFiniteMagnitude] {
            XCTAssertThrowsError(try WalnutCommand.tempBasal(unitsPerHour: rate, duration: 900).packet(serialNumber: serial))
        }
        for duration in [Double.nan, Double.infinity, -Double.infinity, -1, 1, 899, 901, 230400, Double.greatestFiniteMagnitude] {
            XCTAssertThrowsError(try WalnutCommand.tempBasal(unitsPerHour: 1, duration: duration).packet(serialNumber: serial))
        }
        let maximum = Array(try WalnutCommand.tempBasal(unitsPerHour: 1638.375, duration: 229500).packet(serialNumber: serial))
        XCTAssertEqual(Array(maximum[18..<22]), [1,255,255,255])
    }

    func testProfileRequiresExactly48ValidRepresentableRates() {
        for count in [0,1,47,49,1000] {
            XCTAssertThrowsError(try WalnutCommand.writeProfile(rates: Array(repeating: 1, count: count)).packet(serialNumber: serial))
        }
        for invalid in [Double.nan, Double.infinity, -1, 0.01, 1638.4] {
            var rates = Array(repeating: 1.0, count: 48)
            rates[47] = invalid
            XCTAssertThrowsError(try WalnutCommand.writeProfile(rates: rates).packet(serialNumber: serial))
        }
        XCTAssertNoThrow(try WalnutCommand.writeProfile(rates: Array(repeating: 0, count: 48)).packet(serialNumber: serial))
    }

    func testIncompleteSettingsCannotOverwriteUnknownFields() {
        for length in [0,1,15,17,256] {
            XCTAssertThrowsError(try WalnutCommand.settings(payload: Array(repeating: 0, count: length)).packet(serialNumber: serial))
        }
        XCTAssertNoThrow(try WalnutCommand.settings(payload: Array(repeating: 0, count: 16)).packet(serialNumber: serial))
    }

    func testControlCommandsRequireAValidNumericSerial() {
        for serial in ["", "1234567", "123456789", "SNTEST01", "１２３４５６７８", " 12345678"] {
            for command in [WalnutCommand.bolus(units: 1), .cancelBolus, .tempBasal(unitsPerHour: 1, duration: 900), .suspend, .resume] {
                XCTAssertThrowsError(try command.packet(serialNumber: serial))
            }
        }
    }
}

final class WalnutControlReplyTests: XCTestCase {
    private func response(_ payload: [UInt8], mode: UInt8 = 0xA1) -> ReceivedFrame {
        ReceivedFrame(type: 0xAA, commandID: mode, payload: payload)
    }

    func testAcknowledgementIsNotCompletionOrADeliveredAmount() throws {
        XCTAssertEqual(try WalnutControlReply.decode(response([0x55,0xAA,0,0])), .accepted)
        XCTAssertEqual(try WalnutControlReply.decode(response([0xA5,0xAA,0,0])), .rejected)
    }

    func testProgressAndCompletionKeepObservedAmountsSeparateFromTheRequest() throws {
        guard case .progress(let normal, let normalExtended) = try WalnutControlReply.decode(response([0xA0,0xAA,12,0])),
              case .progress(let extended, let isExtended) = try WalnutControlReply.decode(response([0xA1,0xAA,2,0])),
              case .completed(let complete) = try WalnutControlReply.decode(response([0xAA,0xAA,41,0])) else {
            XCTFail("The reply kind must preserve progress, extension, and completion"); return
        }
        XCTAssertEqual(normal, 0.3, accuracy: 1e-9)
        XCTAssertFalse(normalExtended)
        XCTAssertEqual(extended, 0.05, accuracy: 1e-9)
        XCTAssertTrue(isExtended)
        XCTAssertEqual(complete, 1.025, accuracy: 1e-9)
    }

    func testTruncatedProgressAndForeignPacketsCannotBecomeConfirmation() {
        for payload: [UInt8] in [[], [0xA0], [0xA0,0xAA,1], [0xAA,0xAA,1], [0]] {
            XCTAssertThrowsError(try WalnutControlReply.decode(response(payload)))
        }
        XCTAssertThrowsError(try WalnutControlReply.decode(response([0x55,0xAA,0,0], mode: 0xA3)))
        XCTAssertThrowsError(try WalnutControlReply.decode(ReceivedFrame(type: 0x35, commandID: 0xA1, payload: [0x55,0xAA,0,0])))
    }
}

final class WalnutTransmissionBoundaryTests: XCTestCase {
    private enum Failure: Error { case journal, transport }

    func testJournalFailurePreventsEveryByteOfTheWrite() {
        let boundary = WalnutTransmissionBoundary()
        var writes = 0
        XCTAssertThrowsError(try boundary.perform(beforeWrite: { throw Failure.journal }, write: { writes += 1 }))
        XCTAssertFalse(boundary.wasSent)
        XCTAssertEqual(writes, 0)
    }

    func testDurableTransmissionMarkPrecedesTheFirstWrite() throws {
        let boundary = WalnutTransmissionBoundary()
        var order: [String] = []
        try boundary.perform(beforeWrite: {
            XCTAssertFalse(boundary.wasSent)
            order.append("journal")
        }, write: {
            XCTAssertTrue(boundary.wasSent)
            order.append("write")
        })
        XCTAssertEqual(order, ["journal","write"])
    }

    func testExceptionAfterPossibleWritePreventsAnyRetryOnThatBoundary() {
        let boundary = WalnutTransmissionBoundary()
        var writes = 0
        XCTAssertThrowsError(try boundary.perform(beforeWrite: {}, write: {
            writes += 1
            throw Failure.transport
        }))
        XCTAssertTrue(boundary.wasSent)
        XCTAssertThrowsError(try boundary.perform(beforeWrite: { XCTFail("Retry must not create a second intent") }, write: { writes += 1 }))
        XCTAssertEqual(writes, 1)
    }

    func testSuccessCannotBeAccidentallyReplayed() throws {
        let boundary = WalnutTransmissionBoundary()
        var writes = 0
        try boundary.perform(beforeWrite: {}, write: { writes += 1 })
        XCTAssertThrowsError(try boundary.perform(beforeWrite: {}, write: { writes += 1 }))
        XCTAssertEqual(writes, 1)
    }

    func testACommandThatNeverReachedTheWriteCanBeAttemptedAfterJournalRecovery() throws {
        let boundary = WalnutTransmissionBoundary()
        var writes = 0
        XCTAssertThrowsError(try boundary.perform(beforeWrite: { throw Failure.journal }, write: { writes += 1 }))
        try boundary.perform(beforeWrite: {}, write: { writes += 1 })
        XCTAssertEqual(writes, 1)
    }
}
