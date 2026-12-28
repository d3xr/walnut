// SPDX-License-Identifier: MIT
import Foundation
@testable import WalnutProtocol
@testable import WalnutState
import XCTest

final class FrostyDurabilityAndWindowTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("walnut-durability-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func frame(_ bytes: [UInt8]) -> ReceivedFrame {
        .init(type: 0xAA, commandID: 0xA3, payload: bytes)
    }

    private var version: WalnutVersion {
        get throws { try WalnutVersion.decode(frame([0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12])) }
    }

    private func absolute(_ zone: String, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int) throws -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
        return try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: month, day: day,
                                                              hour: hour, minute: minute, second: second)))
    }

    private func wire(_ month: UInt8, _ day: UInt8, _ hour: UInt8, _ minute: UInt8, _ second: UInt8,
                      requested: UInt8, index: UInt8 = 0) throws -> WalnutBolusRecord {
        try WalnutBolusRecord.decode(frame([0x01, index, 26, month, day, hour, minute, second,
                                            requested, 0, requested, 0, 0, 0, 0, 0]))
    }

    private func anchor(_ days: [(UInt8, UInt8, Int)],
                        pumpWall: (UInt8, UInt8, UInt8, UInt8, UInt8),
                        capturedAt: Date) throws -> PumpDailyCounterAnchor {
        let v = try version
        let rows = try days.enumerated().map { index, day in
            try WalnutDailyStatistics.decode(
                frame([0x26, UInt8(index), UInt8(day.2 & 0xFF), UInt8(day.2 >> 8), 4, 0, 0, 0, 26, day.0, day.1, 0]),
                version: v
            )
        }
        var status = [UInt8](repeating: 0, count: 90)
        let total = days[0].2 + 4
        status[18] = UInt8(total & 0xFF)
        status[19] = UInt8(total >> 8)
        status.replaceSubrange(46..<52, with: [26, pumpWall.0, pumpWall.1, pumpWall.2, pumpWall.3, pumpWall.4])
        return try XCTUnwrap(PumpDailyCounterAnchor(days: rows, status: try WalnutStatus.decode(frame(status)), capturedAt: capturedAt))
    }

    /// B-05 (P2-2): an uncertain bolus older than "yesterday" still settles to `.notExecuted`
    /// while its day remains inside the 10-day `0x26` daily counter window.
    func testUncertainBolusOlderThanYesterdaySettlesFromRetainedDailyCounters() throws {
        for zone in ["UTC", "Europe/Moscow"] {
            let store = try PumpStore(
                file: folder.appendingPathComponent("h3c-\(zone.replacingOccurrences(of: "/", with: "_")).json"),
                deviceID: "test",
                timeZoneIdentifier: zone
            )
            let old = try [
                wire(11, 29, 23, 0, 0, requested: 4),
                wire(11, 28, 18, 0, 10, requested: 40, index: 1)
            ]
            let r0 = try absolute(zone, 11, 29, 23, 30, 0)
            let a0 = try anchor([(11, 29, 4), (11, 28, 40)], pumpWall: (11, 29, 23, 30, 0), capturedAt: r0)
            try store.ingestBolusJournal(old, full: true, anchor: a0, at: r0)
            try store.settleDailyBoluses(a0, completeAt: r0, quietBolusStatus: true)
            try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))

            let sent = try absolute(zone, 11, 29, 23, 40, 0)
            let op = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 8), at: sent, pumpTime: sent, automatic: true)
            try store.markTransmissionStarted(op.id, at: sent)
            try store.recordLatestPossibleSend(op.id, at: sent.addingTimeInterval(1))
            try store.markUncertain(op.id, reason: "phone switched off for 3 days")

            // Phone returns on Dec 2: Nov 29 is 3 days earlier, still present in the 0x26 counter window.
            let r1 = try absolute(zone, 12, 2, 10, 0, 0)
            let a1 = try anchor([(12, 2, 0), (12, 1, 0), (11, 30, 0), (11, 29, 4), (11, 28, 40)],
                                pumpWall: (12, 2, 10, 0, 0), capturedAt: r1)
            try store.ingestBolusJournal(old, full: true, anchor: a1, at: r1)
            try store.settleDailyBoluses(a1, completeAt: r1, quietBolusStatus: true)
            try store.finishPicture(at: r1)

            XCTAssertEqual(store.operation(op.id)?.phase, .notExecuted, zone)
            XCTAssertEqual(store.snapshot.lastReconciledAt, r1, zone)
            let next = try store.prepare(kind: .tempBasal, parameters: .init(rateSteps: 20, durationSeconds: 1800), at: r1, pumpTime: r1)
            XCTAssertEqual(next.phase, .prepared, zone)
        }
    }

    /// B-02 (P1-2): 120-day journal with exact basal periods and superseded zero-duration
    /// `:basal-continued:` projections stays well below 8 MiB and never republishes old events.
    func testRetentionPrunesDeadProjectionsAndOldTerminalHistoryAcross120Days() throws {
        let file = folder.appendingPathComponent("retention-120d.json")
        let store = try PumpStore(file: file, deviceID: "retention-pump", timeZoneIdentifier: "UTC")
        let origin = Date(timeIntervalSince1970: 1_790_000_000)

        for day in 0..<120 {
            let dayStart = origin.addingTimeInterval(Double(day) * 86_400)
            try store.reconcilePicture {
                for slot in 0..<12 {
                    let start = dayStart.addingTimeInterval(Double(slot) * 7_200)
                    let continued = PumpEvent(
                        id: "apex:retention-pump:basal-continued:\(Int(start.timeIntervalSince1970))",
                        kind: .tempBasal,
                        startDate: start,
                        endDate: start,
                        valueSteps: 20,
                        deliveredSteps: 0,
                        isMutable: false
                    )
                    try store.publish(continued, expected: false)
                }
                let tbrStart = dayStart.addingTimeInterval(3_600)
                let tbr = PumpTempBasalEvidence(
                    rawClockKey: "d\(day)t0",
                    startDate: tbrStart,
                    plannedDuration: 1800,
                    rateSteps: 20,
                    deliveredSteps: 10,
                    actualEndDate: tbrStart.addingTimeInterval(1800),
                    finality: .completed
                )
                try store.ingestTempBasals([tbr], receivedAt: tbrStart.addingTimeInterval(1800))
                try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
                try store.finishPicture(at: dayStart.addingTimeInterval(85_000))
            }
        }

        let bytes = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)
        XCTAssertLessThan(bytes, 8 * 1024 * 1024)
        XCTAssertFalse(store.snapshot.events.contains { $0.id.contains(":basal-continued:") && $0.endDate < origin.addingTimeInterval(115 * 86_400) })
        // Retained recent TBRs must never be republished as new outbox entries.
        let recent = store.snapshot.tempBasals.suffix(10)
        try store.ingestTempBasals(Array(recent), receivedAt: origin.addingTimeInterval(120 * 86_400))
        XCTAssertTrue(store.pendingEvents().isEmpty)
    }

    /// B-06 (P2-4 + Nit-Clock): invalid clock returns nil instead of 2047; full history > 256 rows
    /// completes with exact wrap-around ordering.
    func testFullHistoryAbove256RowsAndInvalidClockDate() throws {
        let broken = WalnutPumpClock(year: 2026, month: 255, day: 99, hour: 99, minute: 99, second: 99)
        XCTAssertNil(broken.date(in: TimeZone(secondsFromGMT: 0)!))
        let feb31 = WalnutPumpClock(year: 2026, month: 2, day: 31, hour: 12, minute: 0, second: 0)
        XCTAssertNil(feb31.date(in: TimeZone(secondsFromGMT: 0)!))

        for (rows, declared) in [(256, 0), (257, 0), (300, 0), (300, 255)] {
            var collector = WalnutReadCollector(request: .fullBoluses)
            for i in 0..<rows {
                collector.accept(ReceivedFrame(
                    type: 0xAA,
                    commandID: 0xA3,
                    payload: [0x01, UInt8(i & 0xFF), 26, 11, UInt8(1 + i % 28),
                              UInt8(i % 24), UInt8(i % 60), UInt8(i / 60 % 60),
                              4, 0, 4, 0, 0, 0, 0, 0],
                    recordCount: UInt8(declared)
                ))
            }
            collector.accept(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: [0x01, 0], recordCount: 0))
            XCTAssertFalse(collector.isPartial, "rows=\(rows) declared=\(declared)")
            var reader = WalnutJournalReads()
            let decoded = try XCTUnwrap(reader.boluses(collector), "rows=\(rows) declared=\(declared)")
            XCTAssertEqual(decoded.count, rows, "rows=\(rows) declared=\(declared)")
            XCTAssertEqual(decoded.first?.pumpClock.day, 1)
            XCTAssertEqual(decoded.last?.pumpClock.day, 1 + (rows - 1) % 28)
        }
    }

    /// Claude review #2 (P2): accepted uncertain bolus older than yesterday whose daily counter
    /// is below observedSteps throws PumpCounterMismatch for that older day instead of raw invalidEvidence.
    func testOlderDayAcceptedUncertainBolusReportsCounterMismatch() throws {
        let store = try PumpStore(file: folder.appendingPathComponent("older-mismatch.json"),
                                  deviceID: "test", timeZoneIdentifier: "UTC")
        let old = try [
            wire(11, 29, 23, 0, 0, requested: 4),
            wire(11, 28, 18, 0, 10, requested: 40, index: 1)
        ]
        let r0 = try absolute("UTC", 11, 29, 23, 30, 0)
        let a0 = try anchor([(11, 29, 4), (11, 28, 40)], pumpWall: (11, 29, 23, 30, 0), capturedAt: r0)
        try store.ingestBolusJournal(old, full: true, anchor: a0, at: r0)
        try store.settleDailyBoluses(a0, completeAt: r0, quietBolusStatus: true)
        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))

        let sent = try absolute("UTC", 11, 29, 23, 40, 0)
        let op = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 8), at: sent, pumpTime: sent, automatic: true)
        try store.markTransmissionStarted(op.id, at: sent)
        try store.markAccepted(op.id, at: sent.addingTimeInterval(1))
        try store.markCompletionObserved(op.id, deliveredSteps: 8, at: sent.addingTimeInterval(2))
        try store.markUncertain(op.id, reason: "offline 3 days")

        // Field stayed at 4 on Nov 29 even though the ACK'd op expected 8 steps.
        let r1 = try absolute("UTC", 12, 2, 10, 0, 0)
        let a1 = try anchor([(12, 2, 0), (12, 1, 0), (11, 30, 0), (11, 29, 4), (11, 28, 40)],
                            pumpWall: (12, 2, 10, 0, 0), capturedAt: r1)
        try store.ingestBolusJournal(old, full: true, anchor: a1, at: r1)
        XCTAssertThrowsError(try store.settleDailyBoluses(a1, completeAt: r1, quietBolusStatus: true)) { error in
            guard let mismatch = error as? PumpCounterMismatch else {
                XCTFail("Expected PumpCounterMismatch, got \(error)")
                return
            }
            XCTAssertEqual(mismatch.day, try? absolute("UTC", 11, 29, 0, 0, 0))
        }
    }

    /// Claude review #7 (P3): sequential full-bolus reads of 300 then 301 rows with saturated
    /// declaredCount = 255 store the true count and number exactly 1 new sequence step.
    func testSaturatedDeclaredCountSequentialFullBolusReads() throws {
        let store = try PumpStore(file: folder.appendingPathComponent("sat.json"),
                                  deviceID: "sat-test", timeZoneIdentifier: "UTC")
        var snapshot = store.snapshot
        let base = try absolute("UTC", 11, 30, 12, 0, 0)
        func makeRows(_ count: Int, newestOffsetMinutes: Int = 0) throws -> [WalnutBolusRecord] {
            var rows = [WalnutBolusRecord]()
            rows.reserveCapacity(count)
            for i in 0..<count {
                let totalMin = 12 * 60 + newestOffsetMinutes - i
                let dayOffset = totalMin < 0 ? -(((-totalMin) + 1439) / 1440) : 0
                let dayMin = ((totalMin % 1440) + 1440) % 1440
                let day = 30 + dayOffset
                let month = day >= 1 ? 11 : 10
                let calDay = day >= 1 ? day : 31 + day
                rows.append(try WalnutBolusRecord.decode(frame([
                    0x01, UInt8(i & 0xFF), 26, UInt8(month), UInt8(calDay),
                    UInt8(dayMin / 60), UInt8(dayMin % 60), 0,
                    4, 0, 4, 0, 0, 0, 0, 0
                ])))
            }
            return rows
        }
        let r300 = try snapshot.numberBoluses(makeRows(300, newestOffsetMinutes: 0), full: true, declaredCount: 255, readAt: base)
        XCTAssertEqual(r300.count, 300)
        XCTAssertEqual(snapshot.bolusJournalCount, 300)
        let topBefore = try XCTUnwrap(snapshot.bolusTopSequence)

        let r301 = try snapshot.numberBoluses(makeRows(301, newestOffsetMinutes: 1), full: true, declaredCount: 255, readAt: base.addingTimeInterval(60))
        XCTAssertEqual(r301.count, 301)
        XCTAssertEqual(snapshot.bolusJournalCount, 301)
        XCTAssertEqual(snapshot.bolusTopSequence, topBefore + 1)
    }
}
