import Foundation
import XCTest
import WalnutProtocol
@testable import WalnutState

final class OvernightBasalTests: XCTestCase {
    // Pump midnight is 2026-11-20 00:00 at UTC+3, three hours before UTC midnight.
    private let midnight = Date(timeIntervalSince1970: 1_795_122_000)
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        try super.tearDownWithError()
    }

    private func time(_ minute: Int) -> Date { midnight.addingTimeInterval(Double(minute * 60)) }

    private func open(_ name: String = "journal", existing: Bool = false) throws -> PumpStore {
        try PumpStore(file: directory.appendingPathComponent(name + ".json"),
                      deviceID: "overnight", requireExisting: existing, timeZoneIdentifier: "Europe/Moscow")
    }

    // The host timeline stays monotonic when the pump is moved one hour forward.
    private func anchor(_ minute: Int, _ basal: UInt8, _ temp: UInt8,
                        shift: Int = 0, history: Int = 1) throws -> PumpDailyCounterAnchor {
        func frame(_ bytes: [UInt8]) -> ReceivedFrame {
            ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: bytes)
        }
        let version = try WalnutVersion.decode(frame([0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
        let wall = minute + shift
        let days = Int(floor(Double(wall) / 1440))
        let local = wall - days * 1440
        let day = 20 + days
        let rows = try (0 ... history).map { offset -> WalnutDailyStatistics in
            let bytes: [UInt8] = [0x26, UInt8(offset), 0, 0, offset == 0 ? basal : 201, 0,
                                  offset == 0 ? temp : 24, 0, 26, 11, UInt8(day - offset), 0]
            return try WalnutDailyStatistics.decode(frame(bytes), version: version)
        }
        var status = [UInt8](repeating: 0, count: 90)
        status[18] = basal + temp
        status.replaceSubrange(46 ..< 52, with: [26, 11, UInt8(day), UInt8(local / 60), UInt8(local % 60), 0])
        let counter = try XCTUnwrap(PumpDailyCounterAnchor(
            days: rows, status: try WalnutStatus.decode(frame(status)), capturedAt: time(minute)
        ))
        XCTAssertEqual(counter.statusGapSteps, 0)
        return counter
    }

    private func live(_ start: Int, rate: Int) -> PumpTempBasalEvidence {
        PumpTempBasalEvidence(rawClockKey: "tbr-\(start)", startDate: time(start),
                              plannedDuration: 1800, rateSteps: rate, active: true)
    }

    private func projection(_ store: PumpStore, _ minute: Int) throws -> PumpEvent {
        let id = "apex:overnight:basal-continued:\(Int(time(minute).timeIntervalSince1970))"
        let rows = store.snapshot.events.filter { $0.id == id }
        XCTAssertEqual(rows.count, 1)
        return try XCTUnwrap(rows.first)
    }

    private func measured(_ store: PumpStore) -> [PumpEvent] {
        store.snapshot.events.filter { $0.measuredBasalRate != nil }.sorted { $0.startDate < $1.startDate }
    }

    private func seed(_ store: PumpStore, start: Int = -15) throws -> PumpEvent {
        try store.setExactBasal(true)
        try store.closeExactBasalPeriod(anchor(-31, 200, 20))
        try store.ingestTempBasals([live(start, rate: 20)], receivedAt: time(start))
        try store.closeExactBasalPeriod(anchor(-5, 201, 23))
        let tail = try projection(store, -5)
        XCTAssertTrue(tail.isMutable)
        XCTAssertEqual(tail.revision, 1)
        XCTAssertNil(tail.deliveredSteps)
        XCTAssertEqual(tail.endDate, time(start + 30))
        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
        return tail
    }

    func testTwoThreeAndSevenMidnightsWithAndWithoutRetainedHistory() throws {
        for days in [2, 3, 7] {
            for history in [0, days] {
                let name = "gap-\(days)-\(history)"
                let store = try open(name)
                let original = try seed(store)
                let priorFacts = measured(store)
                let next = (days - 1) * 1440 + 5
                let counter = try anchor(next, 2, 0, history: history)
                let previous = try XCTUnwrap(store.snapshot.exactBasalAnchor)
                XCTAssertEqual(counter.interval(since: previous) != nil, history == days)
                try store.reconcileTempBasalStatus(activeKey: nil, at: time(next), pumpDate: time(next))
                XCTAssertEqual(try projection(store, -5), original)
                try store.closeExactBasalPeriod(counter)
                var expected = original
                expected.isMutable = false
                expected.revision += 1
                XCTAssertEqual(try projection(store, -5), expected)
                XCTAssertEqual(measured(store), priorFacts)
                try store.acknowledgeEvents([PumpEventReceipt(id: original.id, revision: original.revision)])
                let reopened = try open(name, existing: true)
                XCTAssertEqual(reopened.pendingEvents().map(\.event), [expected])
                let settled = reopened.snapshot
                try reopened.recoverAfterRestart(at: time(next + 1))
                try reopened.closeExactBasalPeriod(counter)
                XCTAssertEqual(reopened.snapshot, settled)
                try reopened.acknowledgeEvents(reopened.pendingEvents().map(\.receipt))
                try reopened.closeExactBasalPeriod(anchor(next + 5, 4, 0))
                XCTAssertEqual(try projection(reopened, -5), expected)
                XCTAssertEqual(measured(reopened).map(\.startDate), [time(-31), time(next)])
                XCTAssertEqual(measured(reopened).map(\.deliveredSteps), [4, 2])
                XCTAssertEqual(reopened.pendingEvents().map(\.event), Array(measured(reopened).suffix(1)))
            }
        }
    }

    func testReadExactlyAtPumpMidnightThenRestartCountsFirstStepOnce() throws {
        let store = try open()
        var before = try seed(store)
        let boundary = try anchor(0, 0, 1)
        try store.closeExactBasalPeriod(boundary)
        before.endDate = before.startDate
        before.deliveredSteps = 0
        before.isMutable = false
        before.revision += 1
        XCTAssertEqual(try projection(store, -5), before)
        let tail = try projection(store, 0)
        XCTAssertTrue(tail.isMutable)
        XCTAssertEqual(tail.endDate, time(15))
        XCTAssertEqual(store.snapshot.exactBasalFromMidnight, true)
        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
        let reopened = try open(existing: true)
        XCTAssertEqual(try projection(reopened, 0), tail)
        try reopened.closeExactBasalPeriod(anchor(5, 0, 4))
        let facts = measured(reopened)
        XCTAssertEqual(facts.map(\.startDate), [time(-31), time(-5), time(0)])
        XCTAssertEqual(facts.map(\.endDate), [time(-5), time(0), time(5)])
        XCTAssertEqual(facts.map(\.deliveredSteps), [4, 1, 4])
        XCTAssertEqual(facts.map(\.revision), [1, 1, 1])
        XCTAssertEqual(try XCTUnwrap(facts.last?.measuredBasalRate), 1.2, accuracy: 1e-10)
        XCTAssertEqual(reopened.snapshot.exactBasalFromMidnight, false)
        let closed = try projection(reopened, 0)
        XCTAssertEqual(closed.revision, tail.revision + 1)
        XCTAssertEqual(closed.startDate, closed.endDate)
        XCTAssertEqual(closed.deliveredSteps, 0)
        XCTAssertFalse(closed.isMutable)
        XCTAssertEqual(try projection(reopened, -5), before)
        XCTAssertEqual(try projection(reopened, 5).endDate, time(15))
        let snapshot = reopened.snapshot
        try reopened.closeExactBasalPeriod(boundary)
        try reopened.closeExactBasalPeriod(anchor(5, 0, 4))
        XCTAssertEqual(reopened.snapshot, snapshot)
    }

    func testEndAndStartExactlyAtMidnightHaveNoExtraContinuation() throws {
        let store = try open()
        _ = try seed(store, start: -30)
        let next = live(0, rate: 0)
        try store.ingestTempBasals([next], receivedAt: time(0))
        try store.closeExactBasalPeriod(anchor(0, 0, 0))
        XCTAssertFalse(store.snapshot.events.contains { $0.id.contains(":basal-continued:") && $0.startDate == time(0) })
        let nextID = try XCTUnwrap(store.snapshot.historyEventIDs["tbr:\(next.key)"])
        let event = try XCTUnwrap(store.snapshot.events.first { $0.id == nextID })
        XCTAssertEqual(event.startDate, time(0))
        XCTAssertEqual(event.endDate, time(30))
        XCTAssertTrue(event.isMutable)
        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
        try store.closeExactBasalPeriod(anchor(5, 0, 0))
        let closed = try XCTUnwrap(store.snapshot.events.first { $0.id == nextID })
        XCTAssertEqual(closed.revision, event.revision + 1)
        XCTAssertEqual(closed.startDate, closed.endDate)
        XCTAssertEqual(closed.deliveredSteps, 0)
        XCTAssertEqual(measured(store).map(\.deliveredSteps), [4, 1, 0])
        XCTAssertEqual(try projection(store, 5).valueSteps, 0)
    }

    func testClockAdvanceAfterCancellationPreservesKnownEndAndSkipsUnmeasuredGap() throws {
        let store = try open()
        var expected = try seed(store)
        let cancelled = PumpTempBasalEvidence(rawClockKey: "tbr--15", startDate: time(-15),
            plannedDuration: 1800, rateSteps: 20, deliveredSteps: 4, actualEndDate: time(-1), finality: .cancelled)
        try store.ingestTempBasals([cancelled], receivedAt: time(-1))
        try store.advanceClockEpoch(timeZoneIdentifier: "Asia/Dubai", at: time(0))
        let reopened = try open(existing: true)
        XCTAssertNil(reopened.snapshot.exactBasalAnchor)
        XCTAssertEqual(try projection(reopened, -5), expected)
        try reopened.closeExactBasalPeriod(anchor(2, 10, 0, shift: 60))
        expected.revision += 1
        expected.endDate = time(-1)
        expected.isMutable = false
        XCTAssertEqual(try projection(reopened, -5), expected)
        try reopened.closeExactBasalPeriod(anchor(7, 12, 0, shift: 60))
        XCTAssertEqual(measured(reopened).map(\.startDate), [time(-31), time(2)])
        XCTAssertEqual(measured(reopened).map(\.deliveredSteps), [4, 2])
        XCTAssertEqual(try projection(reopened, -5), expected)
    }

    func testReplacementAtSplitMinuteMustNotReviveSupersededProjectionAfterClockChange() throws {
        let store = try open()
        _ = try seed(store)
        try store.closeExactBasalPeriod(anchor(0, 0, 0))
        let stale = try projection(store, 0)
        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
        let replacement = live(0, rate: 0)
        try store.ingestTempBasals([replacement], receivedAt: time(1))
        let oldKey = live(-15, rate: 20).key
        XCTAssertEqual(store.snapshot.tempBasals.first { $0.key == oldKey }?.estimatedEndDate, time(0))
        let id = try XCTUnwrap(store.snapshot.historyEventIDs["tbr:\(replacement.key)"])
        try store.advanceClockEpoch(timeZoneIdentifier: "Asia/Dubai", at: time(2))
        try store.closeExactBasalPeriod(anchor(5, 2, 0, shift: 60))
        try store.closeExactBasalPeriod(anchor(10, 2, 0, shift: 60))
        let old = try projection(store, 0)
        let new = try XCTUnwrap(store.snapshot.events.first { $0.id == id })
        XCTAssertEqual(old.revision, stale.revision + 1)
        XCTAssertFalse(old.isMutable)
        XCTAssertEqual(new.startDate, time(0))
        XCTAssertEqual(new.endDate, time(5))
        XCTAssertLessThanOrEqual(old.endDate, new.startDate, "The confirmed replacement owns the unmeasured interval.")
        XCTAssertEqual(old.deliveredSteps, 0)
    }

    func testReplacementAtSplitMinuteMustNotReviveSupersededProjectionAfterCounterReset() throws {
        let store = try open()
        _ = try seed(store)
        try store.closeExactBasalPeriod(anchor(0, 0, 0))
        let stale = try projection(store, 0)
        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
        let replacement = live(0, rate: 0)
        try store.ingestTempBasals([replacement], receivedAt: time(1))
        let oldKey = live(-15, rate: 20).key
        XCTAssertEqual(store.snapshot.tempBasals.first { $0.key == oldKey }?.estimatedEndDate, time(0))
        let id = try XCTUnwrap(store.snapshot.historyEventIDs["tbr:\(replacement.key)"])
        try store.setExactBasal(false)
        try store.setExactBasal(true)
        try store.reconcileTempBasalStatus(activeKey: replacement.key, at: time(5), pumpDate: time(5))
        try store.closeExactBasalPeriod(anchor(5, 2, 0))
        try store.closeExactBasalPeriod(anchor(10, 2, 0))
        let old = try projection(store, 0)
        let new = try XCTUnwrap(store.snapshot.events.first { $0.id == id })
        XCTAssertEqual(old.revision, stale.revision + 1)
        XCTAssertFalse(old.isMutable)
        XCTAssertEqual(new.startDate, time(0))
        XCTAssertEqual(new.endDate, time(5))
        XCTAssertLessThanOrEqual(old.endDate, new.startDate, "The confirmed replacement owns the unmeasured interval.")
        XCTAssertEqual(old.deliveredSteps, 0)
    }

    // Both programs have the same rate and planned end. Only the earlier start
    // can own the continuation that was already published at midnight.
    private func sameRateReplacement() throws -> (PumpStore, PumpEvent, PumpTempBasalEvidence) {
        let store = try open()
        _ = try seed(store)
        try store.closeExactBasalPeriod(anchor(0, 0, 0))
        let stale = try projection(store, 0)
        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
        let next = PumpTempBasalEvidence(rawClockKey: "midnight", startDate: time(0),
            plannedDuration: 900, rateSteps: 20, active: true)
        try store.ingestTempBasals([next], receivedAt: time(1))
        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
        XCTAssertEqual(try projection(store, 0), stale)
        XCTAssertEqual(next.startDate.addingTimeInterval(next.plannedDuration), stale.endDate)
        return (store, stale, next)
    }

    func testCompletedSameRateReplacementAtSplitDoesNotOwnEarlierContinuationAfterGap() throws {
        let (store, stale, next) = try sameRateReplacement()
        let nextID = try XCTUnwrap(store.snapshot.historyEventIDs["tbr:\(next.key)"])
        let facts = measured(store)
        let read = try anchor(1445, 2, 0, history: 0)
        let finished = PumpTempBasalEvidence(rawClockKey: next.rawClockKey, startDate: next.startDate,
            plannedDuration: next.plannedDuration, rateSteps: next.rateSteps, deliveredSteps: 5,
            actualEndDate: time(15), finality: .completed)
        try store.ingestTempBasals([finished], receivedAt: read.capturedAt)
        try store.reconcileTempBasalStatus(activeKey: nil, at: read.capturedAt, pumpDate: read.capturedAt)
        XCTAssertFalse(store.snapshot.tempBasals.contains { $0.active })
        XCTAssertEqual(store.snapshot.tempBasals.first { $0.key != next.key }?.estimatedEndDate, time(0))
        XCTAssertEqual(try projection(store, 0), stale)
        let replacement = try XCTUnwrap(store.snapshot.events.first { $0.id == nextID })
        XCTAssertEqual(replacement.startDate, time(0))
        XCTAssertEqual(replacement.endDate, time(15))
        XCTAssertEqual(replacement.deliveredSteps, 5)

        try store.closeExactBasalPeriod(read)
        let old = try projection(store, 0)
        XCTAssertEqual(old.revision, stale.revision + 1)
        XCTAssertFalse(old.isMutable)
        XCTAssertEqual(old.startDate, stale.startDate)
        XCTAssertEqual(old.endDate, replacement.startDate)
        XCTAssertEqual(old.deliveredSteps, 0)
        XCTAssertEqual(store.snapshot.events.first { $0.id == nextID }, replacement)
        XCTAssertEqual(measured(store), facts)
        XCTAssertEqual(store.pendingEvents().map(\.event).filter { $0.id == stale.id }, [old])
    }

    func testSameRateAndPlannedEndWithVerifiedRunningProgramAcrossClockWrite() throws {
        let (store, stale, next) = try sameRateReplacement()
        let newID = try XCTUnwrap(store.snapshot.historyEventIDs["tbr:\(next.key)"])
        let liveEvent = try XCTUnwrap(store.snapshot.events.first { $0.id == newID })
        let priorFacts = measured(store)
        var register = [UInt8](repeating: 0, count: 22)
        register.replaceSubrange(0 ..< 8, with: [0x0A, 0xAA, 26, 11, 20, 0, 0, 0])
        register[15] = 1
        register[16] = 1
        register[18] = 20
        let active = try XCTUnwrap(WalnutActiveTempBasal.decode(.init(type: 0xAA, commandID: 0xA3, payload: register)))
        var status = [UInt8](repeating: 0, count: 90)
        status.replaceSubrange(46 ..< 52, with: [26, 11, 20, 0, 3, 0])
        status[53] = 1
        status[82] = 20
        status[84] = 1
        status[86] = 15
        let after = try WalnutStatus.decode(.init(type: 0xAA, commandID: 0xA3, payload: status))
        let zone = "Europe/Moscow"
        var params = PumpOperationParameters(clockDate: time(2), clockTimeZone: zone)
        params.clockRunningBasal = PumpClockRunningBasal(key: next.key, register: active)
        let op = try store.prepare(kind: .clock, parameters: params, at: time(2), pumpTime: time(4))
        try store.markTransmissionStarted(op.id, at: time(2))
        try store.confirmClockWrite(op.id, timeZoneIdentifier: zone, at: time(3), postStatus: after, activeRegister: active)
        XCTAssertEqual(store.snapshot.clockRunningBasal?.key, next.key)
        XCTAssertEqual(store.snapshot.historyEpochs["tbr:\(next.key)"], 1)
        XCTAssertEqual(try projection(store, 0), stale)
        try store.closeExactBasalPeriod(anchor(5, 0, 2))
        var expected = stale
        expected.revision += 1
        expected.isMutable = false
        expected.endDate = expected.startDate
        expected.deliveredSteps = 0
        XCTAssertEqual(store.pendingEvents().map(\.event), [expected])
        let reopened = try open(existing: true)
        XCTAssertEqual(try projection(reopened, 0), expected)
        XCTAssertEqual(reopened.snapshot.events.first { $0.id == newID }, liveEvent)
        XCTAssertEqual(measured(reopened), priorFacts)
        try reopened.acknowledgeEvents(reopened.pendingEvents().map(\.receipt))
        try reopened.closeExactBasalPeriod(anchor(10, 0, 4))
        XCTAssertEqual(try projection(reopened, 0), expected)
        XCTAssertEqual(measured(reopened).map(\.deliveredSteps), [4, 1, 2])
        XCTAssertFalse(reopened.pendingEvents().contains { $0.event.id == stale.id })
    }

    func testRecoveryDoesNotOverrideAmbiguousOrUnverifiedCoverageOrRecordedDelivery() throws {
        let (store, stale, next) = try sameRateReplacement()
        var base = store.snapshot
        base.exactBasalAnchor = try anchor(5, 0, 2)
        base.exactBasalFromMidnight = false
        let oldIndex = try XCTUnwrap(base.tempBasals.firstIndex { !$0.active })
        let tailIndex = try XCTUnwrap(base.events.firstIndex { $0.id == stale.id })
        func unchanged(_ name: String, alter: (inout PumpStoreSnapshot) -> Void) throws {
            var picture = base
            alter(&picture)
            _ = try PumpStore(file: directory.appendingPathComponent(name + ".json"), snapshot: picture)
            let reopened = try open(name, existing: true)
            XCTAssertEqual(reopened.snapshot, picture, name)
            XCTAssertTrue(reopened.pendingEvents().isEmpty, name)
        }
        try unchanged("ambiguous-live") { $0.ambiguousTempBasals = [next] }
        try unchanged("ambiguous-old") { $0.ambiguousTempBasals = [base.tempBasals[oldIndex]] }
        try unchanged("no-known-end") { $0.tempBasals[oldIndex].estimatedEndDate = nil }
        try unchanged("old-still-overlaps") { $0.tempBasals[oldIndex].estimatedEndDate = time(2) }
        try unchanged("unverified-epoch") {
            $0.clockEpoch = 1
            $0.historyEpochs["tbr:\(next.key)"] = 1
        }
        try unchanged("two-possible-owners") {
            $0.tempBasals.append(PumpTempBasalEvidence(rawClockKey: "other", startDate: time(-30),
                plannedDuration: 2700, rateSteps: 20, actualEndDate: time(0), finality: .cancelled))
        }
        try unchanged("reported-quantity") { $0.events[tailIndex].deliveredSteps = 3 }
        try unchanged("measured-rate") { $0.events[tailIndex].measuredBasalRate = 0.5 }
    }

    // Both orders were scheduled to end at 00:15. The first was already
    // cancelled at 23:40, before the second started and before its 23:55 split.
    private func checkSamePlannedEndAfterGap(changeEpoch: Bool, lateCancellation: Bool = false) throws {
        let store = try open()
        let prior = PumpTempBasalEvidence(rawClockKey: "earlier", startDate: time(-30),
            plannedDuration: 2700, rateSteps: 20, deliveredSteps: 3, actualEndDate: time(-20), finality: .cancelled)
        try store.ingestTempBasals([prior], receivedAt: time(-20))
        if changeEpoch {
            try store.advanceClockEpoch(timeZoneIdentifier: "Europe/Moscow", at: time(-19))
        }
        try store.setExactBasal(true)
        try store.closeExactBasalPeriod(anchor(-18, 200, 20))
        let owner = live(-15, rate: 20)
        try store.ingestTempBasals([owner], receivedAt: time(-15))
        try store.closeExactBasalPeriod(anchor(-5, 201, 23))
        let tail = try projection(store, -5)
        XCTAssertTrue(tail.isMutable)
        XCTAssertEqual(tail.endDate, time(15))
        XCTAssertEqual(store.snapshot.historyEpochs["tbr:\(prior.key)"], 0)
        XCTAssertEqual(store.snapshot.historyEpochs["tbr:\(owner.key)"], changeEpoch ? 1 : 0)
        let priorID = try XCTUnwrap(store.snapshot.historyEventIDs["tbr:\(prior.key)"])
        let earlier = try XCTUnwrap(store.snapshot.events.first { $0.id == priorID })
        XCTAssertEqual(earlier.deliveredSteps, 3)
        let facts = measured(store)
        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))

        let resumed = try open(existing: true)
        let read = try anchor(1445, 2, 0, history: 0)
        if lateCancellation {
            let terminal = PumpTempBasalEvidence(rawClockKey: owner.rawClockKey, startDate: owner.startDate,
                plannedDuration: owner.plannedDuration, rateSteps: owner.rateSteps, deliveredSteps: 6,
                actualEndDate: time(4), finality: .cancelled)
            try resumed.ingestTempBasals([terminal], receivedAt: read.capturedAt)
        }
        try resumed.reconcileTempBasalStatus(activeKey: nil, at: read.capturedAt, pumpDate: read.capturedAt)
        XCTAssertEqual(try projection(resumed, -5), tail)
        try resumed.closeExactBasalPeriod(read)
        let settled = try projection(resumed, -5)
        XCTAssertEqual(settled.revision, tail.revision + 1)
        XCTAssertFalse(settled.isMutable)
        XCTAssertEqual(settled.startDate, tail.startDate)
        XCTAssertEqual(settled.endDate, lateCancellation ? time(4) : time(15))
        XCTAssertNil(settled.deliveredSteps, "The old cancellation cannot turn the new unmeasured span into zero.")
        XCTAssertEqual(resumed.snapshot.events.first { $0.id == priorID }, earlier)
        XCTAssertEqual(measured(resumed), facts)
        XCTAssertEqual(resumed.pendingEvents().map(\.event).filter { $0.id == tail.id }, [settled])
    }

    func testEarlierCancellationCannotEraseSameRateContinuationAfterGap() throws {
        try checkSamePlannedEndAfterGap(changeEpoch: false)
    }

    func testEarlierClockEpochCannotEraseSameRateContinuationAfterGap() throws {
        try checkSamePlannedEndAfterGap(changeEpoch: true)
    }

    func testLateTerminalAfterGapBoundsOnlyItsOwnContinuationAcrossEpochs() throws {
        try checkSamePlannedEndAfterGap(changeEpoch: true, lateCancellation: true)
    }
}
