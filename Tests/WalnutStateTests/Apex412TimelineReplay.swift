// SPDX-License-Identifier: MIT
import Foundation
import XCTest
import WalnutState
import WalnutProtocol

#if os(macOS) || os(Linux)

/// Decoded observations from a 4.12 bench. JSONL order is authoritative, also within one second.
/// The journal supplies intent parameters and archive key → plan lookup. Its final quantities
/// are never fed into a running TBR before the relevant 0x0B appears in the trace.
final class Apex412TimelineReplay {
    private struct Row: Decodable {
        let at, event: String
        let kind: PumpOperationKind?
        let phase: PumpOperationPhase?
        let operationID: String?
        let readback: Readback?
    }
    private struct Readback: Decodable {
        let actualStart, legacyStart, end, statusClock, stage, outcome: String?
        let deliveredSteps, result, durationMinutes, declared, frames: Int?
        let finishedRead, statusActive: Bool?
        let openStarts, seriesStarts: [String]?
        let completed, planned: [Int]?
        let inactiveStatusConfirmedAt: Double?
        let continuousClockAvailable: Bool?
        struct Interruption: Decodable {
            let request: UInt8?
            let frames, declared: Int?
            let reason, stage: String
        }
        let interrupted: Interruption?
    }
    private let fixtureScripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/Apex412")
    private var folder: URL!
    private var fixture: URL { folder.appendingPathComponent("projection") }
    private var archive: PumpStoreSnapshot!
    private let hostTime = ISO8601DateFormatter()
    private let pumpTime: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Europe/Moscow")
        f.dateFormat = "dd.MM.yyyy HH:mm:ss"
        return f
    }()
    private var store: PumpStore!
    private var tracePhases = [String: [String]]()
    private var observedTerminal = [String: [Int]]()
    private var ids = [String: String]()

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var initialized = false
        defer { if !initialized { try? FileManager.default.removeItem(at: folder) } }
        // Locate the original pair in the workspace or use an explicit capture directory on CI.
        // Missing or changed inputs fail this gate. Never put delivery profiles in the checkout.
        let env = ProcessInfo.processInfo.environment
        var workspace = fixtureScripts
        while workspace.path != "/" && !FileManager.default.fileExists(
            atPath: workspace.appendingPathComponent("private/trio-plus-29-handoff-2026-12-01").path
        ) { workspace.deleteLastPathComponent() }
        let source = env["APEX412_CAPTURE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? workspace.appendingPathComponent("private/trio-plus-29-handoff-2026-12-01")
        let project = Process()
        project.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        if FileManager.default.fileExists(atPath: source.appendingPathComponent("trio-28-apex-journal.json").path) {
            project.arguments = ["python3", fixtureScripts.appendingPathComponent("verify_capture.py").path,
                                 source.path, "--project-into", fixture.path]
        } else {
            // Fall back to the checked-in sanitized projection when the private raw capture is absent.
            try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.copyItem(
                at: fixtureScripts.appendingPathComponent("trio-28-projected-archive.json"),
                to: fixture.appendingPathComponent("archive.json")
            )
            try FileManager.default.copyItem(
                at: fixtureScripts.appendingPathComponent("trio-28-projected-timeline.jsonl"),
                to: fixture.appendingPathComponent("timeline.jsonl")
            )
            project.arguments = ["python3", fixtureScripts.appendingPathComponent("verify_capture.py").path,
                                 fixture.path, "--verify-projected", fixture.path]
        }
        try project.run()
        project.waitUntilExit()
        guard project.terminationStatus == 0 else { throw PumpStoreError.invalidEvidence }
        archive = try JSONDecoder().decode(PumpStoreSnapshot.self, from: Data(contentsOf: fixture.appendingPathComponent("archive.json")))
        store = try PumpStore(file: folder.appendingPathComponent("live.json"), deviceID: archive.deviceID,
                              timeZoneIdentifier: archive.timeZoneIdentifier)
        initialized = true
    }
    func close() throws {
        try FileManager.default.removeItem(at: folder)
    }

    private func plan(_ record: PumpTempBasalEvidence, active: Bool) -> PumpTempBasalEvidence {
        var copy = PumpTempBasalEvidence(rawClockKey: record.rawClockKey, startDate: record.startDate,
            plannedDuration: record.plannedDuration, rateSteps: record.rateSteps, percent: record.percent, active: active)
        // Status / archive keys do not contain a measured volume.
        copy.progressMeasured = false
        return copy
    }

    private func confirmedOrder(_ op: PumpOperation, at time: Date) throws {
        let record = try XCTUnwrap(archive.tempBasals.first { $0.key == op.historyKey })
        try store.ingestTempBasals([plan(record, active: true)], receivedAt: time)
        XCTAssertEqual(store.operation(op.id)?.historyKey, record.key)
        let eventID = try XCTUnwrap(store.snapshot.historyEventIDs["tbr:" + record.key])
        XCTAssertNil(store.snapshot.events.first { $0.id == eventID }?.deliveredSteps)
        ids[record.rawClockKey] = eventID
    }

    private func command(_ row: Row, at time: Date, line: Int) throws {
        let id = try XCTUnwrap(row.operationID)
        let op = try XCTUnwrap(archive.operations.first { $0.id == id })
        XCTAssertEqual(row.kind, op.kind, "line \(line)")
        let before = store.snapshot
        tracePhases[id, default: []].append(row.event)
        switch row.event {
        case "command-prepared":
            XCTAssertLessThan(abs(time.timeIntervalSince(op.createdAt)), 1.1)
            try store.prepare(kind: op.kind, parameters: op.parameters, at: op.createdAt, pumpTime: op.pumpTime,
                              automatic: op.automatic, id: id)
            XCTAssertNil(store.operation(id)?.sentAt)
        case "transmission-started":
            let sent = try XCTUnwrap(op.sentAt)
            XCTAssertLessThan(abs(time.timeIntervalSince(sent)), 1.1)
            try store.markTransmissionStarted(id, sessionGeneration: op.sessionGeneration ?? 0, at: sent)
            XCTAssertEqual(store.operation(id)?.sentAt, sent)
        case "write-completed":
            XCTAssertEqual(store.operation(id)?.phase, .transmissionStarted)
            XCTAssertNil(store.operation(id)?.confirmedSteps)
            XCTAssertEqual(store.snapshot.events, before.events)
        case "command-failed":
            switch row.phase {
            case .notSent: try store.markNotSent(id)
            case .uncertain:
                try store.markUncertain(id, reason: "capture: write-completed, response lost")
                XCTAssertThrowsError(try store.markTransmissionStarted(id))
            default: XCTFail("Unknown failure at line \(line)")
            }
            XCTAssertNil(store.operation(id)?.historyKey)
            XCTAssertEqual(store.snapshot.events, before.events)
        case "command-finished":
            let accepted = try XCTUnwrap(op.acceptedAt)
            let completed = try XCTUnwrap(op.completedAt)
            XCTAssertLessThan(abs(time.timeIntervalSince(completed)), 1.1)
            try store.markAccepted(id, at: accepted)
            switch op.kind {
            case .tempBasal: try confirmedOrder(op, at: completed)
            case .bolus:
                let record = try XCTUnwrap(archive.boluses.first { $0.key == op.historyKey })
                try store.ingestBoluses([record], receivedAt: completed, fullHistory: false)
                XCTAssertEqual(store.operation(id)?.confirmedSteps, op.confirmedSteps)
                XCTAssertEqual(store.operation(id)?.historyKey, op.historyKey)
            case .suspend, .resume:
                try store.observeBasalState(suspended: op.kind == .suspend, rateSteps: nil, at: completed,
                                            transitionDate: completed, confirming: id)
            case .profile:
                let steps = try XCTUnwrap(op.parameters.profileSteps)
                try store.recordProfileReadback(steps: steps, at: completed)
                fallthrough
            default: try store.confirm(id, at: completed)
            }
        default: XCTFail("Unexpected lifecycle event at line \(line)")
        }
        XCTAssertEqual(store.operation(id)?.phase, row.phase, "line \(line)")
    }

    private func readback(_ b: Readback, at time: Date, line: Int) throws {
        let statusTime = try XCTUnwrap(pumpTime.date(from: XCTUnwrap(b.statusClock)))
        let active = try XCTUnwrap(b.statusActive)
        let open = try XCTUnwrap(b.openStarts)
        let series = try XCTUnwrap(b.seriesStarts)
        let finished = try XCTUnwrap(b.finishedRead)
        if let completed = b.completed { XCTAssertEqual(completed.contains(0x0B), finished, "line \(line)") }
        // openStarts is a list of cached open journal entries, not the current identity
        // in V1. Only a previously confirmed order, within its own interval, can match.
        for key in open { XCTAssertTrue(archive.tempBasals.contains { $0.rawClockKey == key }) }
        let live = store.snapshot.tempBasals.filter { t in
            t.active && t.actualEndDate == nil && t.estimatedEndDate == nil &&
            t.startDate <= statusTime && statusTime < t.startDate.addingTimeInterval(t.plannedDuration)
        }
        let current = active && live.count == 1 ? live.first?.key : nil
        if let confirmedAt = b.inactiveStatusConfirmedAt {
            XCTAssertLessThanOrEqual(confirmedAt, time.timeIntervalSince1970 + 1)
        }
        if let planned = b.planned {
            for id in planned + (b.completed ?? []) {
                XCTAssertNotNil(WalnutReadRequest(rawValue: UInt8(id)), "line \(line)")
            }
        }
        let before = store.snapshot
        try store.reconcilePicture {
            let keys = Set(series)
            let records = try keys.sorted().map { key in
                let source = try XCTUnwrap(archive.tempBasals.first { $0.rawClockKey == key }, "line \(line)")
                return plan(source, active: false)
            }
            if !records.isEmpty { try store.ingestTempBasals(records, receivedAt: time) }
            if let key = b.actualStart {
                XCTAssertTrue(finished)
                XCTAssertEqual(b.legacyStart, key)
                let record = try XCTUnwrap(archive.tempBasals.first { $0.rawClockKey == key })
                let end = try XCTUnwrap(pumpTime.date(from: XCTUnwrap(b.end)))
                let amount = try XCTUnwrap(b.deliveredSteps)
                let finality: PumpHistoryFinality = b.result == 1 ? .completed : .cancelled
                XCTAssertTrue([1, 3].contains(b.result))
                XCTAssertEqual(end, record.actualEndDate)
                XCTAssertEqual(amount, record.deliveredSteps)
                XCTAssertEqual(Double(try XCTUnwrap(b.durationMinutes)) * 60, record.plannedDuration)
                XCTAssertEqual(finality, record.finality)
                let terminal = PumpTempBasalEvidence(rawClockKey: key, startDate: record.startDate,
                    plannedDuration: record.plannedDuration, rateSteps: record.rateSteps, deliveredSteps: amount,
                    actualEndDate: end, finality: finality)
                try store.ingestTempBasals([terminal], receivedAt: time)
                let identity = try XCTUnwrap(store.snapshot.historyEventIDs["tbr:" + record.key])
                if let prior = ids[key] { XCTAssertEqual(identity, prior) }
                ids[key] = identity
                let event = try XCTUnwrap(store.snapshot.events.first { $0.id == identity })
                XCTAssertEqual(event.deliveredSteps, amount, "line \(line)")
                XCTAssertFalse(event.isMutable)
                observedTerminal[key, default: []].append(line)
            } else {
                XCTAssertNil(b.end)
                XCTAssertNil(b.deliveredSteps)
            }
            if !active || current != nil {
                try store.reconcileTempBasalStatus(activeKey: current, at: time, pumpDate: statusTime)
            }
        }
        // Each earlier, independently observed terminal remains final across silence, empty
        // reads, a stale open-start list, and a later latest-terminal record.
        for terminal in before.tempBasals where terminal.actualEndDate != nil {
            let kept = try XCTUnwrap(store.snapshot.tempBasals.first { $0.key == terminal.key })
            XCTAssertEqual(kept.actualEndDate, terminal.actualEndDate, "line \(line)")
            XCTAssertEqual(kept.deliveredSteps, terminal.deliveredSteps, "line \(line)")
        }
    }

    func runTimeline() throws {
        let rows = try Data(contentsOf: fixture.appendingPathComponent("timeline.jsonl"))
            .split(separator: 10).map { try JSONDecoder().decode(Row.self, from: Data($0)) }
        var previous = Date.distantPast
        var counts = [String: Int]()
        var emptyFailure = [String: Int]()
        var statuses = [Bool: Int]()
        var finished = [Bool: Int]()
        var sameSecond = 0
        var pairedInterruptions = 0
        var registerFailures = 0
        var continuousClocks = [Bool: Int]()
        // Operation 22 was confirmed between lines 8 and 9 by a separate timestamped
        // journal transition. That confirmation identifies the order. The first terminal
        // volume in this diagnostic file arrives hours later, on line 122.
        let lost = archive.operations[22]
        let recovered = try XCTUnwrap(lost.completedAt)
        for (index, row) in rows.enumerated() {
            let line = index + 1
            let time = try XCTUnwrap(hostTime.date(from: row.at))
            XCTAssertGreaterThanOrEqual(time, previous)
            if time == previous { sameSecond += 1 }
            if previous < recovered && recovered <= time {
                XCTAssertEqual(store.operation(lost.id)?.phase, .uncertain)
                try confirmedOrder(lost, at: recovered)
            }
            previous = time
            counts[row.event, default: 0] += 1
            if row.operationID != nil { try command(row, at: time, line: line); continue }
            if row.event == "temp-basal-readback" {
                let b = try XCTUnwrap(row.readback)
                try readback(b, at: time, line: line)
                if let available = b.continuousClockAvailable { continuousClocks[available, default: 0] += 1 }
                statuses[try XCTUnwrap(b.statusActive), default: 0] += 1
                finished[try XCTUnwrap(b.finishedRead), default: 0] += 1
                continue
            }
            // The original emits these transport outcomes without new dose/status payload.
            // A failed/partial picture leaves independently saved observations and receipts intact.
            let before = store.snapshot
            switch row.event {
            case "started": XCTAssertEqual(line, 1)
            case "read-finished": XCTAssertNil(row.readback)
            case "read-failed", "read-partial":
                let interruption = index > 0 ? rows[index - 1].readback?.interrupted : nil
                if let interruption {
                    pairedInterruptions += 1
                    XCTAssertEqual(interruption.stage, "reading")
                    if let b = row.readback {
                        XCTAssertEqual(b.outcome, "stop-" + interruption.reason)
                        let stage = interruption.request.map { String(format: "read-%02X", $0) } ?? "connection"
                        XCTAssertEqual(b.stage, stage)
                        XCTAssertEqual(b.frames, interruption.frames)
                        XCTAssertEqual(b.declared, interruption.declared)
                    }
                }
                if let b = row.readback {
                    XCTAssertNil(b.actualStart)
                    let stage = try XCTUnwrap(b.stage)
                    if stage == "connection" {
                        XCTAssertTrue(["stop-other", "stop-notFound", "stop-disconnected", "stop-timeout"].contains(b.outcome))
                        XCTAssertNil(b.frames)
                        XCTAssertNil(b.declared)
                    } else {
                        registerFailures += 1
                        XCTAssertTrue(["stop-timeout", "stop-disconnected"].contains(b.outcome))
                        let code = try XCTUnwrap(UInt8(stage.dropFirst("read-".count), radix: 16))
                        let request = try XCTUnwrap(WalnutReadRequest(rawValue: code))
                        // These 96 actual interruptions all contain zero physical frames.
                        // A fresh collector with this exact payload cannot complete any register.
                        let collector = WalnutReadCollector(request: request)
                        XCTAssertEqual(collector.frames.count, b.frames)
                        XCTAssertEqual(collector.declaredCount, b.declared)
                        XCTAssertFalse(collector.ended)
                        XCTAssertFalse(collector.receivedEndMarker)
                        XCTAssertNil(collector.quietIntervalWhenReady(hasPendingBytes: false))
                        if request.isSeries { XCTAssertTrue(collector.isPartial) }
                    }
                } else { emptyFailure[row.event, default: 0] += 1 }
            default: XCTFail("Unrecognized row \(line)")
            }
            XCTAssertEqual(store.snapshot, before, "line \(line)")
        }
        XCTAssertEqual(rows.count, 1809)
        XCTAssertEqual(sameSecond, 484)
        XCTAssertEqual(pairedInterruptions, 90)
        XCTAssertEqual(registerFailures, 96)
        XCTAssertEqual(continuousClocks, [true: 322, false: 13])
        XCTAssertEqual(counts, ["started": 1, "read-finished": 523, "read-failed": 629, "read-partial": 44,
            "temp-basal-readback": 548, "command-prepared": 17, "transmission-started": 15,
            "write-completed": 15, "command-finished": 14, "command-failed": 3])
        XCTAssertEqual(emptyFailure, ["read-failed": 45, "read-partial": 1])
        XCTAssertEqual(statuses, [true: 59, false: 489])
        XCTAssertEqual(finished, [true: 503, false: 45])
        let spans = observedTerminal.values.sorted { $0[0] < $1[0] }
        XCTAssertEqual(spans.map { [$0.first!, $0.last!, $0.count] },
                       [[122, 475, 102], [1061, 1430, 176], [1471, 1628, 48], [1632, 1690, 29]])
        XCTAssertEqual(store.snapshot.operations.map(\.id), Array(archive.operations[22...]).map(\.id))
        for op in archive.operations[22...] {
            let replayed = try XCTUnwrap(store.operation(op.id))
            XCTAssertEqual(replayed.phase, op.phase)
            XCTAssertEqual(replayed.parameters, op.parameters)
            XCTAssertEqual(replayed.sentAt, op.sentAt)
            XCTAssertEqual(replayed.historyKey, op.historyKey)
            let expected = ["command-prepared"] + (op.sentAt == nil ? [] : ["transmission-started", "write-completed"])
                + [op.sentAt == nil || op.id == lost.id ? "command-failed" : "command-finished"]
            XCTAssertEqual(tracePhases[op.id], expected)
        }
        let owned = store.snapshot.events.filter { $0.id.contains(":op:") }
        for event in owned {
            let source = try XCTUnwrap(archive.events.first { $0.id == event.id })
            XCTAssertEqual(event.kind, source.kind)
            XCTAssertEqual(event.deliveredSteps, source.deliveredSteps)
            XCTAssertEqual(event.valueSteps, source.valueSteps)
        }
        XCTAssertEqual(Set(owned.map(\.id)), Set(archive.events.filter { event in
            archive.operations[22...].contains { event.id == "apex:replay:op:" + $0.id }
        }.map(\.id)))
        let first = try XCTUnwrap(owned.first { $0.id.hasSuffix(":op:op-37") })
        let second = try XCTUnwrap(owned.first { $0.id.hasSuffix(":op:op-38") })
        XCTAssertEqual(first.endDate, second.startDate)
        XCTAssertNil(first.deliveredSteps)
        XCTAssertEqual(second.deliveredSteps, 0)
    }

    func reopenArchive() throws {
        // Only this test starts from the final archive. This also covers operations 0...21,
        // basal observations and service/history events which have no command in the JSONL.
        let file = folder.appendingPathComponent("legacy.json")
        try FileManager.default.copyItem(at: fixture.appendingPathComponent("archive.json"), to: file)
        let reopened = try PumpStore(file: file, deviceID: archive.deviceID, requireExisting: true)
        let snapshot = reopened.snapshot
        XCTAssertEqual(snapshot, archive)
        XCTAssertEqual(snapshot.operations.count, 39)
        XCTAssertEqual(snapshot.events.count, 27)
        XCTAssertEqual(snapshot.tempBasals.count, 11)
        XCTAssertEqual(snapshot.boluses.count, 7)
        XCTAssertEqual(snapshot.historyEventIDs.count, 22)
        XCTAssertEqual(snapshot.historyEpochs.count, 18)
        XCTAssertEqual(Set(snapshot.events.map(\.id)).count, snapshot.events.count)
        XCTAssertTrue(reopened.pendingEvents().isEmpty)
        let byID = Dictionary(uniqueKeysWithValues: snapshot.events.map { ($0.id, $0) })
        for (key, id) in snapshot.historyEventIDs {
            XCTAssertNotNil(byID[id], key)
        }
        for op in snapshot.operations where op.historyKey != nil {
            let kind = op.kind == .bolus ? "bolus" : "tbr"
            let id = try XCTUnwrap(snapshot.historyEventIDs[kind + ":" + XCTUnwrap(op.historyKey)])
            let event = try XCTUnwrap(byID[id])
            XCTAssertTrue(id.hasSuffix(":op:" + op.id))
            if !event.isMutable { XCTAssertEqual(event.deliveredSteps, op.confirmedSteps) }
        }
        for b in snapshot.boluses {
            let id = try XCTUnwrap(snapshot.historyEventIDs["bolus:" + b.key])
            XCTAssertEqual(byID[id]?.deliveredSteps, b.deliveredSteps + b.extendedDeliveredSteps)
        }
        for t in snapshot.tempBasals {
            let id = try XCTUnwrap(snapshot.historyEventIDs["tbr:" + t.key])
            if t.actualEndDate != nil { XCTAssertEqual(byID[id]?.deliveredSteps, t.deliveredSteps) }
            else { XCTAssertNil(byID[id]?.deliveredSteps) }
        }
    }
}
#endif
