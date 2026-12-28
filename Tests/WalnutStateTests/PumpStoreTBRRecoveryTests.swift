// SPDX-License-Identifier: MIT
import XCTest
import WalnutState

final class PumpStoreTBRRecoveryTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent("runtime.json") }
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("walnut-tbr-recovery-" + UUID().uuidString)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func store() throws -> PumpStore { try PumpStore(file: file, deviceID: "instance-one", timeZoneIdentifier: "UTC") }

    func testOlderProgramFinishingAfterTheLostStartRetainsItsOwnIdentity() throws {
        let store = try store()
        let previousStart = now.addingTimeInterval(-15 * 60)
        let earlier = record("previous-start", start: previousStart, rate: 80, active: true)
        try store.ingestTempBasals([earlier], receivedAt: now.addingTimeInterval(-60))
        let existingID = try XCTUnwrap(store.snapshot.events.first { $0.kind == .tempBasal }).id
        let unanswered = try uncertainTBR(store, rate: 80)
        let terminal = record("previous-start", start: previousStart, rate: 80, end: previousStart.addingTimeInterval(1800))
        let readAt = now.addingTimeInterval(3600)
        try store.ingestTempBasals([terminal], receivedAt: readAt)
        try store.settleInactiveTempBasal(terminal: terminal, retained: true, previousOff: nil, at: readAt, pumpDate: readAt)
        XCTAssertEqual(store.operation(unanswered.id)?.phase, .unconfirmed)
        XCTAssertNil(store.operation(unanswered.id)?.confirmedSteps)
        XCTAssertNil(store.operation(unanswered.id)?.historyKey)
        XCTAssertEqual(store.snapshot.events.filter { $0.kind == .tempBasal }.map(\.id), [existingID])
    }

    @discardableResult
    private func uncertainTBR(_ store: PumpStore, id: String = "tbr", rate: Int = 0,
                              duration: TimeInterval = 1800) throws -> PumpOperation {
        let op = try store.prepare(kind: .tempBasal, parameters: .init(rateSteps: rate, durationSeconds: duration),
                                   at: now, pumpTime: now, automatic: true, id: id)
        try store.markTransmissionStarted(op.id, at: now.addingTimeInterval(10))
        try store.markUncertain(op.id, reason: "test")
        return op
    }

    private func record(_ key: String, start: Date, rate: Int = 0, duration: TimeInterval = 1800,
                        end: Date? = nil, active: Bool = false) -> PumpTempBasalEvidence {
        .init(rawClockKey: key, startDate: start, plannedDuration: duration, rateSteps: rate,
              deliveredSteps: 0, actualEndDate: end, active: active,
              finality: end == nil ? .unknown : .completed)
    }

    private func readInactive(_ store: PumpStore, elapsed: TimeInterval = 6 * 3600) throws {
        let when = now.addingTimeInterval(elapsed)
        try store.reconcileTempBasalStatus(activeKey: nil, at: when, pumpDate: when)
    }

    func testUnrelatedTerminalAndInactiveStatusCannotProveAnUnansweredCommandWasNeverExecuted() throws {
        let s = try store()
        let op = try uncertainTBR(s)
        let old = record("old", start: now.addingTimeInterval(-86400), end: now.addingTimeInterval(-86400 + 1800))
        try s.ingestTempBasals([old], receivedAt: now)
        for t: TimeInterval in [1800, 6 * 3600, 12 * 86400] {
            try readInactive(s, elapsed: t)
            let pending = try XCTUnwrap(s.operation(op.id))
            XCTAssertEqual(pending.phase, .uncertain)
            XCTAssertNil(pending.historyKey)
            XCTAssertNil(pending.confirmedSteps)
            XCTAssertEqual(pending.sentAt, now.addingTimeInterval(10))
            XCTAssertTrue(s.snapshot.hasUncertainDelivery)
        }
    }

    func testRunningDifferentProgramDoesNotResolveLostCommand() throws {
        let s = try store()
        let op = try uncertainTBR(s, rate: 40)
        let other = record("different", start: now, rate: 80, active: true)
        try s.ingestTempBasals([other], receivedAt: now)
        try s.reconcileTempBasalStatus(activeKey: other.key, at: now, pumpDate: now)
        XCTAssertEqual(s.operation(op.id)?.phase, .uncertain)
        XCTAssertNil(s.operation(op.id)?.historyKey)
        XCTAssertNil(s.snapshot.events.first { $0.id == "apex:instance-one:op:\(op.id)" })
    }

    func testProofFailsWithUnknownClockEpoch() throws {
        let s = try store()
        let op = try uncertainTBR(s)
        // A journal written before clockEpoch existed: rewrite the file without it.
        var snapshot = s.snapshot
        snapshot.operations[0].clockEpoch = nil
        try JSONEncoder().encode(snapshot).write(to: file)
        let reloaded = try store()
        XCTAssertNil(reloaded.operation(op.id)?.clockEpoch)
        try readInactive(reloaded)
        XCTAssertEqual(reloaded.operation(op.id)?.phase, .uncertain,
                       "Unknown clock epoch must keep the block")
    }

    func testProofFailsAfterClockChange() throws {
        let s = try store()
        let op = try uncertainTBR(s)
        try s.advanceClockEpoch(timeZoneIdentifier: "UTC", at: now.addingTimeInterval(3600))
        try readInactive(s)
        XCTAssertEqual(s.operation(op.id)?.phase, .uncertain)
    }

    func testBolusIsNeverClosedByTempBasalProof() throws {
        let s = try store()
        let bolus = try s.prepare(kind: .bolus, parameters: .init(requestedSteps: 40),
                                  at: now, pumpTime: now, id: "bolus")
        try s.markTransmissionStarted(bolus.id, at: now.addingTimeInterval(10))
        try s.markUncertain(bolus.id, reason: "test")
        try readInactive(s)
        XCTAssertEqual(s.operation(bolus.id)?.phase, .uncertain)
        XCTAssertTrue(s.snapshot.hasUncertainDelivery)
    }

    func testLateRecordBindsToUnansweredCommandWithoutDuplicate() throws {
        let s = try store()
        let op = try uncertainTBR(s)
        try readInactive(s)
        XCTAssertEqual(s.operation(op.id)?.phase, .uncertain)

        let late = record("late", start: now, end: now.addingTimeInterval(1800))
        try s.ingestTempBasals([late], receivedAt: now.addingTimeInterval(7 * 3600))
        let confirmed = try XCTUnwrap(s.operation(op.id))
        XCTAssertEqual(confirmed.phase, .confirmed)
        XCTAssertNotNil(confirmed.historyKey)
        XCTAssertEqual(confirmed.historyKey, late.key)
        let eventID = "apex:instance-one:op:\(op.id)"
        XCTAssertEqual(s.snapshot.events.filter { $0.id == eventID }.count, 1)

        try s.ingestTempBasals([late], receivedAt: now.addingTimeInterval(8 * 3600))
        XCTAssertEqual(s.snapshot.events.filter { $0.id == eventID }.count, 1,
                       "Repeated reads must not duplicate the event")
    }

    func testLateTerminalRejectsStaleDecisionEvenAfterTrioAcknowledges() throws {
        let s = try store()
        let op = try uncertainTBR(s)
        let revisionBeforeClose = s.snapshot.decisionRevision
        try readInactive(s)
        let late = record("late", start: now, end: now.addingTimeInterval(1800))
        try s.ingestTempBasals([late], receivedAt: now.addingTimeInterval(7 * 3600))
        XCTAssertEqual(s.operation(op.id)?.phase, .confirmed)
        // A complete read of the bolus journal anchors the reconciliation point.
        try s.ingestBoluses([], receivedAt: now.addingTimeInterval(7 * 3600), fullHistory: true)
        // Trio accepts the fresh history.
        try s.acknowledgeEvents(s.pendingEvents().map(\.receipt))
        XCTAssertNotNil(s.snapshot.lastReconciledAt)
        // A calculation made before the resolution is still rejected.
        let next = try s.prepare(kind: .bolus, parameters: .init(requestedSteps: 40),
                                 at: now.addingTimeInterval(9 * 3600), pumpTime: now.addingTimeInterval(9 * 3600), id: "next")
        XCTAssertThrowsError(try s.markTransmissionStarted(next.id, expectedDecisionRevision: revisionBeforeClose)) { error in
            XCTAssertEqual(error as? PumpStoreError, .staleDecision)
        }
        XCTAssertNil(s.operation(next.id)?.sentAt)
    }

    func testUncertainStateSurvivesInactiveReadsAndRestart() throws {
        let s = try store()
        let op = try uncertainTBR(s)
        try readInactive(s)
        let restored = try store()
        let persisted = try XCTUnwrap(restored.operation(op.id))
        XCTAssertEqual(persisted.phase, .uncertain)
        XCTAssertNil(persisted.historyKey)
        try restored.recoverAfterRestart()
        XCTAssertEqual(restored.operation(op.id)?.phase, .uncertain)
        XCTAssertTrue(restored.snapshot.hasUncertainDelivery)
    }
}
