// SPDX-License-Identifier: MIT
import WalnutProtocol
@testable import WalnutState
import XCTest

final class PumpBolusJournalTests: XCTestCase {
    // Synthetic decoded journal frames exercise positional overlap at a single pump minute.
    private func wire(_ minute: UInt8, _ steps: UInt8, position: UInt8 = 59,
                      object: UInt8 = 0x01, index: UInt8 = 0, hour: UInt8 = 13, day: UInt8 = 30) throws -> WalnutBolusRecord {
        try WalnutBolusRecord.decode(.init(type: 0xAA, commandID: 0xA3,
            payload: [object, index, 26, 11, day, hour, minute, position, steps, 0, steps, 0, 0, 0, 0, 0]))
    }

    private var folder: URL!
    private var file: URL { folder.appendingPathComponent("pump.json") }
    private func store() throws -> PumpStore { try PumpStore(file: file, deviceID: "test", timeZoneIdentifier: "UTC") }
    private let read = Date(timeIntervalSince1970: 1796043780)

    override func setUpWithError() throws { folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    func testNewestFirstOverlapRetainsTwoIdenticalBolusesAcrossReconnectAndArchivePromotion() throws {
        let journal = try store()
        try journal.ingestBolusJournal([wire(1, 3), wire(0, 1, index: 1)], full: true, at: read)
        let oldIDs = Set(journal.snapshot.events.map(\.id))
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))

        // Two equal new rows precede a repeat of the former top. Record indexes
        // and the rolling seconds positions differ between 0x21 and full 0x01.
        let short = try [wire(5, 2, position: 58, object: 0x21),
                         wire(5, 2, position: 59, object: 0x21, index: 1),
                         wire(1, 3, position: 57, object: 0x21, index: 2)]
        try journal.ingestBolusJournal(short, full: false, at: read.addingTimeInterval(60))
        let events = journal.snapshot.events
        XCTAssertEqual(events.count, 4)
        XCTAssertTrue(oldIDs.isSubset(of: Set(events.map(\.id))))
        let identical = events.filter { $0.deliveredSteps == 2 }
        XCTAssertEqual(identical.count, 2)
        XCTAssertEqual(Set(identical.map(\.id)).count, 2)
        XCTAssertEqual(Set(identical.map(\.startDate)).count, 1)
        XCTAssertEqual(events.compactMap(\.deliveredSteps).reduce(0, +), 8)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        let reopened = try store()
        let archive = try [wire(5, 2), wire(5, 2, position: 58, index: 1),
                           wire(1, 3, index: 2), wire(0, 1, index: 3)]
        try reopened.ingestBolusJournal(archive, full: true, at: read.addingTimeInterval(120))
        XCTAssertEqual(reopened.snapshot.events, events)
        XCTAssertTrue(reopened.pendingEvents().isEmpty)

