// SPDX-License-Identifier: MIT
import XCTest
import WalnutProtocol
@testable import WalnutState

final class CounterConfirmedAmbiguityTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("walnut-h1-" + UUID().uuidString)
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
                      requested: UInt8, delivered: UInt8? = nil, index: UInt8 = 0) throws -> WalnutBolusRecord {
        try WalnutBolusRecord.decode(frame([0x01, index, 26, month, day, hour, minute, second,
                                            requested, 0, delivered ?? requested, 0, 0, 0, 0, 0]))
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

    private func read(_ store: PumpStore, _ rows: [WalnutBolusRecord], _ daily: PumpDailyCounterAnchor, at date: Date) throws {
        try store.ingestBolusJournal(rows, full: true, anchor: daily, at: date)
        try store.settleDailyBoluses(daily, completeAt: date, quietBolusStatus: true)
        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
    }

    /// Reproduces Claude audit H1: a manual bolus of the same volume lands in the same pump minute
    /// as the counter confirmation read. The store must resolve via daily counter balance, bind the
    /// earliest exact row to the counter-confirmed op, publish the manual bolus, and never freeze.
    func testAmbiguousRebindAfterCounterConfirmationResolvesViaCounterBalance_UTC_and_Moscow() throws {
        for zone in ["UTC", "Europe/Moscow"] {
            let store = try PumpStore(
                file: folder.appendingPathComponent("h1-\(zone.replacingOccurrences(of: "/", with: "_")).json"),
                deviceID: "test",
                timeZoneIdentifier: zone
            )
            let old = try [
                wire(11, 30, 13, 5, 20, requested: 4),
                wire(11, 29, 18, 0, 10, requested: 40, index: 1)
            ]
            let r1 = try absolute(zone, 11, 30, 13, 9, 0)
            try read(store, old, try anchor([(11, 30, 4), (11, 29, 40)], pumpWall: (11, 30, 13, 9, 0), capturedAt: r1), at: r1)

            let sent = try absolute(zone, 11, 30, 13, 9, 58)
            let op = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 8), at: sent, pumpTime: sent, automatic: true)
            try store.markTransmissionStarted(op.id, at: sent)
            try store.recordLatestPossibleSend(op.id, at: sent.addingTimeInterval(1))
            try store.markAccepted(op.id, at: sent.addingTimeInterval(1))
            try store.markUncertain(op.id, reason: "BLE lost after ACK")

            let r2 = try absolute(zone, 11, 30, 13, 11, 2)
            try read(store, old, try anchor([(11, 30, 12), (11, 29, 40)], pumpWall: (11, 30, 13, 11, 2), capturedAt: r2), at: r2)
            XCTAssertEqual(store.operation(op.id)?.phase, .confirmed, zone)
            XCTAssertEqual(store.operation(op.id)?.confirmedSteps, 8, zone)
            XCTAssertNotNil(store.operation(op.id)?.counterConfirmedDay, zone)

            let late = try [
                wire(11, 30, 13, 11, 20, requested: 8),
                wire(11, 30, 13, 10, 1, requested: 8, index: 1),
                wire(11, 30, 13, 5, 20, requested: 4, index: 2),
                wire(11, 29, 18, 0, 10, requested: 40, index: 3)
            ]
            for (minute, hour) in [(14, 13), (30, 13), (0, 15)] {
                let at = try absolute(zone, 11, 30, hour, minute, 0)
                try read(store, late, try anchor([(11, 30, 20), (11, 29, 40)],
                                                 pumpWall: (11, 30, UInt8(hour), UInt8(minute), 0), capturedAt: at), at: at)
            }
            let next = try absolute(zone, 12, 1, 9, 0, 0)
            try read(store, late, try anchor([(12, 1, 0), (11, 30, 20), (11, 29, 40)],
                                             pumpWall: (12, 1, 9, 0, 0), capturedAt: next), at: next)

            let settled = try XCTUnwrap(store.operation(op.id))
            XCTAssertEqual(settled.phase, .confirmed, zone)
            XCTAssertNil(settled.counterConfirmedDay, zone)
            XCTAssertNotNil(settled.historyKey, zone)
            XCTAssertEqual(settled.confirmedSteps, 8, zone)
            XCTAssertEqual(store.snapshot.lastReconciledAt, next, zone)
            XCTAssertFalse(store.snapshot.historyIssues.contains { $0.kind == .ambiguousOperation }, zone)

            let delivered = store.snapshot.events.filter { $0.kind == .bolus }.compactMap(\.deliveredSteps).reduce(0, +)
            XCTAssertEqual(delivered, 60, zone)

            // New dosing is unblocked.
            let followUp = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 4), at: next, pumpTime: next)
            XCTAssertEqual(followUp.phase, .prepared, zone)
        }
    }

    /// Reproduces H1b: even if the user starts and finishes the isolated bench after H1,
    /// published bolus volume must match the pump counters (60 steps, no double counting).
    func testH1bBenchCycleNeverDoubleCountsBoluses() throws {
        let zone = "Europe/Moscow"
        let origin = try PumpStore(file: folder.appendingPathComponent("h1b-origin.json"),
                                   deviceID: "origin", timeZoneIdentifier: zone)
        let old = try [
            wire(11, 30, 13, 5, 20, requested: 4),
            wire(11, 29, 18, 0, 10, requested: 40, index: 1)
        ]
        let r1 = try absolute(zone, 11, 30, 13, 9, 0)
        try read(origin, old, try anchor([(11, 30, 4), (11, 29, 40)], pumpWall: (11, 30, 13, 9, 0), capturedAt: r1), at: r1)

        let sent = try absolute(zone, 11, 30, 13, 9, 58)
        let op = try origin.prepare(kind: .bolus, parameters: .init(requestedSteps: 8), at: sent, pumpTime: sent, automatic: true)
        try origin.markTransmissionStarted(op.id, at: sent)
        try origin.recordLatestPossibleSend(op.id, at: sent.addingTimeInterval(1))
        try origin.markAccepted(op.id, at: sent.addingTimeInterval(1))
        try origin.markUncertain(op.id, reason: "BLE lost after ACK")

        let r2 = try absolute(zone, 11, 30, 13, 11, 2)
        try read(origin, old, try anchor([(11, 30, 12), (11, 29, 40)], pumpWall: (11, 30, 13, 11, 2), capturedAt: r2), at: r2)

        let late = try [
            wire(11, 30, 13, 11, 20, requested: 8),
            wire(11, 30, 13, 10, 1, requested: 8, index: 1),
            wire(11, 30, 13, 5, 20, requested: 4, index: 2),
            wire(11, 29, 18, 0, 10, requested: 40, index: 3)
        ]
        let r3 = try absolute(zone, 11, 30, 13, 14, 0)
        try read(origin, late, try anchor([(11, 30, 20), (11, 29, 40)], pumpWall: (11, 30, 13, 14, 0), capturedAt: r3), at: r3)
        try origin.acknowledgeEvents(origin.pendingEvents().map(\.receipt))

        let bench = try PumpStore(file: folder.appendingPathComponent("h1b-bench.json"),
                                  snapshot: origin.snapshot.benchSnapshot(deviceID: "bench"))
        let at = try absolute(zone, 12, 1, 9, 30, 0)
        try read(bench, late, try anchor([(12, 1, 0), (11, 30, 20), (11, 29, 40)], pumpWall: (12, 1, 9, 30, 0), capturedAt: at), at: at)
        let benchSteps = bench.snapshot.events.filter { $0.kind == .bolus }.compactMap(\.deliveredSteps).reduce(0, +)
        XCTAssertEqual(benchSteps, 60)

        try origin.mergeBenchHistory(bench.snapshot)
        let at2 = try absolute(zone, 12, 1, 9, 40, 0)
        try read(origin, late, try anchor([(12, 1, 0), (11, 30, 20), (11, 29, 40)], pumpWall: (12, 1, 9, 40, 0), capturedAt: at2), at: at2)
        let originSteps = origin.snapshot.events.filter { $0.kind == .bolus }.compactMap(\.deliveredSteps).reduce(0, +)
        XCTAssertEqual(originSteps, 60)
        XCTAssertEqual(origin.operation(op.id)?.phase, .confirmed)
        XCTAssertEqual(origin.snapshot.lastReconciledAt, at2)
    }

    /// Chronological tie-breaking within the same pump minute must sort `:seq:9` before `:seq:10`.
    func testChronologicalKeyOrdersSeq9BeforeSeq10WithinSameMinute() throws {
        let store = try PumpStore(file: folder.appendingPathComponent("seq-order.json"),
                                  deviceID: "test", timeZoneIdentifier: "UTC")
        let old = try (0..<8).map { idx in
            try wire(11, 30, 10, 0, UInt8(idx), requested: 4, index: UInt8(idx))
        }
        let r1 = try absolute("UTC", 11, 30, 12, 59, 0)
        try read(store, old, try anchor([(11, 30, 32)], pumpWall: (11, 30, 12, 59, 0), capturedAt: r1), at: r1)

        let sent = try absolute("UTC", 11, 30, 13, 10, 5)
        let op = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 8), at: sent, pumpTime: sent, automatic: true)
        try store.markTransmissionStarted(op.id, at: sent)
        try store.markAccepted(op.id, at: sent.addingTimeInterval(1))
        try store.markUncertain(op.id, reason: "BLE lost")

        let r2 = try absolute("UTC", 11, 30, 13, 10, 50)
        try read(store, old, try anchor([(11, 30, 40)], pumpWall: (11, 30, 13, 10, 50), capturedAt: r2), at: r2)

        // Two new rows in minute 13:10 -> sequences 10 (newest, index 0) and 9 (older, index 1).
        let withTwo = try [
            wire(11, 30, 13, 10, 45, requested: 8, index: 0),
            wire(11, 30, 13, 10, 10, requested: 8, index: 1)
        ] + old.enumerated().map { idx, row in
            try wire(UInt8(row.pumpClock.month), UInt8(row.pumpClock.day),
                     UInt8(row.pumpClock.hour), UInt8(row.pumpClock.minute),
                     UInt8(row.pumpClock.second), requested: 4, index: UInt8(idx + 2))
        }
        let r3 = try absolute("UTC", 11, 30, 13, 15, 0)
        try read(store, withTwo, try anchor([(11, 30, 48)], pumpWall: (11, 30, 13, 15, 0), capturedAt: r3), at: r3)

        let settled = try XCTUnwrap(store.operation(op.id))
        XCTAssertEqual(settled.phase, .confirmed)
        XCTAssertTrue(settled.historyKey?.contains(":seq:9:") == true, "Expected earliest row :seq:9, got \(settled.historyKey ?? "nil")")
        XCTAssertEqual(store.snapshot.events.filter { $0.kind == .bolus }.compactMap(\.deliveredSteps).reduce(0, +), 48)
    }

    /// When two matching rows exist but their sum contradicts the daily counter (phantom duplicate),
    /// the op stays `.confirmed` with `counterConfirmedDay` intact and settle reports `PumpCounterMismatch`
    /// instead of permanently freezing on `invalidEvidence`.
    func testPhantomDuplicateReportsCounterMismatchAndNeverDemotesConfirmedOp() throws {
        let store = try PumpStore(file: folder.appendingPathComponent("phantom.json"),
                                  deviceID: "test", timeZoneIdentifier: "UTC")
        let old = try [
            wire(11, 30, 13, 5, 20, requested: 4),
            wire(11, 29, 18, 0, 10, requested: 40, index: 1)
        ]
        let r1 = try absolute("UTC", 11, 30, 13, 9, 0)
        try read(store, old, try anchor([(11, 30, 4), (11, 29, 40)], pumpWall: (11, 30, 13, 9, 0), capturedAt: r1), at: r1)

        let sent = try absolute("UTC", 11, 30, 13, 9, 58)
        let op = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 8), at: sent, pumpTime: sent, automatic: true)
        try store.markTransmissionStarted(op.id, at: sent)
        try store.markAccepted(op.id, at: sent.addingTimeInterval(1))
        try store.markUncertain(op.id, reason: "BLE lost after ACK")

        let r2 = try absolute("UTC", 11, 30, 13, 11, 2)
        try read(store, old, try anchor([(11, 30, 12), (11, 29, 40)], pumpWall: (11, 30, 13, 11, 2), capturedAt: r2), at: r2)

        // Two 8-step rows appear in the archive, yet the daily counter stayed at 12 (not 20).
        let phantom = try [
            wire(11, 30, 13, 11, 20, requested: 8),
            wire(11, 30, 13, 10, 1, requested: 8, index: 1),
            wire(11, 30, 13, 5, 20, requested: 4, index: 2),
            wire(11, 29, 18, 0, 10, requested: 40, index: 3)
        ]
        let r3 = try absolute("UTC", 11, 30, 13, 14, 0)
        let a3 = try anchor([(11, 30, 12), (11, 29, 40)], pumpWall: (11, 30, 13, 14, 0), capturedAt: r3)
        try store.ingestBolusJournal(phantom, full: true, anchor: a3, at: r3)

        let afterIngest = try XCTUnwrap(store.operation(op.id))
        XCTAssertEqual(afterIngest.phase, .confirmed)
        XCTAssertNotNil(afterIngest.counterConfirmedDay)
        XCTAssertEqual(afterIngest.confirmedSteps, 8)
        XCTAssertTrue(store.snapshot.historyIssues.contains { $0.kind == .ambiguousOperation && $0.key == op.id })

        XCTAssertThrowsError(try store.settleDailyBoluses(a3, completeAt: r3, quietBolusStatus: true)) { error in
            XCTAssertTrue(error is PumpCounterMismatch, "Expected PumpCounterMismatch, got \(error)")
        }
    }

    private func legacyCounterFixture() throws -> (URL, PumpStoreSnapshot, Int) {
        let path = folder.appendingPathComponent("legacy-h1.json")
        let store = try PumpStore(file: path, deviceID: "test", timeZoneIdentifier: "UTC")
        let old = try [wire(11, 30, 13, 5, 20, requested: 4), wire(11, 29, 18, 0, 10, requested: 40, index: 1)]
        let r1 = try absolute("UTC", 11, 30, 13, 9, 0)
        try read(store, old, try anchor([(11, 30, 4), (11, 29, 40)], pumpWall: (11, 30, 13, 9, 0), capturedAt: r1), at: r1)
        let sent = try absolute("UTC", 11, 30, 13, 9, 58)
        let op = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 8), at: sent, pumpTime: sent, automatic: true)
        try store.markTransmissionStarted(op.id, at: sent)
        try store.markAccepted(op.id, at: sent.addingTimeInterval(1))
        try store.markUncertain(op.id, reason: "BLE lost after ACK")
        let r2 = try absolute("UTC", 11, 30, 13, 11, 2)
        try read(store, old, try anchor([(11, 30, 12), (11, 29, 40)], pumpWall: (11, 30, 13, 11, 2), capturedAt: r2), at: r2)


        let idx = try XCTUnwrap(store.snapshot.operations.firstIndex(where: { $0.id == op.id }))
        return (path, store.snapshot, idx)
    }

    func testLegacyCounterReconciliationCannotInventAnAmountOrReverseATerminalDecision() throws {
        let (path, snapshot, index) = try legacyCounterFixture()
        for phase in [PumpOperationPhase.uncertain, .confirmed, .notExecuted, .rejected, .notSent] {
            var damaged = snapshot
            damaged.operations[index].phase = phase
            if phase == .uncertain || phase == .confirmed {
                damaged.operations[index].confirmedSteps = nil
                damaged.operations[index].observedSteps = phase == .uncertain ? nil : 3
            }
            let bytes = try PumpStoreCodec.encode(damaged)
            try bytes.write(to: path)
            XCTAssertThrowsError(try PumpStore(file: path, deviceID: "test", requireExisting: true,
                                               timeZoneIdentifier: "UTC"), "phase = \(phase)") { error in
                XCTAssertEqual(error as? PumpStoreError, .corruptStore)
            }
            XCTAssertEqual(try Data(contentsOf: path), bytes)
        }
    }

    /// A persisted journal captured from the pre-fix build where an operation had
    /// `counterConfirmedDay != nil` and `phase == .uncertain` heals on load instead of corrupting.
    func testLegacyStuckCounterConfirmedUncertainJournalHealsOnLoad() throws {
        let (path, snapshot, idx) = try legacyCounterFixture()
        let op = snapshot.operations[idx]
        // Simulate pre-fix corruption on disk: phase forced back to .uncertain while counterConfirmedDay remains set.
        var corrupted = snapshot
        corrupted.operations[idx].phase = .uncertain
        try PumpStoreCodec.encode(corrupted).write(to: path)

        let reopened = try PumpStore(file: path, deviceID: "test", requireExisting: true, timeZoneIdentifier: "UTC")
        let healed = try XCTUnwrap(reopened.operation(op.id))
        XCTAssertEqual(healed.phase, .confirmed)
        XCTAssertNotNil(healed.counterConfirmedDay)
        XCTAssertEqual(healed.confirmedSteps, 8)
    }

    /// Claude review #3 (P2): Rule 4 `coveredByArchive` must exclude archive rows already bound
    /// to a third operation via `historyKey`, so one row cannot falsely cover two operations.
    func testRule4DoesNotReuseHistoryKeyBoundRowToCoverAnotherOperation() throws {
        let store = try PumpStore(file: folder.appendingPathComponent("rule4-bound.json"),
                                  deviceID: "test", timeZoneIdentifier: "UTC")
        let prior = try [wire(11, 29, 18, 0, 10, requested: 40)]
        let rInit = try absolute("UTC", 11, 30, 11, 55, 0)
        try read(store, prior, try anchor([(11, 30, 0), (11, 29, 40)], pumpWall: (11, 30, 11, 55, 0), capturedAt: rInit), at: rInit)

        // Third operation opBound gets naturally bound to the 12:00 8-step row via historyKey.
        let sBound = try absolute("UTC", 11, 30, 11, 59, 58)
        let opBound = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 8), at: sBound, pumpTime: sBound, automatic: true)
        try store.markTransmissionStarted(opBound.id, at: sBound)
        try store.markAccepted(opBound.id, at: sBound.addingTimeInterval(1))
        try store.markUncertain(opBound.id, reason: "bound")

        let base = try [
            wire(11, 30, 12, 0, 10, requested: 8),
            wire(11, 29, 18, 0, 10, requested: 40, index: 1)
        ]
        let r0 = try absolute("UTC", 11, 30, 12, 5, 0)
        try read(store, base, try anchor([(11, 30, 8), (11, 29, 40)], pumpWall: (11, 30, 12, 5, 0), capturedAt: r0), at: r0)
        let boundKey = try XCTUnwrap(store.operation(opBound.id)?.historyKey)

        // op1 (counter-confirmed, 8 steps, unarchived).
        let s1 = try absolute("UTC", 11, 30, 13, 9, 58)
        let op1 = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 8), at: s1, pumpTime: s1, automatic: true)
        try store.markTransmissionStarted(op1.id, at: s1)
        try store.markAccepted(op1.id, at: s1.addingTimeInterval(1))
        try store.markUncertain(op1.id, reason: "op1")
        let r1 = try absolute("UTC", 11, 30, 13, 10, 50)
        try read(store, base, try anchor([(11, 30, 16), (11, 29, 40)], pumpWall: (11, 30, 13, 10, 50), capturedAt: r1), at: r1)

        // op2 (counter-confirmed, 8 steps, unarchived) right after op1.
        let s2 = try absolute("UTC", 11, 30, 13, 11, 0)
        let op2 = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 8), at: s2, pumpTime: s2, automatic: true)
        try store.markTransmissionStarted(op2.id, at: s2)
        try store.markAccepted(op2.id, at: s2.addingTimeInterval(1))
        try store.markUncertain(op2.id, reason: "op2")
        let r2 = try absolute("UTC", 11, 30, 13, 12, 0)
        try read(store, base, try anchor([(11, 30, 24), (11, 29, 40)], pumpWall: (11, 30, 13, 12, 0), capturedAt: r2), at: r2)

        // Two new rows appear (13:11 and 13:13), matching both op1 and op2.
        // Daily counter is 24 (= 8 bound + 8 op1 + 8 op2), so balance succeeds only if boundKey isn't reused.
        let withNew = try [
            wire(11, 30, 13, 13, 0, requested: 8),
            wire(11, 30, 13, 11, 5, requested: 8, index: 1),
            wire(11, 30, 12, 0, 10, requested: 8, index: 2),
            wire(11, 29, 18, 0, 10, requested: 40, index: 3)
        ]
        let r3 = try absolute("UTC", 11, 30, 13, 15, 0)
        let a3 = try anchor([(11, 30, 24), (11, 29, 40)], pumpWall: (11, 30, 13, 15, 0), capturedAt: r3)
        try store.ingestBolusJournal(withNew, full: true, anchor: a3, at: r3)
        XCTAssertEqual(store.operation(op1.id)?.phase, .confirmed)
        XCTAssertEqual(store.operation(op2.id)?.phase, .confirmed)
        XCTAssertEqual(store.operation(opBound.id)?.historyKey, boundKey)
        XCTAssertNotEqual(store.operation(op1.id)?.historyKey, boundKey)
        XCTAssertNotEqual(store.operation(op2.id)?.historyKey, boundKey)
    }
}
