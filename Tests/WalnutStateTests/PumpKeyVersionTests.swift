// SPDX-License-Identifier: MIT
import Foundation
@testable import WalnutState
import XCTest

final class PumpKeyVersionTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var file: URL { directory.appendingPathComponent("keys.json") }
    private let device = "synthetic-versions"
    private let origin = Date(timeIntervalSince1970: 1_790_000_000)

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func open() throws -> PumpStore {
        try PumpStore(file: file, deviceID: device, timeZoneIdentifier: "UTC", recoverOnLoad: false)
    }

    private func makeVersions() throws -> PumpStoreSnapshot {
        let store = try open()
        var keys = Array(repeating: "first", count: 2048)
        try store.reconcilePicture {
            for i in 0...68 {
                switch i {
                case 0: break
                case 66: keys.reverse()
                case 67: keys = ["e\u{301}", "z", "", "a", "z"]
                case 68: keys[0] = "\u{E9}"
                default:
                    let offset = [keys.count, 0, keys.count / 2][i % 3]
                    keys.insert(i.isMultiple(of: 5) ? "repeat" : "key-\(i)", at: offset)
                }
                let op = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 8),
                    at: origin, pumpTime: origin, baselineBolusKeys: keys,
                    baselineTempBasalKeys: ["e\u{301}", "x", "x"], id: "op-\(i)")
                if i < 68 { try store.markNotSent(op.id) }
                else {
                    try store.markTransmissionStarted(op.id, at: origin)
                    try store.markUncertain(op.id, reason: "disconnect")
                }
            }
        }
        return store.snapshot
    }

    func testReverseAccessCheckpointsSharingOrderAndCopyIsolation() throws {
        let expected = try makeVersions()
        let store = try open()
        XCTAssertEqual(store.snapshot, expected)
        XCTAssertEqual(store.snapshot.pendingOperations.map(\.id), ["op-68"])
        let rows = store.snapshot.operations
        XCTAssertTrue(rows[0].tempBasalVersion === rows[68].tempBasalVersion)
        for i in [31, 32, 33, 65] {
            XCTAssertEqual(rows[i].bolusVersion.depth, i % 32)
            if i.isMultiple(of: 32) { XCTAssertNil(rows[i].bolusVersion.parent) }
            else { XCTAssertTrue(rows[i].bolusVersion.parent === rows[i-1].bolusVersion) }
        }
        for i in rows.indices.reversed() {
            let actual = try XCTUnwrap(store.operation("op-\(i)"))
            let reference = expected.operations[i].baselineBolusKeys
            XCTAssertEqual(actual.baselineBolusKeys.map { Array($0.utf8) }, reference.map { Array($0.utf8) })
            for key in ["e\u{301}", "\u{E9}", "repeat", "key-1", "key-65", "absent", ""] {
                XCTAssertEqual(actual.bolusVersion.contains(key), reference.contains(key))
                XCTAssertEqual(actual.tempBasalVersion.contains(key), actual.baselineTempBasalKeys.contains(key))
            }
        }
        XCTAssertFalse(rows[67].bolusVersion === rows[68].bolusVersion)
        var copy = rows[33]
        copy.baselineBolusKeys[0] = "changed"
        XCTAssertNotEqual(copy.baselineBolusKeys, rows[33].baselineBolusKeys)
        XCTAssertEqual(store.snapshot, expected)
        let late = PumpBolusEvidence(rawClockKey: "later", date: origin, requestedSteps: 8,
                                     deliveredSteps: 8, finality: .completed)
        for _ in 0..<2 {
            try store.ingestBoluses([late], receivedAt: origin.addingTimeInterval(320), fullHistory: true)
        }
        let reopened = try open()
        XCTAssertEqual(reopened.operation("op-68")?.phase, .confirmed)
        XCTAssertEqual(reopened.operation("op-68")?.historyKey, late.key)
        XCTAssertEqual(reopened.snapshot.events.count, 1)
        XCTAssertEqual(reopened.pendingEvents().map(\.receipt), store.pendingEvents().map(\.receipt))
    }

    func testBoundTempBasalsSurviveBaselineBudgetAndReplay() throws {
        try exerciseBaselineBudget(count: 4096, interleaving: .none)
    }

    func testMixedTempBasalsAndCancellationsDoNotFragmentVersionChains() throws {
        try exerciseBaselineBudget(count: 2508, interleaving: .cancellation)
    }

    func testSuspensionAndResumeEveryTwentyTempBasalsDoNotBlockCompaction() throws {
        // 8,386,960 shared references fit v2. The next 3,905 exceed its 8 Mi-key budget.
        try exerciseBaselineBudget(count: 3905, interleaving: .suspension)
    }

    func testCounterEventRetainsRevisionUntilLateArchiveAfterRetention() throws {
        var source = try open().snapshot
        let day = Date(timeIntervalSince1970: floor(origin.timeIntervalSince1970 / 86400) * 86400)
        var op = PumpOperation(id: "counter", kind: .bolus, parameters: .init(requestedSteps: 8),
            createdAt: origin, pumpTime: origin, baselineBolusKeys: ["earlier"], baselineTempBasalKeys: [],
            targetOperationID: nil, automatic: true, phase: .confirmed, clockEpoch: source.clockEpoch)
        op.sentAt = origin
        op.acceptedAt = origin
        op.completedAt = origin.addingTimeInterval(120)
        op.counterConfirmedDay = day
        op.confirmedSteps = 4
        source.operations.append(op)
        let id = "apex:\(device):op:\(op.id)"
        var provisional = PumpEvent(id: id, revision: 3, kind: .bolus, startDate: origin, endDate: origin,
            valueSteps: 8, deliveredSteps: 4, automatic: true)
        provisional.counterAssigned = true
        source.events = [provisional, PumpEvent(id: "obsolete", kind: .resume,
            startDate: origin, endDate: origin, valueSteps: 0)]
        let store = try PumpStore(file: file, snapshot: source)
        let later = origin.addingTimeInterval(100 * 86400)
        try store.finishPicture(at: later)
        let reopened = try open()
        XCTAssertEqual(reopened.operation(op.id), op)
        XCTAssertEqual(reopened.snapshot.events, [provisional])
        XCTAssertTrue(reopened.pendingEvents().isEmpty)
        let row = PumpBolusEvidence(rawClockKey: "late", date: origin, requestedSteps: 8,
            deliveredSteps: 8, finality: .completed)
        try reopened.ingestBoluses([row], receivedAt: later, fullHistory: true)
        let corrected = try open()
        XCTAssertNil(corrected.operation(op.id)?.counterConfirmedDay)
        XCTAssertEqual(corrected.operation(op.id)?.historyKey, row.key)
        XCTAssertEqual(corrected.operation(op.id)?.confirmedSteps, 8)
        XCTAssertEqual(corrected.pendingEvents().map(\.receipt), [.init(id: id, revision: 4)])
        try corrected.acknowledgeEvents([.init(id: id, revision: 3)])
        XCTAssertEqual(try open().pendingEvents().map(\.receipt), [.init(id: id, revision: 4)])
    }

    func testInterleavedPublishedBolusesDoNotPreventJournalCompaction() throws {
        var source = try open().snapshot
        var basalKeys = [String](), bolusKeys = [String]()
        for index in 0..<4096 {
            let at = origin.addingTimeInterval(Double(index * 1800))
            let bolus = index % 16 == 15
            let end = at.addingTimeInterval(bolus ? 30 : 1800)
            var op = PumpOperation(id: "mix-\(index)", kind: bolus ? .bolus : .tempBasal,
                parameters: bolus ? .init(requestedSteps: 8) : .init(rateSteps: 12, durationSeconds: 1800),
                createdAt: at, baselineBolusKeys: bolusKeys, baselineTempBasalKeys: basalKeys,
                targetOperationID: nil, automatic: true, phase: .confirmed)
            op.sentAt = at
            op.acceptedAt = at
            op.completedAt = end
            op.confirmedSteps = bolus ? 8 : 6
            op.shareBaselines(after: source.operations.last)
            let clock = String(format: "m%05d", index)
            let id = "apex:\(device):op:\(op.id)"
            let identity: String
            if bolus {
                // Each exception sits between long eligible runs, so a missing guard would clear it.
                // 255: only the event delivery differs; 767: only the operation delivery;
                // 895: only the event request. Keep the other two comparisons equal.
                if index == 255 { op.confirmedSteps = 5 }
                if index == 767 { op.confirmedSteps = 7 }
                var row = PumpBolusEvidence(rawClockKey: clock, date: at, requestedSteps: 8,
                                            deliveredSteps: index == 255 ? 5 : 8,
                                            finality: index == 383 ? .unknown : .completed)
                if index == 511 { row.counterAssigned = true }
                if index == 639 { source.ambiguousBoluses.append(row) }
                source.boluses.append(row)
                bolusKeys.append(row.key)
                op.historyKey = row.key
                identity = "bolus:\(row.key)"
            } else {
                let row = PumpTempBasalEvidence(rawClockKey: clock, startDate: at, plannedDuration: 1800,
                    rateSteps: 12, deliveredSteps: 6, actualEndDate: end, finality: .completed)
                source.tempBasals.append(row)
                basalKeys.append(row.key)
                op.historyKey = row.key
                identity = "tbr:\(row.key)"
            }
            source.operations.append(op)
            source.historyEventIDs[identity] = id
            source.historyEpochs[identity] = 0
            source.events.append(PumpEvent(id: id, kind: bolus ? .bolus : .tempBasal,
                startDate: at, endDate: end, valueSteps: index == 895 ? 9 : (bolus ? 8 : 12),
                deliveredSteps: bolus ? 8 : 6,
                isMutable: false, automatic: true))
        }
        source.outbox = [.init(event: source.events[127])]
        let store = try PumpStore(file: file, snapshot: source)
        let next = origin.addingTimeInterval(4096 * 1800)
        let pending = try store.prepare(kind: .tempBasal, parameters: .init(rateSteps: 12, durationSeconds: 1800), at: next)
        let reopened = try open()
        XCTAssertEqual(reopened.snapshot.events, source.events)
        XCTAssertEqual(reopened.snapshot.historyEventIDs, source.historyEventIDs)
        XCTAssertEqual(reopened.pendingEvents(), source.outbox)
        for index in [127, 255, 383, 511, 639, 767, 895] {
            XCTAssertTrue(reopened.operation("mix-\(index)") == source.operations[index], "protected mix-\(index)")
            XCTAssertEqual(reopened.operation("mix-\(index + 1)")?.baselineTempBasalKeys, [])
        }
        let compacted = try XCTUnwrap(reopened.operation("mix-31"))
        XCTAssertFalse(source.operations[31].baselineBolusKeys.isEmpty)
        XCTAssertTrue(compacted.baselineBolusKeys.isEmpty)
        XCTAssertTrue(compacted.baselineTempBasalKeys.isEmpty)
        XCTAssertEqual(compacted.confirmedSteps, 8)
        XCTAssertEqual(compacted.historyKey, source.operations[31].historyKey)
        XCTAssertEqual(reopened.operation("mix-15")?.historyKey, source.operations[15].historyKey)
        XCTAssertEqual(reopened.operation(pending.id)?.baselineBolusKeys, bolusKeys)
        XCTAssertEqual(reopened.operation(pending.id)?.baselineTempBasalKeys, basalKeys)
    }

    func testRetentionPreservesQueuedHistoryIdentityUntilExactAcknowledgement() throws {
        let store = try open()
        let next = origin.addingTimeInterval(1800)
        let later = origin.addingTimeInterval(100 * 86400)
        let basal = PumpTempBasalEvidence(rawClockKey: "old-tbr", startDate: origin, plannedDuration: 1800,
            rateSteps: 12, deliveredSteps: 6, actualEndDate: next, finality: .completed)
        let bolus = PumpBolusEvidence(rawClockKey: "old-bolus", date: next, requestedSteps: 8,
            deliveredSteps: 8, finality: .completed)
        try store.reconcilePicture {
            try store.prepare(kind: .tempBasal, parameters: .init(rateSteps: 12, durationSeconds: 1800),
                              at: origin, automatic: true, id: "old-tbr")
            try store.markTransmissionStarted("old-tbr", at: origin)
            try store.ingestTempBasals([basal], receivedAt: next)
            try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 8),
                              at: next, automatic: true, id: "old-bolus")
            try store.markTransmissionStarted("old-bolus", at: next)
            try store.ingestBoluses([bolus], receivedAt: next.addingTimeInterval(30), fullHistory: true)
        }
        let queued = store.pendingEvents()
        XCTAssertEqual(queued.count, 2)
        let identities = store.snapshot.historyEventIDs
        XCTAssertEqual(Set(identities.values), Set(queued.map(\.event.id)))
        let recent = (1...64).map { i in
            let end = later.addingTimeInterval(Double(i - 64) * 1800)
            return PumpTempBasalEvidence(rawClockKey: "new-\(i)", startDate: end.addingTimeInterval(-1800),
                plannedDuration: 1800, rateSteps: 12, deliveredSteps: 6, actualEndDate: end, finality: .completed)
        }
        try store.reconcilePicture {
            try store.ingestTempBasals(recent, receivedAt: later)
            try store.ingestBolusJournal([], full: true, at: later)
            try store.finishPicture(at: later)
            try store.acknowledgeEvents(store.pendingEvents().dropFirst(2).map(\.receipt))
        }
        let reopened = try open()
        XCTAssertNotNil(reopened.snapshot.bolusCells)
        XCTAssertEqual(reopened.pendingEvents(), queued)
        for (key, id) in identities {
            XCTAssertEqual(reopened.snapshot.historyEventIDs[key], id)
            XCTAssertEqual(reopened.snapshot.historyEpochs[key], 0)
        }
        try reopened.reconcilePicture {
            try reopened.acknowledgeEvents(queued.map { .init(id: $0.event.id, revision: $0.event.revision - 1) })
            try reopened.ingestTempBasals([basal], receivedAt: later)
            try reopened.ingestBoluses([bolus], receivedAt: later, fullHistory: true)
        }
        XCTAssertEqual(reopened.pendingEvents().map(\.receipt), queued.map(\.receipt))
        try reopened.acknowledgeEvents(queued.map(\.receipt))
        let final = try open()
        XCTAssertTrue(final.pendingEvents().isEmpty)
        XCTAssertEqual(final.snapshot.events.count, recent.count)
        XCTAssertTrue(final.snapshot.operations.isEmpty)
        for key in identities.keys {
            XCTAssertNil(final.snapshot.historyEventIDs[key])
            XCTAssertNil(final.snapshot.historyEpochs[key])
        }
    }

    func testRollingRetentionCompactsCheckpointsBeforeLogicalLimit() throws {
        try exerciseRollingRetention()
    }

    func testRollingRetentionCompactsShortRunsSeparatedByNotSent() throws {
        try exerciseRollingRetention(notSentEvery: 24)
    }

    func testRollingRetentionCompactsSevenCheckpointsBetweenNotSent() throws {
        try exerciseRollingRetention(notSentEvery: 8)
    }

    func testRollingRetentionCompactsAlternatingIndependentCheckpoints() throws {
        try exerciseRollingRetention(notSentEvery: 2)
    }

    func testRollingRetentionPreservesSharedBolusKeysWhileFreeingBasalCheckpoints() throws {
        let boluses = (0..<1000).map { String(format: "%012x:8:0", $0) }
        try exerciseRollingRetention(notSentEvery: 2, boluses: boluses)
    }

    private func exerciseRollingRetention(notSentEvery: Int? = nil, boluses: [String] = []) throws {
        // After 95 days, each new half-hour TBR ages one out. Replacing the first
        // key and adding one at the end forces a literal in both journal formats.
        let width = 95 * 48 + 1
        let count = boluses.isEmpty ? 317 : 220
        let finalCount = boluses.isEmpty ? 320 : 280
        var source = try open().snapshot
        let keys = (0..<(width + 320)).map { String(format: "%012x:12:1800", $0) }
        for i in 0..<count {
            let at = origin.addingTimeInterval(Double(width + i) * 1800)
            let end = at.addingTimeInterval(1800)
            let row = PumpTempBasalEvidence(rawClockKey: String(format: "%012x", width + i),
                startDate: at, plannedDuration: 1800, rateSteps: 12, deliveredSteps: 6,
                actualEndDate: end, finality: .completed)
            // One short run only inserts keys, so clearing it would break
            // sharing without freeing any full checkpoints inside the run.
            let first = notSentEvery == 24 && (24..<47).contains(i) ? 24 : i
            var window = Array(keys[first..<(i + width)])
            if notSentEvery == 2, i == 5 || i == 9 || i == 13 {
                // Keep one shared prefix, one shared suffix and a full reuse.
                // Dropping their predecessors would force fresh checkpoints.
                window = Array(keys[(i - 1)..<(i + width - 1)])
                if i == 5 { window[width - 1] = keys[i + width - 1] }
                if i == 9 { window[0] = keys[i - 2] }
            }
            var op = PumpOperation(id: "rolling-\(i)", kind: .tempBasal,
                parameters: .init(rateSteps: 12, durationSeconds: 1800), createdAt: at,
                baselineBolusKeys: boluses, baselineTempBasalKeys: window,
                targetOperationID: nil, automatic: true, phase: .confirmed)
            op.shareBaselines(after: source.operations.last)
            if let notSentEvery, (i + 1).isMultiple(of: notSentEvery) {
                op.phase = .notSent
                source.operations.append(op)
                continue
            }
            op.sentAt = at
            op.completedAt = end
            op.confirmedSteps = 6
            op.historyKey = row.key
            source.operations.append(op)
            source.tempBasals.append(row)
            let id = "apex:\(device):op:\(op.id)"
            source.historyEventIDs["tbr:\(row.key)"] = id
            source.historyEpochs["tbr:\(row.key)"] = 0
            source.events.append(PumpEvent(id: id, kind: .tempBasal, startDate: at, endDate: end,
                valueSteps: 12, deliveredSteps: 6, automatic: true))
        }
        let store = try PumpStore(file: file, snapshot: source)
        func prepare(_ i: Int) throws -> PumpOperation {
            try store.prepare(kind: .tempBasal, parameters: .init(rateSteps: 12, durationSeconds: 1800),
                at: origin.addingTimeInterval(Double(width + i) * 1800),
                baselineBolusKeys: boluses, baselineTempBasalKeys: Array(keys[i..<(i + width)]), id: "rolling-\(i)")
        }
        var pending = try prepare(count)
        if notSentEvery != nil {
            try store.reconcilePicture {
                for i in (count + 1)..<finalCount {
                    try store.markNotSent(pending.id)
                    pending = try prepare(i)
                }
            }
        }
        let reopened = try open()
        XCTAssertEqual(reopened.operation("rolling-0")?.tempBasalVersion.count, 0)
        XCTAssertEqual(reopened.operation("rolling-48")?.tempBasalVersion.count, 0)
        if notSentEvery != nil { XCTAssertEqual(reopened.snapshot.operations.count, finalCount) }
        if notSentEvery == 24 {
            XCTAssertTrue(reopened.snapshot.operations[24..<47].elementsEqual(source.operations[24..<47]))
        }
        if notSentEvery == 2 {
            for i in [4, 8, 12] {
                XCTAssertTrue(reopened.operation("rolling-\(i)") == source.operations[i])
            }
        }
        for op in source.operations where op.phase == .notSent {
            XCTAssertTrue(reopened.operation(op.id) == op, "protected \(op.id)")
        }
        if !boluses.isEmpty {
            XCTAssertTrue(reopened.snapshot.operations.allSatisfy { $0.baselineBolusKeys == boluses })
        }
        let protectedCount = 64 - (notSentEvery != nil ? finalCount - count : 1)
        XCTAssertTrue(reopened.snapshot.operations.prefix(count).suffix(protectedCount)
            .elementsEqual(source.operations.suffix(protectedCount)))
        XCTAssertTrue(reopened.operation("rolling-\(count - 1)") == source.operations.last)
        XCTAssertTrue(reopened.operation(pending.id) == pending)
        XCTAssertEqual(reopened.snapshot.historyEventIDs, source.historyEventIDs)
    }

    // Build the settled stretches in batches. The boundary operations, restart,
    // interrupted write, replay and acknowledgement use the real store.
    private func appendSettledHistory(_ source: inout PumpStoreSnapshot, endingAt stop: Date,
                                      batch: Int, count: Int, spacing: TimeInterval) {
        var basal = PumpKeyVersion(literal: source.knownTempBasalKeys)
        var bolus = PumpKeyVersion(literal: source.knownBolusKeys)
        func appending(_ key: String, to version: PumpKeyVersion) -> PumpKeyVersion {
            PumpKeyVersion(adding: key, at: version.count, after: version) ??
                PumpKeyVersion(literal: version.keys + [key])
        }
        for i in 0..<count {
            let at = stop.addingTimeInterval(-Double(count - i) * spacing)
            let clock = String(format: "%012x", Int(at.timeIntervalSince1970))
            let isBolus = i.isMultiple(of: 8)
            let automatic = !isBolus || i.isMultiple(of: 16)
            let interrupted = i.isMultiple(of: 37)
            let requested = isBolus ? (automatic ? 4 : 20) : 12
            let amount = interrupted ? 2 : (isBolus ? requested : 6)
            let end = at.addingTimeInterval(isBolus ? 30 : (interrupted ? 600 : 1800))
            let finality: PumpHistoryFinality = interrupted ? .cancelled : .completed
            var op = PumpOperation(id: "span-\(batch)-\(i)", kind: isBolus ? .bolus : .tempBasal,
                parameters: isBolus ? .init(requestedSteps: requested) : .init(rateSteps: 12, durationSeconds: 1800),
                createdAt: at, baselineBolusKeys: [], baselineTempBasalKeys: [], targetOperationID: nil,
                automatic: automatic, phase: .confirmed, clockEpoch: source.clockEpoch)
            op.bolusVersion = bolus
            op.tempBasalVersion = basal
            // Bracket the 95-day cutoff with two abandoned preparations. The
            // short run between them must keep both nonempty version chains.
            if batch == 1 && (i == 272 || i == 288) {
                op.phase = .notSent
                source.operations.append(op)
                continue
            }
            op.sentAt = at
            op.completedAt = end
            op.confirmedSteps = amount
            let identity: String
            if batch == 0 && i == 120 {
                op.counterConfirmedDay = Date(timeIntervalSince1970: floor(at.timeIntervalSince1970 / 86400) * 86400)
                source.operations.append(op)
                continue
            } else if isBolus {
                let row = PumpBolusEvidence(rawClockKey: clock, date: at, requestedSteps: requested,
                    deliveredSteps: amount, finality: finality)
                source.boluses.append(row)
                op.historyKey = row.key
                identity = "bolus:\(row.key)"
                bolus = appending(row.key, to: bolus)
            } else {
                let row = PumpTempBasalEvidence(rawClockKey: clock, startDate: at, plannedDuration: 1800,
                    rateSteps: 12, deliveredSteps: amount, actualEndDate: end, finality: finality)
                source.tempBasals.append(row)
                op.historyKey = row.key
                identity = "tbr:\(row.key)"
                basal = appending(row.key, to: basal)
            }
            source.operations.append(op)
            let id = "apex:\(device):op:\(op.id)"
            source.historyEventIDs[identity] = id
            source.historyEpochs[identity] = source.clockEpoch
            source.events.append(PumpEvent(id: id, revision: 1, kind: isBolus ? .bolus : .tempBasal,
                startDate: at, endDate: end, valueSteps: requested, deliveredSteps: amount, automatic: automatic))
        }
    }

    func testJointCompactionAcrossBothDSTTransitionsAndInterruptedTransactions() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        // New York, 2026: 01:59:30 before spring forward, 23:59:30 in July,
        // and 01:59:30 before fall back. The archive covers 313 days.
        let times = [1_772_953_170, 1_783_223_970, 1_793_512_770]
        var source = try open().snapshot
        source.timeZoneIdentifier = zone.identifier
        source.bolusCells = []
        var counter: PumpOperation?
        for batch in times.indices {
            let at = Date(timeIntervalSince1970: Double(times[batch]))
            let read = at.addingTimeInterval(90)
            XCTAssertEqual(zone.secondsFromGMT(for: read) - zone.secondsFromGMT(for: at), [3600, 0, -3600][batch])
            XCTAssertEqual(calendar.isDate(at, inSameDayAs: read), batch != 1)
            let count = [3600, 1450, 2800][batch]
            appendSettledHistory(&source, endingAt: at, batch: batch, count: count, spacing: [1800, 7020, 3660][batch])
            if batch == 0 { counter = source.operations[120] }
            let store = try PumpStore(file: file, snapshot: source)
            let id = "crossing-\(batch)"
            try store.reconcilePicture {
                try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 8), at: at,
                                  pumpTime: at, automatic: batch != 1, id: id)
                try store.markTransmissionStarted(id, at: at)
            }
            XCTAssertEqual(store.operation("span-\(batch)-128")?.tempBasalVersion.count, 0)
            XCTAssertTrue(store.operation("span-\(batch)-\(count - 1)") == source.operations.last)
            XCTAssertTrue(store.operation(id)?.baselineBolusKeys == source.knownBolusKeys)
            XCTAssertTrue(store.operation(id)?.baselineTempBasalKeys == source.knownTempBasalKeys)
            if batch == 1 {
                let prior = try XCTUnwrap(store.operation("span-1-280"))
                let surviving = try XCTUnwrap(store.operation("span-1-281"))
                XCTAssertTrue(surviving.bolusVersion.parent === prior.bolusVersion)
                XCTAssertNotNil(surviving.tempBasalVersion.parent)
            }
            let row = PumpBolusEvidence(rawClockKey: String(format: "%012x", Int(at.timeIntervalSince1970)),
                date: at, requestedSteps: 8, deliveredSteps: 5, finality: .cancelled)
            func recover(_ reopened: PumpStore) throws {
                try reopened.reconcilePicture {
                    try reopened.recoverAfterRestart(at: at.addingTimeInterval(10))
                    XCTAssertEqual(reopened.operation(id)?.phase, .uncertain)
                    try reopened.ingestBoluses([row], receivedAt: read, fullHistory: true)
                    try reopened.finishPicture(at: read)
                    if batch != 1 { try reopened.advanceClockEpoch(timeZoneIdentifier: zone.identifier, at: read) }
                }
            }
            if batch != 0 {
                let injected: PumpStoreWriteStage = batch == 1 ? .afterFileSync : .afterRename
                let interrupted = try PumpStore(file: file, deviceID: device, recoverOnLoad: false) { stage in
                    if stage == injected { throw POSIXError(.EIO) }
                }
                XCTAssertThrowsError(try recover(interrupted))
                XCTAssertEqual(interrupted.isPoisoned, batch == 2)
            }
            let restarted = try open()
            if batch != 2 {
                XCTAssertTrue(restarted.snapshot == store.snapshot)
                try recover(restarted)
            }
            XCTAssertEqual(restarted.operation(id)?.phase, .confirmed)
            XCTAssertEqual(restarted.operation(id)?.confirmedSteps, 5)
            XCTAssertEqual(restarted.operation(id)?.historyKey, row.key)
            XCTAssertEqual(restarted.operation("span-0-120"), counter)
            if batch != 0 {
                XCTAssertNil(restarted.operation("span-\(batch - 1)-128"))
                XCTAssertLessThan(restarted.snapshot.operations.count, count)
            }
            if batch == 1 {
                XCTAssertNil(restarted.operation("span-1-280"))
                let surviving = try XCTUnwrap(restarted.operation("span-1-281"))
                XCTAssertTrue(surviving == store.operation(surviving.id))
                XCTAssertNil(surviving.bolusVersion.parent)
                XCTAssertNil(surviving.tempBasalVersion.parent)
            }
            let queued = restarted.pendingEvents()
            XCTAssertEqual(queued.map(\.event.id), ["apex:\(device):op:\(id)"])
            try restarted.reconcilePicture {
                try restarted.ingestBoluses([row], receivedAt: read, fullHistory: true)
                XCTAssertEqual(restarted.pendingEvents(), queued)
                try restarted.acknowledgeEvents(queued.map(\.receipt))
                try restarted.acknowledgeEvents(queued.map(\.receipt))
                try restarted.ingestBoluses([row], receivedAt: read, fullHistory: true)
            }
            let data = try Data(contentsOf: file)
            XCTAssertEqual(try object(data)["journalFormat"] as? String, PumpVersionedJournal.format)
            let durable = try open()
            XCTAssertTrue(durable.snapshot == restarted.snapshot)
            XCTAssertTrue(durable.pendingEvents().isEmpty)
            source = durable.snapshot
            print("JOINT_COMPACTION batch=\(batch) rows=\(source.operations.count) bytes=\(data.count) epoch=\(source.clockEpoch)")
        }
    }

    private enum Interleaving { case none, cancellation, suspension }

    private func exerciseBaselineBudget(count: Int, interleaving: Interleaving) throws {
        var source = try open().snapshot
        var keys = [String]()
        let spacing = interleaving == .suspension ? 360 : 300
        for index in 0..<count {
            let at = origin.addingTimeInterval(Double(index * spacing))
            let end = at.addingTimeInterval(300)
            let row = PumpTempBasalEvidence(rawClockKey: String(format: "t%05d", index), startDate: at,
                plannedDuration: 1800, rateSteps: 12, deliveredSteps: 1, actualEndDate: end, finality: .cancelled)
            var op = PumpOperation(id: "op-\(index)", kind: .tempBasal,
                parameters: .init(rateSteps: 12, durationSeconds: 1800), createdAt: at,
                baselineBolusKeys: [], baselineTempBasalKeys: keys, targetOperationID: nil,
                automatic: true, phase: .confirmed)
            op.sentAt = at
            op.acceptedAt = at
            op.completedAt = end
            op.confirmedSteps = 1
            op.historyKey = row.key
            op.shareBaselines(after: source.operations.last)
            source.operations.append(op)
            source.tempBasals.append(row)
            let id = "apex:\(device):op:\(op.id)"
            source.historyEventIDs["tbr:\(row.key)"] = id
            source.historyEpochs["tbr:\(row.key)"] = 0
            source.events.append(PumpEvent(id: id, kind: .tempBasal, startDate: at, endDate: end,
                valueSteps: 12, deliveredSteps: 1, isMutable: false, automatic: true))
            keys.append(row.key)
            if interleaving == .cancellation {
                var cancel = PumpOperation(id: "cancel-\(index)", kind: .cancelTempBasal,
                    parameters: .init(targetTempBasalKey: row.key), createdAt: end,
                    baselineBolusKeys: [], baselineTempBasalKeys: keys, targetOperationID: nil,
                    automatic: true, phase: .confirmed)
                cancel.sentAt = end
                cancel.acceptedAt = end
                cancel.completedAt = end
                cancel.shareBaselines(after: source.operations.last)
                source.operations.append(cancel)
            } else if interleaving == .suspension, (index + 1).isMultiple(of: 20) {
                for kind in [PumpOperationKind.suspend, .resume] {
                    let stamp = kind == .suspend ? end : end.addingTimeInterval(30)
                    var control = PumpOperation(id: "\(kind.rawValue)-\(index)", kind: kind, parameters: .init(),
                        createdAt: stamp, baselineBolusKeys: [], baselineTempBasalKeys: keys,
                        targetOperationID: nil, automatic: false, phase: .confirmed)
                    control.sentAt = stamp
                    control.completedAt = stamp
                    control.shareBaselines(after: source.operations.last)
                    source.operations.append(control)
                    let event = PumpEvent(id: "apex:\(device):op:\(control.id)", revision: 1,
                        kind: kind == .suspend ? .suspend : .resume, startDate: stamp, endDate: stamp, valueSteps: 0)
                    source.events.append(event)
                    if control.id == "suspend-59" { source.outbox.append(.init(event: event)) }
                }
            }
        }
        let queued = try XCTUnwrap(source.operations.firstIndex { $0.id == "op-120" })
        let unresolved = try XCTUnwrap(source.operations.firstIndex { $0.id == "op-121" })
        source.outbox.append(.init(event: try XCTUnwrap(source.events.first { $0.id == "apex:\(device):op:op-120" })))
        source.operations[unresolved].phase = .notExecuted
        source.operations[unresolved].historyKey = nil
        let store = try PumpStore(file: file, snapshot: source)
        let next = origin.addingTimeInterval(Double(count * spacing))
        let pending = try store.prepare(kind: .tempBasal, parameters: .init(rateSteps: 12, durationSeconds: 1800), at: next)
        let reopened = try open()
        XCTAssertEqual(reopened.snapshot.operations.count, source.operations.count + 1)
        XCTAssertEqual(reopened.operation("op-119")?.baselineTempBasalKeys, [])
        XCTAssertEqual(reopened.operation("op-120"), source.operations[queued])
        XCTAssertEqual(reopened.operation("op-121"), source.operations[unresolved])
        if interleaving == .suspension {
            XCTAssertEqual(reopened.operation("op-31")?.baselineTempBasalKeys, [])
            XCTAssertEqual(reopened.operation("suspend-19")?.baselineTempBasalKeys, [])
            XCTAssertEqual(reopened.operation("resume-19")?.baselineTempBasalKeys, [])
            XCTAssertEqual(reopened.operation("suspend-59")?.tempBasalVersion.count, 60)
            XCTAssertTrue(reopened.snapshot.operations.dropLast().suffix(63).elementsEqual(source.operations.suffix(63)))
            XCTAssertEqual(try object(Data(contentsOf: file))["journalFormat"] as? String, PumpVersionedJournal.format)
        }
        XCTAssertEqual(reopened.operation(pending.id)?.baselineTempBasalKeys, keys)
        XCTAssertEqual(reopened.operation("op-\(count - 1)")?.baselineTempBasalKeys, Array(keys.dropLast()))
        XCTAssertEqual(reopened.snapshot.historyEventIDs, source.historyEventIDs)
        XCTAssertLessThan(try Data(contentsOf: file).count, 32 * 1024 * 1024)
        let replay = [source.tempBasals[1], source.tempBasals[count - 1]]
        try reopened.ingestTempBasals(replay, receivedAt: next)
        XCTAssertEqual(reopened.snapshot.events.count, source.events.count)
        XCTAssertEqual(reopened.snapshot.historyEventIDs, source.historyEventIDs)
        XCTAssertEqual(reopened.pendingEvents(), source.outbox)
    }

    // Structural workload only: the separate end-to-end run exercises real
    // commands, evidence, outbox, restart and injected disk failures.
    func testRealisticWidth120DayKeyVersionsOnly() throws {
        var source = try open().snapshot
        var boluses: [String] = [], temps: [String] = []
        var logicalBytes = 0, logicalEntries = 0, storedEntries = 0
        func add(_ id: String, kind: PumpOperationKind, parameters: PumpOperationParameters) {
            var op = PumpOperation(id: id, kind: kind, parameters: parameters, createdAt: origin,
                baselineBolusKeys: boluses, baselineTempBasalKeys: temps,
                targetOperationID: nil, automatic: true, phase: .notSent)
            let previous = source.operations.last
            op.shareBaselines(after: previous)
            for (list, prior) in [(op.bolusVersion, previous?.bolusVersion),
                                  (op.tempBasalVersion, previous?.tempBasalVersion)] {
                logicalBytes += list.utf8Bytes
                logicalEntries += list.count
                if list !== prior { storedEntries += list.stored.count }
            }
            source.operations.append(op)
        }
        for day in 0..<120 {
            for hour in 0..<20 {
                if hour.isMultiple(of: 2) {
                    let b = hour / 2
                    let steps = 8 + b % 6 * 4
                    add("d\(day)b\(b)", kind: .bolus, parameters: .init(requestedSteps: steps))
                    let clock = String(format: "%010x:seq:%d", day * 1440 + b * 120 + 5, day * 10 + b + 1)
                    boluses.append("\(clock):\(steps):0")
                }
                let rate = hour % 5 * 20
                add("d\(day)t\(hour)", kind: .tempBasal, parameters: .init(rateSteps: rate, durationSeconds: 1800))
                let clock = String(format: "%012x", day * 86_400 + hour * 3600 + 600)
                temps.append("\(clock):\(rate):1800")
            }
        }
        XCTAssertEqual(logicalBytes, 134_434_311)
        XCTAssertEqual(logicalEntries, 6_478_200)
        XCTAssertLessThan(storedEntries, 150_000)
        let started = ProcessInfo.processInfo.systemUptime
        let data = try PumpStoreCodec.encode(source)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertLessThan(data.count, 32 * 1024 * 1024)
        XCTAssertLessThan(elapsed, 5)
        let restored = try PumpStoreCodec.decode(data)
        XCTAssertEqual(restored.operations.count, 3600)
        for i in [3599, 0, 5, 192, 3598, 3218, 33, 99] {
            let op = restored.operations[i]
            XCTAssertEqual(op, source.operations[i])
            XCTAssertEqual(op.baselineBolusKeys, Array(boluses.prefix(op.bolusVersion.count)))
            XCTAssertEqual(op.baselineTempBasalKeys, Array(temps.prefix(op.tempBasalVersion.count)))
        }
        print("KEY_VERSION_LAB logicalEntries=\(logicalEntries) logicalUTF8=\(logicalBytes) storedEntries=\(storedEntries) bytes=\(data.count) encodeMs=\(elapsed * 1000)")
    }

    private typealias Object = [String: Any]
    private func object(_ data: Data) throws -> Object {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
    }

    private func corrupt(_ original: Object, _ edit: (inout [Object], inout [Object]) -> Void) throws {
        var envelope = original
        let encoded = try XCTUnwrap(envelope["payload"] as? String)
        var body = try object(XCTUnwrap(Data(base64Encoded: encoded)))
        var snapshot = try XCTUnwrap(body["snapshot"] as? Object)
        var ops = try XCTUnwrap(snapshot["operations"] as? [Object])
        var pairs = try XCTUnwrap(body["versions"] as? [Object])
        edit(&ops, &pairs)
        body["versions"] = pairs
        snapshot["operations"] = ops
        body["snapshot"] = snapshot
        let payload = try JSONSerialization.data(withJSONObject: body)
        envelope["payload"] = payload.base64EncodedString()
        envelope["crc32"] = PumpStoreCodec.checksum(payload)
        let data = try JSONSerialization.data(withJSONObject: envelope)
        try data.write(to: file)
        XCTAssertThrowsError(try open()) { XCTAssertEqual($0 as? PumpStoreError, .corruptStore) }
        XCTAssertEqual(try Data(contentsOf: file), data)
    }

    func testInvalidLinksDepthAndBudgetsWithValidChecksum() throws {
        _ = try makeVersions()
        let root = try object(Data(contentsOf: file))
        XCTAssertEqual(root["journalFormat"] as? String, PumpVersionedJournal.format)
        try corrupt(root) { _, pairs in pairs.removeLast() }
        try corrupt(root) { _, pairs in pairs[1]["id"] = "op-0" }
        try corrupt(root) { _, pairs in pairs[0]["bolus"] = ["change": "reuse", "version": 0] }
        try corrupt(root) { _, pairs in pairs[1]["bolus"] = ["change": "insert", "version": Int.max, "index": 0] }
        for i in [-1, Int.max] {
            try corrupt(root) { _, pairs in pairs[1]["bolus"] = ["change": "insert", "version": 2, "index": i] }
        }
        try corrupt(root) { ops, pairs in
            ops[32]["baselineBolusKeys"] = ["overflow"]
            pairs[32]["bolus"] = ["change": "insert", "version": 33, "index": 0]
        }
        try corrupt(root) { ops, _ in ops[1]["baselineBolusKeys"] = ["a", "b"] }
        try corrupt(root) { ops, _ in ops[1]["baselineBolusKeys"] = [String(repeating: "a", count: 1025)] }
        try corrupt(root) { ops, pairs in
            ops[0]["baselineBolusKeys"] = Array(repeating: "", count: 125_000)
            for i in 1..<pairs.count {
                pairs[i]["bolus"] = ["change": "reuse", "version": 1]
                ops[i]["baselineBolusKeys"] = []
            }
        }
        let budget = PumpLiteralBudget()
        XCTAssertThrowsError(try budget.reserve(count: 2_097_152))
        XCTAssertThrowsError(try budget.reserve(count: Int.max))
    }

    func testBatchInsertionsExceedingV2CheckpointsFallBackToV1InsteadOfFailingPlain() throws {
        var source = try open().snapshot
        var boluses = (0..<2_000).map { String(format: "base-bolus-key-%09d", $0) }
        for i in 0..<550 {
            if i == 1 {
                boluses.append("single-insert-enables-v2")
            } else if i > 1 {
                boluses.append(String(format: "batch-bolus-a-%09d", i))
                boluses.append(String(format: "batch-bolus-b-%09d", i))
            }
            var op = PumpOperation(id: "batch-\(i)", kind: .bolus, parameters: .init(requestedSteps: 8),
                                   createdAt: origin, baselineBolusKeys: boluses, baselineTempBasalKeys: [],
                                   targetOperationID: nil, automatic: true, phase: .notSent)
            op.shareBaselines(after: source.operations.last)
            source.operations.append(op)
        }
        XCTAssertTrue(source.operations.contains { $0.bolusVersion.parent != nil })
        let data = try PumpStoreCodec.encode(source)
        XCTAssertLessThan(data.count, 2 * 1024 * 1024)
        let root = try object(data)
        XCTAssertEqual(root["journalFormat"] as? String, "walnut-baseline-delta-v1")
        let restored = try PumpStoreCodec.decode(data)
        XCTAssertEqual(restored, source)
    }
}
