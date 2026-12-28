// SPDX-License-Identifier: MIT
import Foundation
import WalnutProtocol
import WalnutState
import XCTest

final class PumpDailyCounterTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    private func anchor(offset: Int, day: UInt8 = 29, basal: UInt8,
                        temp: UInt8, predecessor: UInt8 = 17, bolus: UInt8 = 10,
                        statusTotal: UInt8? = nil) throws -> PumpDailyCounterAnchor? {
        func frame(_ bytes: [UInt8]) -> ReceivedFrame {
            ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: bytes)
        }
        let version = try WalnutVersion.decode(frame([0x31,0,0,0,0,1,1,1,4,11]))
        let statistics = try [
            frame([0x26,0,bolus,0,basal,0,temp,0,26,11,day,0]),
            frame([0x26,1,0,0,predecessor,0,0,0,0,0,0,0])
        ].map { try WalnutDailyStatistics.decode($0, version: version) }
        var status = [UInt8](repeating: 0, count: 90)
        status[18] = statusTotal ?? (bolus + basal + temp)
        status.replaceSubrange(46..<52, with: [26,11,day,21,UInt8(offset / 60),0])
        return PumpDailyCounterAnchor(days: statistics, status: try WalnutStatus.decode(frame(status)),
                                     capturedAt: start.addingTimeInterval(Double(offset)))
    }

    func testMeasuredPeriodCorrectsAnIssuedProjectionDespiteDelayedReceipt() throws {
        for reopen in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let file = directory.appendingPathComponent("runtime.json")
            var store = try PumpStore(file: file, deviceID: "test", timeZoneIdentifier: "UTC")
            try store.setExactBasal(true)
            try store.closeExactBasalPeriod(XCTUnwrap(anchor(offset: 0, basal: 4, temp: 0)))
            let running = PumpTempBasalEvidence(rawClockKey: "tbr", startDate: start.addingTimeInterval(120),
                                                plannedDuration: 1800, rateSteps: 0, active: true)
            try store.ingestTempBasals([running], receivedAt: start.addingTimeInterval(130))
            let first = try XCTUnwrap(store.pendingEvents().first { $0.event.kind == .tempBasal })
            if reopen { store = try PumpStore(file: file, deviceID: "test", timeZoneIdentifier: "UTC") }
            try store.closeExactBasalPeriod(XCTUnwrap(anchor(offset: 180, basal: 6, temp: 0)))
            try store.acknowledgeEvents([first.receipt])
            let correction = try XCTUnwrap(store.pendingEvents().first { $0.event.id == first.event.id })
            XCTAssertGreaterThan(correction.event.revision, first.event.revision)
            XCTAssertEqual(correction.event.endDate, correction.event.startDate)
        }
    }

    func testResetReanchorsAndReopensWithoutPublishingAHistoricalDose() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("runtime.json")
        let store = try PumpStore(file: file, deviceID: "apex", timeZoneIdentifier: "UTC")
        let decisionRevision = store.snapshot.decisionRevision
        let first = try XCTUnwrap(anchor(offset: 0, basal: 50, temp: 5))
        try store.observeDailyCounters(first)
        XCTAssertNil(store.snapshot.lastMeasuredDeliveryInterval)
        let second = try XCTUnwrap(anchor(offset: 60, basal: 51, temp: 7))
        try store.observeDailyCounters(second)
        let beforeReset = try XCTUnwrap(store.snapshot.lastMeasuredDeliveryInterval)
        XCTAssertEqual(beforeReset.basalSteps, 1)
        XCTAssertEqual(beforeReset.tempBasalSteps, 2)
        XCTAssertEqual(beforeReset.bolusSteps, 0)

        let reset = try XCTUnwrap(anchor(offset: 120, basal: 1, temp: 0, predecessor: 30))
        try store.observeDailyCounters(reset)
        try store.observeDailyCounters(second) // A delayed observation must not move the mark backwards.
        XCTAssertEqual(store.snapshot.lastMeasuredDeliveryInterval, beforeReset)

        let reopened = try PumpStore(file: file, deviceID: "apex", timeZoneIdentifier: "UTC")
        XCTAssertEqual(reopened.snapshot.dailyCounterAnchor, reset)
        try reopened.observeDailyCounters(try XCTUnwrap(anchor(offset: 180, basal: 4, temp: 0, predecessor: 30)))
        let afterReset = try XCTUnwrap(reopened.snapshot.lastMeasuredDeliveryInterval)
        XCTAssertEqual(afterReset.start, start.addingTimeInterval(120))
        XCTAssertEqual(afterReset.end, start.addingTimeInterval(180))
        XCTAssertEqual(afterReset.basalSteps, 3)
        XCTAssertEqual(afterReset.tempBasalSteps, 0)
        XCTAssertEqual(reopened.snapshot.decisionRevision, decisionRevision)
        XCTAssertTrue(reopened.snapshot.events.isEmpty)
        XCTAssertTrue(reopened.pendingEvents().isEmpty)

        try reopened.observeDailyCounters(try XCTUnwrap(anchor(offset: 240, day: 30, basal: 5, temp: 0)))
        XCTAssertEqual(reopened.snapshot.lastMeasuredDeliveryInterval, afterReset)
    }

    private func archivedBolus(minute: UInt8, position: UInt8, steps: UInt8) throws -> WalnutBolusRecord {
        let payload: [UInt8] = [0x01, 0, 26, 11, 29, 20, minute, position, steps, 0, steps, 0, 0, 0, 0, 0]
        return try WalnutBolusRecord.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: payload))
    }

    func testArchiveVerificationWaitsForLaterReadAndKeepsIdenticalRows() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("runtime.json")
        let store = try PumpStore(file: file, deviceID: "apex", timeZoneIdentifier: "UTC")
        let first = try XCTUnwrap(anchor(offset: 0, basal: 50, temp: 0))
        let originalRow = try archivedBolus(minute: 40, position: 59, steps: 10)
        try store.observeDailyCounters(first, completeBolusArchive: [originalRow])
        let next = try XCTUnwrap(anchor(offset: 60, basal: 51, temp: 0, bolus: 20))
        // The count already includes the bolus. The archive has not caught up.
        XCTAssertThrowsError(try store.observeDailyCounters(next, completeBolusArchive: [originalRow])) {
            XCTAssertEqual($0 as? PumpStoreError, .invalidEvidence)
        }
        XCTAssertEqual(store.snapshot.dailyCounterAnchor, first)
        XCTAssertNil(store.snapshot.lastMeasuredDeliveryInterval)
        XCTAssertNil(store.snapshot.lastArchiveVerifiedDeliveryInterval)

        let reopened = try PumpStore(file: file, deviceID: "apex", timeZoneIdentifier: "UTC")
        let afterArchive = try XCTUnwrap(anchor(offset: 120, basal: 52, temp: 0, bolus: 20))
        let movedPosition = try archivedBolus(minute: 40, position: 58, steps: 10)
        try reopened.observeDailyCounters(afterArchive, completeBolusArchive: [movedPosition, originalRow])
        let verified = try XCTUnwrap(reopened.snapshot.lastArchiveVerifiedDeliveryInterval)
        XCTAssertEqual(verified.start, start)
        XCTAssertEqual(verified.end, start.addingTimeInterval(120))
        XCTAssertEqual(verified.bolusSteps, 10)
        XCTAssertEqual(verified.basalSteps, 2)
        XCTAssertTrue(reopened.snapshot.events.isEmpty)
        XCTAssertTrue(reopened.pendingEvents().isEmpty)

        let changedArchive = try XCTUnwrap(anchor(offset: 180, basal: 53, temp: 0, bolus: 20))
        let before = reopened.snapshot
        XCTAssertThrowsError(try reopened.observeDailyCounters(changedArchive,
            completeBolusArchive: [try archivedBolus(minute: 41, position: 59, steps: 20)])) {
            XCTAssertEqual($0 as? PumpStoreError, .invalidEvidence)
        }
        XCTAssertEqual(reopened.snapshot, before)
        XCTAssertEqual(reopened.snapshot.lastArchiveVerifiedDeliveryInterval, verified)
    }

    func testClosedDayFlickerIsRereadAtStartupAndPostponesThePeriodIfRepeatedThreeTimes() throws {
        // Apex v4 DayFlickerTest. In a CRC-valid answer only yesterday's bolus field
        // changes from 80 to 0; today's V1 total and 0x26 row agree throughout.
        let version = try WalnutVersion.decode(.init(type: 0xAA, commandID: 0xA3,
            payload: [0x31,0,0,0,0,1,1,1,4,12]))
        func answer(yesterday: UInt8) -> WalnutReadCollector {
            var result = WalnutReadCollector(request: .dailyStatistics)
            result.accept(.init(type: 0xAA, commandID: 0xA3, payload: [0x26,0,44,0,154,1,0,0,26,11,30,0], recordCount: 2))
            result.accept(.init(type: 0xAA, commandID: 0xA3, payload: [0x26,1,yesterday,0,224,4,0,0,26,11,29,0], recordCount: 2))
            return result
        }
        let good = answer(yesterday: 80), flicker = answer(yesterday: 0)
        let kept = try good.frames.map { try WalnutDailyStatistics.decode($0, version: version) }
        var restart = WalnutJournalReads()
        XCTAssertNil(try restart.daily(flicker, version: version, kept: kept, all: true))
        let verified = try XCTUnwrap(restart.daily(good, version: version, kept: kept, all: true))
        XCTAssertEqual(verified.days, kept)
        XCTAssertFalse(verified.repeatedBroken)
        var heartbeat = WalnutJournalReads()
        let current = try XCTUnwrap(heartbeat.daily(flicker, version: version, kept: kept, all: false))
        XCTAssertEqual(current.days, kept)
        XCTAssertFalse(current.repeatedBroken)
        var broken = WalnutJournalReads()
        XCTAssertNil(try broken.daily(flicker, version: version, kept: kept, all: true))
        XCTAssertNil(try broken.daily(flicker, version: version, kept: kept, all: true))
        let repeated = try XCTUnwrap(broken.daily(flicker, version: version, kept: kept, all: true))
        XCTAssertTrue(repeated.repeatedBroken)
        var payload = [UInt8](repeating: 0, count: 90)
        payload.replaceSubrange(18..<20, with: [198,1]) // 44+410 = 454 steps
        payload.replaceSubrange(46..<52, with: [26,11,30,13,0,0])
        let status = try WalnutStatus.decode(.init(type: 0xAA, commandID: 0xA3, payload: payload))
        let previous = try XCTUnwrap(PumpDailyCounterAnchor(days: kept, status: status, capturedAt: start))
        var invalid = try XCTUnwrap(PumpDailyCounterAnchor(days: repeated.days, status: status, capturedAt: start.addingTimeInterval(300)))
        invalid.repeatedBroken = repeated.repeatedBroken
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try PumpStore(file: folder.appendingPathComponent("pump.json"), deviceID: "test", timeZoneIdentifier: "UTC")
        try store.observeDailyCounters(previous)
        let original = store.snapshot
        XCTAssertThrowsError(try store.observeDailyCounters(invalid)) { XCTAssertEqual($0 as? PumpStoreError, .invalidEvidence) }
        XCTAssertEqual(store.snapshot, original)
        XCTAssertNil(store.snapshot.lastMeasuredDeliveryInterval)
        XCTAssertNil(store.snapshot.lastArchiveVerifiedDeliveryInterval)
    }

    func testHealthyDayClosesOneExactBasalPeriodAcrossTwoBrokenReadsAndRestart() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("pump.json")
        let store = try PumpStore(file: file, deviceID: "test", timeZoneIdentifier: "UTC")
        try store.setExactBasal(true)
        let h1 = try XCTUnwrap(anchor(offset: 0, basal: 40, temp: 0, bolus: 0))
        try store.ingestBolusJournal([], full: true, declaredCount: 0, anchor: h1, at: h1.capturedAt)
        try store.settleDailyBoluses(h1)
        for offset in [60, 120] {
            var broken = try XCTUnwrap(anchor(offset: offset, basal: UInt8(40 + offset / 60), temp: 0, bolus: 0))
            broken.repeatedBroken = true
            try store.settleDailyBoluses(broken)
            XCTAssertEqual(store.snapshot.dailyCounterAnchor, broken)
            XCTAssertEqual(store.snapshot.exactBasalAnchor, h1)
            XCTAssertNil(store.snapshot.lastMeasuredDeliveryInterval)
            XCTAssertNil(store.snapshot.lastArchiveVerifiedDeliveryInterval)
            XCTAssertTrue(store.snapshot.events.isEmpty)
        }
        let h4 = try XCTUnwrap(anchor(offset: 300, basal: 44, temp: 0, bolus: 0))
        let reopened = try PumpStore(file: file, deviceID: "test", requireExisting: true)
        try reopened.settleDailyBoluses(h4)
        let measured = try XCTUnwrap(reopened.snapshot.lastMeasuredDeliveryInterval)
        XCTAssertEqual(measured.start, h1.capturedAt)
        XCTAssertEqual(measured.end, h4.capturedAt)
        XCTAssertEqual(measured.basalSteps, 4)
        XCTAssertEqual(reopened.snapshot.lastArchiveVerifiedDeliveryInterval, measured)
        let fact = try XCTUnwrap(reopened.snapshot.events.first)
        XCTAssertEqual(reopened.snapshot.events.count, 1)
        XCTAssertEqual(fact.kind, .tempBasal)
        XCTAssertEqual(fact.deliveredSteps, 4)
        XCTAssertEqual(fact.endDate.timeIntervalSince(fact.startDate), 300)
        XCTAssertEqual(try XCTUnwrap(fact.measuredBasalRate), 1.2, accuracy: 1e-8)
        try reopened.settleDailyBoluses(h4)
        XCTAssertEqual(reopened.snapshot.events.map(\.id), [fact.id])
    }

    func testHealthyCounterWithoutArchiveDoesNotShortenTheNextArchiveVerifiedInterval() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try PumpStore(file: directory.appendingPathComponent("pump.json"), deviceID: "test",
                                  timeZoneIdentifier: "UTC")
        let first = try XCTUnwrap(anchor(offset: 0, basal: 40, temp: 0, bolus: 0))
        let mid = try XCTUnwrap(anchor(offset: 60, basal: 42, temp: 0, bolus: 0))
        let next = try XCTUnwrap(anchor(offset: 120, basal: 43, temp: 0, bolus: 0))
        try store.observeDailyCounters(first, completeBolusArchive: [])
        try store.observeDailyCounters(mid)
        try store.observeDailyCounters(next, completeBolusArchive: [])
        let measured = try XCTUnwrap(store.snapshot.lastMeasuredDeliveryInterval)
        let verified = try XCTUnwrap(store.snapshot.lastArchiveVerifiedDeliveryInterval)
        XCTAssertEqual(measured.start, mid.capturedAt)
        XCTAssertEqual(measured.basalSteps, 1)
        XCTAssertEqual(verified.start, first.capturedAt)
        XCTAssertEqual(verified.basalSteps, 3)
        XCTAssertEqual(verified.end, measured.end)
    }

    func testStatusAndIndependentDailyReadKeepOneStepAndLargerGapsForBolusGate() throws {
        let single = try XCTUnwrap(anchor(offset: 0, basal: 50, temp: 5, statusTotal: 66))
        let larger = try XCTUnwrap(anchor(offset: 0, basal: 50, temp: 5, statusTotal: 68))
        XCTAssertEqual(single.today.totalSteps, 65)
        XCTAssertEqual(single.statusGapSteps, 1)
        XCTAssertEqual(larger.statusGapSteps, 3)
    }
}
