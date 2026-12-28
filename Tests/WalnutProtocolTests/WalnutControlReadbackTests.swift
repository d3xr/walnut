// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import Foundation
import XCTest
@testable import WalnutProtocol

final class WalnutControlReadbackTests: XCTestCase {
    private func frame(_ payload: [UInt8], count: UInt8 = 1) -> ReceivedFrame {
        ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: payload, recordCount: count)
    }

    func testDosingPreflightIncludesExternalDeliveryAndTheActualProfile() {
        let expected: [WalnutReadRequest] = [.version,.status,.profiles,.boluses,.activeTempBasal,.finishedTempBasal,.tempBasals]
        for command in [WalnutCommand.bolus(units: 1), .tempBasal(unitsPerHour: 1, duration: 1800), .resume] {
            XCTAssertEqual(command.preflightRequests, expected)
            XCTAssertFalse(command.preflightRequests.contains(.statusV2), "Protocol 4.10 must be usable without V2")
        }
    }

    func testRecoveryPreflightDoesNotDelayCancellationUntilTheWholeHistoryArrives() {
        for command in [WalnutCommand.cancelBolus, .suspend] {
            XCTAssertEqual(command.preflightRequests, [.version, .status])
        }
        for command in [WalnutCommand.cancelTempBasal, .tempBasal(unitsPerHour: 0, duration: 0)] {
            XCTAssertEqual(command.preflightRequests, [.version, .status, .activeTempBasal])
        }
    }

    func testFullAndRecentBolusHistoryDecodeTheSameObservedAmounts() throws {
        let body: [UInt8] = [0x21,3,26,11,10,9,1,59,40,0,12,0,80,0,2,0]
        var full = body; full[0] = 1
        let recent = try WalnutBolusRecord.decode(frame(body))
        let historical = try WalnutBolusRecord.decode(frame(full))
        XCTAssertEqual(recent, historical)
        XCTAssertEqual(historical.deliveredUnits, 0.3, accuracy: 1e-9)
        XCTAssertEqual(historical.extendedDeliveredUnits, 0.05, accuracy: 1e-9)
    }

    func testWholeHistoryUsesQueryGroupRatherThanControlGroup() throws {
        for request in [WalnutReadRequest.fullBoluses, .alarms, .refills] {
            let packet = Array(try request.packet(serialNumber: "12345678"))
            XCTAssertEqual(packet[0], 0x55)
            XCTAssertEqual(packet[3], 0xA3)
            XCTAssertEqual(packet[5], 0xAA)
        }
        XCTAssertEqual(Array(try WalnutReadRequest.boluses.packet(serialNumber: "12345678"))[0], 0x35)
    }

    func testLastTemporaryBasalKeepsItsActualStartAndObservedCounter() throws {
        var p = [UInt8](repeating: 0, count: 22)
        p[0] = 0x0A; p[1] = 0xAA
        p.replaceSubrange(2..<8, with: [26,11,10,9,1,2])
        p.replaceSubrange(9..<15, with: [26,11,10,8,0,0])
        p[15] = 1; p[16] = 2; p[18] = 40; p[20] = 7
        let record = try XCTUnwrap(WalnutActiveTempBasal.decode(frame(p)))
        XCTAssertEqual(record.pumpClock.description, "10.11.2026 09:01:02")
        XCTAssertEqual(record.rate, 1)
        XCTAssertNil(record.percent)
        XCTAssertEqual(record.durationMinutes, 30)
        XCTAssertEqual(record.deliveredUnits, 0.175, accuracy: 1e-9)
        XCTAssertThrowsError(try WalnutActiveTempBasal.decode(frame(Array(p.dropLast()))))
    }

    func testLastTemporaryBasalUsesRepeatedClockOnlyWhenFirstClockIsEntirelyEmpty() throws {
        var p = [UInt8](repeating: 0, count: 22)
        p[0] = 0x0A; p[1] = 0xAA
        p.replaceSubrange(9..<15, with: [26,11,10,9,1,2])
        p[15] = 0; p[16] = 4; p[18] = 150
        let record = try XCTUnwrap(WalnutActiveTempBasal.decode(frame(p)))
        XCTAssertEqual(record.pumpClock.description, "10.11.2026 09:01:02")
        XCTAssertNil(record.rate)
        XCTAssertEqual(record.percent, 150)
        p[2] = 26 // A non-empty but malformed clock must not silently fall back to another time.
        XCTAssertThrowsError(try WalnutActiveTempBasal.decode(frame(p)))
    }

    func testFinishedTemporaryBasalKeepsEarlyCancellationTimeAndDelivery() throws {
        var p = [UInt8](repeating: 0, count: 28)
        p[0] = 0x0B; p[1] = 0xAA; p[2] = 3
        p.replaceSubrange(3..<9, with: [26,11,10,9,0,0])
        p[15] = 1; p[16] = 2; p[18] = 40
        p.replaceSubrange(20..<26, with: [26,11,10,9,5,10])
        p[26] = 3
        let record = try XCTUnwrap(WalnutFinishedTempBasal.decode(frame(p)))
        XCTAssertEqual(record.resultCode, 3)
        XCTAssertEqual(record.pumpClock.description, "10.11.2026 09:00:00")
        XCTAssertEqual(record.endClock.description, "10.11.2026 09:05:10")
        XCTAssertEqual(record.durationMinutes, 30, "Programmed duration is distinct from actual end")
        XCTAssertEqual(record.deliveredUnits, 0.075, accuracy: 1e-9)
        XCTAssertThrowsError(try WalnutFinishedTempBasal.decode(frame(Array(p.dropLast()))))
    }

    func testExplicitEmptyTemporaryBasalReadbackIsDifferentFromTruncation() throws {
        XCTAssertNil(try WalnutActiveTempBasal.decode(frame([0x0A,0xAA], count: 0)))
        XCTAssertNil(try WalnutFinishedTempBasal.decode(frame([0x0B,0xAA], count: 0)))
        XCTAssertThrowsError(try WalnutActiveTempBasal.decode(frame([0x0A,0xAA,1])))
        XCTAssertThrowsError(try WalnutFinishedTempBasal.decode(frame([0x0B,0xAA,1])))
    }

    func testFourByteEmptyTemporaryBasalReadbackIsNotAnInvalidDate() throws {
        XCTAssertNil(try WalnutActiveTempBasal.decode(frame([0x0A, 0, 0, 0], count: 0)))
        XCTAssertNil(try WalnutFinishedTempBasal.decode(frame([0x0B, 0, 0, 0], count: 0)))
        XCTAssertThrowsError(try WalnutActiveTempBasal.decode(frame([0x0A, 0, 0, 1], count: 0)))
        XCTAssertThrowsError(try WalnutFinishedTempBasal.decode(frame([0x0B, 0, 1, 0], count: 0)))
    }

    func testApex412ZeroFilledTempBasalReadbacksAreEmptyNotInvalidDates() throws {
        // Captured from a real Apex True Care 3 (protocol 4.12), 2026-11-18:
        // 0A returned 22 bytes, 0B returned 28 bytes, both zero-filled,
        // recordCount 0. No current or completed temporary basal was active.
        let activeEmpty = [UInt8(0x0A)] + [UInt8](repeating: 0, count: 21)
        let finishedEmpty = [UInt8(0x0B)] + [UInt8](repeating: 0, count: 27)
        XCTAssertNil(try WalnutActiveTempBasal.decode(frame(activeEmpty, count: 0)))
        XCTAssertNil(try WalnutFinishedTempBasal.decode(frame(finishedEmpty, count: 0)))

        // A nonzero count or any nonzero payload byte is not an empty-slot
        // sentinel. Fail closed rather than silently dropping a real record.
        XCTAssertThrowsError(try WalnutActiveTempBasal.decode(frame(activeEmpty, count: 1)))
        XCTAssertThrowsError(try WalnutFinishedTempBasal.decode(frame(finishedEmpty, count: 1)))
        var activeCorrupt = activeEmpty; activeCorrupt[3] = 1
        var finishedCorrupt = finishedEmpty; finishedCorrupt[3] = 1
        XCTAssertThrowsError(try WalnutActiveTempBasal.decode(frame(activeCorrupt, count: 0)))
        XCTAssertThrowsError(try WalnutFinishedTempBasal.decode(frame(finishedCorrupt, count: 0)))
    }

    func testUnknownHighByteRefillKindMustNotBecomeAPrime() throws {
        let record = try WalnutRefillRecord.decode(frame([4,0,26,11,10,9,0,0,40,0,0,1]))
        XCTAssertEqual(record.kind, 256)
        XCTAssertFalse(record.isPrime)
        XCTAssertFalse(record.isRefill)
        XCTAssertThrowsError(try WalnutRefillRecord.decode(frame([4,0,26,11,10,9,0,0,40,0,0])))
    }

    func testRefillOfZeroAndPrimeRemainDifferentEvents() throws {
        let refill = try WalnutRefillRecord.decode(frame([4,0,26,11,10,9,0,0,0,0,1,0]))
        let prime = try WalnutRefillRecord.decode(frame([4,1,26,11,10,9,1,0,40,0,0,0]))
        XCTAssertTrue(refill.isRefill)
        XCTAssertEqual(refill.units, 0)
        XCTAssertTrue(prime.isPrime)
        XCTAssertEqual(prime.units, 1)
    }

    func testAlarmCodePreservesBothBytesAndRejectsHeartbeatMode() throws {
        let payload: [UInt8] = [3,0,26,11,10,9,0,0,8,1]
        XCTAssertEqual(try WalnutAlarmRecord.decode(frame(payload)).code, 264)
        XCTAssertThrowsError(try WalnutAlarmRecord.decode(frame(Array(payload.dropLast()))))
        XCTAssertThrowsError(try WalnutAlarmRecord.decode(ReceivedFrame(type: 0xAA, commandID: 0xA5, payload: payload)))
    }

    func testSettingsReadbackRequiresExplicitUnknownAlarmDurationForAWrite() throws {
        var p = [UInt8](repeating: 0, count: 53)
        p[0] = 0; p[3] = 2; p[4] = 1; p[5] = 4; p[6] = 6
        p[7] = 1; p[8] = 1; p[9] = 8; p[10] = 20; p[11] = 4; p[12] = 1; p[15] = 1
        p[16] = 0x2C; p[17] = 1; p[22] = 100; p[26] = 0x90; p[27] = 1
        p[28] = 0x20; p[29] = 3; p[52] = 1
        let settings = try WalnutPumpSettings.decode(frame(p))
        XCTAssertEqual(settings.maximumBasalRate, 10)
        XCTAssertEqual(settings.maximumBolus, 20)
        let baseline = try settings.payload(alarmDuration: 2)
        XCTAssertEqual(baseline, [0x6F,2,4,8,20,4,3,2,0x2C,1,100,0,0x90,1,0x20,3])
        let changed = try settings.changingLimits(maximumBasalRate: 2, maximumBolus: 4, alarmDuration: 2)
        XCTAssertEqual(Array(changed.prefix(12)), Array(baseline.prefix(12)))
        XCTAssertEqual(Array(changed.suffix(4)), [80,0,160,0])
        XCTAssertThrowsError(try settings.payload(alarmDuration: 3))
        XCTAssertTrue(settings.matchesWrittenPayload(baseline))
        XCTAssertFalse(settings.matchesWrittenPayload(changed))
        var differentUnknownAlarm = baseline; differentUnknownAlarm[7] = 0
        XCTAssertTrue(settings.matchesWrittenPayload(differentUnknownAlarm), "Unreported alarm duration is not a confirmed readback field")
    }
}