        let before = reopened.snapshot
        XCTAssertThrowsError(try reopened.ingestBolusJournal([wire(6, 8, object: 0x21)], full: false,
            at: read.addingTimeInterval(180))) { XCTAssertEqual($0 as? PumpStoreError, .invalidEvidence) }
        XCTAssertEqual(reopened.snapshot, before)
    }

    func testFirstShortWindowWaitsForArchiveAndCannotResolveAnAlreadySentBolus() throws {
        let journal = try store()
        let row = try wire(1, 4)
        let before = journal.snapshot
        XCTAssertThrowsError(try journal.ingestBolusJournal([row], full: false, at: read)) {
            XCTAssertEqual($0 as? PumpStoreError, .invalidEvidence)
        }
        XCTAssertEqual(journal.snapshot, before)
        try journal.ingestBolusJournal([row], full: true, at: read)
        let old = try XCTUnwrap(journal.snapshot.events.first)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        let sent = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 4), at: read, pumpTime: read)
        try journal.markTransmissionStarted(sent.id, at: read)
        let reopened = try store()
        try reopened.ingestBolusJournal([wire(1, 4, position: 57, object: 0x21)], full: false, at: read.addingTimeInterval(30))
        XCTAssertNil(reopened.operation(sent.id)?.historyKey)
        XCTAssertNotEqual(reopened.operation(sent.id)?.phase, .confirmed)
        XCTAssertEqual(reopened.snapshot.events, [old])
        XCTAssertTrue(reopened.pendingEvents().isEmpty)
    }

    func testDisjointArchiveRequiresStrictlyNewerRowsOrSmallerJournal() throws {
        let journal = try store()
        try journal.ingestBolusJournal([wire(2, 4), wire(1, 3, index: 1)], full: true, at: read)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        let before = journal.snapshot
        let disjoint = try [wire(2, 8), wire(0, 7, index: 1)]
        XCTAssertThrowsError(try journal.ingestBolusJournal(disjoint, full: true, at: read.addingTimeInterval(4))) {
            XCTAssertEqual($0 as? PumpStoreError, .invalidEvidence)
        }
        XCTAssertEqual(journal.snapshot, before)
        try journal.ingestBolusJournal([wire(5, 2), wire(4, 1, index: 1)], full: true, at: read.addingTimeInterval(120))
        XCTAssertEqual(journal.snapshot.events.count, 4)
        XCTAssertEqual(Set(journal.pendingEvents().compactMap(\.event.deliveredSteps)), [1, 2])
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        try journal.ingestBolusJournal([wire(1, 9)], full: true, at: read.addingTimeInterval(125))
        XCTAssertEqual(journal.pendingEvents().compactMap(\.event.deliveredSteps), [9])
        XCTAssertTrue(Set(before.events.map(\.id)).isSubset(of: Set(journal.snapshot.events.map(\.id))))
    }

    func testExplicitEmptyAfterFiveHoursRetainsPreviouslyPublishedDoses() throws {
        let journal = try store()
        try journal.ingestBolusJournal([wire(2, 4)], full: true, at: read)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        let before = journal.snapshot
        XCTAssertThrowsError(try journal.ingestBolusJournal([], full: true, at: read.addingTimeInterval(5 * 3600 - 1)))
        XCTAssertEqual(journal.snapshot, before)
        let accepted = read.addingTimeInterval(5 * 3600)
        try journal.ingestBolusJournal([], full: true, at: accepted)
        XCTAssertEqual(journal.snapshot.lastFullBolusHistoryAt, accepted)
        XCTAssertEqual(journal.snapshot.events, before.events)
        XCTAssertTrue(journal.pendingEvents().isEmpty)
        let restored = try store()
        XCTAssertEqual(restored.snapshot.events, before.events)
        XCTAssertEqual(restored.snapshot.lastFullBolusHistoryAt, accepted)
    }

    func testFirstWireArchiveCannotChooseBetweenTwoMatchingLegacyIDs() throws {
        let journal = try store()
        let raw = try wire(1, 9)
        let oldDate = try XCTUnwrap(raw.pumpClock.date(in: XCTUnwrap(TimeZone(identifier: "UTC"))))
        let legacy = ["1a0b1e0d01:ordinal:0", "1a0b1e0d01:ordinal:1"].map {
            PumpBolusEvidence(rawClockKey: $0, date: oldDate, requestedSteps: 9, deliveredSteps: 9, finality: .completed)
        }
        try journal.ingestBoluses(legacy, receivedAt: read, fullHistory: true)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        let before = journal.snapshot
        XCTAssertThrowsError(try journal.ingestBolusJournal([raw], full: true, at: read.addingTimeInterval(60)))
        XCTAssertEqual(journal.snapshot, before)
        XCTAssertTrue(journal.pendingEvents().isEmpty)
    }

    func testMutableLegacyBolusCannotGiveItsPublishedIDToANewerIncompleteBolusInTheSameMinute() throws {
        let journal = try store()
        let date = try XCTUnwrap(try wire(1, 1, position: 0).pumpClock.date(in: XCTUnwrap(TimeZone(identifier: "UTC"))))
        let original = PumpBolusEvidence(rawClockKey: "1a0b1e0d01:ordinal:0", date: date,
            requestedSteps: 40, deliveredSteps: 12, finality: .unknown)
        try journal.ingestBoluses([original], receivedAt: read, fullHistory: false)
        let event = try XCTUnwrap(journal.snapshot.events.first)
        XCTAssertTrue(event.isMutable)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        let originalSnapshot = journal.snapshot
        let newest = try WalnutBolusRecord.decode(.init(type: 0xAA, commandID: 0xA3,
            payload: [1,0,26,11,30,13,1,59,40,0,12,0,0,0,0,0]))
        let oldFinished = try wire(1, 40, position: 58, index: 1)
        do {
            try journal.ingestBolusJournal([newest, oldFinished], full: true, at: read.addingTimeInterval(60))
            let events = journal.snapshot.events
            XCTAssertEqual(events.count, 2)
            let older = try XCTUnwrap(events.first { $0.id == event.id })
            XCTAssertEqual(older.deliveredSteps, 40, "The newer 12-step cancellation cannot inherit the original in-progress ID")
            XCTAssertFalse(older.isMutable)
            XCTAssertEqual(events.first { $0.id != event.id }?.deliveredSteps, 12)
            XCTAssertEqual(events.compactMap(\.deliveredSteps).reduce(0,+), 52)
            try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
            try journal.ingestBolusJournal([newest, oldFinished], full: true, at: read.addingTimeInterval(120))
            XCTAssertEqual(journal.snapshot.events, events)
            XCTAssertTrue(journal.pendingEvents().isEmpty)
        } catch PumpStoreError.invalidEvidence {
            // A legacy short read may lack the oldest boundary. An unplaceable
            // archive must not replace the previously published observation.
            XCTAssertEqual(journal.snapshot, originalSnapshot)
            XCTAssertTrue(journal.pendingEvents().isEmpty)
        }
    }

    func testOneLegacyOrdinalStaysAtOlderPositionWhenFullArchiveContainsTwoEqualRows() throws {
        let journal = try store()
        let date = try XCTUnwrap(try wire(1, 9, position: 0).pumpClock.date(in: XCTUnwrap(TimeZone(identifier: "UTC"))))
        let old = PumpBolusEvidence(rawClockKey: "1a0b1e0d01:ordinal:0", date: date,
            requestedSteps: 9, deliveredSteps: 9, finality: .completed)
        try journal.ingestBoluses([old], receivedAt: read, fullHistory: true)
        let oldEvent = try XCTUnwrap(journal.snapshot.events.first)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        try journal.ingestBolusJournal([wire(1, 9), wire(1, 9, position: 58, index: 1)], full: true, at: read.addingTimeInterval(60))
        let cells = try XCTUnwrap(journal.snapshot.bolusCells)
        XCTAssertEqual(cells.count, 2)
        XCTAssertEqual(cells.last?.record.key, old.key)
        XCTAssertNotEqual(cells.first?.record.key, old.key)
        XCTAssertEqual(journal.snapshot.events.first { $0.id == oldEvent.id }, oldEvent)
        XCTAssertEqual(journal.snapshot.events.compactMap(\.deliveredSteps).reduce(0,+), 18)
        XCTAssertEqual(journal.pendingEvents().count, 1)
    }

    func testTwoIdenticalLegacyOrdinalsKeepBothEventIDsWhenCompleteWireArchiveProvesTheirCount() throws {
        let journal = try store()
        let raw = try wire(1, 9)
        let oldDate = try XCTUnwrap(raw.pumpClock.date(in: XCTUnwrap(TimeZone(identifier: "UTC"))))
        let legacy = [0, 1].map {
            PumpBolusEvidence(rawClockKey: "1a0b1e0d01:ordinal:\($0)", date: oldDate,
                requestedSteps: 9, deliveredSteps: 9, finality: .completed)
        }
        try journal.ingestBoluses(legacy, receivedAt: read, fullHistory: true)
        let events = journal.snapshot.events
        XCTAssertEqual(Set(events.map(\.id)).count, 2)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        let restored = try store()
        try restored.ingestBolusJournal([raw, wire(1, 9, position: 58, index: 1)], full: true, at: read.addingTimeInterval(30))
        XCTAssertEqual(restored.snapshot.events, events)
        XCTAssertTrue(restored.pendingEvents().isEmpty)
        let again = try store()
        try again.ingestBolusJournal([wire(1, 9, object: 0x21), wire(1, 9, position: 57, object: 0x21, index: 1)],
                                     full: false, at: read.addingTimeInterval(60))
        XCTAssertEqual(again.snapshot.events, events)
        XCTAssertTrue(again.pendingEvents().isEmpty)
    }

    func testWholeJournalBalancesTheOnlyAcceptedBolusWithNoProgressOrArchiveRecord() throws {
        // Apex v4 WholeJournalTest 86/96. These frames reproduce donor vectors.
        for (total, own): (UInt8, Int) in [(12, 0), (32, 20)] {
            let path = folder.appendingPathComponent("whole-\(total).json")
            let journal = try PumpStore(file: path, deviceID: "test", timeZoneIdentifier: "UTC")
            let rows = try [wire(9, 4), wire(7, 4, index: 1), wire(5, 4, index: 2), wire(0, 8, index: 3, hour: 18, day: 29)]
            let sentAt = try XCTUnwrap(try wire(10, 4, position: 0).pumpClock.date(in: XCTUnwrap(TimeZone(identifier: "UTC"))))
            let op = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: sentAt, pumpTime: sentAt)
            try journal.markTransmissionStarted(op.id, at: sentAt)
            try journal.markAccepted(op.id, at: sentAt)
            try journal.markUncertain(op.id, reason: "No progress notification")
            let readAt = sentAt.addingTimeInterval(10 * 60)
            let statistics = try dailyAnchor(bolus: total, at: readAt)
            // A short answer without overlap cannot establish the opening boundary.
            XCTAssertThrowsError(try journal.ingestBolusJournal(Array(rows.prefix(3)), full: false, at: readAt))
            XCTAssertEqual(journal.operation(op.id)?.phase, .uncertain)
            XCTAssertNil(journal.operation(op.id)?.confirmedSteps)
            try journal.ingestBolusJournal(rows, full: true, at: readAt)
            try journal.settleDailyBoluses(statistics)
            let settled = try XCTUnwrap(journal.operation(op.id))
            XCTAssertTrue(settled.phase.isTerminal)
            XCTAssertEqual(settled.confirmedSteps, own)
            if own == 0 { XCTAssertNotNil(settled.resolutionNote) }
            let facts = journal.snapshot.events.filter { $0.kind == .bolus }
            XCTAssertEqual(facts.compactMap(\.deliveredSteps).reduce(0,+), Int(total) + 8)
            XCTAssertEqual(facts.filter { $0.id == "apex:test:op:\(op.id)" && ($0.deliveredSteps ?? 0) > 0 }.count,
                           own == 0 ? 0 : 1)
            try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
            let reopened = try PumpStore(file: path, deviceID: "test", timeZoneIdentifier: "UTC")
            try reopened.ingestBolusJournal(rows, full: true, at: readAt)
            try reopened.settleDailyBoluses(statistics)
            XCTAssertEqual(reopened.snapshot.events, facts)
            XCTAssertTrue(reopened.pendingEvents().isEmpty)
            XCTAssertEqual(reopened.snapshot.operations.map(\.id), [op.id])
        }
    }

    func testRepeatedBrokenDateCanBePlacedOnlyBetweenKnownRowsAndWithinTheDayBalance() throws {
        // Donor ReadAgain + WholeJournal/FaultyCell: repeated raw answer is evidence
        // of a faulty physical row, not evidence that the pump's calendar was valid.
        var answer = WalnutReadCollector(request: .fullBoluses)
        for (index, minute, day, steps): (UInt8, UInt8, UInt8, UInt8) in [(0,9,30,8),(1,8,0,4),(2,7,30,8),(3,0,29,8)] {
            let month: UInt8 = day == 0 ? 0 : 11
            answer.accept(.init(type: 0xAA, commandID: 0xA3,
                payload: [1,index,26,month,day,13,minute,59,steps,0,steps,0,0,0,0,0], recordCount: 4))
        }
        let journal = try store()
        var reader = WalnutJournalReads()
        XCTAssertNil(try reader.boluses(answer))
        XCTAssertNil(try reader.boluses(answer))
        let rows = try XCTUnwrap(reader.boluses(answer))
        XCTAssertTrue(rows[1].repeatedBroken)
        let at = try XCTUnwrap(try wire(20, 1, position: 0).pumpClock.date(in: XCTUnwrap(TimeZone(identifier: "UTC"))))
        let counter = try dailyAnchor(bolus: 20, at: at)
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(rows, full: true, anchor: counter, reservoirSteps: 4000, at: at)
            try journal.settleDailyBoluses(counter)
        }
        let facts = journal.snapshot.events.filter { $0.kind == .bolus }
        XCTAssertEqual(facts.count, 4)
        XCTAssertEqual(facts.compactMap(\.deliveredSteps).reduce(0,+), 28)
        let broken = try XCTUnwrap(facts.first { $0.deliveredSteps == 4 })
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let earlier = try XCTUnwrap(try wire(7, 8, position: 0).pumpClock.date(in: utc))
        let later = try XCTUnwrap(try wire(9, 8, position: 0).pumpClock.date(in: utc))
        XCTAssertGreaterThanOrEqual(broken.startDate, earlier)
        XCTAssertLessThanOrEqual(broken.startDate, later)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        let reopened = try store()
        try reopened.reconcilePicture {
            try reopened.ingestBolusJournal(rows, full: true, anchor: counter, reservoirSteps: 4000, at: at)
            try reopened.settleDailyBoluses(counter)
        }
        XCTAssertEqual(reopened.snapshot.events, facts)
        XCTAssertTrue(reopened.pendingEvents().isEmpty)
    }

    func testOnlyPreviouslyVerifiedEmptyJournalCanAssignLaterDayIncreaseToAcceptedIntent() throws {
        for hasAnchor in [false, true] {
            let path = folder.appendingPathComponent("empty-\(hasAnchor).json")
            let journal = try PumpStore(file: path, deviceID: "test", timeZoneIdentifier: "UTC")
            let first = try XCTUnwrap(try wire(5, 1, position: 0).pumpClock.date(in: XCTUnwrap(TimeZone(identifier: "UTC"))))
            if hasAnchor {
                try journal.ingestBolusJournal([], full: true, at: first)
                try journal.settleDailyBoluses(dailyAnchor(bolus: 0, at: first))
            }
            let sent = first.addingTimeInterval(60)
            let op = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: sent, pumpTime: sent)
            try journal.markTransmissionStarted(op.id, at: sent)
            try journal.markAccepted(op.id, at: sent)
            try journal.markUncertain(op.id, reason: "No progress notification")
            let next = sent.addingTimeInterval(60)
            try journal.ingestBolusJournal([], full: true, at: next)
            let counter = try dailyAnchor(bolus: 20, at: next)
            if hasAnchor {
                try journal.settleDailyBoluses(counter)
                XCTAssertEqual(journal.operation(op.id)?.confirmedSteps, 20)
                XCTAssertTrue(try XCTUnwrap(journal.operation(op.id)).phase.isTerminal)
                XCTAssertEqual(journal.snapshot.events.compactMap(\.deliveredSteps), [20])
            } else {
                XCTAssertThrowsError(try journal.settleDailyBoluses(counter))
                XCTAssertNil(journal.operation(op.id)?.confirmedSteps)
                XCTAssertEqual(journal.operation(op.id)?.phase, .uncertain)
                XCTAssertTrue(journal.snapshot.events.isEmpty)
            }
            XCTAssertEqual(journal.snapshot.operations.map(\.id), [op.id])
        }
    }

    func testConfirmedPriorDayRowsResolveAcceptedBolusJustBeforeMidnightAgainstYesterdaysField() throws {
        let journal = try store()
        let yesterday = try [wire(55, 4, hour: 23, day: 29), wire(54, 4, index: 1, hour: 23, day: 29),
                             wire(52, 4, index: 2, hour: 23, day: 29), wire(0, 8, index: 3, hour: 18, day: 28)]
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let sent = try XCTUnwrap(try wire(59, 1, position: 0, hour: 23, day: 29).pumpClock.date(in: utc))
        let op = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: sent, pumpTime: sent)
        try journal.markTransmissionStarted(op.id, at: sent)
        try journal.markAccepted(op.id, at: sent)
        try journal.markUncertain(op.id, reason: "No progress notification")
        let midnight = sent.addingTimeInterval(120)
        try journal.ingestBolusJournal(yesterday, full: true, at: midnight)
        try journal.settleDailyBoluses(dailyAnchor(bolus: 0, at: midnight, previous: 32))
        XCTAssertEqual(journal.operation(op.id)?.confirmedSteps, 20)
        let own = try XCTUnwrap(journal.snapshot.events.first { $0.id == "apex:test:op:\(op.id)" })
        XCTAssertEqual(own.startDate, sent)
        XCTAssertLessThan(own.startDate, midnight)
        XCTAssertEqual(journal.snapshot.events.compactMap(\.deliveredSteps).reduce(0,+), 40)
        XCTAssertEqual(journal.snapshot.operations.map(\.id), [op.id])
    }

    func testTwoRepeatedFaultyAmountsShareMatchingCounterRemainderWithoutExceedingIt() throws {
        // Apex v4 StartFaultsTest: two physically repeatable 4/12 rows and two sound 4s.
        var answer = WalnutReadCollector(request: .fullBoluses)
        for (index, minute, day, requested, delivered): (UInt8, UInt8, UInt8, UInt8, UInt8)
            in [(0,9,30,4,12),(1,8,30,4,4),(2,7,30,4,12),(3,6,30,4,4),(4,1,29,8,8)] {
            answer.accept(.init(type: 0xAA, commandID: 0xA3,
                payload: [1,index,26,11,day,13,minute,59,requested,0,delivered,0,0,0,0,0], recordCount: 5))
        }
        var reader = WalnutJournalReads()
        XCTAssertNil(try reader.boluses(answer))
        XCTAssertNil(try reader.boluses(answer))
        let rows = try XCTUnwrap(reader.boluses(answer))
        XCTAssertEqual(rows.map(\.repeatedBroken), [true,false,true,false,false])
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let at = try XCTUnwrap(try wire(20, 1, position: 0).pumpClock.date(in: utc))
        let counter = try dailyAnchor(bolus: 20, at: at)
        let journal = try store()
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(rows, full: true, anchor: counter, reservoirSteps: 4000, at: at)
            try journal.settleDailyBoluses(counter)
        }
        let minimum = try XCTUnwrap(try wire(0, 1, position: 0, hour: 0).pumpClock.date(in: utc))
        let delivered = journal.snapshot.events.filter { $0.kind == .bolus && $0.startDate >= minimum }.compactMap(\.deliveredSteps)
        XCTAssertEqual(delivered.filter { $0 > 0 }.sorted(), [4,4,12])
        XCTAssertEqual(delivered.reduce(0,+), 20)
        XCTAssertTrue(journal.snapshot.operations.isEmpty)
    }

    // Build 34 bench, 2 Dec 2026 20:10Z: an automatic bolus was written and its reply was lost; no
    // acceptance or progress frame reached Walnut. Later full journal reads showed no new row and an
    // unmoved bolus field, yet the read history was reported as "not reconciled". The first reads cannot
    // tell a command that never arrived from one the pump took whose record and counter come later
    // (Apex v4 BolusTiming: the record is written only after the last portion). So the outcome stays
    // uncertain and dosing stays held, while the synchronised history is reported on its own.
    private func uncertainBolusAfterEmptyReads(_ journal: PumpStore, rows: [WalnutBolusRecord])
        throws -> (operation: PumpOperation, emptyReads: [Date], events: [PumpEvent]) {
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let first = try XCTUnwrap(try wire(5, 1, position: 0).pumpClock.date(in: utc))
        try sync(journal, rows: rows, bolusField: 3, at: first)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        try journal.finishPicture(at: first)
        let events = journal.snapshot.events
        let sent = first.addingTimeInterval(60)
        let op = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: sent, pumpTime: sent, automatic: true)
        try journal.markTransmissionStarted(op.id, at: sent)
        try journal.markUncertain(op.id, reason: "The response to the sent command was lost. Checking pump history.")
        var reads: [Date] = []
        for seconds in [20.0, 200, 600] {
            let at = sent.addingTimeInterval(seconds)
            try sync(journal, rows: rows, bolusField: 3, at: at)
            reads.append(at)
            XCTAssertEqual(journal.operation(op.id)?.phase, .uncertain, "an empty full read is no terminal evidence")
            XCTAssertNil(journal.operation(op.id)?.confirmedSteps)
            XCTAssertTrue(journal.snapshot.hasUncertainDelivery)
            XCTAssertNil(journal.snapshot.lastReconciledAt, "dosing stays held while the outcome is unknown")
            XCTAssertEqual(journal.snapshot.lastHistorySyncAt, at, "the read history itself is synchronised")
            XCTAssertEqual(journal.snapshot.events, events)
            XCTAssertTrue(journal.pendingEvents().isEmpty)
        }
        return (op, reads, events)
    }

    private func sync(_ store: PumpStore, rows: [WalnutBolusRecord], bolusField: UInt8, at date: Date) throws {
        try store.reconcilePicture {
            try store.ingestBolusJournal(rows, full: true, at: date)
            try store.settleDailyBoluses(dailyAnchor(bolus: bolusField, at: date))
        }
        try store.finishPicture(at: date)
    }

    func testHistorySyncMarkNeedsTheFullJournalAndAnEmptyOutbox() throws {
        let journal = try store()
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let first = try XCTUnwrap(try wire(5, 1, position: 0).pumpClock.date(in: utc))
        try journal.ingestBolusJournal([wire(1, 3)], full: true, at: first)
        XCTAssertFalse(journal.snapshot.outbox.isEmpty)
        XCTAssertNil(journal.snapshot.lastHistorySyncAt, "events Trio has not stored yet")
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        XCTAssertEqual(journal.snapshot.lastHistorySyncAt, first)

        // A short 0x21 overlapping the stored archive reconciles the picture (no overlap issue).
        let short = first.addingTimeInterval(60)
        try journal.ingestBolusJournal([wire(1, 3, object: 0x21)], full: false, at: short)
        XCTAssertEqual(journal.snapshot.lastHistoryReadAt, short)
        XCTAssertEqual(journal.snapshot.lastFullBolusHistoryAt, first)
        XCTAssertEqual(journal.snapshot.lastReconciledAt, short)
        XCTAssertEqual(journal.snapshot.lastHistorySyncAt, short)

        // A short read whose rows do not overlap is rejected and the mark does not advance.
        let gap = short.addingTimeInterval(60)
        XCTAssertThrowsError(try journal.ingestBolusJournal([wire(6, 8, object: 0x21)], full: false, at: gap))
        XCTAssertEqual(journal.snapshot.lastHistorySyncAt, short)

        // An interrupted read raises incompleteHistory: no mark.
        let interrupted = gap.addingTimeInterval(60)
        try journal.ingestBoluses([], receivedAt: interrupted, fullHistory: false, complete: false)
        XCTAssertNil(journal.snapshot.lastHistorySyncAt)
    }

    func testFirstShortReadWithoutStoredArchiveGivesNoHistorySyncMark() throws {
        let journal = try store()
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let at = try XCTUnwrap(try wire(5, 1, position: 0).pumpClock.date(in: utc))
        XCTAssertThrowsError(try journal.ingestBolusJournal([wire(1, 3, object: 0x21)], full: false, at: at))
        XCTAssertNil(journal.snapshot.lastHistorySyncAt)
    }

    // Antigravity on 32a62cf: after a full read at t1, an ordinary heartbeat at t2 whose BolusGate
    // skipped the journal reconciles the picture (lastReconciledAt == t2), yet the mark fell to nil.
    func testHeartbeatThatSkipsTheJournalAfterAFullReadKeepsTheHistorySyncMarkFresh() throws {
        let journal = try store()
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let first = try XCTUnwrap(try wire(5, 1, position: 0).pumpClock.date(in: utc))
        let rows = try [wire(1, 3)]
        try sync(journal, rows: rows, bolusField: 3, at: first)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        try journal.finishPicture(at: first)
        XCTAssertEqual(journal.snapshot.lastHistorySyncAt, first)

        let heartbeat = first.addingTimeInterval(300)
        try journal.reconcilePicture { try journal.settleDailyBoluses(dailyAnchor(bolus: 3, at: heartbeat), completeAt: heartbeat) }
        try journal.finishPicture(at: heartbeat)
        XCTAssertEqual(journal.snapshot.lastFullBolusHistoryAt, first)
        XCTAssertEqual(journal.snapshot.lastReconciledAt, heartbeat)
        XCTAssertEqual(journal.snapshot.lastHistorySyncAt, heartbeat)

        // Trio has not stored a new event yet: no mark until it does.
        let sent = heartbeat.addingTimeInterval(30)
        let op = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 20), at: sent, pumpTime: sent, automatic: true)
        try journal.markTransmissionStarted(op.id, at: sent)
        try journal.markUncertain(op.id, reason: "The response to the sent command was lost. Checking pump history.")
        // With the outcome open, only a full journal read counts; a skipped one does not.
        let skipped = sent.addingTimeInterval(60)
        try journal.reconcilePicture { try journal.settleDailyBoluses(dailyAnchor(bolus: 3, at: skipped), completeAt: skipped) }
        try journal.finishPicture(at: skipped)
        XCTAssertNil(journal.snapshot.lastReconciledAt)
        XCTAssertNil(journal.snapshot.lastHistorySyncAt)
    }

    func testUndeliveredUnacknowledgedBolusStaysUncertainAcrossEmptyReadsAndRestartWhileHistorySyncIsReported() throws {
        let rows = try [wire(1, 3)]
        let journal = try store()
        let (op, reads, events) = try uncertainBolusAfterEmptyReads(journal, rows: rows)

        // A dropped link and an app restart, then the next sync: still no terminal evidence.
        let reopened = try store()
        try reopened.recoverAfterRestart()
        let later = reads.last!.addingTimeInterval(300)
        try sync(reopened, rows: rows, bolusField: 3, at: later)
        XCTAssertEqual(reopened.operation(op.id)?.phase, .uncertain)
        XCTAssertNotEqual(reopened.operation(op.id)?.phase, .notExecuted)
        XCTAssertNil(reopened.snapshot.lastReconciledAt)
        XCTAssertEqual(reopened.snapshot.lastHistorySyncAt, later)
        XCTAssertEqual(reopened.snapshot.events, events)
        XCTAssertTrue(reopened.pendingEvents().isEmpty)
    }

    func testAcceptedBolusWhoseReplyWasLostIsConfirmedOnceByItsLateRecordAfterEmptyReads() throws {
        let journal = try store()
        let (op, reads, events) = try uncertainBolusAfterEmptyReads(journal, rows: [wire(1, 3)])

        // The same first reads, but the pump had taken the command: its row and the field arrive later.
        let lateRows = try [wire(6, 20), wire(1, 3, index: 1)]
        let late = reads.last!.addingTimeInterval(60)
        try sync(journal, rows: lateRows, bolusField: 23, at: late)
        XCTAssertEqual(journal.operation(op.id)?.phase, .confirmed)
        XCTAssertEqual(journal.operation(op.id)?.confirmedSteps, 20)
        let own = journal.snapshot.events.filter { $0.id == "apex:test:op:\(op.id)" }
        XCTAssertEqual(own.count, 1)
        XCTAssertEqual(own.first?.deliveredSteps, 20)
        XCTAssertEqual(journal.snapshot.events.count, events.count + 1)
        XCTAssertFalse(journal.snapshot.hasUncertainDelivery)
        XCTAssertNil(journal.snapshot.lastHistorySyncAt, "Trio has not stored the new dose yet")
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        try journal.finishPicture(at: late)
        XCTAssertEqual(journal.snapshot.lastHistorySyncAt, late)
        XCTAssertEqual(journal.snapshot.lastReconciledAt, late)

        // Restart and resync: the dose is neither lost nor doubled.
        let reopened = try store()
        try reopened.recoverAfterRestart()
        let after = late.addingTimeInterval(300)
        try sync(reopened, rows: lateRows, bolusField: 23, at: after)
        XCTAssertEqual(reopened.snapshot.events, journal.snapshot.events)
        XCTAssertEqual(Set(reopened.snapshot.events.map(\.id)).count, reopened.snapshot.events.count)
        XCTAssertTrue(reopened.pendingEvents().isEmpty)
        XCTAssertEqual(reopened.snapshot.lastHistorySyncAt, after)
    }

    private func dailyAnchor(bolus: UInt8, at time: Date, previous: UInt8 = 40) throws -> PumpDailyCounterAnchor {
        func frame(_ bytes: [UInt8]) -> ReceivedFrame { .init(type: 0xAA, commandID: 0xA3, payload: bytes) }
        let version = try WalnutVersion.decode(frame([0x31,0,0,0,0,1,1,1,4,12]))
        let rows = try [[0x26,0,bolus,0,4,0,0,0,26,11,30,0], [0x26,1,previous,0,4,0,0,0,26,11,29,0]].map {
            try WalnutDailyStatistics.decode(frame($0), version: version)
        }
        var status = [UInt8](repeating: 0, count: 90)
        status[18] = bolus + 4
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: time)
        status.replaceSubrange(46..<52, with: [UInt8(components.year! - 2000), UInt8(components.month!),
            UInt8(components.day!), UInt8(components.hour!), UInt8(components.minute!), UInt8(components.second!)])
        return try XCTUnwrap(PumpDailyCounterAnchor(days: rows, status: try WalnutStatus.decode(frame(status)), capturedAt: time))
    }

    func testWireJournalCommitsEventsAndSequenceInOneDurableWrite() throws {
        let baseline = try store()
        let rows = try [wire(5, 2), wire(1, 3, index: 1)]
        let before = baseline.snapshot
        var writes = 0
        let injected = try PumpStore(file: file, deviceID: "test", requireExisting: true,
            timeZoneIdentifier: "UTC", recoverOnLoad: false) { stage in
                guard case .beforeWrite = stage else { return }
                writes += 1
                throw CocoaError(.fileWriteUnknown)
            }
        XCTAssertThrowsError(try injected.ingestBolusJournal(rows, full: true, at: read))
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(try store().snapshot, before)
        writes = 0
        let retry = try PumpStore(file: file, deviceID: "test", requireExisting: true,
            timeZoneIdentifier: "UTC", recoverOnLoad: false) { stage in
                if case .beforeWrite = stage { writes += 1 }
            }
        try retry.ingestBolusJournal(rows, full: true, at: read)
        XCTAssertEqual(writes, 1, "The host-facing events and their positional journal must survive together")
        let persisted = try store()
        let events = persisted.snapshot.events
        XCTAssertEqual(events.count, 2)
        try persisted.acknowledgeEvents(persisted.pendingEvents().map(\.receipt))
        try persisted.ingestBolusJournal(rows, full: false, at: read.addingTimeInterval(60))
        XCTAssertEqual(persisted.snapshot.events, events)
        XCTAssertTrue(persisted.pendingEvents().isEmpty)
    }

    func testFirstNumberedArchivePreservesLegacyEventThenClockWriteKeepsItAtItsOriginalTime() throws {
        let journal = try store()
        let row = try wire(1, 9)
        let oldDate = try XCTUnwrap(row.pumpClock.date(in: XCTUnwrap(TimeZone(identifier: "UTC"))))
        let legacy = PumpBolusEvidence(rawClockKey: "1a0b1e0d01:ordinal:0",
            date: oldDate, requestedSteps: 9, deliveredSteps: 9, finality: .completed)
        try journal.ingestBoluses([legacy], receivedAt: read, fullHistory: true)
        let original = try XCTUnwrap(journal.snapshot.events.first)
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        let reopened = try store()
        try reopened.ingestBolusJournal([row], full: true, at: read.addingTimeInterval(1))
        XCTAssertEqual(reopened.snapshot.events, [original])
        let clockAt = read.addingTimeInterval(60)
        let clock = try reopened.prepare(kind: .clock,
            parameters: .init(clockDate: clockAt, clockTimeZone: "Europe/Moscow"), at: clockAt)
        try reopened.markTransmissionStarted(clock.id, freshPumpTime: clockAt, at: clockAt)
        try reopened.confirmClockWrite(clock.id, timeZoneIdentifier: "Europe/Moscow", at: clockAt)
        let restored = try store()
        try restored.ingestBolusJournal([wire(5, 4, hour: 16), wire(1, 9, position: 58, index: 1)], full: true,
                                       at: clockAt.addingTimeInterval(60))
        XCTAssertEqual(restored.snapshot.events.filter { $0.id == original.id }, [original])
        XCTAssertEqual(restored.snapshot.events.count, 2)
        let newer = try XCTUnwrap(restored.snapshot.events.first { $0.id != original.id })
        let stamp = try wire(5, 4, position: 0, hour: 16).pumpClock
        XCTAssertEqual(newer.startDate, stamp.date(in: try XCTUnwrap(TimeZone(identifier: "Europe/Moscow"))))
    }

    private func datedAnchor(todayDay: (y: UInt8, m: UInt8, d: UInt8), todayBolus: UInt8,
                             prevDay: (y: UInt8, m: UInt8, d: UInt8), prevBolus: UInt8,
                             pumpHour: UInt8, pumpMinute: UInt8, capturedAt: Date,
                             statusTotalOverride: UInt8? = nil, repeatedBroken: Bool = false) throws -> PumpDailyCounterAnchor {
        func frame(_ bytes: [UInt8]) -> ReceivedFrame { .init(type: 0xAA, commandID: 0xA3, payload: bytes) }
        let version = try WalnutVersion.decode(frame([0x31,0,0,0,0,1,1,1,4,12]))
        let rows = try [
            [0x26,0,todayBolus,0,4,0,0,0,todayDay.y,todayDay.m,todayDay.d,0],
            [0x26,1,prevBolus,0,4,0,0,0,prevDay.y,prevDay.m,prevDay.d,0]
        ].map { try WalnutDailyStatistics.decode(frame($0), version: version) }
        var status = [UInt8](repeating: 0, count: 90)
        status[18] = statusTotalOverride ?? (todayBolus + 4)
        status.replaceSubrange(46..<52, with: [todayDay.y, todayDay.m, todayDay.d, pumpHour, pumpMinute, 0])
        var anchor = try XCTUnwrap(PumpDailyCounterAnchor(days: rows, status: try WalnutStatus.decode(frame(status)), capturedAt: capturedAt))
        if repeatedBroken { anchor.repeatedBroken = true }
        return anchor
    }

    private func partialWire(minute: UInt8, requested: UInt8, delivered: UInt8,
                             index: UInt8 = 0, hour: UInt8 = 13, day: UInt8 = 30) throws -> WalnutBolusRecord {
        let payload: [UInt8] = [0x01, index, 26, 11, day, hour, minute, 59, requested, 0, delivered, 0, 0, 0, 0, 0]
        return try WalnutBolusRecord.decode(.init(type: 0xAA, commandID: 0xA3, payload: payload))
    }

    // Scenario 1 (Build 34): unacknowledged SMB settles as .notExecuted after quiet full read + 0x26,
    // both on the same day and after crossing midnight (Europe/Moscow 23:10 -> 07:21 next day).
    func testUnacknowledgedSMBSettlesAsNotExecutedAfterQuietFullReadAndMidnightCrossing() throws {
        // 1a) Build 34 midnight crossing in Europe/Moscow (UTC+3), 19 steps (0.475 U -> slow window 100.2s).
        let msk = try XCTUnwrap(TimeZone(identifier: "Europe/Moscow"))
        let mskPath = folder.appendingPathComponent("build34-msk.json")
        let journal = try PumpStore(file: mskPath, deviceID: "test", timeZoneIdentifier: msk.identifier)
        let priorRow = try wire(0, 8, index: 0, hour: 12, day: 28) // covers day 29
        let sentPumpTime = try XCTUnwrap(try WalnutPumpClock.decode([26, 11, 29, 23, 10, 0], offset: 0).date(in: msk))
        let sentAt = sentPumpTime.addingTimeInterval(42)
        try journal.ingestBolusJournal([priorRow], full: true, at: sentPumpTime.addingTimeInterval(-300))
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        let baselineEvents = journal.snapshot.events

        let op = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 19),
                                     at: sentAt, pumpTime: sentPumpTime, automatic: true, id: "smb-34")
        try journal.markTransmissionStarted(op.id, at: sentAt)
        try journal.markUncertain(op.id, reason: "The response to the sent command was lost.")
        let revBefore = journal.snapshot.decisionRevision

        // Restart + quiet full read next morning at 07:21 MSK (day 30, previous day 29 bolusSteps == 0).
        let reopened = try PumpStore(file: mskPath, deviceID: "test", requireExisting: true)
        let readAt = sentAt.addingTimeInterval(8 * 3600 + 10 * 60)
        let anchor = try datedAnchor(todayDay: (26, 11, 30), todayBolus: 0,
                                     prevDay: (26, 11, 29), prevBolus: 0,
                                     pumpHour: 7, pumpMinute: 21, capturedAt: readAt)
        try reopened.reconcilePicture {
            try reopened.ingestBolusJournal([priorRow], full: true, anchor: anchor, at: readAt)
            try reopened.settleDailyBoluses(anchor, completeAt: readAt, quietBolusStatus: true)
            try reopened.finishPicture(at: readAt)
        }

        let settled = try XCTUnwrap(reopened.operation(op.id))
        XCTAssertEqual(settled.phase, .notExecuted)
        XCTAssertNil(settled.confirmedSteps)
        XCTAssertEqual(settled.sentAt, sentAt)
        XCTAssertNotNil(settled.resolutionNote)
        XCTAssertGreaterThan(reopened.snapshot.decisionRevision, revBefore)
        XCTAssertEqual(reopened.snapshot.events, baselineEvents, "Must not fabricate a 0 U bolus event")
        XCTAssertTrue(reopened.pendingEvents().isEmpty)
        XCTAssertFalse(reopened.snapshot.hasUncertainDelivery)
        XCTAssertEqual(reopened.snapshot.lastReconciledAt, readAt)

        // Survives restart without re-opening or emitting events.
        let again = try PumpStore(file: mskPath, deviceID: "test", requireExisting: true)
        XCTAssertEqual(again.operation(op.id)?.phase, .notExecuted)
        XCTAssertEqual(again.snapshot.events, baselineEvents)

        // 1b) Same-day unacknowledged SMB with balanced dailyBolusPicture prior to sentAt (no older day row).
        let sameDayPath = folder.appendingPathComponent("same-day-quiet.json")
        let sameDay = try PumpStore(file: sameDayPath, deviceID: "test", timeZoneIdentifier: "UTC")
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let first = try XCTUnwrap(try wire(5, 1, position: 0).pumpClock.date(in: utc))
        let sameDayRows = try [wire(1, 3)]
        try sameDay.reconcilePicture {
            try sameDay.ingestBolusJournal(sameDayRows, full: true, at: first)
            try sameDay.settleDailyBoluses(dailyAnchor(bolus: 3, at: first), completeAt: first, quietBolusStatus: true)
            try sameDay.finishPicture(at: first)
        }
        try sameDay.acknowledgeEvents(sameDay.pendingEvents().map(\.receipt))
        let sent2 = first.addingTimeInterval(60)
        let op2 = try sameDay.prepare(kind: .bolus, parameters: .init(requestedSteps: 20),
                                      at: sent2, pumpTime: sent2, automatic: true, id: "smb-same-day")
        try sameDay.markTransmissionStarted(op2.id, at: sent2)
        try sameDay.markUncertain(op2.id, reason: "reply lost")
        let rev2 = sameDay.snapshot.decisionRevision
        // 20 steps = 0.500 U -> 20 portions slow: 5.2 + 19*5.0 + 5.0 = 105.2s; read at +106s settles.
        let read2 = sent2.addingTimeInterval(106)
        try sameDay.reconcilePicture {
            try sameDay.ingestBolusJournal(sameDayRows, full: true, at: read2)
            try sameDay.settleDailyBoluses(dailyAnchor(bolus: 3, at: read2), completeAt: read2, quietBolusStatus: true)
            try sameDay.finishPicture(at: read2)
        }
        XCTAssertEqual(sameDay.operation(op2.id)?.phase, .notExecuted)
        XCTAssertNil(sameDay.operation(op2.id)?.confirmedSteps)
        XCTAssertGreaterThan(sameDay.snapshot.decisionRevision, rev2)
        XCTAssertEqual(sameDay.snapshot.lastReconciledAt, read2)
    }

    // Scenario 2: all 7 negative subcases must keep unacknowledged SMB in .uncertain.
    func testUnacknowledgedSMBStaysUncertainWhenAnySafetyPreconditionFails() throws {
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let baseTime = try XCTUnwrap(try wire(10, 1, position: 0).pumpClock.date(in: utc))
        let coveredRows = try [wire(1, 3), wire(0, 8, index: 1, hour: 18, day: 29)]

        func makeOpenSMB(_ name: String, rows: [WalnutBolusRecord] = coveredRows,
                         establishPicture: Bool = true, steps: Int = 20) throws -> (PumpStore, PumpOperation, Date) {
            let s = try PumpStore(file: folder.appendingPathComponent("\(name).json"),
                                  deviceID: "test", timeZoneIdentifier: "UTC")
            let t0 = baseTime.addingTimeInterval(-300)
            if establishPicture {
                try s.reconcilePicture {
                    try s.ingestBolusJournal(rows, full: true, at: t0)
                    try s.settleDailyBoluses(dailyAnchor(bolus: 3, at: t0, previous: 8), completeAt: t0, quietBolusStatus: true)
                }
                try s.acknowledgeEvents(s.pendingEvents().map(\.receipt))
            }
            let sent = baseTime
            let op = try s.prepare(kind: .bolus, parameters: .init(requestedSteps: steps),
                                   at: sent, pumpTime: sent, automatic: true, id: "op-\(name)")
            try s.markTransmissionStarted(op.id, at: sent)
            try s.markUncertain(op.id, reason: "reply lost")
            return (s, op, sent)
        }

        // (i) quietBolusStatus == false
        do {
            let (s, op, sent) = try makeOpenSMB("not-quiet")
            let readAt = sent.addingTimeInterval(600)
            try s.reconcilePicture {
                try s.ingestBolusJournal(coveredRows, full: true, at: readAt)
                try s.settleDailyBoluses(dailyAnchor(bolus: 3, at: readAt, previous: 8), completeAt: readAt, quietBolusStatus: false)
                try s.finishPicture(at: readAt)
            }
            XCTAssertEqual(s.operation(op.id)?.phase, .uncertain)
            XCTAssertNil(s.snapshot.lastReconciledAt)
        }

        // (ii) before conservative BolusTiming slow window (20 steps = 105.2s; read at 105.0s must stay uncertain)
        do {
            let (s, op, sent) = try makeOpenSMB("too-early")
            let readAt = sent.addingTimeInterval(105.0)
            try s.reconcilePicture {
                try s.ingestBolusJournal(coveredRows, full: true, at: readAt)
                try s.settleDailyBoluses(dailyAnchor(bolus: 3, at: readAt, previous: 8), completeAt: readAt, quietBolusStatus: true)
                try s.finishPicture(at: readAt)
            }
            XCTAssertEqual(s.operation(op.id)?.phase, .uncertain)
            XCTAssertNil(s.snapshot.lastReconciledAt)
        }

        // (iii) incomplete archive / lastFullBolusHistoryAt != readAt
        do {
            let (s, op, sent) = try makeOpenSMB("not-full")
            let readAt = sent.addingTimeInterval(600)
            try s.reconcilePicture {
                try s.settleDailyBoluses(dailyAnchor(bolus: 3, at: readAt, previous: 8), completeAt: readAt, quietBolusStatus: true)
                try s.finishPicture(at: readAt)
            }
            XCTAssertEqual(s.operation(op.id)?.phase, .uncertain)
            XCTAssertNil(s.snapshot.lastReconciledAt)
        }

        // (iv) day not covered (no row before today and no dailyBolusPicture prior to sentAt)
        do {
            let (s, op, sent) = try makeOpenSMB("uncovered", rows: try [wire(1, 3)], establishPicture: false)
            let readAt = sent.addingTimeInterval(600)
            try s.reconcilePicture {
                try s.ingestBolusJournal(try [wire(1, 3)], full: true, at: readAt)
                try s.settleDailyBoluses(dailyAnchor(bolus: 3, at: readAt, previous: 8), completeAt: readAt, quietBolusStatus: true)
                try s.finishPicture(at: readAt)
            }
            XCTAssertEqual(s.operation(op.id)?.phase, .uncertain)
            XCTAssertNil(s.snapshot.lastReconciledAt)
        }

        // (v) statusGapSteps > 1 or repeatedBroken == true
        do {
            let (s, op, sent) = try makeOpenSMB("status-gap")
            let readAt = sent.addingTimeInterval(600)
            let gapped = try datedAnchor(todayDay: (26, 11, 30), todayBolus: 3,
                                         prevDay: (26, 11, 29), prevBolus: 8,
                                         pumpHour: 13, pumpMinute: 20, capturedAt: readAt,
                                         statusTotalOverride: 3 + 4 + 2) // gap == 2
            try s.reconcilePicture {
                try s.ingestBolusJournal(coveredRows, full: true, at: readAt)
                try s.settleDailyBoluses(gapped, completeAt: readAt, quietBolusStatus: true)
                try s.finishPicture(at: readAt)
            }
            XCTAssertEqual(s.operation(op.id)?.phase, .uncertain)

            let readAt2 = sent.addingTimeInterval(900)
            let broken = try datedAnchor(todayDay: (26, 11, 30), todayBolus: 3,
                                         prevDay: (26, 11, 29), prevBolus: 8,
                                         pumpHour: 13, pumpMinute: 25, capturedAt: readAt2,
                                         repeatedBroken: true)
            try s.reconcilePicture {
                try s.ingestBolusJournal(coveredRows, full: true, at: readAt2)
                try s.settleDailyBoluses(broken, completeAt: readAt2, quietBolusStatus: true)
                try s.finishPicture(at: readAt2)
            }
            XCTAssertEqual(s.operation(op.id)?.phase, .uncertain)
        }

        // (vi) clockChanged after sentAt
        do {
            let (s, op, sent) = try makeOpenSMB("clock-changed")
            try s.advanceClockEpoch(timeZoneIdentifier: "UTC", at: sent.addingTimeInterval(30))
            let readAt = sent.addingTimeInterval(600)
            try s.reconcilePicture {
                try s.ingestBolusJournal(coveredRows, full: true, at: readAt)
                try s.settleDailyBoluses(dailyAnchor(bolus: 3, at: readAt, previous: 8), completeAt: readAt, quietBolusStatus: true)
                try s.finishPicture(at: readAt)
            }
            XCTAssertEqual(s.operation(op.id)?.phase, .uncertain)
        }

        // (vii) two competing open boluses on the same day
        do {
            let (s, op1, sent) = try makeOpenSMB("two-open")
            let raw = try JSONEncoder().encode(s.snapshot)
            var dict = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            var ops = try XCTUnwrap(dict["operations"] as? [[String: Any]])
            var copy = ops[0]
            copy["id"] = "op-two-open-2"
            ops.append(copy)
            dict["operations"] = ops
            let twoFile = folder.appendingPathComponent("two-open-reloaded.json")
            try JSONSerialization.data(withJSONObject: dict).write(to: twoFile)
            let twoStore = try PumpStore(file: twoFile, deviceID: "test", requireExisting: true)
            let readAt = sent.addingTimeInterval(600)
            try twoStore.reconcilePicture {
                try twoStore.ingestBolusJournal(coveredRows, full: true, at: readAt)
                try twoStore.settleDailyBoluses(dailyAnchor(bolus: 3, at: readAt, previous: 8), completeAt: readAt, quietBolusStatus: true)
                try twoStore.finishPicture(at: readAt)
            }
            XCTAssertEqual(twoStore.operation(op1.id)?.phase, .uncertain)
            XCTAssertEqual(twoStore.operation("op-two-open-2")?.phase, .uncertain)
        }
    }

    // Scenario 3: a late unique matching bolus record after .notExecuted rebinds under the same op.id.
    func testLateBolusRecordAfterNotExecutedRebindsUnderSameOperationID() throws {
        let journal = try store()
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let baseRows = try [wire(1, 3), wire(0, 8, index: 1, hour: 18, day: 29)]
        let first = try XCTUnwrap(try wire(5, 1, position: 0).pumpClock.date(in: utc))
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(baseRows, full: true, at: first)
            try journal.settleDailyBoluses(dailyAnchor(bolus: 3, at: first, previous: 8), completeAt: first, quietBolusStatus: true)
        }
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        let sent = first.addingTimeInterval(60)
        let op = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 20),
                                     at: sent, pumpTime: sent, automatic: true, id: "late-after-notexec")
        try journal.markTransmissionStarted(op.id, at: sent)
        try journal.markUncertain(op.id, reason: "reply lost")

        let quietAt = sent.addingTimeInterval(200)
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(baseRows, full: true, at: quietAt)
            try journal.settleDailyBoluses(dailyAnchor(bolus: 3, at: quietAt, previous: 8), completeAt: quietAt, quietBolusStatus: true)
            try journal.finishPicture(at: quietAt)
        }
        XCTAssertEqual(journal.operation(op.id)?.phase, .notExecuted)
        let noteAfterResolve = try XCTUnwrap(journal.operation(op.id)?.resolutionNote)
        let revAfterNotExec = journal.snapshot.decisionRevision

        // Late unique record matching op arrives in full archive with agreeing 0x26.
        let lateAt = quietAt.addingTimeInterval(120)
        let lateRows = try [wire(6, 20), wire(1, 3, index: 1), wire(0, 8, index: 2, hour: 18, day: 29)]
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(lateRows, full: true, at: lateAt)
            try journal.settleDailyBoluses(dailyAnchor(bolus: 23, at: lateAt, previous: 8), completeAt: lateAt, quietBolusStatus: true)
            try journal.finishPicture(at: lateAt)
        }
        let confirmed = try XCTUnwrap(journal.operation(op.id))
        XCTAssertEqual(confirmed.phase, .confirmed)
        XCTAssertEqual(confirmed.confirmedSteps, 20)
        XCTAssertEqual(confirmed.resolutionNote, noteAfterResolve)
        XCTAssertGreaterThan(journal.snapshot.decisionRevision, revAfterNotExec)
        let opEvents = journal.snapshot.events.filter { $0.id == "apex:test:op:\(op.id)" }
        XCTAssertEqual(opEvents.count, 1)
        XCTAssertEqual(opEvents.first?.deliveredSteps, 20)
        XCTAssertEqual(opEvents.first?.isMutable, false)
        // Re-reading does not duplicate.
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(lateRows, full: true, at: lateAt.addingTimeInterval(60))
            try journal.settleDailyBoluses(dailyAnchor(bolus: 23, at: lateAt.addingTimeInterval(60), previous: 8),
                                           completeAt: lateAt.addingTimeInterval(60), quietBolusStatus: true)
            try journal.finishPicture(at: lateAt.addingTimeInterval(60))
        }
        XCTAssertEqual(journal.snapshot.events.filter { $0.id == "apex:test:op:\(op.id)" }.count, 1)
    }

    // Scenario 4: partial immediate bolus in full archive 0x01 finalizes on quiet read + agreeing 0x26
    // when progressAhead == false, and stays mutable if progressAhead == true.
    func testPartialImmediateBolusInFullArchiveFinalizesOnQuietReadWithAgreeingCounter() throws {
        let journal = try store()
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let sent = try XCTUnwrap(try wire(6, 1, position: 0).pumpClock.date(in: utc))
        let op = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 40),
                                     at: sent, pumpTime: sent, automatic: false, id: "partial-bolus")
        try journal.markTransmissionStarted(op.id, at: sent)
        try journal.markUncertain(op.id, reason: "BLE dropped mid-bolus")

        let partialRows = try [partialWire(minute: 6, requested: 40, delivered: 16),
                               wire(0, 8, index: 1, hour: 18, day: 29)]
        let t1 = sent.addingTimeInterval(60)
        // Partial bolus from 0x01 stays mutable with bolusEndUnknown before quiet reconciliation (no legacyPartial workaround).
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(partialRows, full: true, at: t1)
            try journal.settleDailyBoluses(dailyAnchor(bolus: 16, at: t1, previous: 8), completeAt: t1, quietBolusStatus: false)
            try journal.finishPicture(at: t1)
        }
        XCTAssertEqual(journal.operation(op.id)?.phase, .uncertain)
        XCTAssertTrue(journal.snapshot.historyIssues.contains { $0.kind == .bolusEndUnknown })
        XCTAssertEqual(journal.snapshot.events.first(where: { $0.id == "apex:test:op:\(op.id)" })?.isMutable, true)

        // Quiet full read with agreeing 0x26 finalizes under the same op.id.
        let t2 = sent.addingTimeInterval(120)
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(partialRows, full: true, at: t2)
            try journal.settleDailyBoluses(dailyAnchor(bolus: 16, at: t2, previous: 8), completeAt: t2, quietBolusStatus: true)
            try journal.finishPicture(at: t2)
        }
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))
        try journal.finishPicture(at: t2)
        let confirmed = try XCTUnwrap(journal.operation(op.id))
        XCTAssertEqual(confirmed.phase, .confirmed)
        XCTAssertEqual(confirmed.confirmedSteps, 16)
        XCTAssertFalse(journal.snapshot.historyIssues.contains { $0.kind == .bolusEndUnknown })
        let event = try XCTUnwrap(journal.snapshot.events.first { $0.id == "apex:test:op:\(op.id)" })
        XCTAssertEqual(event.deliveredSteps, 16)
        XCTAssertEqual(event.valueSteps, 40)
        XCTAssertEqual(event.isMutable, false)
        XCTAssertEqual(journal.snapshot.lastReconciledAt, t2)

        // If observed progress is ahead of archive, quiet read must NOT finalize.
        let aheadJournal = try PumpStore(file: folder.appendingPathComponent("progress-ahead.json"),
                                         deviceID: "test", timeZoneIdentifier: "UTC")
        let aheadOp = try aheadJournal.prepare(kind: .bolus, parameters: .init(requestedSteps: 40),
                                               at: sent, pumpTime: sent, automatic: false, id: "ahead-bolus")
        try aheadJournal.markTransmissionStarted(aheadOp.id, at: sent)
        try aheadJournal.markAccepted(aheadOp.id, at: sent)
        try aheadJournal.observeProgress(aheadOp.id, deliveredSteps: 24, at: sent.addingTimeInterval(10))
        try aheadJournal.markUncertain(aheadOp.id, reason: "BLE dropped")
        try aheadJournal.reconcilePicture {
            try aheadJournal.ingestBolusJournal(partialRows, full: true, at: t2)
            try aheadJournal.settleDailyBoluses(dailyAnchor(bolus: 16, at: t2, previous: 8), completeAt: t2, quietBolusStatus: true)
            try aheadJournal.finishPicture(at: t2)
        }
        XCTAssertEqual(aheadJournal.operation(aheadOp.id)?.phase, .uncertain)
        XCTAssertTrue(aheadJournal.snapshot.historyIssues.contains { $0.kind == .progressAheadOfHistory })
        XCTAssertEqual(aheadJournal.snapshot.events.first(where: { $0.id == "apex:test:op:\(aheadOp.id)" })?.isMutable, true)
    }

    // Scenario 5 & 6: error before transmission stays .notSent; 2 ambiguous matching records stay .uncertain even on quiet read.
    func testNotSentBeforeTransmissionAndAmbiguousBolusRecordsStaySafe() throws {
        // Scenario 5: error before send -> .notSent, no event, does not block reconciliation.
        let notSentStore = try PumpStore(file: folder.appendingPathComponent("not-sent.json"),
                                         deviceID: "test", timeZoneIdentifier: "UTC")
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let t0 = try XCTUnwrap(try wire(5, 1, position: 0).pumpClock.date(in: utc))
        let op = try notSentStore.prepare(kind: .bolus, parameters: .init(requestedSteps: 20),
                                          at: t0, pumpTime: t0, automatic: true, id: "pre-write-fail")
        try notSentStore.markNotSent(op.id, reason: "preflight failed")
        try notSentStore.ingestBolusJournal([], full: true, at: t0.addingTimeInterval(10))
        try notSentStore.finishPicture(at: t0.addingTimeInterval(10))
        XCTAssertEqual(notSentStore.operation(op.id)?.phase, .notSent)
        XCTAssertNil(notSentStore.operation(op.id)?.sentAt)
        XCTAssertTrue(notSentStore.snapshot.events.isEmpty)
        XCTAssertEqual(notSentStore.snapshot.lastReconciledAt, t0.addingTimeInterval(10))

        // Scenario 6: two matching bolus records raise ambiguousOperation and block auto-.notExecuted.
        let ambigStore = try PumpStore(file: folder.appendingPathComponent("ambig-bolus.json"),
                                       deviceID: "test", timeZoneIdentifier: "UTC")
        let priorRow = try wire(0, 8, index: 0, hour: 18, day: 29)
        try ambigStore.ingestBolusJournal([priorRow], full: true, at: t0.addingTimeInterval(-300))
        try ambigStore.acknowledgeEvents(ambigStore.pendingEvents().map(\.receipt))
        let sent = t0
        let ambigOp = try ambigStore.prepare(kind: .bolus, parameters: .init(requestedSteps: 20),
                                             at: sent, pumpTime: sent, automatic: true, id: "ambig-smb")
        try ambigStore.markTransmissionStarted(ambigOp.id, at: sent)
        try ambigStore.markUncertain(ambigOp.id, reason: "reply lost")
        let twoMatches = try [wire(6, 20, index: 0), wire(5, 20, index: 1), wire(0, 8, index: 2, hour: 18, day: 29)]
        let readAt = sent.addingTimeInterval(300)
        try ambigStore.reconcilePicture {
            try ambigStore.ingestBolusJournal(twoMatches, full: true, at: readAt)
            try ambigStore.settleDailyBoluses(dailyAnchor(bolus: 40, at: readAt, previous: 8), completeAt: readAt, quietBolusStatus: true)
            try ambigStore.finishPicture(at: readAt)
        }
        XCTAssertEqual(ambigStore.operation(ambigOp.id)?.phase, .uncertain)
        XCTAssertTrue(ambigStore.snapshot.historyIssues.contains { $0.kind == .ambiguousOperation && $0.key == ambigOp.id })
        XCTAssertNil(ambigStore.snapshot.lastReconciledAt)
    }

    func testConservativeBolusWindowMatchesDonorBolusTiming() {
        // Apex v4 BolusTiming.kt slow speed: 5200 + (portions - 1) * 5000 + AFTER_END_MS (5000).
        XCTAssertEqual(PumpStore.conservativeBolusWindow(requestedSteps: 1), 10.2, accuracy: 1e-6)
        XCTAssertEqual(PumpStore.conservativeBolusWindow(requestedSteps: 19), 100.2, accuracy: 1e-6)
        XCTAssertEqual(PumpStore.conservativeBolusWindow(requestedSteps: 20), 105.2, accuracy: 1e-6)
        XCTAssertEqual(PumpStore.conservativeBolusWindow(requestedSteps: 40), 105.2, accuracy: 1e-6)
        XCTAssertEqual(PumpStore.conservativeBolusWindow(requestedSteps: 300), 755.2, accuracy: 1e-6)
        XCTAssertEqual(PumpStore.conservativeBolusWindow(requestedSteps: 600), 755.2, accuracy: 1e-6)
        XCTAssertEqual(PumpStore.conservativeBolusWindow(requestedSteps: 800), 1005.2, accuracy: 1e-6)
        XCTAssertEqual(PumpStore.minimumUnacknowledgedBolusSettlementWindow, 105.2, accuracy: 1e-6)
    }

    func testTinySMBRequiresMinimumSettlementFloorAndLatePartialAfterNotExecutedStaysMutableUntilQuiet() throws {
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let baseRows = try [wire(1, 3), wire(0, 8, index: 1, hour: 18, day: 29)]
        let first = try XCTUnwrap(try wire(5, 1, position: 0).pumpClock.date(in: utc))
        let journal = try store()
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(baseRows, full: true, at: first)
            try journal.settleDailyBoluses(dailyAnchor(bolus: 3, at: first, previous: 8), completeAt: first, quietBolusStatus: true)
        }
        try journal.acknowledgeEvents(journal.pendingEvents().map(\.receipt))

        // 0.1 U (4 steps): donor BolusTiming is 25.2 s, but archive-lag floor holds .uncertain until 105.2 s.
        let sent = first.addingTimeInterval(60)
        let op = try journal.prepare(kind: .bolus, parameters: .init(requestedSteps: 4),
                                     at: sent, pumpTime: sent, automatic: true, id: "tiny-smb")
        try journal.markTransmissionStarted(op.id, at: sent)
        try journal.markUncertain(op.id, reason: "reply lost")

        let earlyQuiet = sent.addingTimeInterval(60)
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(baseRows, full: true, at: earlyQuiet)
            try journal.settleDailyBoluses(dailyAnchor(bolus: 3, at: earlyQuiet, previous: 8), completeAt: earlyQuiet, quietBolusStatus: true)
            try journal.finishPicture(at: earlyQuiet)
        }
        XCTAssertEqual(journal.operation(op.id)?.phase, .uncertain)

        let settledQuiet = sent.addingTimeInterval(106)
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(baseRows, full: true, at: settledQuiet)
            try journal.settleDailyBoluses(dailyAnchor(bolus: 3, at: settledQuiet, previous: 8), completeAt: settledQuiet, quietBolusStatus: true)
            try journal.finishPicture(at: settledQuiet)
        }
        XCTAssertEqual(journal.operation(op.id)?.phase, .notExecuted)
        XCTAssertNotNil(journal.operation(op.id)?.completedAt)

        // Late partial record arriving on a non-quiet read must NOT treat .notExecuted's completedAt as terminalEvidence.
        let lateNonQuiet = settledQuiet.addingTimeInterval(30)
        let partialRows = try [partialWire(minute: 6, requested: 4, delivered: 2),
                               wire(1, 3, index: 1),
                               wire(0, 8, index: 2, hour: 18, day: 29)]
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(partialRows, full: true, at: lateNonQuiet)
            try journal.settleDailyBoluses(dailyAnchor(bolus: 5, at: lateNonQuiet, previous: 8), completeAt: lateNonQuiet, quietBolusStatus: false)
            try journal.finishPicture(at: lateNonQuiet)
        }
        XCTAssertEqual(journal.operation(op.id)?.phase, .uncertain)
        XCTAssertNil(journal.operation(op.id)?.completedAt)
        XCTAssertEqual(journal.snapshot.events.first(where: { $0.id == "apex:test:op:\(op.id)" })?.isMutable, true)

        // Subsequent quiet read finalizes the partial bolus cleanly.
        let lateQuiet = lateNonQuiet.addingTimeInterval(30)
        try journal.reconcilePicture {
            try journal.ingestBolusJournal(partialRows, full: true, at: lateQuiet)
            try journal.settleDailyBoluses(dailyAnchor(bolus: 5, at: lateQuiet, previous: 8), completeAt: lateQuiet, quietBolusStatus: true)
            try journal.finishPicture(at: lateQuiet)
        }
        XCTAssertEqual(journal.operation(op.id)?.phase, .confirmed)
        XCTAssertEqual(journal.operation(op.id)?.confirmedSteps, 2)
        XCTAssertEqual(journal.snapshot.events.first(where: { $0.id == "apex:test:op:\(op.id)" })?.isMutable, false)
    }
}
