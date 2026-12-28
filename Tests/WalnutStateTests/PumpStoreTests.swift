// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import XCTest
import WalnutState

final class PumpStoreTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent("runtime.json") }
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("walnut-runtime-" + UUID().uuidString)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }
    private func store() throws -> PumpStore { try PumpStore(file: file, deviceID: "instance-one", timeZoneIdentifier: "UTC") }
    @discardableResult private func sent(_ store: PumpStore, id: String = "dose", steps: Int = 40) throws -> PumpOperation {
        let op = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: steps), at: now, pumpTime: now, id: id)
        try store.markTransmissionStarted(op.id, sessionGeneration: 5, at: now)
        return op
    }
    private func bolus(_ stamp: String = "26-11-10-08-00-01", delivered: Int = 40, requested: Int = 40,
                       date: Date? = nil, finality: PumpHistoryFinality = .unknown,
                       extendedRequested: Int = 0, extendedDelivered: Int = 0) -> PumpBolusEvidence {
        .init(rawClockKey: stamp, date: date ?? now, requestedSteps: requested, deliveredSteps: delivered,
              extendedRequestedSteps: extendedRequested, extendedDeliveredSteps: extendedDelivered, finality: finality)
    }
    private func ackAll(_ store: PumpStore) throws { try store.acknowledgeEvents(store.pendingEvents().map(\.receipt)) }

    func testDecisionChangedAfterPrewriteSnapshotCannotStartTransmission() throws {
        let s = try store()
        let revision = s.snapshot.decisionRevision
        let op = try s.prepare(kind: .bolus, parameters: .init(requestedSteps: 40), at: now, id: "stale-dose")
        try s.setExpectedProfile(Array(repeating: 20, count: 48))
        XCTAssertThrowsError(try s.markTransmissionStarted(op.id, expectedDecisionRevision: revision, at: now)) { error in
            XCTAssertEqual(error as? PumpStoreError, .staleDecision)
        }
        XCTAssertEqual(s.operation(op.id)?.phase, .prepared)
        XCTAssertNil(s.operation(op.id)?.sentAt)
        let recovered = try store()
        XCTAssertEqual(recovered.operation(op.id)?.phase, .notSent)
        XCTAssertNil(recovered.operation(op.id)?.sentAt)
    }

    func testPreparedIntentPersistsAndRecoversAsNotSent() throws {
        let s = try store()
        try s.prepare(kind: .bolus, parameters: .init(requestedSteps: 40), at: now, id: "intent")
        let recovered = try store()
        XCTAssertEqual(recovered.operation("intent")?.phase, .notSent)
        XCTAssertNil(recovered.operation("intent")?.sentAt)
        XCTAssertNoThrow(try recovered.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: now))
    }

    func testWrittenDoseRecoversUnknownAndAllowsRecoveryCommands() throws {
        let s = try store(); try sent(s)
        let recovered = try store()
        XCTAssertEqual(recovered.operation("dose")?.phase, .uncertain)
        XCTAssertEqual(recovered.operation("dose")?.sessionGeneration, 5)
        XCTAssertThrowsError(try recovered.prepare(kind: .bolus, parameters: .init(requestedSteps: 40))) {
            XCTAssertEqual($0 as? PumpStoreError, .pendingOperation)
        }
        XCTAssertNoThrow(try recovered.prepare(kind: .cancelBolus, targetOperationID: "dose"))
        XCTAssertNoThrow(try recovered.prepare(kind: .suspend))
        XCTAssertNoThrow(try recovered.prepare(kind: .profile, parameters: .init(profileSteps: Array(repeating: 20, count: 48))))
    }

    func testAcknowledgmentAndCompletionAreNotRequestedDelivery() throws {
        let s = try store(); try sent(s)
        try s.markAccepted("dose", at: now)
        XCTAssertEqual(s.operation("dose")?.phase, .accepted)
        XCTAssertTrue(s.snapshot.events.isEmpty)
        try s.markCompletionObserved("dose", deliveredSteps: 12, at: now.addingTimeInterval(40))
        XCTAssertEqual(s.operation("dose")?.phase, .awaitingHistory)
        XCTAssertNil(s.operation("dose")?.confirmedSteps)
        XCTAssertTrue(s.snapshot.events.isEmpty)
        try s.ingestBoluses([bolus(delivered: 12)], receivedAt: now.addingTimeInterval(50), fullHistory: false)
        XCTAssertEqual(s.operation("dose")?.confirmedSteps, 12)
        XCTAssertEqual(s.snapshot.events.first?.deliveredSteps, 12)
        XCTAssertEqual(s.snapshot.events.first?.isMutable, false)
    }

    func testLateAcceptanceDoesNotClearUncertainty() throws {
        let s = try store(); try sent(s)
        try s.markUncertain("dose", reason: "disconnect")
        try s.markAccepted("dose", at: now)
        XCTAssertEqual(s.operation("dose")?.phase, .uncertain)
        XCTAssertNotNil(s.operation("dose")?.acceptedAt)
    }

    func testLateAcceptanceDoesNotMoveCompletedObservationBackToAccepted() throws {
        let s = try store(); try sent(s)
        try s.markCompletionObserved("dose", deliveredSteps: 20, at: now)
        try s.markAccepted("dose", at: now)
        XCTAssertEqual(s.operation("dose")?.phase, .awaitingHistory)
    }

    func testUniqueHistoryUsesOwnStableIDAndPreservesAutomaticFlag() throws {
        let s = try store(); try sent(s)
        let id = "apex:instance-one:op:dose"
        try s.publish(.init(id: id, kind: .bolus, startDate: now, endDate: now, valueSteps: 40,
                            deliveredSteps: 0, isMutable: true, automatic: true))
        try s.ingestBoluses([bolus(delivered: 12)], receivedAt: now, fullHistory: false)
        XCTAssertEqual(s.snapshot.events.count, 1)
        XCTAssertEqual(s.snapshot.events[0].id, id)
        XCTAssertTrue(s.snapshot.events[0].isMutable)
        try s.ingestBoluses([bolus(delivered: 18, finality: .cancelled)], receivedAt: now, fullHistory: false)
        XCTAssertEqual(s.snapshot.events.count, 1)
        XCTAssertEqual(s.snapshot.events[0].id, id)
        XCTAssertEqual(s.snapshot.events[0].deliveredSteps, 18)
        XCTAssertFalse(s.snapshot.events[0].isMutable)
        XCTAssertTrue(s.snapshot.events[0].automatic)
        XCTAssertEqual(s.operation("dose")?.phase, .confirmed)
    }

    func testTwoNewHistoryCandidatesNeverChooseFirstForOwnDose() throws {
        let s = try store(); try sent(s)
        try s.ingestBoluses([bolus("ordinal-1"), bolus("ordinal-2")], receivedAt: now, fullHistory: true)
        XCTAssertNil(s.operation("dose")?.historyKey)
        XCTAssertEqual(s.operation("dose")?.phase, .uncertain)
        XCTAssertEqual(s.snapshot.events.count, 2)
        XCTAssertTrue(s.snapshot.events.allSatisfy { !$0.id.contains(":op:") })
        XCTAssertTrue(s.snapshot.historyIssues.contains { $0.kind == .ambiguousOperation })
    }

    func testPreflightHistoryCannotConfirmNewCommand() throws {
        let s = try store()
        try s.ingestBoluses([bolus()], receivedAt: now, fullHistory: true)
        try sent(s)
        try s.ingestBoluses([bolus()], receivedAt: now, fullHistory: false)
        XCTAssertNil(s.operation("dose")?.historyKey)
        XCTAssertNil(s.operation("dose")?.confirmedSteps)
    }

    func testExternalMutableToFinalAndReplayKeepSameEventID() throws {
        let s = try store()
        try s.ingestBoluses([bolus(delivered: 10)], receivedAt: now, fullHistory: true)
        let first = try XCTUnwrap(s.snapshot.events.first)
        XCTAssertTrue(first.isMutable)
        try s.ingestBoluses([bolus()], receivedAt: now, fullHistory: false)
        let last = try XCTUnwrap(s.snapshot.events.first)
        XCTAssertEqual(last.id, first.id)
        XCTAssertEqual(last.revision, first.revision + 1)
        XCTAssertFalse(last.isMutable)
        try ackAll(s)
        let restored = try store()
        try restored.ingestBoluses([bolus()], receivedAt: now, fullHistory: true)
        XCTAssertEqual(restored.snapshot.events.count, 1)
        XCTAssertTrue(restored.pendingEvents().isEmpty)
    }

    func testLateHostAckCannotDiscardNewerCorrection() throws {
        let s = try store()
        try s.ingestBoluses([bolus(delivered: 8)], receivedAt: now, fullHistory: true)
        let old = try XCTUnwrap(s.pendingEvents().first?.receipt)
        try s.ingestBoluses([bolus()], receivedAt: now, fullHistory: false)
        try s.acknowledgeEvents([old])
        XCTAssertEqual(s.pendingEvents().count, 1)
        XCTAssertEqual(s.pendingEvents()[0].event.deliveredSteps, 40)
        try ackAll(s)
        XCTAssertTrue(s.pendingEvents().isEmpty)
        XCTAssertEqual(s.snapshot.lastReconciledAt, now)
    }

    func testActualExceedingRequestIsPreserved() throws {
        let s = try store(); try sent(s)
        try s.observeProgress("dose", deliveredSteps: 44, at: now)
        XCTAssertEqual(s.operation("dose")?.observedSteps, 44)
        XCTAssertEqual(s.operation("dose")?.phase, .uncertain)
        try s.ingestBoluses([bolus(delivered: 44)], receivedAt: now, fullHistory: true)
        XCTAssertEqual(s.snapshot.events[0].deliveredSteps, 44)
        XCTAssertEqual(s.operation("dose")?.confirmedSteps, 44)
        XCTAssertTrue(s.activeHistoryIssues(at: now).contains { $0.kind == .deliveryExceededRequest })
    }

    func testRegressedActualDoesNotReplaceHigherFact() throws {
        let s = try store()
        try s.ingestBoluses([bolus(delivered: 30)], receivedAt: now, fullHistory: true)
        try s.ingestBoluses([bolus(delivered: 10)], receivedAt: now, fullHistory: false)
        XCTAssertEqual(s.snapshot.events[0].deliveredSteps, 30)
        XCTAssertEqual(s.snapshot.boluses[0].deliveredSteps, 30)
        XCTAssertEqual(s.snapshot.ambiguousBoluses[0].deliveredSteps, 10)
    }

    func testDuplicateIdentityQuarantinesBothRecordsWithoutInventingOneDose() throws {
        let s = try store()
        try s.ingestBoluses([bolus(), bolus()], receivedAt: now, fullHistory: true)
        XCTAssertTrue(s.snapshot.events.isEmpty)
        XCTAssertEqual(s.snapshot.ambiguousBoluses.count, 2)
        XCTAssertTrue(s.activeHistoryIssues(at: now).contains { $0.kind == .ambiguousIdentity })
        try s.ingestBoluses([bolus(), bolus()], receivedAt: now, fullHistory: true)
        XCTAssertEqual(s.snapshot.ambiguousBoluses.count, 2)
    }

    func testStaleHistoryCannotEraseHigherCompletionProgress() throws {
        let s = try store(); try sent(s)
        try s.markCompletionObserved("dose", deliveredSteps: 20, at: now.addingTimeInterval(30))
        try s.ingestBoluses([bolus(delivered: 12)], receivedAt: now.addingTimeInterval(35), fullHistory: false)
        XCTAssertEqual(s.operation("dose")?.phase, .uncertain)
        XCTAssertNil(s.operation("dose")?.confirmedSteps)
        XCTAssertEqual(s.operation("dose")?.observedSteps, 20)
        try s.ingestBoluses([bolus(delivered: 20)], receivedAt: now.addingTimeInterval(45), fullHistory: false)
        XCTAssertEqual(s.operation("dose")?.phase, .confirmed)
        XCTAssertEqual(s.snapshot.events[0].deliveredSteps, 20)
        XCTAssertFalse(s.activeHistoryIssues(at: now).contains { $0.kind == .progressAheadOfHistory })
    }

    func testLaggingHistoryAfterRestartPreservesPublishedProgressAndItsReceipt() throws {
        let s = try store(); try sent(s)
        let id = "apex:instance-one:op:dose"
        let progressAt = now.addingTimeInterval(20)
        try s.observeProgress("dose", deliveredSteps: 20, at: progressAt)
        try s.publish(.init(id: id, kind: .bolus, startDate: now, endDate: progressAt, valueSteps: 40,
                            deliveredSteps: 20, isMutable: true, automatic: true))
        let progress = try XCTUnwrap(s.pendingEvents().first)

        let restored = try store()
        try restored.ingestBoluses([bolus(delivered: 12)], receivedAt: now.addingTimeInterval(40), fullHistory: true)
        XCTAssertEqual(restored.operation("dose")?.phase, .uncertain)
        XCTAssertEqual(restored.operation("dose")?.observedSteps, 20)
        XCTAssertNil(restored.operation("dose")?.confirmedSteps)
        XCTAssertEqual(restored.snapshot.boluses.first?.deliveredSteps, 12)
        XCTAssertEqual(restored.snapshot.events, [progress.event])
        XCTAssertEqual(restored.pendingEvents().map(\.event), [progress.event])

        try restored.acknowledgeEvents([progress.receipt])
        try restored.ingestBoluses([bolus(delivered: 12)], receivedAt: now.addingTimeInterval(45), fullHistory: true)
        XCTAssertTrue(restored.pendingEvents().isEmpty)
        try restored.ingestBoluses([bolus(delivered: 20, finality: .cancelled)],
                                   receivedAt: now.addingTimeInterval(50), fullHistory: true)
        let final = try XCTUnwrap(restored.pendingEvents().first?.event)
        XCTAssertEqual(restored.operation("dose")?.confirmedSteps, 20)
        XCTAssertEqual(final.id, id)
        XCTAssertEqual(final.deliveredSteps, 20)
        XCTAssertEqual(final.revision, progress.event.revision + 1)
        XCTAssertFalse(final.isMutable)
        XCTAssertTrue(final.automatic)
    }

    func testLocalFinalHistoryReplayKeepsEndDateAndDoesNotRepublish() throws {
        let s = try store(); try sent(s)
        let final = bolus(date: now.addingTimeInterval(5))
        try s.ingestBoluses([final], receivedAt: now.addingTimeInterval(120), fullHistory: true)
        let first = try XCTUnwrap(s.snapshot.events.first)
        try ackAll(s)

        let restored = try store()
        try restored.ingestBoluses([final], receivedAt: now.addingTimeInterval(240), fullHistory: true)
        XCTAssertEqual(first.endDate, final.date)
        XCTAssertEqual(restored.snapshot.events, [first])
        XCTAssertTrue(restored.pendingEvents().isEmpty)
    }

    func testExtendedDeliveryStoredSeparatelyFromImmediateEvent() throws {
        let s = try store()
        try s.ingestBoluses([bolus(delivered: 20, requested: 20, extendedRequested: 80, extendedDelivered: 50)],
                           receivedAt: now, fullHistory: true)
        XCTAssertEqual(s.snapshot.boluses[0].extendedDeliveredSteps, 50)
        XCTAssertEqual(s.snapshot.events.count, 1)
        XCTAssertEqual(s.snapshot.events[0].deliveredSteps, 20)
        XCTAssertFalse(s.snapshot.events[0].isMutable)
        XCTAssertTrue(s.activeHistoryIssues(at: now).contains { $0.kind == .extendedTimingUnknown })
    }

    func testIncompleteAndNonoverlappingReadsDoNotClaimReconciliation() throws {
        let s = try store()
        try s.ingestBoluses([bolus("old")], receivedAt: now, fullHistory: true)
        try ackAll(s)
        try s.ingestBoluses([bolus("new")], receivedAt: now, fullHistory: false)
        try ackAll(s)
        XCTAssertNil(s.snapshot.lastReconciledAt)
        XCTAssertTrue(s.activeHistoryIssues(at: now).contains { $0.kind == .missingHistoryOverlap })
        try s.ingestBoluses([bolus("old"), bolus("new")], receivedAt: now, fullHistory: true, complete: false)
        XCTAssertTrue(s.activeHistoryIssues(at: now).contains { $0.kind == .incompleteHistory })
        XCTAssertNil(s.snapshot.lastReconciledAt)
        try s.ingestBoluses([bolus("old"), bolus("new")], receivedAt: now, fullHistory: true)
        XCTAssertTrue(s.activeHistoryIssues(at: now).isEmpty)
        XCTAssertEqual(s.snapshot.lastReconciledAt, now)
    }

    func testExplicitCancellationFinalityIsNotLostOnOrdinaryRead() throws {
        let s = try store()
        try s.ingestBoluses([bolus(delivered: 10, finality: .cancelled)], receivedAt: now, fullHistory: true)
        try s.ingestBoluses([bolus(delivered: 10)], receivedAt: now, fullHistory: false)
        XCTAssertFalse(s.snapshot.events[0].isMutable)
        XCTAssertEqual(s.snapshot.boluses[0].finality, .cancelled)
    }

    func testTempBasalUsesActualEndAndPreservesTerminalReadback() throws {
        let s = try store()
        let active = PumpTempBasalEvidence(rawClockKey: "tbr", startDate: now, plannedDuration: 1800,
                                          rateSteps: 40, deliveredSteps: 2, active: true)
        try s.ingestTempBasals([active], receivedAt: now)
        let id = s.snapshot.events[0].id
        XCTAssertTrue(s.snapshot.events[0].isMutable)
        XCTAssertNil(s.snapshot.events[0].deliveredSteps)
        let end = now.addingTimeInterval(300)
        let finished = PumpTempBasalEvidence(rawClockKey: "tbr", startDate: now, plannedDuration: 1800,
            rateSteps: 40, deliveredSteps: 3, actualEndDate: end, finality: .cancelled)
        try s.ingestTempBasals([finished], receivedAt: end)
        XCTAssertEqual(s.snapshot.events[0].id, id)
        XCTAssertEqual(s.snapshot.events[0].endDate, end)
        XCTAssertEqual(s.snapshot.events[0].deliveredSteps, 3)
        XCTAssertFalse(s.snapshot.events[0].isMutable)
        try s.ingestTempBasals([.init(rawClockKey: "tbr", startDate: now, plannedDuration: 1800, rateSteps: 40)], receivedAt: end)
        XCTAssertEqual(s.snapshot.tempBasals[0].actualEndDate, end)
        XCTAssertFalse(s.snapshot.events[0].isMutable)
    }

    func testLateTempBasalEndAfterRestartPublishesOnlyOnce() throws {
        let start = now.addingTimeInterval(-3600)
        let plan = PumpTempBasalEvidence(rawClockKey: "late", startDate: start,
            plannedDuration: 1800, rateSteps: 40)
        let key = "tbr:\(plan.key)"
        let reservedID: String
        do {
            let first = try store()
            try first.ingestTempBasals([plan], receivedAt: now)
            reservedID = try XCTUnwrap(first.snapshot.historyEventIDs[key])
            XCTAssertTrue(first.snapshot.events.isEmpty)
            XCTAssertTrue(first.pendingEvents().isEmpty)
        }

        let end = start.addingTimeInterval(300)
        let finished = PumpTempBasalEvidence(rawClockKey: "late", startDate: start,
            plannedDuration: 1800, rateSteps: 40, deliveredSteps: 3, actualEndDate: end, finality: .cancelled)
        do {
            let restored = try store()
            try restored.ingestTempBasals([plan], receivedAt: now.addingTimeInterval(1))
            XCTAssertEqual(restored.snapshot.historyIssues.filter { $0.kind == .tempBasalEndUnknown }.count, 1)
            XCTAssertTrue(restored.pendingEvents().isEmpty)
            try restored.ingestTempBasals([finished], receivedAt: now.addingTimeInterval(2))
            XCTAssertFalse(restored.snapshot.historyIssues.contains { $0.kind == .tempBasalEndUnknown })
            XCTAssertEqual(restored.snapshot.events.map(\.id), [reservedID])
            XCTAssertEqual(restored.snapshot.events.first?.endDate, end)
            XCTAssertEqual(restored.pendingEvents().count, 1)
            try ackAll(restored)
        }

        let replayed = try store()
        try replayed.ingestTempBasals([plan], receivedAt: now.addingTimeInterval(3))
        try replayed.ingestTempBasals([finished], receivedAt: now.addingTimeInterval(4))
        XCTAssertEqual(replayed.snapshot.events.map(\.id), [reservedID])
        XCTAssertEqual(replayed.snapshot.events.first?.endDate, end)
        XCTAssertFalse(replayed.snapshot.historyIssues.contains { $0.kind == .tempBasalEndUnknown })
        XCTAssertTrue(replayed.pendingEvents().isEmpty)
    }

    func testTenUnknownEndsRetainOnePendingEventAcrossRestartBeforeAck() throws {
        let plans = (1...10).map { index in
            PumpTempBasalEvidence(rawClockKey: "unknown-\(index)",
                startDate: now.addingTimeInterval(-3600 * Double(index)), plannedDuration: 1800, rateSteps: 40)
        }
        let plan = plans[4]
        let end = plan.startDate.addingTimeInterval(300)
        let finished = PumpTempBasalEvidence(rawClockKey: plan.rawClockKey, startDate: plan.startDate,
            plannedDuration: plan.plannedDuration, rateSteps: plan.rateSteps,
            deliveredSteps: 3, actualEndDate: end, finality: .cancelled)
        let original: [String: String]
        do {
            let first = try store()
            try first.ingestTempBasals(plans, receivedAt: now)
            original = first.snapshot.historyEventIDs
            XCTAssertEqual(Set(original.values).count, 10)
            XCTAssertTrue(first.pendingEvents().isEmpty)
            try first.ingestTempBasals([finished], receivedAt: now.addingTimeInterval(1))
            XCTAssertEqual(first.pendingEvents().count, 1)
        }

        let recovered = try store()
        let id = try XCTUnwrap(original["tbr:\(plan.key)"])
        XCTAssertEqual(recovered.pendingEvents().count, 1)
        try recovered.ingestTempBasals(Array(plans.reversed()), receivedAt: now.addingTimeInterval(2))
        try recovered.ingestTempBasals([finished], receivedAt: now.addingTimeInterval(3))
        XCTAssertEqual(recovered.snapshot.historyEventIDs, original)
        XCTAssertEqual(recovered.snapshot.events.map(\.id), [id])
        XCTAssertEqual(recovered.snapshot.events.first?.endDate, end)
        let unknown = recovered.snapshot.historyIssues.filter { $0.kind == .tempBasalEndUnknown }
        XCTAssertEqual(Set(unknown.map(\.key)), Set(plans.map(\.key)).subtracting([plan.key]))
        XCTAssertEqual(unknown.count, 9)
        XCTAssertEqual(recovered.pendingEvents().count, 1)
        try ackAll(recovered)
        XCTAssertTrue(recovered.pendingEvents().isEmpty)
    }

    func testUncertainLocalTempBasalWithOnlyAPlanStaysUnconfirmedAfterQuietReadAndRestart() throws {
        let plan = PumpTempBasalEvidence(rawClockKey: "unknown-local", startDate: now,
            plannedDuration: 1800, rateSteps: 40)
        let id = "unresolved-local"
        let reserved: String
        do {
            let first = try store()
            _ = try first.prepare(kind: .tempBasal, parameters: .init(rateSteps: 40, durationSeconds: 1800),
                                  at: now, pumpTime: now, id: id)
            try first.markTransmissionStarted(id, at: now)
            try first.markUncertain(id, reason: "Synthetic response loss")
            try first.ingestTempBasals([plan], receivedAt: now.addingTimeInterval(60))
            reserved = try XCTUnwrap(first.snapshot.historyEventIDs["tbr:\(plan.key)"])
            XCTAssertEqual(first.operation(id)?.historyKey, plan.key)
            XCTAssertEqual(first.operation(id)?.phase, .uncertain)
            let quiet = now.addingTimeInterval(1900)
            try first.ingestTempBasals([], receivedAt: quiet)
            try first.reconcileTempBasalStatus(activeKey: nil, at: quiet, pumpDate: quiet)
            try first.finishPicture(at: quiet)
            XCTAssertNil(first.snapshot.lastReconciledAt)
        }

        let restored = try store()
        let next = now.addingTimeInterval(2200)
        try restored.ingestTempBasals([plan], receivedAt: next)
        try restored.finishPicture(at: next)
        XCTAssertEqual(restored.snapshot.operations.count, 1)
        XCTAssertEqual(restored.operation(id)?.historyKey, plan.key)
        XCTAssertEqual(restored.operation(id)?.phase, .uncertain)
        XCTAssertEqual(restored.snapshot.historyEventIDs["tbr:\(plan.key)"], reserved)
        XCTAssertNil(restored.snapshot.lastReconciledAt)
        XCTAssertTrue(restored.snapshot.events.isEmpty)
        XCTAssertTrue(restored.pendingEvents().isEmpty)
    }

    // Characterize the existing distinction between completing a read and
    // knowing the actual end of an individual historical record.
    func testFreshPlanWithoutEndDoesNotPublishAnEventEvenWhenReadReconciles() throws {
        let s = try store()
        let plan = PumpTempBasalEvidence(rawClockKey: "recent", startDate: now,
            plannedDuration: 1800, rateSteps: 40)
        let read = now.addingTimeInterval(300)
        try s.ingestTempBasals([plan], receivedAt: read)
        try s.ingestTempBasals([plan], receivedAt: read)
        try s.finishPicture(at: read)
        XCTAssertEqual(s.snapshot.historyIssues.filter { $0.kind == .tempBasalEndUnknown }.count, 1)
        XCTAssertTrue(s.activeHistoryIssues(at: read, insulinActionDuration: 14400).isEmpty)
        XCTAssertEqual(s.snapshot.lastReconciledAt, read)
        XCTAssertTrue(s.snapshot.events.isEmpty)
        XCTAssertTrue(s.pendingEvents().isEmpty)
    }

    func testUnknownTempBasalEndStaysDiagnosticWithoutBlockingDelivery() throws {
        let s = try store()
        let record = PumpTempBasalEvidence(rawClockKey: "tbr", startDate: now, plannedDuration: 1800, rateSteps: 40, deliveredSteps: 10)
        try s.ingestTempBasals([record], receivedAt: now)
        XCTAssertTrue(s.snapshot.events.isEmpty)
        XCTAssertTrue(s.snapshot.historyIssues.contains { $0.kind == .tempBasalEndUnknown })
        XCTAssertFalse(s.activeHistoryIssues(at: now).contains { $0.kind == .tempBasalEndUnknown })
        XCTAssertTrue(s.activeHistoryIssues(at: now.addingTimeInterval(24 * 3600)).isEmpty)
        XCTAssertFalse(s.snapshot.historyIssues.isEmpty)
    }

    func testClockChangeReplayUsesStableIDButChangedCollisionIsQuarantined() throws {
        let s = try store()
        try s.ingestBoluses([bolus(delivered: 10)], receivedAt: now, fullHistory: true)
        let id = s.snapshot.events[0].id
        try s.advanceClockEpoch(timeZoneIdentifier: "Europe/Moscow", at: now)
        try s.ingestBoluses([bolus(delivered: 10)], receivedAt: now, fullHistory: true)
        XCTAssertEqual(s.snapshot.events.count, 1)
        XCTAssertEqual(s.snapshot.events[0].id, id)
        try s.ingestBoluses([bolus(delivered: 20)], receivedAt: now, fullHistory: true)
        XCTAssertEqual(s.snapshot.events[0].deliveredSteps, 10)
        XCTAssertTrue(s.snapshot.historyIssues.contains { $0.kind == .ambiguousIdentity })
    }

    func testBasalObservationsNeverInventContinuousCoverage() throws {
        let s = try store()
        try s.observeBasalState(suspended: false, rateSteps: 40, at: now)
        try s.observeBasalState(suspended: false, rateSteps: 40, at: now.addingTimeInterval(300))
        XCTAssertTrue(s.snapshot.basalCoverage.isEmpty)
        XCTAssertTrue(s.snapshot.events.isEmpty)
        try s.observeBasalState(suspended: true, rateSteps: nil, at: now.addingTimeInterval(600))
        XCTAssertTrue(s.snapshot.events.isEmpty)
        XCTAssertTrue(s.snapshot.historyIssues.contains { $0.kind == .basalTransitionUnknown })
        let transition = now.addingTimeInterval(600)
        XCTAssertFalse(s.activeHistoryIssues(at: transition.addingTimeInterval(15 * 60)).contains {
            $0.kind == .basalTransitionUnknown
        })
        XCTAssertFalse(s.activeHistoryIssues(at: transition.addingTimeInterval(8 * 3600 - 1)).contains {
            $0.kind == .basalTransitionUnknown
        })
        XCTAssertFalse(s.activeHistoryIssues(at: transition.addingTimeInterval(8 * 3600)).contains {
            $0.kind == .basalTransitionUnknown
        })
    }

    func testReadbackRecoversNonBolusCommandAfterRestart() throws {
        let s = try store()
        try s.prepare(kind: .suspend, at: now, id: "stop")
        try s.markTransmissionStarted("stop", at: now)
        let recovered = try store()
        try recovered.observeBasalState(suspended: true, rateSteps: nil, at: now.addingTimeInterval(10), confirming: "stop")
        XCTAssertEqual(recovered.operation("stop")?.phase, .confirmed)
        XCTAssertTrue(recovered.snapshot.events.isEmpty)
        let resume = try recovered.prepare(kind: .resume, at: now.addingTimeInterval(20), id: "resume")
        try recovered.markTransmissionStarted(resume.id, at: now.addingTimeInterval(20))
        try recovered.observeBasalState(suspended: false, rateSteps: 40, at: now.addingTimeInterval(22),
            transitionDate: now.addingTimeInterval(21), confirming: resume.id)
        XCTAssertEqual(recovered.snapshot.events[0].kind, .resume)
        XCTAssertEqual(recovered.snapshot.events[0].startDate, now.addingTimeInterval(21))
    }

    func testFailureBeforeRenameKeepsDiskAndMemoryUnchanged() throws {
        var armed = false
        let s = try PumpStore(file: file, deviceID: "instance-one", faultInjector: { stage in
            if armed && stage == .afterFileSync { throw CocoaError(.fileWriteUnknown) }
        })
        let initial = s.snapshot
        armed = true
        XCTAssertThrowsError(try s.prepare(kind: .suspend, at: now))
        XCTAssertEqual(s.snapshot, initial)
        XCTAssertFalse(s.isPoisoned)
        let restored = try store()
        XCTAssertEqual(restored.snapshot, initial)
    }

    func testFailureAfterRenamePoisonsInstanceAndReloadsDurableIntent() throws {
        var armed = false
        let s = try PumpStore(file: file, deviceID: "instance-one", faultInjector: { stage in
            if armed && stage == .afterRename { throw CocoaError(.fileWriteUnknown) }
        })
        let op = try s.prepare(kind: .bolus, parameters: .init(requestedSteps: 40), at: now)
        armed = true
        XCTAssertThrowsError(try s.markTransmissionStarted(op.id, at: now))
        XCTAssertTrue(s.isPoisoned)
        XCTAssertEqual(s.operation(op.id)?.phase, .prepared)
        XCTAssertThrowsError(try s.markNotSent(op.id)) { XCTAssertEqual($0 as? PumpStoreError, .poisoned) }
        let restored = try store()
        XCTAssertEqual(restored.operation(op.id)?.phase, .uncertain)
        XCTAssertNotNil(restored.operation(op.id)?.sentAt)
    }

    func testFailureAfterDirectorySyncPoisonsInstanceAndReloadsDurableIntent() throws {
        var armed = false
        let s = try PumpStore(file: file, deviceID: "instance-one", faultInjector: { stage in
            if armed && stage == .afterDirectorySync { throw CocoaError(.fileWriteUnknown) }
        })
        let op = try s.prepare(kind: .bolus, parameters: .init(requestedSteps: 40), at: now)
        armed = true
        XCTAssertThrowsError(try s.markTransmissionStarted(op.id, at: now))
        XCTAssertTrue(s.isPoisoned)
        XCTAssertEqual(s.operation(op.id)?.phase, .prepared)
        let restored = try store()
        XCTAssertEqual(restored.operation(op.id)?.phase, .uncertain)
        XCTAssertNotNil(restored.operation(op.id)?.sentAt)
    }

    func testRegisteredMissingStoreAndWrongDeviceAreErrors() throws {
        XCTAssertThrowsError(try PumpStore(file: file, deviceID: "instance-one", requireExisting: true)) {
            XCTAssertEqual($0 as? PumpStoreError, .missingStore)
        }
        _ = try store()
        XCTAssertThrowsError(try PumpStore(file: file, deviceID: "another-instance")) {
            XCTAssertEqual($0 as? PumpStoreError, .wrongDevice)
        }
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
    }

    func testLimitsAndProfileChangesInvalidateDecisionRevisionOnlyWhenChanged() throws {
        let s = try store()
        let initial = s.snapshot.decisionRevision
        try s.setLocalLimits(maximumBolusSteps: 400, maximumBasalSteps: 160)
        XCTAssertEqual(s.snapshot.decisionRevision, initial + 1)
        try s.setLocalLimits(maximumBolusSteps: 400, maximumBasalSteps: 160)
        XCTAssertEqual(s.snapshot.decisionRevision, initial + 1)
        try s.setExpectedProfile(Array(repeating: 40, count: 48))
        let afterProfileChange = s.snapshot.decisionRevision
        XCTAssertGreaterThan(afterProfileChange, initial + 1)
        try s.setExpectedProfile(Array(repeating: 40, count: 48))
        XCTAssertEqual(s.snapshot.decisionRevision, afterProfileChange)
    }

    func testTempBasalPreflightRecordCannotConfirmNewIdenticalCommand() throws {
        let s = try store()
        let old = PumpTempBasalEvidence(rawClockKey: "old", startDate: now.addingTimeInterval(-60), plannedDuration: 1800,
            rateSteps: 40, deliveredSteps: 1, actualEndDate: now.addingTimeInterval(-30), finality: .cancelled)
        try s.ingestTempBasals([old], receivedAt: now)
        let op = try s.prepare(kind: .tempBasal, parameters: .init(rateSteps: 40, durationSeconds: 1800), at: now, pumpTime: now)
        try s.markTransmissionStarted(op.id, at: now)
        try s.ingestTempBasals([old], receivedAt: now)
        XCTAssertNil(s.operation(op.id)?.historyKey)
        XCTAssertEqual(s.operation(op.id)?.phase, .transmissionStarted)
        XCTAssertEqual(s.operation(op.id)?.baselineTempBasalKeys, [old.key])
        let fresh = PumpTempBasalEvidence(rawClockKey: "new", startDate: now, plannedDuration: 1800, rateSteps: 40, active: true)
        try s.ingestTempBasals([old, fresh], receivedAt: now)
        XCTAssertEqual(s.operation(op.id)?.historyKey, fresh.key)
        XCTAssertEqual(s.operation(op.id)?.phase, .confirmed)
    }

    func testTempBasalBatchAmbiguityDoesNotChooseFirstCandidate() throws {
        let s = try store()
        let op = try s.prepare(kind: .tempBasal, parameters: .init(rateSteps: 40, durationSeconds: 1800), at: now, pumpTime: now)
        try s.markTransmissionStarted(op.id, at: now)
        let a = PumpTempBasalEvidence(rawClockKey: "a", startDate: now, plannedDuration: 1800, rateSteps: 40, active: true)
        let b = PumpTempBasalEvidence(rawClockKey: "b", startDate: now, plannedDuration: 1800, rateSteps: 40, active: true)
        try s.ingestTempBasals([b, a], receivedAt: now)
        XCTAssertNil(s.operation(op.id)?.historyKey)
        XCTAssertEqual(s.operation(op.id)?.phase, .uncertain)
        XCTAssertEqual(s.snapshot.events.count, 2)
        XCTAssertTrue(s.snapshot.events.allSatisfy { !$0.id.contains(":op:") })
        XCTAssertTrue(s.activeHistoryIssues(at: now).contains { $0.kind == .ambiguousOperation })
    }

    func testTempBasalHistoryBindingCannotMoveToAnotherRecord() throws {
        let s = try store()
        let op = try s.prepare(kind: .tempBasal, parameters: .init(rateSteps: 40, durationSeconds: 1800), at: now, pumpTime: now)
        try s.markTransmissionStarted(op.id, at: now)
        let a = PumpTempBasalEvidence(rawClockKey: "a", startDate: now, plannedDuration: 1800, rateSteps: 40)
        try s.ingestTempBasals([a], receivedAt: now)
        XCTAssertEqual(s.operation(op.id)?.historyKey, a.key)
        let b = PumpTempBasalEvidence(rawClockKey: "b", startDate: now, plannedDuration: 1800, rateSteps: 40, active: true)
        try s.ingestTempBasals([b], receivedAt: now)
        XCTAssertEqual(s.operation(op.id)?.historyKey, a.key)
        XCTAssertEqual(s.operation(op.id)?.phase, .transmissionStarted)
        XCTAssertTrue(s.snapshot.events.allSatisfy { !$0.id.contains(":op:") })
    }

    func testProfileMismatchPersistsUntilMatchingReadback() throws {
        let s = try store()
        let expected = Array(repeating: 40, count: 48)
        let actual = Array(repeating: 44, count: 48)
        try s.setExpectedProfile(expected)
        XCTAssertTrue(s.activeHistoryIssues(at: now).contains { $0.kind == .profileUnknown })
        try s.recordProfileReadback(steps: actual, at: now)
        XCTAssertTrue(s.activeHistoryIssues(at: now.addingTimeInterval(30 * 86400)).contains { $0.kind == .profileMismatch })
        let before = s.snapshot.decisionRevision
        try s.setExpectedProfile(expected)
        XCTAssertTrue(s.activeHistoryIssues(at: now).contains { $0.kind == .profileMismatch })
        XCTAssertEqual(s.snapshot.decisionRevision, before)
        try s.recordProfileReadback(steps: expected, at: now.addingTimeInterval(10))
        XCTAssertFalse(s.activeHistoryIssues(at: now).contains { [.profileMismatch, .profileUnknown].contains($0.kind) })
        XCTAssertGreaterThan(s.snapshot.decisionRevision, before)
    }

    func testExpectedProfileCanBeSetAfterReadbackWithoutInventingAnotherRead() throws {
        let s = try store()
        let profile = Array(repeating: 40, count: 48)
        try s.recordProfileReadback(steps: profile, at: now)
        XCTAssertTrue(s.activeHistoryIssues(at: now).contains { $0.kind == .profileUnknown })
        try s.setExpectedProfile(profile)
        XCTAssertTrue(s.activeHistoryIssues(at: now).isEmpty)
        XCTAssertEqual(s.snapshot.lastProfileReadAt, now)
    }

    func testReloadRejectsMalformedPersistedProfileArrays() throws {
        let s = try store()
        try s.setExpectedProfile(Array(repeating: 40, count: 48))
        try s.recordProfileReadback(steps: Array(repeating: 40, count: 48), at: now)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        object["expectedProfileSteps"] = Array(repeating: 40, count: 47)
        object["lastProfileReadback"] = Array(repeating: 40, count: 47)
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        XCTAssertThrowsError(try store()) { XCTAssertEqual($0 as? PumpStoreError, .corruptStore) }
    }

    func testUnfinishedExtendedBolusDoesNotExpireWithoutDurationOrTerminalEvidence() throws {
        let s = try store()
        let oldStart = now.addingTimeInterval(-30 * 86400)
        let unfinished = bolus(delivered: 0, requested: 0, date: oldStart, extendedRequested: 80, extendedDelivered: 20)
        try s.ingestBoluses([unfinished], receivedAt: now, fullHistory: true)
        let muchLater = now.addingTimeInterval(30 * 86400)
        XCTAssertTrue(s.activeHistoryIssues(at: muchLater).contains { $0.kind == .extendedTimingUnknown })
        let stopped = bolus(delivered: 0, requested: 0, date: oldStart, finality: .cancelled, extendedRequested: 80, extendedDelivered: 20)
        try s.ingestBoluses([stopped], receivedAt: muchLater, fullHistory: true)
        XCTAssertTrue(s.activeHistoryIssues(at: muchLater.addingTimeInterval(7 * 3600)).contains { $0.kind == .extendedTimingUnknown })
        XCTAssertFalse(s.activeHistoryIssues(at: muchLater.addingTimeInterval(9 * 3600)).contains { $0.kind == .extendedTimingUnknown })
    }
}
