// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import Foundation
import XCTest
@testable import WalnutProtocol

final class WalnutReadProtocolTests: XCTestCase {
    // Synthetic data following the pinned ApexKit/atc3 field layouts; no hardware capture.
    private func frame(_ payload: [UInt8], count: UInt8 = 1) -> ReceivedFrame {
        ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: payload, recordCount: count)
    }

    private func statusPayload() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 90)
        bytes[0] = 0
        bytes[1] = 0xAA
        bytes[13] = 1
        bytes[14] = 3
        bytes[18] = 0xC4; bytes[19] = 1 // 452 steps = 11.3 U.
        bytes.replaceSubrange(46..<52, with: [26, 11, 9, 23, 18, 4])
        bytes.replaceSubrange(54..<58, with: [0xB5, 0x96, 4, 0xFF]) // Only first 3 bytes belong to reservoir.
        bytes[78] = 27 // 0.675 U/h.
        bytes[82] = 40 // 1 U/h temporary rate.
        bytes[84] = 1
        bytes[86] = 30
        bytes[88] = 12
        return bytes
    }

    func testReadRequestsMatchIndependentWholePacketVectors() throws {
        // CRC values fixed independently; the expected value is not built by ModbusCRC in this test.
        let vectors: [(WalnutReadRequest, [UInt8])] = [
            (.version, [0x35,0x14,0,0xA3,0x31,0xAA,0x41,0x50,0x45,0x58,0x30,0x30,0x30,0x30,0x30,0x30,0x30,0x31,0xB2,0xC3]),
            (.status, [0x35,0x14,0,0xA3,0,0xAA,0x41,0x50,0x45,0x58,0x30,0x30,0x30,0x30,0x30,0x30,0x30,0x31,0x82,0x32]),
            (.statusV2, [0x35,0x14,0,0xA3,0x0C,0xAA,0x41,0x50,0x45,0x58,0x30,0x30,0x30,0x30,0x30,0x30,0x30,0x31,0x8E,0x3E]),
            (.profiles, [0x35,0x14,0,0xA3,0x08,0xAA,0x41,0x50,0x45,0x58,0x30,0x30,0x30,0x30,0x30,0x30,0x30,0x31,0x8B,0xFA]),
            (.boluses, [0x35,0x14,0,0xA3,0x21,1,0x41,0x50,0x45,0x58,0x30,0x30,0x30,0x30,0x30,0x30,0x30,0x31,0x39,0x39]),
            (.dailyStatistics, [0x35,0x14,0,0xA3,0x26,1,0x41,0x50,0x45,0x58,0x30,0x30,0x30,0x30,0x30,0x30,0x30,0x31,0x3F,0xFE]),
            (.tempBasals, [0x35,0x14,0,0xA3,0x27,1,0x41,0x50,0x45,0x58,0x30,0x30,0x30,0x30,0x30,0x30,0x30,0x31,0x3F,0x3F])
        ]
        for (request, expected) in vectors {
            XCTAssertEqual(Array(try request.packet(serialNumber: "00000001")), expected, "\(request)")
        }
    }

    func testDailyStatisticsDecodesPinnedV4VectorAndPackedDates() throws {
        let v411 = try WalnutVersion.decode(frame([0x31,0,0,0,0,1,1,1,4,11]))
        let v410 = try WalnutVersion.decode(frame([0x31,0,0,0,0,1,1,1,4,10]))
        let raw: [UInt8] = [0xAA,0x12,0x64,0xA3,0x26,0,0,0,0,0,0,0,0x1A,0x0B,0x1C,0,0xC5,0x49]
        var decoder = ReceivedFrameDecoder()
        let received = try XCTUnwrap(decoder.append(raw).first)
        let day = try WalnutDailyStatistics.decode(received, version: v411)
        XCTAssertEqual(day.totalSteps, 0)
        var packed = received.payload
        packed.replaceSubrange(8...10, with: [0x26,0x11,0x28])
        packed[2] = 40
        packed[4] = 126
        packed[5] = 2
        packed[6] = 31
        let counted = try WalnutDailyStatistics.decode(frame(packed), version: v410)
        XCTAssertEqual(counted.day, day.day)
        XCTAssertEqual(counted.bolusSteps, 40)
        XCTAssertEqual(counted.basalSteps, 638)
        XCTAssertEqual(counted.tempBasalSteps, 31)
        packed.replaceSubrange(8...10, with: [0,0,0])
        XCTAssertNil(try WalnutDailyStatistics.decode(frame(packed), version: v410).day)
        packed[8] = 0x26
        XCTAssertThrowsError(try WalnutDailyStatistics.decode(frame(packed), version: v410))
    }

    func testDailyStatisticsCollectorAcceptsTenOfALargerRing() {
        var collector = WalnutReadCollector(request: .dailyStatistics)
        for index: UInt8 in 0..<10 {
            XCTAssertTrue(collector.accept(frame([0x26,index,0,0,0,0,0,0,26,11,29,0], count: 100)))
            XCTAssertEqual(collector.isPartial, index < 9)
        }
        XCTAssertEqual(collector.frames.count, 10)
    }

    func testInvalidSerialCannotCreateAnyRequest() {
        for serial in ["", "1234567", "123456789", "WALNUT12345678", "1234567x", "１２３４５６７８", "١٢٣٤٥٦٧٨", " 12345678", "12345678\n"] {
            for request in WalnutReadRequest.allCases {
                XCTAssertThrowsError(try request.packet(serialNumber: serial)) { error in
                    XCTAssertEqual(error as? WalnutProtocolError, .invalidSerial)
                }
            }
        }
    }

    func testPasswordPreservesLeadingZeroAndIsOnlyAuthenticationPayload() throws {
        XCTAssertEqual(try WalnutAuthentication.payload(password: "000123"), Data("000123000123".utf8))
        XCTAssertEqual(try WalnutAuthentication.payload(password: "000000"), Data(repeating: 48, count: 12))
        for password in ["", "12345", "1234567", "12345a", "１２３４５６", "١٢٣٤٥٦", " 12345", "12345\n"] {
            XCTAssertThrowsError(try WalnutAuthentication.payload(password: password)) { error in
                XCTAssertEqual(error as? WalnutProtocolError, .invalidPassword)
            }
        }
    }

    func testVersionPreservesAllFourFirmwareComponentsAndUnknownProtocol() throws {
        let version = try WalnutVersion.decode(frame([0x31,0xAA,9,8,0,1,1,6,4,12]))
        XCTAssertEqual(version.firmware, [6,1,1,0])
        XCTAssertEqual(version.firmwareText, "6.1.1.0")
        XCTAssertEqual(version.protocolText, "4.12")
        XCTAssertTrue(version.hasKnownReadLayout)
        let unknown = try WalnutVersion.decode(frame([0x31,0,0,0,4,3,2,1,4,99]))
        XCTAssertEqual(unknown.firmwareText, "1.2.3.4")
        XCTAssertFalse(unknown.hasKnownReadLayout)
    }

    func testVersionRejectsEveryTruncationAndForeignEnvelope() {
        let valid: [UInt8] = [0x31,0,0,0,0,1,1,1,4,12]
        for length in 0..<valid.count {
            XCTAssertThrowsError(try WalnutVersion.decode(frame(Array(valid.prefix(length)))))
        }
        for (type, command) in [(UInt8(0x35), UInt8(0xA3)), (UInt8(0xAA), UInt8(0xA1)), (UInt8(0xAA), UInt8(0xA5))] {
            XCTAssertThrowsError(try WalnutVersion.decode(ReceivedFrame(type: type, commandID: command, payload: valid)))
        }
        XCTAssertThrowsError(try WalnutVersion.decode(frame([0,0,0,0,0,1,1,1,4,12])))
    }

    func testReadPlanSkipsUnsupportedV2OnProtocol410ButStillReadsHistory() throws {
        let old = try WalnutVersion.decode(frame([0x31,0,0,0,0,1,1,1,4,10]))
        let ancillary: [WalnutReadRequest] = [.profiles, .activeTempBasal, .finishedTempBasal, .tempBasals,
                                              .alarms, .refills, .boluses, .fullBoluses]
        XCTAssertEqual(WalnutReadRequest.requests(for: old), [.version, .status, .dailyStatistics] + ancillary)
        for minor: UInt8 in [11,12] {
            let current = try WalnutVersion.decode(frame([0x31,0,0,0,0,1,1,1,4,minor]))
            XCTAssertEqual(WalnutReadRequest.requests(for: current), [.version, .status, .dailyStatistics, .statusV2] + ancillary)
        }
    }

    func testStatusUsesThreeReservoirBytesAndDoesNotTreatAlarmAsSuspension() throws {
        var bytes = statusPayload()
        bytes[58] = 8
        let status = try WalnutStatus.decode(frame(bytes))
        XCTAssertEqual(status.reservoirUnits, 300.725, accuracy: 1e-9)
        XCTAssertEqual(status.deliveredTodayUnits, 11.3, accuracy: 1e-9)
        XCTAssertEqual(status.scheduledBasalRate, 0.675, accuracy: 1e-9)
        XCTAssertEqual(status.activeProfileIndex, 3)
        XCTAssertTrue(status.locked)
        XCTAssertFalse(status.suspended)
        XCTAssertEqual(status.alarmCodes, [8])
        XCTAssertEqual(status.pumpClock.description, "09.11.2026 23:18:04")
    }

    func testStatusSuspensionSentinelAndTemporaryBasalRemainSeparate() throws {
        var bytes = statusPayload()
        bytes[78] = 0xFF; bytes[79] = 0xFF
        bytes[53] = 1
        let status = try WalnutStatus.decode(frame(bytes))
        XCTAssertTrue(status.suspended)
        XCTAssertEqual(status.scheduledBasalRate, 0)
        XCTAssertTrue(status.tempBasalActive)
        XCTAssertEqual(status.tempBasalRate, 1)
        XCTAssertEqual(status.tempBasalDurationMinutes, 30)
        XCTAssertEqual(status.tempBasalElapsedMinutes, 12)
    }

    func testStatusSettingsDecodesExtendedBolusAllowedBit() throws {
        var bytes = statusPayload()
        bytes[6] = 0x00
        XCTAssertEqual(try WalnutStatus.decode(frame(bytes)).settings?.extendedBolusAllowed, false)
        bytes[6] = 0x04 // BG reminder bit only, not extended bolus.
        XCTAssertEqual(try WalnutStatus.decode(frame(bytes)).settings?.extendedBolusAllowed, false)
        bytes[6] = 0x02 // Status V1 shifts bolus types left by 1 (ApexSettings.BOLUS_TYPES_STATUS_SHIFT).
        XCTAssertEqual(try WalnutStatus.decode(frame(bytes)).settings?.extendedBolusAllowed, true)
        bytes[6] = 0x06 // Both extended bolus and BG reminder.
        XCTAssertEqual(try WalnutStatus.decode(frame(bytes)).settings?.extendedBolusAllowed, true)
    }

    func testStatusRequiresCompletePayloadIncludingLastField() {
        let bytes = statusPayload()
        for size in 0..<90 {
            XCTAssertThrowsError(try WalnutStatus.decode(frame(Array(bytes.prefix(size)))))
        }
    }

    func testBatteryIsVoltageAndPumpIOBIsIndependent() throws {
        let status = try WalnutStatusV2.decode(frame([0x0C,0xAA,0x11,0,1,0x95]))
        XCTAssertEqual(status.batteryVolts, 1.49, accuracy: 1e-9)
        XCTAssertEqual(status.activeInsulinUnits, 0.425, accuracy: 1e-9)
        XCTAssertThrowsError(try WalnutStatusV2.decode(frame([0x0C,0xAA,0x11,0,1])))
    }

    func testPumpCalendarRejectsNormalizedInvalidDates() throws {
        for clock: [UInt8] in [[26,2,29,1,1,1], [26,2,31,1,1,1], [26,13,1,1,1,1], [26,0,1,1,1,1], [26,1,0,1,1,1], [26,1,1,24,1,1], [26,1,1,1,60,1], [26,1,1,1,1,60]] {
            XCTAssertThrowsError(try WalnutPumpClock.decode(clock, offset: 0))
        }
        let leapDay = try WalnutPumpClock.decode([24,2,29,23,59,59], offset: 0)
        XCTAssertEqual(leapDay.description, "29.02.2024 23:59:59")
        XCTAssertThrowsError(try WalnutPumpClock.decode([26,1,1], offset: 0))
        XCTAssertThrowsError(try WalnutPumpClock.decode([26,1,1,0,0,0], offset: -1))
        XCTAssertThrowsError(try WalnutPumpClock.decode([26,1,1,0,0,0], offset: Int.max))
    }

    func testProfilePreservesEveryHalfHourAndRequiresLastByte() throws {
        var bytes: [UInt8] = [8, 3]
        for step in 1...48 { bytes += [UInt8(step), 0] }
        let profile = try WalnutBasalProfile.decode(frame(bytes))
        XCTAssertEqual(profile.index, 3)
        XCTAssertEqual(profile.rates.count, 48)
        for index in 0..<48 { XCTAssertEqual(profile.rates[index], Double(index + 1) * 0.025, accuracy: 1e-9) }
        XCTAssertEqual(profile.dailyUnits, 14.7, accuracy: 1e-9)
        XCTAssertThrowsError(try WalnutBasalProfile.decode(frame(Array(bytes.dropLast()))))
    }

    func testCancelledDualBolusKeepsRequestedAndObservedAmountsApart() throws {
        let bytes: [UInt8] = [0x21,7,26,11,9,20,4,59,80,0,18,0,40,0,2,0]
        let bolus = try WalnutBolusRecord.decode(frame(bytes, count: 11))
        XCTAssertEqual(bolus.index, 7)
        XCTAssertEqual(bolus.requestedUnits, 2)
        XCTAssertEqual(bolus.deliveredUnits, 0.45, accuracy: 1e-9)
        XCTAssertEqual(bolus.extendedRequestedUnits, 1)
        XCTAssertEqual(bolus.extendedDeliveredUnits, 0.05, accuracy: 1e-9)
        XCTAssertEqual(bolus.pumpClock.minuteDescription, "09.11.2026 20:04")
        XCTAssertThrowsError(try WalnutBolusRecord.decode(frame(Array(bytes.dropLast()))))
    }

    func testObservedDeliveryAboveRequestIsNotDiscarded() throws {
        let bolus = try WalnutBolusRecord.decode(frame([0x21,0,26,11,9,20,4,59,40,0,41,0,0,0,0,0]))
        XCTAssertEqual(bolus.requestedUnits, 1)
        XCTAssertEqual(bolus.deliveredUnits, 1.025, accuracy: 1e-9)
    }

    func testTemporaryBasalDistinguishesRateFromPercentageAndRejectsOtherModes() throws {
        var bytes: [UInt8] = [0x27,2,26,11,9,20,4,0,1,0,2,0,40,0,7,0]
        let absolute = try WalnutTempBasalRecord.decode(frame(bytes))
        XCTAssertEqual(absolute.rate, 1)
        XCTAssertNil(absolute.percent)
        XCTAssertEqual(absolute.durationMinutes, 30)
        XCTAssertEqual(absolute.deliveredUnits, 0.175, accuracy: 1e-9)
        bytes[8] = 0; bytes[12] = 150
        let percent = try WalnutTempBasalRecord.decode(frame(bytes))
        XCTAssertNil(percent.rate)
        XCTAssertEqual(percent.percent, 150)
        bytes[8] = 2
        XCTAssertThrowsError(try WalnutTempBasalRecord.decode(frame(bytes)))
    }
}
