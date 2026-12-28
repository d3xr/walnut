// SPDX-License-Identifier: MIT
import XCTest
import WalnutState

final class PumpStoreControlRecoveryTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent("runtime.json") }
    private let commandAt = Date(timeIntervalSince1970: 1_795_253_266)
    private let sentAt = Date(timeIntervalSince1970: 1_795_253_276)
    private let readAt = Date(timeIntervalSince1970: 1_796_300_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("walnut-control-recovery-" + UUID().uuidString)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func store() throws -> PumpStore {
        try PumpStore(file: file, deviceID: "instance-one", timeZoneIdentifier: "UTC")
    }

    @discardableResult
    private func uncertainTBR(_ store: PumpStore) throws -> PumpOperation {
        let operation = try store.prepare(kind: .tempBasal,
            parameters: .init(rateSteps: 0, durationSeconds: 1800),
            at: commandAt, pumpTime: commandAt, automatic: true, id: "tbr-0921")
        try store.markTransmissionStarted(operation.id, at: sentAt)
        try store.markUncertain(operation.id, reason: "test restart")
        return operation
    }

    private func freshFacts(_ store: PumpStore, at date: Date, profileAt: Date? = nil) throws {
        let profile = Array(repeating: 44, count: 48)
        try store.setExpectedProfile(profile)
        try store.recordProfileReadback(steps: profile, at: profileAt ?? date)
        try store.ingestBoluses([], receivedAt: date, fullHistory: true)
        try store.observeBasalState(suspended: false, rateSteps: 44, at: date)
    }

    func testMatchingRunningStatusKeepsSingleSlotOpenAndOffBoundsOnlyOrder() throws {
        let journal = try store()
        let offset: TimeInterval = 7 * 3600 + 18 * 60
        let start = readAt.addingTimeInterval(-offset - 10 * 60)
        let active = PumpTempBasalEvidence(rawClockKey: "live", startDate: start,
            plannedDuration: 1800, rateSteps: 40, deliveredSteps: 3, active: true)
        try journal.ingestTempBasals([active], receivedAt: readAt.addingTimeInterval(-600))
        let eventID = try XCTUnwrap(journal.snapshot.events.first?.id)
        let pumpDate = readAt.addingTimeInterval(-offset)
        try journal.reconcileTempBasalStatus(activeKey: active.key, at: readAt, pumpDate: pumpDate)
        XCTAssertEqual(journal.snapshot.tempBasals, [active])
        try journal.reconcileTempBasalStatus(activeKey: nil, at: readAt, pumpDate: pumpDate)
        let ended = try XCTUnwrap(journal.snapshot.tempBasals.first)
        XCTAssertFalse(ended.active)
        XCTAssertEqual(ended.estimatedEndDate, pumpDate)
        XCTAssertNil(ended.actualEndDate)
        XCTAssertEqual(ended.deliveredSteps, 3)
        let event = try XCTUnwrap(journal.snapshot.events.first)
        XCTAssertEqual(event.id, eventID)
        XCTAssertEqual(event.endDate, pumpDate)
        XCTAssertNil(event.deliveredSteps)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        let reopened = try store()
        try reopened.reconcileTempBasalStatus(activeKey: nil, at: readAt.addingTimeInterval(60),
                                             pumpDate: pumpDate.addingTimeInterval(60))
        XCTAssertEqual(reopened.snapshot.events, [event])
        XCTAssertTrue(reopened.pendingEvents().isEmpty)

        let late = PumpTempBasalEvidence(rawClockKey: active.rawClockKey, startDate: start,
            plannedDuration: active.plannedDuration, rateSteps: 40, deliveredSteps: 5,
            actualEndDate: pumpDate.addingTimeInterval(-60), finality: .cancelled)
        try reopened.ingestTempBasals([late], receivedAt: readAt.addingTimeInterval(120))
        XCTAssertEqual(reopened.snapshot.events.map(\.id), [eventID])
        XCTAssertEqual(reopened.snapshot.events.first?.endDate, late.actualEndDate)
        XCTAssertEqual(reopened.snapshot.events.first?.deliveredSteps, 5)
        XCTAssertEqual(reopened.snapshot.events.first?.isMutable, false)
    }

    func testDuplicateSuccessorAndPlannedSeriesCannotEndLiveProgram() throws {
        let journal = try store()
        let live = PumpTempBasalEvidence(rawClockKey: "live", startDate: commandAt, plannedDuration: 1800,
            rateSteps: 20, deliveredSteps: 3, active: true)
        let nextStart = commandAt.addingTimeInterval(180)
        let planned = PumpTempBasalEvidence(rawClockKey: "archive", startDate: nextStart, plannedDuration: 1800,
            rateSteps: 0, deliveredSteps: 0)
        let next = PumpTempBasalEvidence(rawClockKey: "ambiguous", startDate: nextStart, plannedDuration: 1800,
            rateSteps: 0, deliveredSteps: 0, active: true)
        try journal.ingestTempBasals([live], receivedAt: commandAt)
        try journal.ingestTempBasals([planned], receivedAt: nextStart)
        XCTAssertEqual(journal.snapshot.tempBasals.first { $0.key == live.key }, live)
        try journal.ingestTempBasals([next, next], receivedAt: nextStart)
        XCTAssertEqual(journal.snapshot.tempBasals.first { $0.key == live.key }, live)
        XCTAssertEqual(journal.snapshot.ambiguousTempBasals.count, 2)
        XCTAssertNil(journal.snapshot.events.first?.deliveredSteps)
    }

    func testFullInactiveReadAfterElevenDaysAndRestartCannotResolveUnknownWrite() throws {
        let journal = try store()
        let operation = try uncertainTBR(journal)
        let future = readAt.addingTimeInterval(12 * 86400)
        try freshFacts(journal, at: future)
        try journal.reconcileTempBasalStatus(activeKey: nil, at: future, pumpDate: future)
        let restored = try store()
        XCTAssertEqual(restored.operation(operation.id)?.phase, .uncertain)
        XCTAssertEqual(restored.operation(operation.id)?.sentAt, sentAt)
        XCTAssertNil(restored.operation(operation.id)?.historyKey)
        XCTAssertNil(restored.operation(operation.id)?.confirmedSteps)
        XCTAssertTrue(restored.snapshot.hasUncertainDelivery)
        XCTAssertTrue(restored.snapshot.events.isEmpty)
        XCTAssertThrowsError(try restored.prepare(kind: .bolus, parameters: .init(requestedSteps: 2))) {
            XCTAssertEqual($0 as? PumpStoreError, .pendingOperation)
        }
    }

    func testInactiveStatusCannotResolveUnknownBolusOrResume() throws {
        for kind in [PumpOperationKind.bolus, .resume] {
            let journal = try PumpStore(file: directory.appendingPathComponent(kind.rawValue), deviceID: "replay")
            let op = try journal.prepare(kind: kind, parameters: .init(requestedSteps: kind == .bolus ? 8 : 0), at: commandAt)
            try journal.markTransmissionStarted(op.id, at: sentAt)
            try journal.markUncertain(op.id, reason: "connection lost")
            try freshFacts(journal, at: readAt)
            try journal.reconcileTempBasalStatus(activeKey: nil, at: readAt, pumpDate: readAt)
            XCTAssertTrue(journal.snapshot.hasUncertainDelivery)
            XCTAssertEqual(journal.operation(op.id)?.phase, .uncertain)
            XCTAssertNil(journal.operation(op.id)?.confirmedSteps)
        }
    }

    func testLegacyLateRecordDoesNotConfirmOperationWithoutClockEvidence() throws {
        let original = try store()
        let operation = try uncertainTBR(original)
        var legacy = original.snapshot
        legacy.operations[0].clockEpoch = nil
        try JSONEncoder().encode(legacy).write(to: file)
        let store = try store()
        let late = PumpTempBasalEvidence(rawClockKey: "legacy-late", startDate: commandAt,
            plannedDuration: 1800, rateSteps: 0, deliveredSteps: 0,
            actualEndDate: commandAt.addingTimeInterval(1800), finality: .completed)

        try store.ingestTempBasals([late], receivedAt: readAt)

        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)
        XCTAssertNil(store.operation(operation.id)?.historyKey)
        let operationEventID = "apex:instance-one:op:\(operation.id)"
        XCTAssertFalse(store.snapshot.events.contains { $0.id == operationEventID })
        XCTAssertEqual(store.snapshot.events.count, 1)
        XCTAssertTrue(store.snapshot.events[0].id.contains(":tbr:"))
    }

    func testUncertainCancelTempBasalHoldsLastReconciledAtAndKeepsRecoveryCommandsAvailable() throws {
        let journal = try store()
        try freshFacts(journal, at: commandAt)
        let active = PumpTempBasalEvidence(rawClockKey: "tbr-active", startDate: commandAt,
            plannedDuration: 1800, rateSteps: 40, deliveredSteps: 2, active: true)
        try journal.ingestTempBasals([active], receivedAt: commandAt)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))

        let cancel = try journal.prepare(kind: .cancelTempBasal,
            parameters: .init(targetTempBasalKey: active.key), at: sentAt, pumpTime: sentAt)
        try journal.markTransmissionStarted(cancel.id, at: sentAt)
        try journal.markUncertain(cancel.id, reason: "connection lost")

        let reopened = try store()
        try reopened.finishPicture(at: sentAt.addingTimeInterval(60))
        XCTAssertEqual(reopened.operation(cancel.id)?.phase, .uncertain)
        XCTAssertTrue(reopened.snapshot.hasUncertainDelivery)
        XCTAssertNil(reopened.snapshot.lastReconciledAt)
        XCTAssertThrowsError(try reopened.prepare(kind: .bolus, parameters: .init(requestedSteps: 4))) {
            XCTAssertEqual($0 as? PumpStoreError, .pendingOperation)
        }
        XCTAssertThrowsError(try reopened.prepare(kind: .tempBasal, parameters: .init(rateSteps: 20, durationSeconds: 1800))) {
            XCTAssertEqual($0 as? PumpStoreError, .pendingOperation)
        }
        // Manual recovery commands remain permitted while cancelTempBasal is uncertain.
        let suspend = try reopened.prepare(kind: .suspend, at: sentAt.addingTimeInterval(70))
        try reopened.markNotSent(suspend.id)
        let retryCancel = try reopened.prepare(kind: .cancelTempBasal, at: sentAt.addingTimeInterval(80))
        try reopened.markNotSent(retryCancel.id)
        let cancelBolus = try reopened.prepare(kind: .cancelBolus, at: sentAt.addingTimeInterval(90))
        try reopened.markNotSent(cancelBolus.id)
    }

    func testUnacknowledgedCancelTempBasalSettlesOnlyOnProvenTargetTerminal() throws {
        // Case 1: OFF without 0x0B or 0x0B of an unrelated older TBR must NOT settle.
        // Then 0x0B .cancelled for targetKey confirms with resolutionNote and bumps decisionRevision.
        let journal = try store()
        try freshFacts(journal, at: commandAt)
        let older = PumpTempBasalEvidence(rawClockKey: "tbr-older", startDate: commandAt.addingTimeInterval(-3600),
            plannedDuration: 1800, rateSteps: 20, deliveredSteps: 10,
            actualEndDate: commandAt.addingTimeInterval(-1800), finality: .completed)
        let active = PumpTempBasalEvidence(rawClockKey: "tbr-target", startDate: commandAt,
            plannedDuration: 1800, rateSteps: 40, deliveredSteps: 2, active: true)
        try journal.ingestTempBasals([older, active], receivedAt: commandAt)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))

        let cancel = try journal.prepare(kind: .cancelTempBasal,
            parameters: .init(targetTempBasalKey: active.key), at: sentAt, pumpTime: sentAt)
        try journal.markTransmissionStarted(cancel.id, at: sentAt)
        try journal.markUncertain(cancel.id, reason: "reply lost")
        let revBefore = journal.snapshot.decisionRevision

        let t1 = sentAt.addingTimeInterval(60)
        try journal.ingestTempBasals([older], receivedAt: t1)
        try journal.resolveUncertainCancelTempBasal(cancel.id, inactiveConfirmed: true, quietBolusStatus: true, at: t1)
        try journal.finishPicture(at: t1)
        XCTAssertEqual(journal.operation(cancel.id)?.phase, .uncertain)
        XCTAssertNil(journal.snapshot.lastReconciledAt)

        // Now proven 0x0B (.cancelled) arrives for targetKey.
        let t2 = sentAt.addingTimeInterval(120)
        let cancelledTarget = PumpTempBasalEvidence(rawClockKey: active.rawClockKey, startDate: active.startDate,
            plannedDuration: active.plannedDuration, rateSteps: active.rateSteps, deliveredSteps: 4,
            actualEndDate: sentAt.addingTimeInterval(30), finality: .cancelled)
        try journal.ingestTempBasals([cancelledTarget], receivedAt: t2)
        try journal.resolveUncertainCancelTempBasal(cancel.id, inactiveConfirmed: true, quietBolusStatus: true, at: t2)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        try journal.finishPicture(at: t2)

        let settled = try XCTUnwrap(journal.operation(cancel.id))
        XCTAssertEqual(settled.phase, .confirmed)
        XCTAssertNotNil(settled.resolutionNote)
        XCTAssertGreaterThan(journal.snapshot.decisionRevision, revBefore)
        XCTAssertFalse(journal.snapshot.hasUncertainDelivery)
        XCTAssertEqual(journal.snapshot.lastReconciledAt, t2)
    }

    func testUnacknowledgedCancelTempBasalClosesAsNotExecutedWhenTargetCompletedByPlan() throws {
        let journal = try store()
        try freshFacts(journal, at: commandAt)
        let active = PumpTempBasalEvidence(rawClockKey: "tbr-completed", startDate: commandAt,
            plannedDuration: 1800, rateSteps: 40, deliveredSteps: 2, active: true)
        try journal.ingestTempBasals([active], receivedAt: commandAt)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))

        let cancel = try journal.prepare(kind: .cancelTempBasal,
            parameters: .init(targetTempBasalKey: active.key), at: sentAt, pumpTime: sentAt)
        try journal.markTransmissionStarted(cancel.id, at: sentAt)
        try journal.markUncertain(cancel.id, reason: "reply lost")
        let revBefore = journal.snapshot.decisionRevision

        let t1 = commandAt.addingTimeInterval(1900)
        let completedTarget = PumpTempBasalEvidence(rawClockKey: active.rawClockKey, startDate: active.startDate,
            plannedDuration: active.plannedDuration, rateSteps: active.rateSteps, deliveredSteps: 20,
            actualEndDate: commandAt.addingTimeInterval(1800), finality: .completed)
        try journal.ingestTempBasals([completedTarget], receivedAt: t1)
        try journal.resolveUncertainCancelTempBasal(cancel.id, inactiveConfirmed: true, quietBolusStatus: true, at: t1)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        try journal.finishPicture(at: t1)

        let settled = try XCTUnwrap(journal.operation(cancel.id))
        XCTAssertEqual(settled.phase, .notExecuted)
        XCTAssertEqual(settled.sentAt, sentAt)
        XCTAssertNotNil(settled.resolutionNote)
        XCTAssertGreaterThan(journal.snapshot.decisionRevision, revBefore)
        XCTAssertFalse(journal.snapshot.hasUncertainDelivery)
        XCTAssertEqual(journal.snapshot.lastReconciledAt, t1)
    }

    func testUnacknowledgedCancelTempBasalDoesNotSettleAfterClockChangeAndHandlesUntargetedQuietOff() throws {
        // Clock change blocks auto-resolution.
        let clockJournal = try PumpStore(file: directory.appendingPathComponent("clock-cancel.json"),
                                         deviceID: "instance-one", timeZoneIdentifier: "UTC")
        try freshFacts(clockJournal, at: commandAt)
        let active = PumpTempBasalEvidence(rawClockKey: "tbr-clock", startDate: commandAt,
            plannedDuration: 1800, rateSteps: 40, deliveredSteps: 2, active: true)
        try clockJournal.ingestTempBasals([active], receivedAt: commandAt)
        let cancel = try clockJournal.prepare(kind: .cancelTempBasal,
            parameters: .init(targetTempBasalKey: active.key), at: sentAt, pumpTime: sentAt)
        try clockJournal.markTransmissionStarted(cancel.id, at: sentAt)
        try clockJournal.markUncertain(cancel.id, reason: "reply lost")
        try clockJournal.advanceClockEpoch(timeZoneIdentifier: "UTC", at: sentAt.addingTimeInterval(30))
        let cancelled = PumpTempBasalEvidence(rawClockKey: active.rawClockKey, startDate: active.startDate,
            plannedDuration: active.plannedDuration, rateSteps: active.rateSteps, deliveredSteps: 2,
            actualEndDate: sentAt.addingTimeInterval(20), finality: .cancelled)
        try clockJournal.ingestTempBasals([cancelled], receivedAt: sentAt.addingTimeInterval(60))
        try clockJournal.resolveUncertainCancelTempBasal(cancel.id, inactiveConfirmed: true, quietBolusStatus: true,
                                                         at: sentAt.addingTimeInterval(60))
        XCTAssertEqual(clockJournal.operation(cancel.id)?.phase, .uncertain)

        // Untargeted unacknowledged cancel with no active TBR closes as .notExecuted on quiet OFF.
        let emptyJournal = try PumpStore(file: directory.appendingPathComponent("empty-cancel.json"),
                                         deviceID: "instance-one", timeZoneIdentifier: "UTC")
        try freshFacts(emptyJournal, at: commandAt)
        let untargeted = try emptyJournal.prepare(kind: .cancelTempBasal, at: sentAt, pumpTime: sentAt)
        try emptyJournal.markTransmissionStarted(untargeted.id, at: sentAt)
        try emptyJournal.markUncertain(untargeted.id, reason: "reply lost")
        let revBefore = emptyJournal.snapshot.decisionRevision
        let readLater = sentAt.addingTimeInterval(60)
        try emptyJournal.resolveUncertainCancelTempBasal(untargeted.id, inactiveConfirmed: true, quietBolusStatus: false, at: readLater)
        XCTAssertEqual(emptyJournal.operation(untargeted.id)?.phase, .uncertain)
        try emptyJournal.resolveUncertainCancelTempBasal(untargeted.id, inactiveConfirmed: true, quietBolusStatus: true, at: readLater)
        try emptyJournal.finishPicture(at: readLater)
        XCTAssertEqual(emptyJournal.operation(untargeted.id)?.phase, .notExecuted)
        XCTAssertNotNil(emptyJournal.operation(untargeted.id)?.resolutionNote)
        XCTAssertGreaterThan(emptyJournal.snapshot.decisionRevision, revBefore)
        XCTAssertEqual(emptyJournal.snapshot.lastReconciledAt, readLater)
    }

    func testUntargetedCancelRejectsPriorMinuteForeignCancelAndInactive0x27Without0x0BDoesNotDeadlock() throws {
        // 1. Foreign TBR cancelled in an earlier pump minute (< floor(sentAt / 60)) must NOT confirm untargeted cancelTempBasal.
        let foreignJournal = try PumpStore(file: directory.appendingPathComponent("foreign-cancel.json"),
                                           deviceID: "instance-one", timeZoneIdentifier: "UTC")
        let alignedSent = Date(timeIntervalSince1970: floor(sentAt.timeIntervalSince1970 / 60) * 60)
        try freshFacts(foreignJournal, at: alignedSent.addingTimeInterval(-120))
        let priorCancelled = PumpTempBasalEvidence(
            rawClockKey: "foreign-prior",
            startDate: alignedSent.addingTimeInterval(-600),
            plannedDuration: 1800,
            rateSteps: 40,
            deliveredSteps: 6,
            actualEndDate: alignedSent.addingTimeInterval(-60),
            finality: .cancelled
        )
        try foreignJournal.ingestTempBasals([priorCancelled], receivedAt: alignedSent.addingTimeInterval(-30))
        let cancel = try foreignJournal.prepare(kind: .cancelTempBasal, at: alignedSent, pumpTime: alignedSent)
        try foreignJournal.markTransmissionStarted(cancel.id, at: alignedSent)
        try foreignJournal.markUncertain(cancel.id, reason: "reply lost")
        let checkAt = alignedSent.addingTimeInterval(30)
        try foreignJournal.resolveUncertainCancelTempBasal(cancel.id, inactiveConfirmed: true, quietBolusStatus: true, at: checkAt)
        XCTAssertEqual(foreignJournal.operation(cancel.id)?.phase, .notExecuted,
                       "A foreign TBR cancelled in an earlier minute produces .notExecuted, not .confirmed")

        // 2. Local .tempBasal in .uncertain seeing an inactive 0x27 row without 0x0B must not prematurely bind historyKey,
        // and resolves out of .uncertain once a later confirmed TBR proves 0x0B moved past it.
        let displacedJournal = try PumpStore(file: directory.appendingPathComponent("displaced-tbr.json"),
                                             deviceID: "instance-one", timeZoneIdentifier: "UTC")
        try freshFacts(displacedJournal, at: commandAt)
        let tbrOp = try displacedJournal.prepare(
            kind: .tempBasal,
            parameters: .init(rateSteps: 40, durationSeconds: 1800),
            at: sentAt,
            pumpTime: sentAt,
            automatic: true
        )
        try displacedJournal.markTransmissionStarted(tbrOp.id, at: sentAt)
        try displacedJournal.markUncertain(tbrOp.id, reason: "reply lost")

        // Partial 0x27-only observation (inactive, no 0x0B, no successor yet): binds identity and holds .uncertain while 0x0B may still report it.
        let archiveOnly = PumpTempBasalEvidence(rawClockKey: "tbr-displaced", startDate: sentAt,
                                                plannedDuration: 1800, rateSteps: 40, deliveredSteps: 0)
        try displacedJournal.ingestTempBasals([archiveOnly], receivedAt: sentAt.addingTimeInterval(600))
        XCTAssertEqual(displacedJournal.operation(tbrOp.id)?.phase, .uncertain)
        XCTAssertEqual(displacedJournal.operation(tbrOp.id)?.historyKey, archiveOnly.key)

        // Now a newer active TBR proves 0x0B will never report archiveOnly -> operation exits .uncertain without deadlock.
        let successor = PumpTempBasalEvidence(rawClockKey: "tbr-successor", startDate: sentAt.addingTimeInterval(900),
                                              plannedDuration: 1800, rateSteps: 60, active: true)
        let readAt = sentAt.addingTimeInterval(960)
        try displacedJournal.ingestTempBasals([archiveOnly, successor], receivedAt: readAt)
        try displacedJournal.acknowledgeEvents(displacedJournal.pendingEvents().map(\.receipt))
        try displacedJournal.finishPicture(at: readAt)
        XCTAssertEqual(displacedJournal.operation(tbrOp.id)?.phase, .confirmed)
        XCTAssertEqual(displacedJournal.operation(tbrOp.id)?.historyKey, archiveOnly.key)
        XCTAssertFalse(displacedJournal.snapshot.hasUncertainDelivery)
        XCTAssertEqual(displacedJournal.snapshot.lastReconciledAt, readAt)
    }

    func testOneNonZeroPlusZeroDuplicateTempBasalSelfHeals() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try PumpStore(file: dir.appendingPathComponent("journal.json"), deviceID: "apex-tbr-heal",
                                  timeZoneIdentifier: "UTC")
        let t0 = Date(timeIntervalSince1970: 1_798_057_531)
        let rowOneStep = PumpTempBasalEvidence(rawClockKey: "1a0c1717191f", startDate: t0,
                                               plannedDuration: 2700, rateSteps: 15, deliveredSteps: 1)
        let rowZeroStep = PumpTempBasalEvidence(rawClockKey: "1a0c1717191f", startDate: t0,
                                                plannedDuration: 2700, rateSteps: 15, deliveredSteps: 0)
        try store.ingestTempBasals([rowOneStep, rowZeroStep], receivedAt: t0.addingTimeInterval(40))
        XCTAssertEqual(store.snapshot.ambiguousTempBasals.count, 2)
        XCTAssertTrue(store.snapshot.hasHealablyDuplicatedAmbiguousTempBasal)

        // Two distinct non-zero deliveries remain non-healable.
        let storeTwoNonZero = try PumpStore(file: dir.appendingPathComponent("journal2.json"), deviceID: "apex-tbr-nonheal",
                                            timeZoneIdentifier: "UTC")
        let rowTwoStep = PumpTempBasalEvidence(rawClockKey: "1a0c1717191f", startDate: t0,
                                               plannedDuration: 2700, rateSteps: 15, deliveredSteps: 2)
        try storeTwoNonZero.ingestTempBasals([rowOneStep, rowTwoStep], receivedAt: t0.addingTimeInterval(40))
        XCTAssertFalse(storeTwoNonZero.snapshot.hasHealablyDuplicatedAmbiguousTempBasal)

        // Deduplicated winner (1 step) heals ambiguousTempBasals and clears ambiguousIdentity.
        let healAt = t0.addingTimeInterval(300)
        try store.ingestTempBasals([rowOneStep], receivedAt: healAt)
        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
        try store.finishPicture(at: healAt)
        XCTAssertTrue(store.snapshot.ambiguousTempBasals.isEmpty)
        XCTAssertFalse(store.snapshot.historyIssues.contains { $0.kind == .ambiguousIdentity })
        XCTAssertEqual(store.snapshot.tempBasals.first(where: { $0.key == rowOneStep.key })?.deliveredSteps, 1)
        XCTAssertEqual(store.snapshot.lastReconciledAt, healAt)
    }

}
