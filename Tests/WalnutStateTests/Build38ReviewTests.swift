// SPDX-License-Identifier: MIT
import XCTest
import WalnutProtocol
@testable import WalnutState

final class Build38ReviewTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testAcceptedWithoutProgressNeedsTerminalEvidence() throws {
        let path = folder.appendingPathComponent("ack.json")
        let journal = try PumpStore(file: path, deviceID: "test", timeZoneIdentifier: "UTC")
        let rows = try [wire(9, 4), wire(7, 4, index: 1), wire(5, 4, index: 2), wire(0, 8, index: 3, hour: 18, day: 29)]
        let sent = try XCTUnwrap(try wire(10, 4, position: 0).pumpClock.date(in: XCTUnwrap(TimeZone(identifier: "UTC"))))
        let op = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: sent, pumpTime: sent)
        try journal.markTransmissionStarted(op.id, at: sent)
        try journal.markAccepted(op.id, at: sent)
        try journal.markUncertain(op.id, reason: "BLE disconnected after ACK")

        // At +15s the pump motor can still be delivering: keep uncertain with nil confirmedSteps.
        let earlyRead = sent.addingTimeInterval(15)
        let earlyAnchor = try dailyAnchor(bolus: 12, at: earlyRead)
        try journal.ingestBolusJournal(rows, full: true, at: earlyRead)
        try journal.settleDailyBoluses(earlyAnchor, completeAt: earlyRead, quietBolusStatus: true)
        let earlyResult = try XCTUnwrap(journal.operation(op.id))
        XCTAssertEqual(earlyResult.phase, .uncertain)
        XCTAssertNil(earlyResult.confirmedSteps)

        // Past the conservative settlement window (+120s) with unchanged counters, settle as 0.
        let settledRead = sent.addingTimeInterval(120)
        let settledAnchor = try dailyAnchor(bolus: 12, at: settledRead)
        try journal.ingestBolusJournal(rows, full: true, at: settledRead)
        try journal.settleDailyBoluses(settledAnchor, completeAt: settledRead, quietBolusStatus: true)
        let settledResult = try XCTUnwrap(journal.operation(op.id))
        XCTAssertEqual(settledResult.phase, .confirmed)
        XCTAssertEqual(settledResult.confirmedSteps, 0)
        let revisionBeforeLateArchive = journal.snapshot.decisionRevision

        // If a late 20-step archive row arrives afterwards, re-bind to the same op, update steps,
        // clear counterConfirmedDay (no double count), and bump decisionRevision.
        let lateRead = sent.addingTimeInterval(180)
        let lateRows = try [wire(10, 20, position: 30, index: 0),
                            wire(9, 4, index: 1),
                            wire(7, 4, index: 2),
                            wire(5, 4, index: 3),
                            wire(0, 8, index: 4, hour: 18, day: 29)]
        try journal.ingestBolusJournal(lateRows, full: true, at: lateRead)
        try journal.settleDailyBoluses(try dailyAnchor(bolus: 32, at: lateRead), completeAt: lateRead, quietBolusStatus: true)
        let corrected = try XCTUnwrap(journal.operation(op.id))
        XCTAssertEqual(corrected.phase, .confirmed)
        XCTAssertEqual(corrected.confirmedSteps, 20)
        XCTAssertNil(corrected.counterConfirmedDay)
        XCTAssertNotNil(corrected.historyKey)
        XCTAssertGreaterThan(journal.snapshot.decisionRevision, revisionBeforeLateArchive)
        let opEvents = journal.snapshot.events.filter { $0.id == "apex:test:op:\(op.id)" }
        XCTAssertEqual(opEvents.count, 1)
        XCTAssertEqual(opEvents.first?.deliveredSteps, 20)
    }

    func testEarliestSuccessorWinsAcrossReopen() throws {
        let t = Date(timeIntervalSince1970: 1_796_032_800)
        let a = PumpTempBasalEvidence(rawClockKey: "a", startDate: t, plannedDuration: 3600, rateSteps: 40, active: true)
        let b = PumpTempBasalEvidence(rawClockKey: "b", startDate: t.addingTimeInterval(600), plannedDuration: 900,
                                      rateSteps: 60, deliveredSteps: 15, actualEndDate: t.addingTimeInterval(1500), finality: .completed)
        let c = PumpTempBasalEvidence(rawClockKey: "c", startDate: t.addingTimeInterval(1560), plannedDuration: 900,
                                      rateSteps: 20, active: true)
        var histogram: [Int: Int] = [:]
        for i in 0..<64 {
            let path = folder.appendingPathComponent("tbr-\(i).json")
            let journal = try PumpStore(file: path, deviceID: "test", timeZoneIdentifier: "UTC")
            try journal.ingestTempBasals([a], receivedAt: t.addingTimeInterval(60))
            let batch = i.isMultiple(of: 2) ? [b, c] : [c, b]
            try journal.ingestTempBasals(batch, receivedAt: t.addingTimeInterval(1620))
            let reloaded = try PumpStore(file: path, deviceID: "test", timeZoneIdentifier: "UTC")
            try reloaded.ingestTempBasals(batch, receivedAt: t.addingTimeInterval(1680))
            let event = try XCTUnwrap(reloaded.snapshot.events.first { $0.startDate == t && $0.kind == .tempBasal })
            histogram[Int(event.endDate.timeIntervalSince(t)), default: 0] += 1
        }
        XCTAssertEqual(histogram, [600: 64])
    }

    func testPartialCounterBolusUpgradesCleanlyWhenFullArchiveRecordArrives() throws {
        let path = folder.appendingPathComponent("counter-upgrade.json")
        let journal = try PumpStore(file: path, deviceID: "test", timeZoneIdentifier: "UTC")
        let baseRows = try [wire(9, 4), wire(7, 4, index: 1), wire(5, 4, index: 2), wire(0, 8, index: 3, hour: 18, day: 29)]
        let baseMinute = try XCTUnwrap(try wire(10, 4, position: 0).pumpClock.date(in: XCTUnwrap(TimeZone(identifier: "UTC"))))
        // Non-zero seconds on pumpTime verify floor(wall / 60) * 60 rounding on provisional rows.
        let sent = baseMinute.addingTimeInterval(37)
        let op = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: sent, pumpTime: sent)
        try journal.markTransmissionStarted(op.id, at: sent)
        try journal.markAccepted(op.id, at: sent)
        try journal.markUncertain(op.id, reason: "BLE disconnected after ACK")

        // Counter settles provisionally at 4 steps (16 = 12 archive + 4 own) after settlement window.
        let t1 = sent.addingTimeInterval(120)
        try journal.ingestBolusJournal(baseRows, full: true, at: t1)
        try journal.settleDailyBoluses(try dailyAnchor(bolus: 16, at: t1), completeAt: t1, quietBolusStatus: true)
        XCTAssertEqual(journal.operation(op.id)?.confirmedSteps, 4)
        XCTAssertNotNil(journal.operation(op.id)?.counterConfirmedDay)
        let provisionalRow = try XCTUnwrap(journal.snapshot.dailyBolusPicture?.rows.first { $0.operationID == op.id })
        XCTAssertEqual(provisionalRow.pumpMinute, baseMinute)
        XCTAssertEqual(provisionalRow.deliveredSteps, 4)

        // Late full archive record (even stamped in the next minute +60s) shows 20 steps and counter advances to 32 (12 + 20).
        let t2 = sent.addingTimeInterval(180)
        let upgradedRows = try [wire(11, 20, position: 30, index: 0),
                                wire(9, 4, index: 1),
                                wire(7, 4, index: 2),
                                wire(5, 4, index: 3),
                                wire(0, 8, index: 4, hour: 18, day: 29)]
        try journal.ingestBolusJournal(upgradedRows, full: true, at: t2)
        try journal.settleDailyBoluses(try dailyAnchor(bolus: 32, at: t2), completeAt: t2, quietBolusStatus: true)

        let updated = try XCTUnwrap(journal.operation(op.id))
        XCTAssertEqual(updated.phase, .confirmed)
        XCTAssertEqual(updated.confirmedSteps, 20)
        XCTAssertNil(updated.counterConfirmedDay)
        XCTAssertNotNil(updated.historyKey)
        let events = journal.snapshot.events.filter { $0.id == "apex:test:op:\(op.id)" }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.deliveredSteps, 20)

        // Direct invariant check: agreesWith still rejects disappeared real archive rows or unreplaced provisional rows.
        let picBefore = try XCTUnwrap(PumpDailyBolusPicture(
            anchor: try dailyAnchor(bolus: 16, at: t1),
            archive: baseRows,
            accounted: [.init(pumpMinute: baseMinute, deliveredSteps: 4, operationID: "op-prov")]
        ))
        let alteredArchive = try [wire(11, 20, position: 30, index: 0),
                                  wire(9, 8, index: 1),
                                  wire(5, 4, index: 2),
                                  wire(0, 8, index: 3, hour: 18, day: 29)]
        let picAlteredArchive = try XCTUnwrap(PumpDailyBolusPicture(
            anchor: try dailyAnchor(bolus: 32, at: t2),
            archive: alteredArchive
        ))
        let movement = PumpMeasuredDeliveryInterval(start: t1, end: t2, bolusSteps: 16, basalSteps: 0, tempBasalSteps: 0)
        XCTAssertFalse(picAlteredArchive.agreesWith(
            movement, since: picBefore,
            replacedProvisional: ["op-prov": .init(pumpMinute: baseMinute.addingTimeInterval(60), deliveredSteps: 20)]
        ), "Real archive rows must never disappear or mutate")
        let picValidArchive = try XCTUnwrap(PumpDailyBolusPicture(
            anchor: try dailyAnchor(bolus: 32, at: t2),
            archive: upgradedRows
        ))
        XCTAssertFalse(picValidArchive.agreesWith(movement, since: picBefore, replacedProvisional: [:]),
                       "Provisional row cannot vanish without a matching archive replacement")
    }

    func testCounterZeroFollowedByTwoPartialArchiveReadsStaysUncertainUntilTerminal() throws {
        // Case A: synthetic completedAt from counter settlement (resolveAcceptedBolus).
        let path = folder.appendingPathComponent("zero-partial.json")
        let journal = try PumpStore(file: path, deviceID: "test", timeZoneIdentifier: "UTC")
        let baseRows = try [wire(9, 4), wire(7, 4, index: 1), wire(5, 4, index: 2), wire(0, 8, index: 3, hour: 18, day: 29)]
        let sent = try XCTUnwrap(try wire(10, 4, position: 0).pumpClock.date(in: XCTUnwrap(TimeZone(identifier: "UTC"))))
        let op = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: sent, pumpTime: sent)
        try journal.markTransmissionStarted(op.id, at: sent)
        try journal.markAccepted(op.id, at: sent)
        try journal.markUncertain(op.id, reason: "BLE disconnected after ACK")

        let t1 = sent.addingTimeInterval(120)
        try journal.ingestBolusJournal(baseRows, full: true, at: t1)
        try journal.settleDailyBoluses(try dailyAnchor(bolus: 12, at: t1), completeAt: t1, quietBolusStatus: true)
        XCTAssertEqual(journal.operation(op.id)?.phase, .confirmed)
        XCTAssertEqual(journal.operation(op.id)?.confirmedSteps, 0)
        let revAfterCounter = journal.snapshot.decisionRevision

        // Two consecutive partial archive reads (8/20, finality = unknown) must stay uncertain with bolusEndUnknown.
        let partial = PumpBolusEvidence(rawClockKey: "1a0b1e0d0a3b", date: sent,
                                        requestedSteps: 20, deliveredSteps: 8, finality: .unknown)
        for offset in [180.0, 240.0] {
            try journal.ingestBoluses([partial], receivedAt: sent.addingTimeInterval(offset), fullHistory: true)
            let state = try XCTUnwrap(journal.operation(op.id))
            XCTAssertEqual(state.phase, .uncertain, "Partial 8/20 with finality=unknown must not confirm at +\(offset)s")
            XCTAssertNil(state.completedAt)
            XCTAssertNil(state.confirmedSteps)
            XCTAssertNil(state.counterConfirmedDay)
            XCTAssertTrue(journal.snapshot.historyIssues.contains { $0.kind == .bolusEndUnknown && $0.key == partial.key })
            let ev = try XCTUnwrap(journal.snapshot.events.first { $0.id == "apex:test:op:\(op.id)" })
            XCTAssertTrue(ev.isMutable)
        }
        XCTAssertGreaterThan(journal.snapshot.decisionRevision, revAfterCounter)

        // Terminal evidence (cancelled at 8/20) confirms cleanly.
        let terminal = PumpBolusEvidence(rawClockKey: "1a0b1e0d0a3b", date: sent,
                                         requestedSteps: 20, deliveredSteps: 8, finality: .cancelled)
        try journal.ingestBoluses([terminal], receivedAt: sent.addingTimeInterval(300), fullHistory: true)
        let done = try XCTUnwrap(journal.operation(op.id))
        XCTAssertEqual(done.phase, .confirmed)
        XCTAssertEqual(done.confirmedSteps, 8)
        XCTAssertFalse(try XCTUnwrap(journal.snapshot.events.first { $0.id == "apex:test:op:\(op.id)" }).isMutable)

        // Case B: synthetic completedAt from .notExecuted (resolveUnacknowledgedBolus) must also clear on partial archive.
        let pathUnack = folder.appendingPathComponent("notexec-partial.json")
        let journalUnack = try PumpStore(file: pathUnack, deviceID: "test", timeZoneIdentifier: "UTC")
        let opUnack = try journalUnack.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: sent, pumpTime: sent)
        try journalUnack.markTransmissionStarted(opUnack.id, at: sent)
        try journalUnack.markUncertain(opUnack.id, reason: "No ACK")
        try journalUnack.ingestBolusJournal(baseRows, full: true, at: t1)
        try journalUnack.settleDailyBoluses(try dailyAnchor(bolus: 12, at: t1), completeAt: t1, quietBolusStatus: true)
        XCTAssertEqual(journalUnack.operation(opUnack.id)?.phase, .notExecuted)
        XCTAssertNotNil(journalUnack.operation(opUnack.id)?.completedAt)
        for offset in [180.0, 240.0] {
            try journalUnack.ingestBoluses([partial], receivedAt: sent.addingTimeInterval(offset), fullHistory: true)
            let state = try XCTUnwrap(journalUnack.operation(opUnack.id))
            XCTAssertEqual(state.phase, .uncertain)
            XCTAssertNil(state.completedAt)
            XCTAssertNil(state.confirmedSteps)
        }

        // Case C: real BLE completion (markCompletionObserved) IS preserved on partial archive.
        let pathReal = folder.appendingPathComponent("real-completion.json")
        let journalReal = try PumpStore(file: pathReal, deviceID: "test", timeZoneIdentifier: "UTC")
        let opReal = try journalReal.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: sent, pumpTime: sent)
        try journalReal.markTransmissionStarted(opReal.id, at: sent)
        try journalReal.markAccepted(opReal.id, at: sent)
        let bleCompletedAt = sent.addingTimeInterval(25)
        try journalReal.markCompletionObserved(opReal.id, deliveredSteps: 8, at: bleCompletedAt)
        try journalReal.ingestBoluses([partial], receivedAt: sent.addingTimeInterval(40), fullHistory: true)
        XCTAssertEqual(journalReal.operation(opReal.id)?.phase, .confirmed)
        XCTAssertEqual(journalReal.operation(opReal.id)?.completedAt, bleCompletedAt)
        XCTAssertEqual(journalReal.operation(opReal.id)?.confirmedSteps, 8)
    }

    func testEarlyReadWithEmptyArchiveDoesNotDestroyPreSendBaseline() throws {
        // Accepted bolus settles as 0 at +1h despite an early +15s empty read.
        let pathA = folder.appendingPathComponent("empty-baseline-ack.json")
        let journalA = try PumpStore(file: pathA, deviceID: "test", timeZoneIdentifier: "UTC")
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let t0 = try XCTUnwrap(try wire(8, 1, position: 0).pumpClock.date(in: utc))
        try journalA.ingestBolusJournal([], full: true, at: t0)
        try journalA.settleDailyBoluses(try dailyAnchor(bolus: 0, at: t0, previous: 0), completeAt: t0, quietBolusStatus: true)

        let sent = t0.addingTimeInterval(60)
        let opA = try journalA.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: sent, pumpTime: sent)
        XCTAssertNil(journalA.operation(opA.id)?.preSendVerifiedBolusDay, "Captured at transmission boundary, not prepare")
        try journalA.markTransmissionStarted(opA.id, at: sent)
        XCTAssertNotNil(journalA.operation(opA.id)?.preSendVerifiedBolusDay)
        try journalA.markAccepted(opA.id, at: sent)
        try journalA.markUncertain(opA.id, reason: "BLE drop after ACK")

        let early = sent.addingTimeInterval(15)
        try journalA.ingestBolusJournal([], full: true, at: early)
        try journalA.settleDailyBoluses(try dailyAnchor(bolus: 0, at: early, previous: 0), completeAt: early, quietBolusStatus: true)
        XCTAssertEqual(journalA.operation(opA.id)?.phase, .uncertain)

        let late = sent.addingTimeInterval(3600)
        try journalA.ingestBolusJournal([], full: true, at: late)
        try journalA.settleDailyBoluses(try dailyAnchor(bolus: 0, at: late, previous: 0), completeAt: late, quietBolusStatus: true)
        XCTAssertEqual(journalA.operation(opA.id)?.phase, .confirmed)
        XCTAssertEqual(journalA.operation(opA.id)?.confirmedSteps, 0)

        // Unacknowledged bolus also retains pre-send baseline and resolves as .notExecuted at +1h.
        let pathB = folder.appendingPathComponent("empty-baseline-unack.json")
        let journalB = try PumpStore(file: pathB, deviceID: "test", timeZoneIdentifier: "UTC")
        try journalB.ingestBolusJournal([], full: true, at: t0)
        try journalB.settleDailyBoluses(try dailyAnchor(bolus: 0, at: t0, previous: 0), completeAt: t0, quietBolusStatus: true)
        let opB = try journalB.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: sent, pumpTime: sent)
        try journalB.markTransmissionStarted(opB.id, at: sent)
        try journalB.markUncertain(opB.id, reason: "BLE drop before ACK")
        try journalB.ingestBolusJournal([], full: true, at: early)
        try journalB.settleDailyBoluses(try dailyAnchor(bolus: 0, at: early, previous: 0), completeAt: early, quietBolusStatus: true)
        XCTAssertEqual(journalB.operation(opB.id)?.phase, .uncertain)
        try journalB.ingestBolusJournal([], full: true, at: late)
        try journalB.settleDailyBoluses(try dailyAnchor(bolus: 0, at: late, previous: 0), completeAt: late, quietBolusStatus: true)
        XCTAssertEqual(journalB.operation(opB.id)?.phase, .notExecuted)

        // Clock epoch guard: advancing clockEpoch invalidates preSendVerifiedBolusDay for resolveAcceptedBolus.
        let pathC = folder.appendingPathComponent("empty-baseline-epoch.json")
        let journalC = try PumpStore(file: pathC, deviceID: "test", timeZoneIdentifier: "UTC")
        try journalC.ingestBolusJournal([], full: true, at: t0)
        try journalC.settleDailyBoluses(try dailyAnchor(bolus: 0, at: t0, previous: 0), completeAt: t0, quietBolusStatus: true)
        let opC = try journalC.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: sent, pumpTime: sent)
        try journalC.markTransmissionStarted(opC.id, at: sent)
        try journalC.markAccepted(opC.id, at: sent)
        try journalC.markUncertain(opC.id, reason: "BLE drop before clock change")
        try journalC.advanceClockEpoch(timeZoneIdentifier: "UTC", at: sent.addingTimeInterval(30))
        try journalC.ingestBolusJournal([], full: true, at: late)
        try journalC.settleDailyBoluses(try dailyAnchor(bolus: 0, at: late, previous: 0), completeAt: late, quietBolusStatus: true)
        XCTAssertEqual(journalC.operation(opC.id)?.phase, .uncertain,
                       "Old clockEpoch preSendVerifiedBolusDay must not settle across beginClockEpoch")
    }

    func testOvernightActiveBaselineTempBasalResolvesUnacknowledgedReplacementAsNotExecuted() throws {
        // Replays the sanitized 2026-12-22 06:04 MSK XR incident (0A5BD329-843D-4856-8B77-835FA913607F):
        // OP[182] at 05:59:31 MSK (pump clock -5m12s => startDate 05:54:00 MSK, key 1a0c16053600:0:7200)
        // started 0.0 U/h for 7200s. OP[183] at 06:04:29.852 MSK (pumpTime 05:59:04.528 MSK,
        // latestPossibleStartAt 06:04:30.746 MSK, 12 steps / 1800s) lost BLE reply.
        let msk = try XCTUnwrap(TimeZone(identifier: "Europe/Moscow"))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = msk
        let baseStart = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 5, minute: 54, second: 0)))
        let op182Sent = baseStart.addingTimeInterval(5 * 60 + 31) // 05:59:31 MSK
        let incidentID = "0A5BD329-843D-4856-8B77-835FA913607F"
        let op183Sent = baseStart.addingTimeInterval(10 * 60 + 29.852) // 06:04:29.852 MSK
        let op183PumpTime = baseStart.addingTimeInterval(5 * 60 + 4.528) // 05:59:04.528 MSK
        let op183LatestStart = baseStart.addingTimeInterval(10 * 60 + 30.746) // 06:04:30.746 MSK

        let seedPath = folder.appendingPathComponent("xr-seed.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let seed = try PumpStore(file: seedPath, deviceID: "xr-sanitized", timeZoneIdentifier: "Europe/Moscow")
        let profile = Array(repeating: 40, count: 48)
        try seed.setExpectedProfile(profile)
        try seed.recordProfileReadback(steps: profile, at: op182Sent)
        let baseline = PumpTempBasalEvidence(rawClockKey: "1a0c16053600", startDate: baseStart,
                                             plannedDuration: 7200, rateSteps: 0, deliveredSteps: 0, active: true)
        try seed.ingestTempBasals([baseline], receivedAt: op182Sent)
        try seed.ingestBoluses([], receivedAt: op182Sent, fullHistory: true)
        try seed.acknowledgeEvents(seed.pendingEvents().map(\.receipt))
        _ = try seed.prepare(kind: .tempBasal, parameters: .init(rateSteps: 12, durationSeconds: 1800),
                             at: op183Sent.addingTimeInterval(-12), pumpTime: op183PumpTime,
                             automatic: true, id: incidentID)
        try seed.markTransmissionStarted(incidentID, freshPumpTime: op183PumpTime, at: op183Sent)
        try seed.recordLatestPossibleStart(incidentID, at: op183LatestStart)
        try seed.markUncertain(incidentID, reason: "BLE disconnected")

        // Strip any Build-39 optional keys from raw JSON so we prove exact Build-38 XR schema compatibility.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var rawObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(seed.snapshot)) as? [String: Any])
        if var ops = rawObject["operations"] as? [[String: Any]] {
            for idx in ops.indices {
                ops[idx].removeValue(forKey: "preSendVerifiedBolusDay")
                ops[idx].removeValue(forKey: "preflightActiveTempBasalKey")
            }
            rawObject["operations"] = ops
        }
        let build38PlainJSON = try JSONSerialization.data(withJSONObject: rawObject, options: [.sortedKeys])

        // Part A: Online resolution while 1a0c16053600:0:7200 is still active (06:09:42 MSK).
        let onlinePath = folder.appendingPathComponent("xr-online.json")
        try build38PlainJSON.write(to: onlinePath)
        let onlineStore = try PumpStore(file: onlinePath, deviceID: "xr-sanitized", requireExisting: true)
        XCTAssertEqual(onlineStore.snapshot.schemaVersion, 1)
        XCTAssertNil(onlineStore.operation(incidentID)?.preflightActiveTempBasalKey)
        XCTAssertNil(onlineStore.operation(incidentID)?.preflightInactiveTempBasalKey)
        let revBeforeOnline = onlineStore.snapshot.decisionRevision
        let onlineReadAt = baseStart.addingTimeInterval(15 * 60 + 42) // 06:09:42 MSK
        let onlinePumpDate = baseStart.addingTimeInterval(10 * 60 + 30) // 06:04:30 pump clock
        try onlineStore.ingestTempBasals([baseline], receivedAt: onlineReadAt)
        try onlineStore.settlePreexistingActiveTempBasal(active: baseline, at: onlineReadAt, pumpDate: onlinePumpDate)
        try onlineStore.finishPicture(at: onlineReadAt)

        let onlineResolved = try XCTUnwrap(onlineStore.operation(incidentID))
        XCTAssertEqual(onlineResolved.phase, .notExecuted)
        XCTAssertEqual(onlineResolved.completedAt, onlineReadAt)
        XCTAssertGreaterThan(onlineStore.snapshot.decisionRevision, revBeforeOnline)
        XCTAssertNotNil(onlineStore.snapshot.lastReconciledAt)
        XCTAssertTrue(onlineStore.snapshot.pendingOperations.isEmpty)
        XCTAssertFalse(onlineStore.snapshot.hasUncertainDelivery)

        // Verify PumpStore.swift:1281 and 1063 for .notExecuted tempBasal:
        // 1) An older record (< 05:59 minute) with same rate/duration must NOT bind to .notExecuted OP[183].
        let olderSameParams = PumpTempBasalEvidence(rawClockKey: "1a0c16053a00",
                                                    startDate: baseStart.addingTimeInterval(4 * 60), // 05:58 < 05:59
                                                    plannedDuration: 1800, rateSteps: 12, deliveredSteps: 6,
                                                    actualEndDate: baseStart.addingTimeInterval(34 * 60), finality: .completed)
        try onlineStore.ingestTempBasals([olderSameParams], receivedAt: onlineReadAt.addingTimeInterval(60))
        XCTAssertNil(onlineStore.operation(incidentID)?.historyKey)
        XCTAssertEqual(onlineStore.operation(incidentID)?.phase, .notExecuted)
        // 2) Two ambiguous >= 05:59 matching records raise ambiguousOperation on .notExecuted OP[183].
        let amb1 = PumpTempBasalEvidence(rawClockKey: "1a0c16053b01", startDate: baseStart.addingTimeInterval(5 * 60),
                                         plannedDuration: 1800, rateSteps: 12, active: true)
        let amb2 = PumpTempBasalEvidence(rawClockKey: "1a0c16053c01", startDate: baseStart.addingTimeInterval(6 * 60),
                                         plannedDuration: 1800, rateSteps: 12, active: true)
        try onlineStore.ingestTempBasals([amb1, amb2], receivedAt: onlineReadAt.addingTimeInterval(120))
        XCTAssertTrue(onlineStore.snapshot.historyIssues.contains { $0.kind == .ambiguousOperation && $0.key == incidentID })
        XCTAssertEqual(onlineStore.operation(incidentID)?.phase, .uncertain)

        // Part B: Post-completion resolution after 07:54 pump time when 0x0A is empty (retained == false).
        let postPath = folder.appendingPathComponent("xr-post-0754.json")
        try build38PlainJSON.write(to: postPath)
        let postStore = try PumpStore(file: postPath, deviceID: "xr-sanitized", requireExisting: true)
        let revBeforePost = postStore.snapshot.decisionRevision
        let postReadAt = baseStart.addingTimeInterval(2 * 3600 + 11 * 60) // 08:05:00 MSK
        let postPumpDate = baseStart.addingTimeInterval(2 * 3600 + 5 * 60 + 48) // 07:59:48 pump clock
        let finishedBaseline = PumpTempBasalEvidence(
            rawClockKey: "1a0c16053600", startDate: baseStart, plannedDuration: 7200,
            rateSteps: 0, deliveredSteps: 0, actualEndDate: baseStart.addingTimeInterval(7200),
            active: false, finality: .completed
        )
        try postStore.ingestTempBasals([finishedBaseline], receivedAt: postReadAt)
        try postStore.acknowledgeEvents(postStore.pendingEvents().map(\.receipt))
        // Without 0x27 archiveChecked, retained == false must NOT unlock prematurely.
        try postStore.settleInactiveTempBasal(terminal: finishedBaseline, retained: false,
                                              previousOff: nil, archiveChecked: false,
                                              at: postReadAt, pumpDate: postPumpDate)
        XCTAssertEqual(postStore.operation(incidentID)?.phase, .uncertain)

        // With 0x27 archiveChecked == true and end (07:54) >= transmissionEnd (~06:00:05), settles as .unconfirmed!
        try postStore.settleInactiveTempBasal(terminal: finishedBaseline, retained: false,
                                              previousOff: nil, archiveChecked: true,
                                              at: postReadAt, pumpDate: postPumpDate)
        try postStore.finishPicture(at: postReadAt)
        let postResolved = try XCTUnwrap(postStore.operation(incidentID))
        XCTAssertEqual(postResolved.phase, .unconfirmed)
        XCTAssertNotNil(postResolved.unconfirmedStartBefore)
        XCTAssertGreaterThan(postStore.snapshot.decisionRevision, revBeforePost)
        XCTAssertTrue(postStore.snapshot.pendingOperations.isEmpty)
        XCTAssertFalse(postStore.snapshot.hasUncertainDelivery)
        XCTAssertNotNil(postStore.snapshot.lastReconciledAt)

        // Also verify PumpStoreCodec v1 / v2 round-trip with the new optional fields populated and nil.
        let codecPath = folder.appendingPathComponent("xr-codec-v2.json")
        let codecStore = try PumpStore(file: codecPath, deviceID: "xr-codec", timeZoneIdentifier: "Europe/Moscow")
        let bigKeys = (0..<900).map { String(format: "k-%04d", $0) }
        try codecStore.reconcilePicture {
            for idx in 0..<80 {
                let op = try codecStore.prepare(kind: .tempBasal, parameters: .init(rateSteps: 12, durationSeconds: 1800),
                                                at: baseStart.addingTimeInterval(Double(idx)),
                                                pumpTime: baseStart.addingTimeInterval(Double(idx)),
                                                baselineBolusKeys: bigKeys, baselineTempBasalKeys: bigKeys + ["1a0c16053600:0:7200"],
                                                id: "v2-\(idx)")
                if idx == 79 {
                    try codecStore.markTransmissionStarted(op.id, preflightActiveTempBasalKey: "1a0c16053600:0:7200",
                                                           at: baseStart.addingTimeInterval(Double(idx)))
                    try codecStore.markUncertain(op.id, reason: "drop")
                } else {
                    try codecStore.markNotSent(op.id, reason: "skip")
                }
            }
        }
        let reopenedCodec = try PumpStore(file: codecPath, deviceID: "xr-codec", requireExisting: true, recoverOnLoad: false)
        XCTAssertEqual(reopenedCodec.operation("v2-79")?.preflightActiveTempBasalKey, "1a0c16053600:0:7200")
    }

    func testImmediateTempBasalRetryAfterPreexistingActiveSettlementConfirmsCleanly() throws {
        // Verifies both same-minute (+25s) and next-minute (+65s) immediate retries of identical rate/duration
        // after settlePreexistingActiveTempBasal, plus Build-39 legacy .notExecuted (unconfirmedStartBefore == nil)
        // and archive-only 0x27 (!active && actualEndDate == nil) non-mutation.
        let baseStart = Date(timeIntervalSince1970: 1_797_910_440) // 05:54:00
        let baseline = PumpTempBasalEvidence(rawClockKey: "1a0c16053600", startDate: baseStart,
                                             plannedDuration: 7200, rateSteps: 0, deliveredSteps: 0, active: true)
        for settleDelay in [25.0, 65.0] {
            let path = folder.appendingPathComponent("tbr-retry-\(Int(settleDelay)).json")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let store = try PumpStore(file: path, deviceID: "test", timeZoneIdentifier: "UTC")
            try store.ingestTempBasals([baseline], receivedAt: baseStart.addingTimeInterval(60))
            try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))

            let op1Sent = baseStart.addingTimeInterval(5 * 60 + 5) // 05:59:05
            let op1 = try store.prepare(kind: .tempBasal, parameters: .init(rateSteps: 12, durationSeconds: 1800),
                                        at: op1Sent, pumpTime: op1Sent, automatic: true, id: "op1-\(Int(settleDelay))")
            try store.markTransmissionStarted(op1.id, freshPumpTime: op1Sent,
                                              preflightActiveTempBasalKey: baseline.key, at: op1Sent)
            try store.recordLatestPossibleStart(op1.id, at: op1Sent.addingTimeInterval(1))
            try store.markUncertain(op1.id, reason: "BLE disconnected")

            let settleAt = op1Sent.addingTimeInterval(settleDelay) // +25s (05:59:30 same minute) or +65s (06:00:10 next minute)
            try store.ingestTempBasals([baseline], receivedAt: settleAt)
            try store.settlePreexistingActiveTempBasal(active: baseline, at: settleAt, pumpDate: settleAt)
            let settled1 = try XCTUnwrap(store.operation(op1.id))
            XCTAssertEqual(settled1.phase, .notExecuted)
            XCTAssertNotNil(settled1.unconfirmedStartBefore)

            // Immediately retry identical TBR (12 steps / 1800s) 2s after settlement.
            let op2Sent = settleAt.addingTimeInterval(2)
            let op2Minute = Date(timeIntervalSince1970: floor(op2Sent.timeIntervalSince1970 / 60) * 60)
            let op2 = try store.prepare(kind: .tempBasal, parameters: .init(rateSteps: 12, durationSeconds: 1800),
                                        at: op2Sent, pumpTime: op2Sent, automatic: true, id: "op2-\(Int(settleDelay))")
            try store.markTransmissionStarted(op2.id, freshPumpTime: op2Sent,
                                              preflightActiveTempBasalKey: baseline.key, at: op2Sent)
            try store.recordLatestPossibleStart(op2.id, at: op2Sent.addingTimeInterval(1))
            try store.markAccepted(op2.id, at: op2Sent.addingTimeInterval(1))

            let newKey = settleDelay < 60 ? "1a0c16053b00" : "1a0c16060000"
            let tNew = PumpTempBasalEvidence(rawClockKey: newKey, startDate: op2Minute,
                                             plannedDuration: 1800, rateSteps: 12, deliveredSteps: 0, active: true)
            try store.ingestTempBasals([tNew], receivedAt: op2Sent.addingTimeInterval(2))
            XCTAssertEqual(store.operation(op2.id)?.phase, .confirmed)
            XCTAssertEqual(store.operation(op2.id)?.historyKey, tNew.key)
            XCTAssertEqual(store.operation(op1.id)?.phase, .notExecuted)
            XCTAssertNil(store.operation(op1.id)?.historyKey)
            XCTAssertFalse(store.snapshot.historyIssues.contains { $0.kind == .ambiguousOperation })

            // Subsequent refresh after op2 is already terminal (.confirmed) must stay idempotent without ambiguity.
            try store.ingestTempBasals([tNew], receivedAt: op2Sent.addingTimeInterval(30))
            XCTAssertEqual(store.operation(op2.id)?.phase, .confirmed)
            XCTAssertEqual(store.operation(op1.id)?.phase, .notExecuted)
            XCTAssertNil(store.operation(op1.id)?.historyKey)
            XCTAssertFalse(store.snapshot.historyIssues.contains { $0.kind == .ambiguousOperation })
        }

        // Legacy Build-39 snapshot check (op1 in .notExecuted with unconfirmedStartBefore == nil):
        // 1) Archive-only 0x27 (!active && actualEndDate == nil) must NOT leave op1 with non-nil historyKey.
        // 2) Live op2 sent after op1.completedAt still wins cleanly over legacy .notExecuted op1.
        let legacyPath = folder.appendingPathComponent("tbr-legacy-b39.json")
        let legacyStore = try PumpStore(file: legacyPath, deviceID: "test", timeZoneIdentifier: "UTC")
        try legacyStore.ingestTempBasals([baseline], receivedAt: baseStart.addingTimeInterval(60))
        let op1Sent = baseStart.addingTimeInterval(5 * 60 + 5)
        let op1 = try legacyStore.prepare(kind: .tempBasal, parameters: .init(rateSteps: 12, durationSeconds: 1800),
                                          at: op1Sent, pumpTime: op1Sent, automatic: true, id: "legacy-op1")
        try legacyStore.markTransmissionStarted(op1.id, freshPumpTime: op1Sent, at: op1Sent)
        try legacyStore.markUncertain(op1.id, reason: "drop")
        try legacyStore.settlePreexistingActiveTempBasal(active: baseline, at: op1Sent.addingTimeInterval(25),
                                                         pumpDate: op1Sent.addingTimeInterval(25))
        var snap = legacyStore.snapshot
        let op1Idx = try XCTUnwrap(snap.operations.firstIndex { $0.id == op1.id })
        snap.operations[op1Idx].unconfirmedStartBefore = nil
        let reopenedLegacy = try PumpStore(file: folder.appendingPathComponent("tbr-legacy-b39-reopen.json"), snapshot: snap)
        XCTAssertNil(reopenedLegacy.operation(op1.id)?.unconfirmedStartBefore)

        let op1Minute = Date(timeIntervalSince1970: floor(op1Sent.timeIntervalSince1970 / 60) * 60)
        let archiveOnlyRow = PumpTempBasalEvidence(rawClockKey: "1a0c16053b10", startDate: op1Minute,
                                                   plannedDuration: 1800, rateSteps: 12, deliveredSteps: 0, active: false)
        try reopenedLegacy.ingestTempBasals([archiveOnlyRow], receivedAt: op1Sent.addingTimeInterval(26))
        XCTAssertEqual(reopenedLegacy.operation(op1.id)?.phase, .notExecuted)
        XCTAssertNil(reopenedLegacy.operation(op1.id)?.historyKey,
                     "Archive-only unfinished 0x27 row must not leave .notExecuted with half-bound historyKey")

        let op2Sent = op1Sent.addingTimeInterval(28)
        let op2 = try reopenedLegacy.prepare(kind: .tempBasal, parameters: .init(rateSteps: 12, durationSeconds: 1800),
                                             at: op2Sent, pumpTime: op2Sent, automatic: true, id: "legacy-op2")
        try reopenedLegacy.markTransmissionStarted(op2.id, freshPumpTime: op2Sent, at: op2Sent)
        try reopenedLegacy.markAccepted(op2.id, at: op2Sent.addingTimeInterval(1))
        let liveRow = PumpTempBasalEvidence(rawClockKey: "1a0c16053b20", startDate: op1Minute,
                                            plannedDuration: 1800, rateSteps: 12, deliveredSteps: 0, active: true)
        try reopenedLegacy.ingestTempBasals([liveRow], receivedAt: op2Sent.addingTimeInterval(2))
        XCTAssertEqual(reopenedLegacy.operation(op2.id)?.phase, .confirmed)
        XCTAssertEqual(reopenedLegacy.operation(op1.id)?.phase, .notExecuted)
        XCTAssertNil(reopenedLegacy.operation(op1.id)?.historyKey)
        XCTAssertFalse(reopenedLegacy.snapshot.historyIssues.contains { $0.kind == .ambiguousOperation })
    }

    func testImmediateSMBBolusRetryAfterNotExecutedCounterSettlementConfirmsCleanly() throws {
        let path = folder.appendingPathComponent("smb-retry-after-notexec.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let journal = try PumpStore(file: path, deviceID: "test", timeZoneIdentifier: "UTC")
        let baseRows = try [wire(5, 4, index: 0), wire(0, 8, index: 1, hour: 18, day: 29)]
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let t0 = try XCTUnwrap(try wire(9, 4, position: 0).pumpClock.date(in: utc))
        try journal.ingestBolusJournal(baseRows, full: true, at: t0)
        try journal.settleDailyBoluses(try dailyAnchor(bolus: 4, at: t0), completeAt: t0, quietBolusStatus: true)

        // bolus1 (0.2 U = 8 steps) loses BLE reply at 13:10:00 and settles to .notExecuted at +106s.
        let sent1 = t0.addingTimeInterval(60) // 13:10:00
        let bolus1 = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 8),
                                         at: sent1, pumpTime: sent1, automatic: true, id: "smb-1")
        try journal.markTransmissionStarted(bolus1.id, at: sent1)
        try journal.markUncertain(bolus1.id, reason: "BLE drop before ACK")

        let settledAt = sent1.addingTimeInterval(106) // +106s > 105.2s floor
        try journal.ingestBolusJournal(baseRows, full: true, at: settledAt)
        try journal.settleDailyBoluses(try dailyAnchor(bolus: 4, at: settledAt), completeAt: settledAt, quietBolusStatus: true)
        XCTAssertEqual(journal.operation(bolus1.id)?.phase, .notExecuted)
        XCTAssertEqual(journal.operation(bolus1.id)?.completedAt, settledAt)

        // At +110s (within <= 120s of bolus1!), bolus2 (0.2 U = 8 steps) is sent and delivered (minute 11 = +60s from 13:10).
        let sent2 = sent1.addingTimeInterval(110) // 13:11:50
        let bolus2 = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 8),
                                         at: sent2, pumpTime: sent2, automatic: true, id: "smb-2")
        try journal.markTransmissionStarted(bolus2.id, at: sent2)
        try journal.markAccepted(bolus2.id, at: sent2)

        let rowsAfter2 = try [wire(11, 8, position: 50, index: 0),
                              wire(5, 4, index: 1),
                              wire(0, 8, index: 2, hour: 18, day: 29)]
        let read2At = sent2.addingTimeInterval(6)
        try journal.ingestBolusJournal(rowsAfter2, full: true, at: read2At)
        try journal.settleDailyBoluses(try dailyAnchor(bolus: 12, at: read2At), completeAt: read2At, quietBolusStatus: true)

        XCTAssertEqual(journal.operation(bolus2.id)?.phase, .confirmed)
        XCTAssertEqual(journal.operation(bolus2.id)?.confirmedSteps, 8)
        XCTAssertNotNil(journal.operation(bolus2.id)?.historyKey)
        XCTAssertEqual(journal.operation(bolus1.id)?.phase, .notExecuted)
        XCTAssertNil(journal.operation(bolus1.id)?.historyKey)
        XCTAssertFalse(journal.snapshot.historyIssues.contains { $0.kind == .ambiguousOperation })

        // Even a third 0.2 U bolus within <= 120s of bolus1 (e.g. at 13:11:58, different position/minute) + full archive re-read
        // must not trip the pre-pass matches.count > 1 on settled bolus1!
        let sent3 = sent1.addingTimeInterval(118)
        let bolus3 = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 8),
                                         at: sent3, pumpTime: sent3, automatic: false, id: "smb-3")
        try journal.markTransmissionStarted(bolus3.id, at: sent3)
        try journal.markAccepted(bolus3.id, at: sent3)
        let rowsAfter3 = try [wire(12, 8, position: 10, index: 0),
                              wire(11, 8, position: 50, index: 1),
                              wire(5, 4, index: 2),
                              wire(0, 8, index: 3, hour: 18, day: 29)]
        let read3At = sent3.addingTimeInterval(10)
        try journal.ingestBolusJournal(rowsAfter3, full: true, at: read3At)
        try journal.settleDailyBoluses(try dailyAnchor(bolus: 20, at: read3At), completeAt: read3At, quietBolusStatus: true)
        XCTAssertEqual(journal.operation(bolus3.id)?.phase, .confirmed)
        XCTAssertEqual(journal.operation(bolus2.id)?.phase, .confirmed)
        XCTAssertEqual(journal.operation(bolus1.id)?.phase, .notExecuted)
        XCTAssertFalse(journal.snapshot.historyIssues.contains { $0.kind == .ambiguousOperation })
    }

    func testJournalCompactsAtRealWorldScale() throws {
        let path = folder.appendingPathComponent("compact-realworld.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = Date(timeIntervalSince1970: 1_797_910_440)
        let keys = (0..<100).map { String(format: "1a0c16%06x:12:1800", $0) }
        let store = try PumpStore(file: path, deviceID: "test", timeZoneIdentifier: "UTC")
        try store.reconcilePicture {
            for i in 0..<60 {
                let at = base.addingTimeInterval(Double(i * 60))
                let op = try store.prepare(kind: .tempBasal, parameters: .init(rateSteps: 12, durationSeconds: 1800),
                                           at: at, pumpTime: at, baselineTempBasalKeys: keys, id: "scale-\(i)")
                try store.markNotSent(op.id, reason: "fixture")
            }
        }
        let encoded = try Data(contentsOf: path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plain = try encoder.encode(store.snapshot)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNotNil(root["journalFormat"])
        XCTAssertLessThan(encoded.count, plain.count)
        let reopened = try PumpStore(file: path, deviceID: "test", requireExisting: true, recoverOnLoad: false)
        XCTAssertEqual(reopened.snapshot, store.snapshot)
    }

    func testMidnightStraddlingBolusSettlesAcrossRolloverAndNextDay() throws {
        let path = folder.appendingPathComponent("midnight-spillover.json")
        let journal = try PumpStore(file: path, deviceID: "test", timeZoneIdentifier: "Europe/Moscow")
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        func decWire(_ day: UInt8, _ hour: UInt8, _ minute: UInt8, _ steps: UInt8,
                     index: UInt8, month: UInt8 = 12, second: UInt8 = 59) throws -> WalnutBolusRecord {
            try WalnutBolusRecord.decode(.init(type: 0xAA, commandID: 0xA3,
                payload: [0x01, index, 26, month, day, hour, minute, second, steps, 0, steps, 0, 0, 0, 0, 0]))
        }
        func decAnchor(days: [(month: UInt8, day: UInt8, bolus: UInt8)], clockDay: UInt8, clockHour: UInt8, clockMinute: UInt8, at: Date) throws -> PumpDailyCounterAnchor {
            func frame(_ bytes: [UInt8]) -> ReceivedFrame { .init(type: 0xAA, commandID: 0xA3, payload: bytes) }
            let version = try WalnutVersion.decode(frame([0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
            let stats = try days.enumerated().map { idx, row in
                try WalnutDailyStatistics.decode(frame([0x26, UInt8(idx), row.bolus, 0, 4, 0, 0, 0, 26, row.month, row.day, 0]), version: version)
            }
            var status = [UInt8](repeating: 0, count: 90)
            status[18] = days[0].bolus + 4
            status.replaceSubrange(46..<52, with: [26, 12, clockDay, clockHour, clockMinute, 0])
            return try XCTUnwrap(PumpDailyCounterAnchor(days: stats, status: try WalnutStatus.decode(frame(status)), capturedAt: at))
        }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        let dec23Day = try XCTUnwrap(cal.date(from: .init(year: 2026, month: 12, day: 23, hour: 0, minute: 0, second: 0)))
        let readDec23 = try XCTUnwrap(cal.date(from: .init(year: 2026, month: 12, day: 22, hour: 21, minute: 4, second: 13)))

        // Exact Build 40 overnight hardware snapshot: 30 prior steps + 8-step SMB at 23:59:59 Dec 22.
        // 0x26 reports 31 on Dec 22 and 7 on Dec 23.
        let rowsDec23 = try [
            decWire(22, 23, 59, 8, index: 0),
            decWire(22, 23, 49, 4, index: 1),
            decWire(22, 21, 54, 10, index: 2),
            decWire(22, 21, 44, 10, index: 3),
            decWire(22, 20, 44, 6, index: 4),
            decWire(30, 13, 18, 20, index: 5, month: 11),
        ]
        // Seed a stale Build 40 mismatch (1s before the fresh recovery read) and verify Build 42 clears it automatically.
        try journal.recordCounterMismatch(PumpCounterMismatch(
            observedAt: readDec23.addingTimeInterval(-1), pumpTime: dec23Day.addingTimeInterval(240),
            day: dec23Day, fieldSteps: 7, residualSteps: 7))
        XCTAssertNotNil(journal.snapshot.counterMismatch)

        let anchorDec23 = try decAnchor(days: [(12, 23, 7), (12, 22, 31)], clockDay: 23, clockHour: 0, clockMinute: 4, at: readDec23)
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(rowsDec23, full: true, at: readDec23)
            try journal.settleDailyBoluses(anchorDec23, completeAt: readDec23, quietBolusStatus: true)
        }
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        try journal.finishPicture(at: readDec23)
        XCTAssertNil(journal.snapshot.counterMismatch)
        XCTAssertFalse(journal.snapshot.historyIssues.contains { $0.kind == .counterMismatch })
        XCTAssertNotNil(journal.snapshot.lastReconciledAt)
        XCTAssertEqual(journal.snapshot.dailyBolusPicture?.effectiveSpilloverSteps, 7)
        let dec22Events = journal.snapshot.events.filter { $0.kind == .bolus && $0.startDate >= dec23Day.addingTimeInterval(-86400 - 3 * 3600) }
        XCTAssertEqual(dec22Events.compactMap(\.deliveredSteps).reduce(0, +), 38)

        // Subsequent 4-step bolus on Dec 23: todayField = 11 (7 spillover + 4 archive).
        let readDec23Later = readDec23.addingTimeInterval(600)
        let rowsDec23Later = try [decWire(23, 0, 10, 4, index: 0)] + rowsDec23.enumerated().map { idx, _ in
            try decWire(idx == 5 ? 30 : 22,
                        idx == 0 ? 23 : idx == 1 ? 23 : idx == 2 ? 21 : idx == 3 ? 21 : idx == 4 ? 20 : 13,
                        idx == 0 ? 59 : idx == 1 ? 49 : idx == 2 ? 54 : idx == 3 ? 44 : idx == 4 ? 44 : 18,
                        idx == 0 ? 8 : idx == 1 ? 4 : idx == 2 ? 10 : idx == 3 ? 10 : idx == 4 ? 6 : 20,
                        index: UInt8(idx + 1),
                        month: idx == 5 ? 11 : 12)
        }
        let anchorDec23Later = try decAnchor(days: [(12, 23, 11), (12, 22, 31)], clockDay: 23, clockHour: 0, clockMinute: 14, at: readDec23Later)
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(rowsDec23Later, full: true, at: readDec23Later)
            try journal.settleDailyBoluses(anchorDec23Later, completeAt: readDec23Later, quietBolusStatus: true)
        }
        XCTAssertNil(journal.snapshot.counterMismatch)

        // Unacknowledged bolus on Dec 23 with unchanged field (11 = 4 archive + 7 spillover) must settle as .notExecuted.
        let unackSent = readDec23Later.addingTimeInterval(60)
        let unackOp = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 8),
                                          at: unackSent, pumpTime: unackSent, automatic: true, id: "unack-dec23")
        try journal.markTransmissionStarted(unackOp.id, at: unackSent)
        try journal.markUncertain(unackOp.id, reason: "No ACK")
        let readAfterWindow = unackSent.addingTimeInterval(180)
        let anchorAfterWindow = try decAnchor(days: [(12, 23, 11), (12, 22, 31)], clockDay: 23, clockHour: 0, clockMinute: 18, at: readAfterWindow)
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(rowsDec23Later, full: true, at: readAfterWindow)
            try journal.settleDailyBoluses(anchorAfterWindow, completeAt: readAfterWindow, quietBolusStatus: true)
        }
        XCTAssertEqual(journal.operation(unackOp.id)?.phase, .notExecuted)
        XCTAssertNil(journal.operation(unackOp.id)?.confirmedSteps)

        // Roll over to Dec 24: today=0, yesterday(Dec 23)=11, dayBefore(Dec 22)=31.
        let readDec24 = try XCTUnwrap(cal.date(from: .init(year: 2026, month: 12, day: 23, hour: 21, minute: 5, second: 0)))
        let anchorDec24 = try decAnchor(days: [(12, 24, 0), (12, 23, 11), (12, 22, 31)], clockDay: 24, clockHour: 0, clockMinute: 5, at: readDec24)
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(rowsDec23Later, full: true, at: readDec24)
            try journal.settleDailyBoluses(anchorDec24, completeAt: readDec24, quietBolusStatus: true)
        }
        XCTAssertNil(journal.snapshot.counterMismatch)
        XCTAssertEqual(journal.snapshot.dailyBolusPicture?.effectiveSpilloverSteps, 0)
    }

    func testMidnightSpilloverRejectsUnexplainedExcessWithoutMidnightBolus() throws {
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        func decWire(_ day: UInt8, _ hour: UInt8, _ minute: UInt8, _ steps: UInt8,
                     index: UInt8, month: UInt8 = 12) throws -> WalnutBolusRecord {
            try WalnutBolusRecord.decode(.init(type: 0xAA, commandID: 0xA3,
                payload: [0x01, index, 26, month, day, hour, minute, 59, steps, 0, steps, 0, 0, 0, 0, 0]))
        }
        func decAnchor(todayBolus: UInt8, prevBolus: UInt8, at: Date) throws -> PumpDailyCounterAnchor {
            func frame(_ bytes: [UInt8]) -> ReceivedFrame { .init(type: 0xAA, commandID: 0xA3, payload: bytes) }
            let version = try WalnutVersion.decode(frame([0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
            let stats = try [
                WalnutDailyStatistics.decode(frame([0x26, 0, todayBolus, 0, 4, 0, 0, 0, 26, 12, 23, 0]), version: version),
                WalnutDailyStatistics.decode(frame([0x26, 1, prevBolus, 0, 4, 0, 0, 0, 26, 12, 22, 0]), version: version),
            ]
            var status = [UInt8](repeating: 0, count: 90)
            status[18] = todayBolus + 4
            status.replaceSubrange(46..<52, with: [26, 12, 23, 0, 4, 0])
            return try XCTUnwrap(PumpDailyCounterAnchor(days: stats, status: try WalnutStatus.decode(frame(status)), capturedAt: at))
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        let readAt = try XCTUnwrap(cal.date(from: .init(year: 2026, month: 12, day: 22, hour: 21, minute: 4, second: 13)))

        let noMidnightRows = try [
            decWire(22, 21, 54, 30, index: 0),
            decWire(30, 13, 18, 20, index: 1, month: 11),
        ]
        let withMidnightRows = try [
            decWire(22, 23, 59, 8, index: 0),
            decWire(22, 21, 54, 30, index: 1),
            decWire(30, 13, 18, 20, index: 2, month: 11),
        ]

        let cases: [(String, [WalnutBolusRecord], UInt8, UInt8, Int)] = [
            ("no-midnight-bolus", noMidnightRows, 7, 23, 7),
            ("no-prev-deficit", withMidnightRows, 7, 38, 7),
            ("excess-beyond-spillover", withMidnightRows, 11, 31, 4),
            ("day-flicker-exceeds-capacity", withMidnightRows, 7, 0, 7),
        ]

        for (label, rows, todayField, prevField, expectedResidual) in cases {
            let store = try PumpStore(file: folder.appendingPathComponent("\(label).json"), deviceID: "test", timeZoneIdentifier: "UTC")
            let anchor = try decAnchor(todayBolus: todayField, prevBolus: prevField, at: readAt)
            try store.ingestBolusJournal(rows, full: true, at: readAt)
            do {
                try store.settleDailyBoluses(anchor, completeAt: readAt, quietBolusStatus: true)
                XCTFail("\(label): expected PumpCounterMismatch")
            } catch let mismatch as PumpCounterMismatch {
                XCTAssertEqual(mismatch.residualSteps, expectedResidual, label)
            }
        }
    }

    private func wire(_ minute: UInt8, _ steps: UInt8, position: UInt8 = 59,
                      object: UInt8 = 0x01, index: UInt8 = 0, hour: UInt8 = 13, day: UInt8 = 30) throws -> WalnutBolusRecord {
        try WalnutBolusRecord.decode(.init(type: 0xAA, commandID: 0xA3,
            payload: [object, index, 26, 11, day, hour, minute, position, steps, 0, steps, 0, 0, 0, 0, 0]))
    }

    private func dailyAnchor(bolus: UInt8, at time: Date, previous: UInt8 = 40) throws -> PumpDailyCounterAnchor {
        func frame(_ bytes: [UInt8]) -> ReceivedFrame { .init(type: 0xAA, commandID: 0xA3, payload: bytes) }
        let version = try WalnutVersion.decode(frame([0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
        let rows = try [[0x26, 0, bolus, 0, 4, 0, 0, 0, 26, 11, 30, 0], [0x26, 1, previous, 0, 4, 0, 0, 0, 26, 11, 29, 0]].map {
            try WalnutDailyStatistics.decode(frame($0), version: version)
        }
        var status = [UInt8](repeating: 0, count: 90)
        status[18] = bolus + 4
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: time)
        status.replaceSubrange(46..<52, with: [
            UInt8(components.year! - 2000), UInt8(components.month!), UInt8(components.day!),
            UInt8(components.hour!), UInt8(components.minute!), UInt8(components.second!),
        ])
        return try XCTUnwrap(PumpDailyCounterAnchor(days: rows, status: try WalnutStatus.decode(frame(status)), capturedAt: time))
    }

    func testLateBolusPairReusesCounterEventAndKeepsBothDeliveries() throws {
        let cases: [(UInt8, UInt8, Bool?, UInt8)] = [
            (10, 11, true, 8), (10, 12, true, 8), (10, 13, true, 8),
            (10, 12, false, 8), (10, 12, nil, 8), (10, 12, nil, 2),
            (11, 12, true, 8), (11, 12, false, 8), (11, 12, nil, 8)
        ]
        for (index, item) in cases.enumerated() {
            let (firstMinute, minute, secondAck, delivered) = item
            let store = try PumpStore(file: folder.appendingPathComponent("late-\(index).json"), deviceID: "test", timeZoneIdentifier: "UTC")
            let t = try XCTUnwrap(try wire(10, 8, position: 0).pumpClock.date(in: XCTUnwrap(TimeZone(identifier: "UTC"))))
            let old = try [wire(5, 4), wire(0, 40, index: 1, hour: 18, day: 29)]
            func read(_ rows: [WalnutBolusRecord], field: UInt8, at date: Date) throws {
                let anchor = try dailyAnchor(bolus: field, at: date)
                try store.ingestBolusJournal(rows, full: true, anchor: anchor, at: date)
                try store.settleDailyBoluses(anchor, completeAt: date, quietBolusStatus: true)
                try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
            }
            func send(_ time: Date, ack: Bool = true) throws -> String {
                let op = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 8), at: time, pumpTime: time)
                try store.markTransmissionStarted(op.id, at: time)
                if ack { try store.markAccepted(op.id, at: time.addingTimeInterval(1)) }
                try store.markUncertain(op.id, reason: "lost reply")
                return op.id
            }
            try read(old, field: 4, at: t.addingTimeInterval(-60))
            let first = try send(t)
            try read(old, field: 12, at: t.addingTimeInterval(62))
            XCTAssertEqual(store.operation(first)?.confirmedSteps, 8)
            let second = try secondAck.map { try send(t.addingTimeInterval(Double(minute - 10) * 60 + 40), ack: $0) }
            let additional = try WalnutBolusRecord.decode(.init(type: 0xAA, commandID: 0xA3,
                payload: [1, 0, 26, 11, 30, 13, minute, 59, 8, 0, delivered, 0, 0, 0, 0, 0]))
            let late = try [additional, wire(firstMinute, 8, index: 1), wire(5, 4, index: 2), wire(0, 40, index: 3, hour: 18, day: 29)]
            for delay in [240.0, 300.0] {
                try read(late, field: 12 + delivered, at: t.addingTimeInterval(delay))
                let boluses = store.snapshot.events.filter { $0.kind == .bolus && $0.startDate >= t.addingTimeInterval(-600) }
                XCTAssertEqual(boluses.compactMap(\.deliveredSteps).sorted(), [4, 8, Int(delivered)].sorted())
                XCTAssertNotNil(store.operation(first)?.historyKey)
                if let second {
                    XCTAssertNotNil(store.operation(second)?.historyKey)
                    XCTAssertNotEqual(store.operation(first)?.historyKey, store.operation(second)?.historyKey)
                }
                if delivered == 8 { XCTAssertFalse(store.snapshot.hasUncertainDelivery) }
            }
        }
    }

    func testCrashBeforeBolusWriteReceiptKeepsFullSettlementWindow() throws {
        let store = try PumpStore(file: folder.appendingPathComponent("restart-send.json"), deviceID: "test", timeZoneIdentifier: "UTC")
        let t = try XCTUnwrap(try wire(10, 8, position: 0).pumpClock.date(in: XCTUnwrap(TimeZone(identifier: "UTC"))))
        let rows = try [wire(5, 4), wire(0, 40, index: 1, hour: 18, day: 29)]
        func read(at date: Date) throws {
            let anchor = try dailyAnchor(bolus: 4, at: date)
            try store.ingestBolusJournal(rows, full: true, anchor: anchor, at: date)
            try store.settleDailyBoluses(anchor, completeAt: date, quietBolusStatus: true)
            try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
        }
        try read(at: t.addingTimeInterval(-60))
        let op = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: t, pumpTime: t)
        try store.markTransmissionStarted(op.id, at: t)
        try store.recoverAfterRestart(at: t.addingTimeInterval(5))
        try read(at: t.addingTimeInterval(106))
        XCTAssertEqual(store.operation(op.id)?.phase, .uncertain)
        try read(at: t.addingTimeInterval(111))
        XCTAssertEqual(store.operation(op.id)?.phase, .notExecuted)
    }

    func testBuild43MultiDayMismatchesAndBrokenCellSpilloverAndLatestPossibleSend() throws {
        let baseDay = Date(timeIntervalSinceReferenceDate: 819_676_800) // 2026-12-23 00:00 UTC
        func frame(_ bytes: [UInt8]) -> ReceivedFrame { .init(type: 0xAA, commandID: 0xA3, payload: bytes) }
        let version = try WalnutVersion.decode(frame([0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
        func rows(_ list: [(UInt8, UInt8, UInt8, UInt8)], pos: UInt8 = 59) throws -> [WalnutBolusRecord] {
            try list.enumerated().map { idx, item in
                try WalnutBolusRecord.decode(frame([0x01, UInt8(idx), 26, 12, item.0, item.1, item.2, pos, item.3, 0, item.3, 0, 0, 0, 0, 0]))
            }
        }
        func makeAnchor(_ day: UInt8, _ h: UInt8, _ m: UInt8, _ fields: [UInt8], _ at: Date) throws -> PumpDailyCounterAnchor {
            let stats = try fields.enumerated().map { idx, val in
                try WalnutDailyStatistics.decode(frame([0x26, UInt8(idx), val, 0, 4, 0, 0, 0, 26, 12, day - UInt8(idx), 0]), version: version)
            }
            var status = [UInt8](repeating: 0, count: 90)
            status[18] = fields[0] + 4
            status.replaceSubrange(46..<52, with: [26, 12, day, h, m, 0])
            return try XCTUnwrap(PumpDailyCounterAnchor(days: stats, status: try WalnutStatus.decode(frame(status)), capturedAt: at))
        }

        // 1. Multi-day unresolved counter mismatches must preserve the earlier day's hold even after today's mismatch resolves.
        let store = try PumpStore(file: folder.appendingPathComponent("b43-multimark.json"), deviceID: "test", timeZoneIdentifier: "UTC")
        let priorRows = try rows([(22, 12, 0, 4), (21, 12, 0, 1)])
        let a0 = try makeAnchor(23, 0, 1, [0, 4, 1], baseDay.addingTimeInterval(60))
        try store.ingestBolusJournal(priorRows, full: true, anchor: a0, at: a0.capturedAt)
        try store.settleDailyBoluses(a0, completeAt: a0.capturedAt, deferExactBasal: true, quietBolusStatus: true)
        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))

        let a1 = try makeAnchor(23, 0, 4, [7, 4, 1], baseDay.addingTimeInterval(240))
        try store.ingestBolusJournal(priorRows, full: true, anchor: a1, at: a1.capturedAt)
        XCTAssertThrowsError(try store.settleDailyBoluses(a1, completeAt: a1.capturedAt, deferExactBasal: true, quietBolusStatus: true)) { err in
            if let mismatch = err as? PumpCounterMismatch { try? store.recordCounterMismatch(mismatch) }
        }
        XCTAssertEqual(store.snapshot.counterMismatch?.fieldSteps, 7)

        // Later cell on the same day (00:10 > 00:04) must NOT clear an earlier 00:04 mismatch when field stayed 7.
        let lateSameSize = try rows([(23, 0, 10, 7), (22, 12, 0, 4), (21, 12, 0, 1)])
        let aLate = try makeAnchor(23, 0, 14, [7, 4, 1], baseDay.addingTimeInterval(840))
        try store.ingestBolusJournal(lateSameSize, full: true, anchor: aLate, at: aLate.capturedAt)
        XCTAssertThrowsError(try store.settleDailyBoluses(aLate, completeAt: aLate.capturedAt, deferExactBasal: true, quietBolusStatus: true))
        XCTAssertNotNil(store.snapshot.counterMismatch)

        // 2. Conservative upper send bound (recordLatestPossibleSend) keeps unacknowledged bolus uncertain until window after physical write.
        let delayStore = try PumpStore(file: folder.appendingPathComponent("b43-sendbound.json"), deviceID: "test", timeZoneIdentifier: "UTC")
        let t = baseDay.addingTimeInterval(47_400)
        let baseRows = try rows([(23, 13, 5, 4), (22, 18, 0, 8)])
        let pre = try makeAnchor(23, 13, 9, [4, 8], t.addingTimeInterval(-60))
        try delayStore.ingestBolusJournal(baseRows, full: true, anchor: pre, at: pre.capturedAt)
        try delayStore.settleDailyBoluses(pre, completeAt: pre.capturedAt, deferExactBasal: true, quietBolusStatus: true)
        try delayStore.acknowledgeEvents(delayStore.pendingEvents().map(\.receipt))

        let op = try delayStore.prepare(kind: .bolus, parameters: .init(requestedSteps: 8), at: t, pumpTime: t, automatic: true)
        try delayStore.markTransmissionStarted(op.id, at: t)
        let physicalSend = t.addingTimeInterval(106)
        try delayStore.recordLatestPossibleSend(op.id, at: physicalSend)
        try delayStore.markUncertain(op.id, reason: "transport timeout")

        let earlyRead = try makeAnchor(23, 13, 11, [4, 8], physicalSend.addingTimeInterval(4))
        try delayStore.ingestBolusJournal(baseRows, full: true, anchor: earlyRead, at: earlyRead.capturedAt)
        try delayStore.settleDailyBoluses(earlyRead, completeAt: earlyRead.capturedAt, deferExactBasal: true, quietBolusStatus: true)
        XCTAssertEqual(delayStore.operation(op.id)?.phase, .uncertain,
                       "4s after latestPossibleSendAt must remain uncertain even 110s after markTransmissionStarted")

        let settledRead = try makeAnchor(23, 13, 13, [4, 8], physicalSend.addingTimeInterval(110))
        try delayStore.ingestBolusJournal(baseRows, full: true, anchor: settledRead, at: settledRead.capturedAt)
        try delayStore.settleDailyBoluses(settledRead, completeAt: settledRead.capturedAt, deferExactBasal: true, quietBolusStatus: true)
        XCTAssertEqual(delayStore.operation(op.id)?.phase, .notExecuted)
    }
}
