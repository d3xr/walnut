// SPDX-License-Identifier: MIT
import XCTest
import WalnutState
import WalnutProtocol

final class Apex412ReplayTests: XCTestCase {
    #if os(macOS) || os(Linux)
    func testEveryDiagnosticInArrivalOrderAgainstTheDurableJournal() throws {
        let replay = try Apex412TimelineReplay()
        addTeardownBlock { try replay.close() }
        try replay.runTimeline()
    }

    func testReopenEntireLegacyJournalWithoutRepublishingAnyArchivedDelivery() throws {
        let replay = try Apex412TimelineReplay()
        addTeardownBlock { try replay.close() }
        try replay.reopenArchive()
    }

    func testReopenSanitizedXRBuild37JournalPreservesAllEventsWithoutDuplicates() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Apex412/trio-37-xr-sanitized.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.path), "Sanitized XR Build 37 journal fixture must be present")
        let target = folder.appendingPathComponent("xr37.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture, to: target)
        let store = try PumpStore(file: target, deviceID: "xr-device", requireExisting: true)
        let snapshot = store.snapshot
        XCTAssertEqual(snapshot.events.count, 566)
        XCTAssertEqual(Set(snapshot.events.map(\.id)).count, snapshot.events.count)
        XCTAssertTrue(store.pendingEvents().isEmpty)
        let byID = Dictionary(uniqueKeysWithValues: snapshot.events.map { ($0.id, $0) })
        let missing = snapshot.historyEventIDs.filter { byID[$0.value] == nil }
        // Exact 10 pre-Dec-2 tempBasal keys from Nov 30 - Dec 2 whose historyEventIDs entries
        // were retained in the XR journal snapshot without event rows after instance rotation.
        let expectedOrphanKeys: Set<String> = [
            "tbr:1a0b1e0d3500:0:7200",
            "tbr:1a0c010e1700:33:1800",
            "tbr:1a0c010e2c00:51:1800",
            "tbr:1a0c02142200:32:1800",
            "tbr:1a0c02142500:0:1800",
            "tbr:1a0c02143000:0:1800",
            "tbr:1a0c02150400:40:1800",
            "tbr:1a0c02151e00:0:1800",
            "tbr:1a0c02160d06:40:1800",
            "tbr:1a0c02170a00:80:1800",
        ]
        XCTAssertEqual(Set(missing.keys), expectedOrphanKeys)
        for (_, id) in snapshot.historyEventIDs where id.contains(":op:") {
            XCTAssertNotNil(byID[id], "Missing event for owned operation \(id)")
        }
        let reopened = try PumpStore(file: target, deviceID: "xr-device", requireExisting: true)
        XCTAssertEqual(reopened.snapshot.events, snapshot.events)
        XCTAssertTrue(reopened.pendingEvents().isEmpty)
    }
    #endif

    // trio-28-apex-journal.json operations 37/38 (zero-based), tempBasals 9/10.
    // These are decoded 4.12 observations, not reconstructed GATT packets.
    private struct Capture: Decodable {
        struct Operation: Decodable {
            let createdAt, sentAt, acceptedAt, completedAt, pumpTime: Date
            let historyKey: String
            let parameters: PumpOperationParameters
        }
        struct Row: Decodable {
            struct Readback: Decodable {
                let actualStart, statusClock: String?
                let result, deliveredSteps: Int?
                let inactiveStatusConfirmedAt: Double?
                let openStarts, seriesStarts: [String]?
                let completed: [UInt8]?
            }
            let sourceLine: Int
            let at, event: String
            let readback: Readback?
        }
        let operations: [Operation]
        let history: [PumpTempBasalEvidence]
        let counterAnchors: [PumpDailyCounterAnchor]
        let readbacks: [Row]

        func readback(_ line: Int) throws -> Row.Readback {
            try XCTUnwrap(readbacks.first { $0.sourceLine == line }?.readback)
        }
    }

    private var capture: Capture!
    private var folder: URL!
    private var file: URL { folder.appendingPathComponent("pump.json") }

    override func setUpWithError() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Apex412/trio-28.json")
        capture = try JSONDecoder().decode(Capture.self, from: Data(contentsOf: fixture))
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    private func openStore() throws -> PumpStore {
        try PumpStore(file: file, deviceID: "replay", timeZoneIdentifier: "Europe/Moscow")
    }

    private func replayStart(_ op: Capture.Operation, record: PumpTempBasalEvidence, id: String,
                             store: PumpStore) throws {
        try store.prepare(kind: .tempBasal, parameters: op.parameters, at: op.createdAt,
                          pumpTime: op.pumpTime, automatic: true, id: id)
        try store.markTransmissionStarted(id, at: op.sentAt)
        try store.markAccepted(id, at: op.acceptedAt)
        try store.ingestTempBasals([record], receivedAt: op.completedAt)
        XCTAssertEqual(store.operation(id)?.historyKey, op.historyKey)
        XCTAssertEqual(store.operation(id)?.phase, .confirmed)
    }

    func testConfirmedZeroProgramsKeepSeparateIntervalsAndOnlySecondHasTerminalEvidence() throws {
        let store = try openStore()
        let first = capture.history[1], terminal = capture.history[2]
        let activeRead = try capture.readback(1537)
        XCTAssertTrue(try XCTUnwrap(activeRead.openStarts).contains(terminal.rawClockKey))
        // At this earlier read the successor was active. Its terminal volume arrives at line 1632.
        let second = PumpTempBasalEvidence(rawClockKey: terminal.rawClockKey, startDate: terminal.startDate,
            plannedDuration: terminal.plannedDuration, rateSteps: terminal.rateSteps, active: true)
        try replayStart(capture.operations[1], record: first, id: "first", store: store)
        let firstID = try XCTUnwrap(store.snapshot.events.first?.id)
        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
        try replayStart(capture.operations[2], record: second, id: "second", store: store)
        let finished = try capture.readback(1632)
        XCTAssertEqual(finished.actualStart, second.rawClockKey)
        XCTAssertEqual(finished.result, 1)
        XCTAssertEqual(finished.deliveredSteps, terminal.deliveredSteps)
        try store.ingestTempBasals([terminal], receivedAt: Date(timeIntervalSince1970: XCTUnwrap(finished.inactiveStatusConfirmedAt)))
        let events = store.snapshot.events
        let older = try XCTUnwrap(events.first { $0.id == firstID })
        let newer = try XCTUnwrap(events.first { $0.id == "apex:replay:op:second" })
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(older.endDate, newer.startDate, "The confirmed successor replaced the first program in the single running slot")
        XCTAssertNil(older.deliveredSteps, "The pump supplied no terminal volume for the superseded program")
        XCTAssertNil(store.snapshot.tempBasals.first { $0.key == first.key }?.actualEndDate)
        XCTAssertEqual(newer.endDate, terminal.startDate.addingTimeInterval(terminal.plannedDuration))
        let reportedEnd = try XCTUnwrap(terminal.actualEndDate)
        XCTAssertEqual(store.snapshot.tempBasals.first { $0.key == terminal.key }?.actualEndDate, reportedEnd)
        XCTAssertEqual(reportedEnd.timeIntervalSince(newer.endDate), 60)
        XCTAssertEqual(newer.deliveredSteps, 0)
        XCTAssertFalse(newer.isMutable)

        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
        let reopened = try openStore()
        // JSONL 1808: both starts remain in the archive; no new 0x0B result.
        let series = [second, first].map {
            PumpTempBasalEvidence(rawClockKey: $0.rawClockKey, startDate: $0.startDate,
                plannedDuration: $0.plannedDuration, rateSteps: $0.rateSteps, deliveredSteps: 0)
        }
        let repeated = try capture.readback(1808)
        XCTAssertEqual(Array(try XCTUnwrap(repeated.seriesStarts).prefix(2)), series.map(\.rawClockKey))
        try reopened.ingestTempBasals(series, receivedAt: Date(timeIntervalSince1970: XCTUnwrap(repeated.inactiveStatusConfirmedAt)))
        XCTAssertEqual(reopened.snapshot.events, events)
        XCTAssertTrue(reopened.pendingEvents().isEmpty)
    }

    func testDailyRolloverLeavesNewDaysBasalForTheFollowingPeriod() throws {
        // Decoded 4.12 journals bracketing the pump's local midnight, followed by
        // the 00:09 sample in the handoff. No new bolus was delivered in either interval.
        let store = try openStore()
        let anchors = capture.counterAnchors
        XCTAssertEqual(anchors.map(\.today.basalSteps), [710, 4, 6])
        XCTAssertEqual(anchors.map(\.today.bolusSteps), [256, 0, 0])
        try store.observeDailyCounters(anchors[0])
        try store.observeDailyCounters(anchors[1])
        let first = try XCTUnwrap(store.snapshot.lastMeasuredDeliveryInterval)
        XCTAssertEqual(first.basalSteps, 864 - 710)
        XCTAssertEqual(first.tempBasalSteps, 0)
        let reopened = try openStore()
        try reopened.observeDailyCounters(anchors[2])
        let second = try XCTUnwrap(reopened.snapshot.lastMeasuredDeliveryInterval)
        XCTAssertEqual(second.start, first.end)
        XCTAssertEqual(second.basalSteps, 6)
        XCTAssertEqual(second.bolusSteps, 0)
        XCTAssertEqual(second.tempBasalSteps, 0)
        XCTAssertTrue(reopened.snapshot.events.isEmpty)
    }

    func testLostWriteResponseResolvesOnceFromSixDeliveredStepsAfterRestart() throws {
        // JSONL 5–8: write-completed followed by command-failed/uncertain.
        // Journal operation 22 subsequently matched a cancelled program with 6 delivered steps.
        let store = try openStore()
        let op = capture.operations[0]
        XCTAssertEqual(capture.readbacks.filter { (5...8).contains($0.sourceLine) }.map(\.event),
                       ["command-prepared", "transmission-started", "write-completed", "command-failed"])
        let operation = try store.prepare(kind: .tempBasal, parameters: op.parameters,
            at: op.createdAt, pumpTime: op.pumpTime, automatic: false, id: "lost-reply")
        try store.markTransmissionStarted(operation.id, at: op.sentAt)
        try store.markUncertain(operation.id, reason: "write-completed then command-failed")
        let reopened = try openStore()
        XCTAssertEqual(reopened.operation(operation.id)?.sentAt, op.sentAt)
        XCTAssertNil(reopened.operation(operation.id)?.confirmedSteps)
        XCTAssertTrue(reopened.snapshot.events.isEmpty)
        XCTAssertThrowsError(try reopened.markTransmissionStarted(operation.id)) { error in
            XCTAssertEqual(error as? PumpStoreError, .invalidTransition)
        }
        XCTAssertThrowsError(try reopened.prepare(kind: .tempBasal, parameters: operation.parameters)) { error in
            XCTAssertEqual(error as? PumpStoreError, .pendingOperation)
        }
        let terminal = capture.history[0], read = op.completedAt
        try reopened.ingestTempBasals([terminal], receivedAt: read)
        XCTAssertEqual(reopened.operation(operation.id)?.phase, .confirmed)
        XCTAssertEqual(reopened.operation(operation.id)?.confirmedSteps, 6)
        XCTAssertEqual(reopened.snapshot.events.map(\.id), ["apex:replay:op:lost-reply"])
        XCTAssertEqual(reopened.snapshot.events.first?.deliveredSteps, 6)
        try reopened.acknowledgeEvents(reopened.pendingEvents().map(\.receipt))
        try reopened.ingestTempBasals([terminal], receivedAt: read)
        XCTAssertEqual(reopened.snapshot.operations.count, 1)
        XCTAssertEqual(reopened.snapshot.events.count, 1)
        XCTAssertTrue(reopened.pendingEvents().isEmpty)
    }
}
