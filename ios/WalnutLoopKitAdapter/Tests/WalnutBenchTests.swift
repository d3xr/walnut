// SPDX-License-Identifier: MIT
import XCTest
import WalnutProtocol
import WalnutState
@testable import WalnutLoopKitAdapter

final class WalnutBenchTests: XCTestCase {
    private func build31RejectedPicture() throws -> (journal: PumpStoreSnapshot, date: Date, plan: [UInt8]) {
        struct Entry: Codable {
            struct Readback: Codable { let completed: [UInt8]; let planned: [UInt8] }
            let at: Date
            let event: String
            let readback: Readback?
        }
        let relative = "reviews/trio-plus-31-bench-2026-12-02/device-logs"
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while root.path != "/", !FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path) {
            root.deleteLastPathComponent()
        }
        let source = ProcessInfo.processInfo.environment["APEX412_31_CAPTURE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? root.appendingPathComponent(relative)
        let prior: PumpStoreSnapshot
        let captured: Entry
        let outcome: Entry
        if FileManager.default.fileExists(atPath: source.appendingPathComponent("31-final-journal.json").path) {
            let before = try Data(contentsOf: source.appendingPathComponent("31-final-journal.json"))
            prior = try JSONDecoder().decode(PumpStoreSnapshot.self, from: before)
            let lines = try String(contentsOf: source.appendingPathComponent("31-mirror-first-events.jsonl"),
                                   encoding: .utf8).split(separator: "\n")
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            captured = try decoder.decode(Entry.self, from: Data(try XCTUnwrap(lines.dropLast().last).utf8))
            outcome = try decoder.decode(Entry.self, from: Data(try XCTUnwrap(lines.last).utf8))
        } else {
            let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Tests/Fixtures/Apex412/trio-31-bench.json")
            let data = try Data(contentsOf: fixture)
            // Decode events with iso8601 and journal with default Apple reference-date decoding.
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            prior = try JSONDecoder().decode(PumpStoreSnapshot.self,
                from: JSONSerialization.data(withJSONObject: XCTUnwrap(raw["journal"])))
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let events = try decoder.decode([Entry].self,
                from: JSONSerialization.data(withJSONObject: XCTUnwrap(raw["events"])))
            captured = try XCTUnwrap(events.dropLast().last)
            outcome = try XCTUnwrap(events.last)
        }
        let readback = try XCTUnwrap(captured.readback)
        XCTAssertEqual(captured.event, "temp-basal-readback")
        XCTAssertEqual(outcome.event, "read-failed")
        XCTAssertEqual(captured.at, outcome.at)
        XCTAssertEqual(readback.completed, readback.planned)
        XCTAssertEqual(readback.completed, [0x31, 0x00, 0x26, 0x0C, 0x0B, 0x21, 0x08, 0x03, 0x04])

        return (prior, captured.at, readback.completed)
    }

    @MainActor
    func testRejectedCompleteBenchReadPreservesInputForHardwareReplay() async throws {
        struct RejectedRead: Decodable {
            let journal: PumpStoreSnapshot
            let observation: WalnutReadResult
        }
        let (prior, readAt, plan) = try build31RejectedPicture()
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        try rig.manager.startIsolatedBench()
        let context = try XCTUnwrap(rig.manager.benchContext)
        let file = context.directory.appendingPathComponent("last-rejected-read.json")
        let store = try PumpStore(file: context.benchURL, snapshot: prior)
        rig.manager.trioBasalScheduleProvider = nil
        rig.manager.pumpStore = store

        // The capture omits the 0x21/0x26 rows. Inject a contradictory journal row:
        // the very same legacy stamp now reports a different requested amount for the recorded bolus.
        let legacy = try XCTUnwrap(prior.boluses.last)
        var pumpCalendar = Calendar(identifier: .gregorian)
        pumpCalendar.timeZone = try XCTUnwrap(TimeZone(identifier: prior.timeZoneIdentifier))
        let parts = pumpCalendar.dateComponents([.year, .month, .day, .hour, .minute], from: legacy.date)
        let local = try XCTUnwrap(Calendar.current.date(from: parts))
        let row = try makeWalnutUIBolus(at: local, requested: UInt16(legacy.requestedSteps + 1),
                                        delivered: UInt16(legacy.deliveredSteps))
        for offset in [0.0, 60.0] {
            let at = readAt.addingTimeInterval(offset)
            let base = try makeWalnutUIResult(readAt: at, boluses: [row], fullBoluses: nil)
            let observation = WalnutReadResult(version: base.version, status: base.status,
                profiles: base.profiles, boluses: [row], readAt: at, bolusRecordCount: 1,
                readRequestsCompleted: plan, readRequestsPlanned: plan,
                dailyCounterAnchor: try XCTUnwrap(base.dailyCounterAnchor))
            rig.transport.result = observation
            let beforeRead = store.snapshot
            let result = await withCheckedContinuation { continuation in
                rig.manager.refresh { continuation.resume(returning: $0) }
            }
            if case let .failure(error) = result { XCTAssertEqual(error as? PumpStoreError, .invalidEvidence) }
            else { XCTFail("The contradictory legacy bolus must reject the complete transport response") }
            XCTAssertEqual(store.snapshot.dailyCounterAnchor, beforeRead.dailyCounterAnchor)
            XCTAssertEqual(store.snapshot.lastFullBolusHistoryAt, beforeRead.lastFullBolusHistoryAt)
            XCTAssertEqual(store.snapshot.boluses, beforeRead.boluses)
            XCTAssertTrue(rig.transport.executions.isEmpty)
            let data = try XCTUnwrap(try? Data(contentsOf: file),
                                     "A rejected, complete bench response must remain reproducible after rollback")
            let saved = try JSONDecoder().decode(RejectedRead.self, from: data)
            XCTAssertEqual(saved.journal, beforeRead)
            XCTAssertEqual(saved.observation, observation)
        }
    }

    @MainActor
    func testBuild31AncientBrokenDailyRecordKeepsTheCompleteBolusAndBasalRead() async throws {
        let (prior, date, plan) = try build31RejectedPicture()
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        try rig.manager.startIsolatedBench()
        let store = try PumpStore(file: XCTUnwrap(rig.manager.benchStoreURL), snapshot: prior)
        rig.manager.trioBasalScheduleProvider = nil
        rig.manager.pumpStore = store
        try store.setExactBasal(true)
        var archive: [WalnutBolusRecord] = []
        for (index, record) in prior.boluses.sorted(by: { $0.date > $1.date }).enumerated() {
            let minute = Array(record.rawClockKey.prefix(10))
            let stamp = try stride(from: 0, to: minute.count, by: 2).map {
                try XCTUnwrap(UInt8(String(minute[$0..<($0 + 2)]), radix: 16))
            }
            let amounts = [record.requestedSteps, record.deliveredSteps, record.extendedRequestedSteps, record.extendedDeliveredSteps]
            let payload = [UInt8(0x21), UInt8(index)] + stamp + [0] + amounts.flatMap {
                [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)]
            }
            archive.append(try WalnutBolusRecord.decode(.init(type: 0xAA, commandID: 0xA3, payload: payload)))
        }
        XCTAssertEqual(archive.count, 7)
        let base = try makeWalnutUIResult(readAt: date, boluses: archive, fullBoluses: nil, basalSteps: 64)
        let profileSteps = try XCTUnwrap(prior.lastProfileReadback)
        let profile = try WalnutBasalProfile.decode(.init(type: 0xAA, commandID: 0xA3,
            payload: [8, 0] + profileSteps.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] }))
        // The build-31 backtrace proves repeatedBroken; 0x26 bytes were not captured.
        // Inject one flickering closed field at position nine, preserving a sound today.
        func days(ancientBasal: UInt8, todayBolus: UInt8) -> WalnutReadCollector {
            var answer = WalnutReadCollector(request: .dailyStatistics)
            for index in 0..<10 {
                let stamp: [UInt8] = index < 2 ? [26, 12, UInt8(2 - index)] : [26, 11, UInt8(32 - index)]
                let frame: [UInt8] = [0x26, UInt8(index), index == 0 ? todayBolus : 0, 0,
                                      index == 9 ? ancientBasal : 64, 0, 0, 0] + stamp + [0]
                answer.accept(.init(type: 0xAA, commandID: 0xA3, payload: frame, recordCount: 10))
            }
            return answer
        }
        let kept = try days(ancientBasal: 64, todayBolus: 0).frames.map { try WalnutDailyStatistics.decode($0, version: base.version) }
        // 0x0B reflects the actual recorded completed TBR on Dec 1, including its 25 delivered steps.
        let terminal = try XCTUnwrap(WalnutFinishedTempBasal.decode(.init(type: 0xAA, commandID: 0xA3, payload:
            [0x0B, 0xAA, 1, 26, 12, 1, 14, 44, 0, 26, 12, 1, 14, 44, 0, 1, 2, 0, 51, 0, 26, 12, 1, 15, 15, 0, 25, 0])))
        for todayBolus: UInt8 in [0, 16] {
            var reads = WalnutJournalReads()
            let answer = days(ancientBasal: 0, todayBolus: todayBolus)
            XCTAssertNil(try reads.daily(answer, version: base.version, kept: kept, all: true))
            XCTAssertNil(try reads.daily(answer, version: base.version, kept: kept, all: true))
            let third = try XCTUnwrap(reads.daily(answer, version: base.version, kept: kept, all: true))
            XCTAssertTrue(third.repeatedBroken)
            let at = date.addingTimeInterval(Double(todayBolus))
            var anchor = try XCTUnwrap(PumpDailyCounterAnchor(days: third.days, status: base.status, capturedAt: at))
            anchor.repeatedBroken = third.repeatedBroken
            var observation = WalnutReadResult(version: base.version, status: base.status,
                profiles: [profile], boluses: archive, readAt: at, bolusRecordCount: archive.count,
                finishedTempBasal: terminal, readRequestsCompleted: plan, readRequestsPlanned: plan,
                dailyCounterAnchor: anchor)
            // A completed standard BLE heartbeat has already obtained two quiet V1 reads.
            observation.quietBolusStatus = true
            XCTAssertTrue(rig.manager.readContainsControlState(observation))
            rig.transport.result = observation
            let before = store.snapshot
            let sync: Date? = await withCheckedContinuation { completion in
                rig.manager.ensureCurrentPumpData { completion.resume(returning: $0) }
            }
            if todayBolus == 0 {
                XCTAssertEqual(sync, at, "The old daily field cannot discard seven independent boluses and a terminal TBR")
                XCTAssertEqual(store.snapshot.lastFullBolusHistoryAt, at)
                XCTAssertEqual(store.snapshot.boluses, prior.boluses)
                XCTAssertEqual(store.snapshot.tempBasals.last?.deliveredSteps, 25)
                let reopened = try PumpStore(file: XCTUnwrap(rig.manager.benchStoreURL), deviceID: prior.deviceID,
                                             requireExisting: true, recoverOnLoad: false)
                XCTAssertEqual(reopened.snapshot.boluses, prior.boluses)
                XCTAssertEqual(reopened.snapshot.events.filter { $0.kind == .bolus }.map(\.id),
                               prior.events.filter { $0.kind == .bolus }.map(\.id))
            } else {
                XCTAssertNil(sync, "No archive entry accounts for today's 16 extra bolus steps")
                XCTAssertThrowsError(try rig.manager.validateDelivery())
            }
            XCTAssertEqual(store.snapshot.lastMeasuredDeliveryInterval, before.lastMeasuredDeliveryInterval)
            XCTAssertEqual(store.snapshot.lastArchiveVerifiedDeliveryInterval, before.lastArchiveVerifiedDeliveryInterval)
            XCTAssertFalse(store.snapshot.events.contains { $0.id.contains(":basal-period:") })
            XCTAssertTrue(rig.transport.executions.isEmpty)
        }
    }

    @MainActor
    func testBenchStartAndReturnPreserveOriginalJournal() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let originID = rig.manager.instanceID
        let originURL = rig.folder.appendingPathComponent("pump.json")
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let operation = try store.prepare(kind: .tempBasal,
            parameters: .init(rateSteps: 0, durationSeconds: 1800), id: "origin-uncertain")
        try store.markTransmissionStarted(operation.id)
        try store.markUncertain(operation.id, reason: "test")
        let original = try Data(contentsOf: originURL)

        try rig.manager.startIsolatedBench()

        XCTAssertTrue(rig.manager.isBenchActive)
        XCTAssertNotEqual(rig.manager.instanceID, originID)
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.operations, [])
        XCTAssertEqual(try Data(contentsOf: originURL), original)
        XCTAssertNil(rig.manager.snapshot)

        try rig.manager.finishIsolatedBench()

        XCTAssertFalse(rig.manager.isBenchActive)
        XCTAssertEqual(rig.manager.instanceID, originID)
        XCTAssertEqual(rig.manager.pumpStore?.operation(operation.id)?.phase, .uncertain)
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.events, store.snapshot.events)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    @MainActor
    func testDiagnosticsStartsBenchExportsWithoutSnapshotAndReturns() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let event = PumpEvent(id: "apex:bench-test:event", kind: .bolus, startDate: Date(), endDate: Date(),
            valueSteps: 40, deliveredSteps: 40, isMutable: false)
        try rig.manager.pumpStore?.publish(event, expected: false)
        try rig.manager.pumpStore?.acknowledgeEvents(rig.manager.pumpStore?.pendingEvents().map(\.receipt) ?? [])
        let model = WalnutPumpViewModel(manager: rig.manager)
        let screen = WalnutDiagnosticsViewController(viewModel: model)
        let (window, original) = try makeWalnutUIWindow(screen)
        defer { window.isHidden = true; original?.makeKeyAndVisible() }
        let start = try XCTUnwrap(screen.makeSections().flatMap(\.rows).first {
            $0.id == "walnut.diagnostics.bench.start"
        })

        XCTAssertEqual(start.title, WalnutLocalized("Сбросить старые команды стенда"))
        start.action?()
        let startAlert = try XCTUnwrap(screen.presentedViewController as? WalnutConfirmationController)
        startAlert.performAction(at: 1)
        startAlert.dismiss(animated: false)
        model.reload()
        let dismissed = expectation(for: NSPredicate { _, _ in screen.presentedViewController == nil }, evaluatedWith: nil)
        await fulfillment(of: [dismissed], timeout: 2)

        XCTAssertTrue(rig.manager.isBenchActive)
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.operations, [])
        XCTAssertEqual(rig.transport.reads, 2, "The same manager must immediately reread the pump")
        XCTAssertEqual(model.benchPreparation?.title, WalnutLocalized("Стенд готов к тестам"))
        XCTAssertEqual(rig.delegate.rawStates.last?["instanceID"] as? String, rig.manager.instanceID.uuidString)
        let rows = screen.makeSections().flatMap(\.rows)
        XCTAssertNotNil(rows.first { $0.id == "walnut.diagnostics.share" }?.action)
        let report = try XCTUnwrap(String(data: model.diagnosticData(), encoding: .utf8))
        XCTAssertTrue(report.contains("originSHA256"))
        XCTAssertTrue(report.contains("events.jsonl"))
        XCTAssertTrue(report.contains("\"id\""))
        XCTAssertFalse(report.contains("12345678"))

        model.refreshPumpData()
        XCTAssertNil(model.benchPreparation)
        let refreshed = XCTestExpectation(description: "Bench refresh callbacks drained")
        DispatchQueue.main.async { refreshed.fulfill() }
        await fulfillment(of: [refreshed], timeout: 2)

        let finish = try XCTUnwrap(rows.first { $0.id == "walnut.diagnostics.bench.finish" })
        finish.action?()
        let finishAlert = try XCTUnwrap(screen.presentedViewController as? WalnutConfirmationController)
        finishAlert.performAction(at: 1)
        finishAlert.dismiss(animated: false)
        XCTAssertFalse(rig.manager.isBenchActive, rig.manager.lastError.map {
            "\($0); executing=\(rig.manager.isExecuting); publishing=\(rig.manager.historyPublishing); outbox=\(rig.manager.pumpStore?.snapshot.outbox.count ?? -1); deactivated=\(rig.manager.deactivated); current=\(rig.manager.instanceID.uuidString); manifest=\(rig.manager.benchContext?.manifest.benchInstanceID ?? "none")"
        } ?? "No error was published")
    }

    @MainActor
    func testBenchPreparationReportsConcretePartialReadFailure() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let model = WalnutPumpViewModel(manager: rig.manager)
        let screen = WalnutDiagnosticsViewController(viewModel: model)
        let (window, original) = try makeWalnutUIWindow(screen)
        defer { window.isHidden = true; original?.makeKeyAndVisible() }
        let base = try makeWalnutUIResult()
        rig.transport.result = WalnutReadResult(version: base.version, status: base.status,
            statusV2: base.statusV2, profiles: base.profiles, boluses: base.boluses,
            tempBasals: base.tempBasals, readAt: base.readAt, bolusRecordCount: base.bolusRecordCount,
            tempBasalRecordCount: base.tempBasalRecordCount, fullBoluses: base.fullBoluses,
            fullBolusRecordCount: base.fullBolusRecordCount, fullBolusHistoryComplete: true,
            readRequestsCompleted: [0x31, 0x00, 0x0C, 0x08, 0x21, 0x27, 0x01],
            readRequestsPlanned: base.readRequestsPlanned)
        let start = try XCTUnwrap(screen.makeSections().flatMap(\.rows).first {
            $0.id == "walnut.diagnostics.bench.start"
        })

        start.action?()
        let alert = try XCTUnwrap(screen.presentedViewController as? WalnutConfirmationController)
        alert.performAction(at: 1)
        alert.dismiss(animated: false)
        let finished = expectation(for: NSPredicate { _, _ in model.benchPreparation != nil }, evaluatedWith: nil)
        await fulfillment(of: [finished], timeout: 2)

        XCTAssertEqual(model.benchPreparation?.succeeded, false)
        XCTAssertTrue(model.benchPreparation?.detail.contains(WalnutConnectionState.reading(.activeTempBasal).title) == true)
        XCTAssertTrue(rig.manager.isBenchActive)
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.operations, [])
    }

    @MainActor
    func testBenchStartRequiresOriginalHistorySavedByTrio() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let event = PumpEvent(id: "apex:origin:pending", kind: .bolus, startDate: Date(), endDate: Date(),
            valueSteps: 40, deliveredSteps: 40, isMutable: false)
        try rig.manager.pumpStore?.publish(event, expected: false)

        XCTAssertThrowsError(try rig.manager.startIsolatedBench())
        XCTAssertFalse(rig.manager.isBenchActive)
    }

    @MainActor
    func testServiceEventKeepsIdentityAcrossBenchAndReturn() async throws {
        let readAt = Date()
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: readAt)
        let refill = try WalnutRefillRecord.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3,
            payload: [4, 0, UInt8(c.year! - 2000), UInt8(c.month!), UInt8(c.day!), UInt8(c.hour!),
                UInt8(c.minute!), UInt8(c.second!), 40, 0, 1, 0]))
        let result = try makeWalnutUIResult(readAt: readAt, refills: [refill])
        let rig = try await makeWalnutUIRig(onboarding: true, result: result)
        defer { rig.cleanup() }
        let originalID = try XCTUnwrap(rig.manager.pumpStore?.snapshot.events.first { $0.kind == .rewind }?.id)

        try rig.manager.startIsolatedBench()
        rig.transport.result = try makeWalnutUIResult(readAt: readAt.addingTimeInterval(10), refills: [refill])
        rig.manager.refresh()
        let benchRead = XCTestExpectation(description: "Bench service replay")
        DispatchQueue.main.async { benchRead.fulfill() }
        await fulfillment(of: [benchRead], timeout: 2)
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.events.filter { $0.kind == .rewind }.map(\.id), [originalID])

        try rig.manager.finishIsolatedBench()
        rig.transport.result = try makeWalnutUIResult(readAt: readAt.addingTimeInterval(20), refills: [refill])
        rig.manager.refresh()
        let originRead = XCTestExpectation(description: "Origin service replay")
        DispatchQueue.main.async { originRead.fulfill() }
        await fulfillment(of: [originRead], timeout: 2)
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.events.filter { $0.kind == .rewind }.map(\.id), [originalID])
    }

    @MainActor
    func testLegacyServiceEventWithoutMappingDoesNotDuplicateInBench() async throws {
        let readAt = Date()
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: readAt)
        let refill = try WalnutRefillRecord.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3,
            payload: [4, 0, UInt8(c.year! - 2000), UInt8(c.month!), UInt8(c.day!), UInt8(c.hour!),
                UInt8(c.minute!), UInt8(c.second!), 40, 0, 1, 0]))
        let identity = "service:\(rig.manager.stamp(refill.pumpClock)):\(refill.kind):40"
        let legacyID = "apex:\(rig.manager.instanceID.uuidString):\(identity)"
        try rig.manager.pumpStore?.publish(PumpEvent(id: legacyID, kind: .rewind,
            startDate: readAt, endDate: readAt, valueSteps: 40, deliveredSteps: 0), expected: false)
        try rig.manager.pumpStore?.acknowledgeEvents(rig.manager.pumpStore?.pendingEvents().map(\.receipt) ?? [])

        try rig.manager.startIsolatedBench()
        rig.transport.result = try makeWalnutUIResult(readAt: readAt.addingTimeInterval(10), refills: [refill])
        rig.manager.refresh()
        let read = XCTestExpectation(description: "Legacy service read")
        DispatchQueue.main.async { read.fulfill() }
        await fulfillment(of: [read], timeout: 2)

        XCTAssertEqual(rig.manager.pumpStore?.snapshot.events.filter { $0.kind == .rewind }.map(\.id), [legacyID])
    }

    @MainActor
    func testBenchStartFailsBeforeBluetoothWhenRawStatePersistenceFails() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let reads = rig.transport.reads
        rig.delegate.persistenceError = WalnutConnectionError.cancelled

        XCTAssertThrowsError(try rig.manager.startIsolatedBench())
        XCTAssertEqual(rig.transport.reads, reads)
        XCTAssertTrue(rig.transport.executions.isEmpty)

        rig.delegate.persistenceError = nil
        try rig.manager.startIsolatedBench()
        XCTAssertTrue(rig.manager.isBenchActive)
    }

    @MainActor
    func testBenchReturnKeepsBenchActiveWhenRawStatePersistenceFails() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let originID = rig.manager.instanceID
        try rig.manager.startIsolatedBench()
        let benchID = rig.manager.instanceID
        rig.delegate.persistenceError = WalnutConnectionError.cancelled

        XCTAssertThrowsError(try rig.manager.finishIsolatedBench())
        XCTAssertTrue(rig.manager.isBenchActive)
        XCTAssertEqual(rig.manager.instanceID, benchID)

        rig.delegate.persistenceError = nil
        try rig.manager.finishIsolatedBench()
        XCTAssertFalse(rig.manager.isBenchActive)
        XCTAssertEqual(rig.manager.instanceID, originID)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    @MainActor
    func testColdRestoreExposesLegacyBenchEventIDsForExportSuppression() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        try rig.manager.startIsolatedBench()
        let event = PumpEvent(id: "apex:\(rig.manager.instanceID.uuidString):op:legacy-bench",
            kind: .bolus, startDate: Date(), endDate: Date(), valueSteps: 40, deliveredSteps: 20)
        try rig.manager.pumpStore?.publish(event, expected: false)
        try rig.manager.pumpStore?.acknowledgeEvents(rig.manager.pumpStore?.pendingEvents().map(\.receipt) ?? [])
        var legacy = try XCTUnwrap(rig.manager.pumpStore?.snapshot)
        legacy.isBenchSession = nil
        for index in legacy.events.indices { legacy.events[index].isExternalUploadSuppressed = nil }
        let journalURL = try XCTUnwrap(rig.manager.benchStoreURL)
        try JSONEncoder().encode(legacy).write(to: journalURL)

        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState,
            transport: rig.transport, credentials: WalnutUICredentials(),
            storeURL: rig.folder.appendingPathComponent("missing-standard.json")))

        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    @MainActor
    func testCompletedLegacyBenchRestoresOriginFromFinishedManifest() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        try rig.manager.startIsolatedBench()
        let event = PumpEvent(id: "apex:\(rig.manager.instanceID.uuidString):op:completed-legacy",
            kind: .bolus, startDate: Date(), endDate: Date(), valueSteps: 40, deliveredSteps: 20)
        try rig.manager.pumpStore?.publish(event, expected: false)
        try rig.manager.pumpStore?.acknowledgeEvents(rig.manager.pumpStore?.pendingEvents().map(\.receipt) ?? [])
        let benchURL = try XCTUnwrap(rig.manager.benchStoreURL)
        try rig.manager.finishIsolatedBench()
        let originURL = rig.folder.appendingPathComponent("pump.json")
        for url in [originURL, benchURL] {
            let store = try PumpStore(file: url, deviceID: url == originURL ?
                rig.manager.instanceID.uuidString : String(event.id.split(separator: ":")[1]), recoverOnLoad: false)
            var legacy = store.snapshot
            legacy.isBenchSession = nil
            for index in legacy.events.indices { legacy.events[index].isExternalUploadSuppressed = nil }
            try JSONEncoder().encode(legacy).write(to: url)
        }

        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState,
            transport: rig.transport, credentials: WalnutUICredentials(), storeURL: originURL))

        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    @MainActor
    func testCompletedLegacyAIsRestoredInsideActiveLegacyB() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let originID = rig.manager.instanceID
        let inherited = PumpEvent(id: "apex:\(originID.uuidString):op:inherited", kind: .bolus,
            startDate: Date(), endDate: Date(), valueSteps: 40, deliveredSteps: 40)
        try rig.manager.pumpStore?.publish(inherited, expected: false)
        try rig.manager.pumpStore?.acknowledgeEvents(rig.manager.pumpStore?.pendingEvents().map(\.receipt) ?? [])
        try rig.manager.startIsolatedBench()
        let benchAID = rig.manager.instanceID
        let benchAURL = try XCTUnwrap(rig.manager.benchStoreURL)
        let eventA = PumpEvent(id: "apex:\(benchAID.uuidString):op:event-a", kind: .bolus,
            startDate: Date(), endDate: Date(), valueSteps: 40, deliveredSteps: 20)
        try rig.manager.pumpStore?.publish(eventA, expected: false)
        try rig.manager.pumpStore?.acknowledgeEvents(rig.manager.pumpStore?.pendingEvents().map(\.receipt) ?? [])
        try rig.manager.finishIsolatedBench()
        let publicationDrained = XCTestExpectation(description: "Origin publication drained before bench B")
        DispatchQueue.main.async { publicationDrained.fulfill() }
        await fulfillment(of: [publicationDrained], timeout: 2)
        try rig.manager.startIsolatedBench()
        let benchBID = rig.manager.instanceID
        let benchBURL = try XCTUnwrap(rig.manager.benchStoreURL)
        let eventB = PumpEvent(id: "apex:\(benchBID.uuidString):op:event-b", kind: .tempBasal,
            startDate: Date(), endDate: Date().addingTimeInterval(1800), valueSteps: 20, deliveredSteps: 10)
        try rig.manager.pumpStore?.publish(eventB, expected: false)
        try rig.manager.pumpStore?.acknowledgeEvents(rig.manager.pumpStore?.pendingEvents().map(\.receipt) ?? [])
        let originURL = rig.folder.appendingPathComponent("pump.json")
        for (url, id) in [(originURL, originID), (benchAURL, benchAID), (benchBURL, benchBID)] {
            var legacy = try PumpStore(file: url, deviceID: id.uuidString, recoverOnLoad: false).snapshot
            legacy.isBenchSession = nil
            for index in legacy.events.indices { legacy.events[index].isExternalUploadSuppressed = nil }
            try JSONEncoder().encode(legacy).write(to: url)
        }

        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState,
            transport: rig.transport, credentials: WalnutUICredentials(), storeURL: originURL))
        restored.delegateQueue = .main
        restored.pumpManagerDelegate = rig.delegate
        var correctedA = eventA
        correctedA.deliveredSteps = 30
        try restored.pumpStore?.publish(correctedA, expected: false)
        XCTAssertNotEqual(restored.pumpStore?.snapshot.events.first { $0.id == eventA.id }?.isExternalUploadSuppressed, true)
        XCTAssertEqual(restored.pumpStore?.snapshot.events.first { $0.id == eventA.id }?.deliveredSteps, 30)
        try restored.pumpStore?.acknowledgeEvents(restored.pumpStore?.pendingEvents().map(\.receipt) ?? [])
        for url in [originURL, benchBURL] {
            var legacy = try PumpStore(file: url, deviceID: url == originURL ? originID.uuidString : benchBID.uuidString,
                recoverOnLoad: false).snapshot
            for index in legacy.events.indices where legacy.events[index].id == eventA.id {
                legacy.events[index].isExternalUploadSuppressed = nil
            }
            try JSONEncoder().encode(legacy).write(to: url)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rig.folder.path)
        let failingRestore = try XCTUnwrap(WalnutPumpManager(rawState: restored.rawState,
            transport: rig.transport, credentials: WalnutUICredentials(), storeURL: originURL))
        failingRestore.delegateQueue = .main
        failingRestore.pumpManagerDelegate = rig.delegate
        XCTAssertNil(failingRestore.storageError)
        let drained = XCTestExpectation(description: "Legacy callbacks drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rig.folder.path)
        try failingRestore.startIsolatedBench()
        XCTAssertNil(failingRestore.storageError)
        try failingRestore.finishIsolatedBench()
        XCTAssertFalse(failingRestore.isBenchActive)
        XCTAssertNotEqual(failingRestore.pumpStore?.snapshot.events.first { $0.id == eventA.id }?.isExternalUploadSuppressed, true)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    @MainActor
    func testColdRestoreDoesNotRewriteOriginalPendingJournal() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let operation = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 40), id: "origin-pending")
        try store.markTransmissionStarted(operation.id)
        try store.markUncertain(operation.id, reason: "test")
        let original = try Data(contentsOf: rig.folder.appendingPathComponent("pump.json"))
        try rig.manager.startIsolatedBench()

        _ = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState,
            transport: rig.transport, credentials: WalnutUICredentials(),
            storeURL: rig.folder.appendingPathComponent("missing-standard.json")))

        XCTAssertEqual(try Data(contentsOf: rig.folder.appendingPathComponent("pump.json")), original)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    // MARK: - Exit boundary recovery (Trio+ 1.0.2 (8))

    @MainActor
    private func assertBolusRejected(_ rig: WalnutUIRig, file: StaticString = #filePath, line: UInt = #line) async {
        let rejected = expectation(description: "Dosing rejected before regular reconciliation")
        rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { error in
            XCTAssertNotNil(error, file: file, line: line)
            rejected.fulfill()
        }
        await fulfillment(of: [rejected], timeout: 2)
    }

    @MainActor
    func testBenchReturnSurvivesFinalManifestWriteFailure() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rig.folder.path)
            rig.cleanup()
        }
        let originID = rig.manager.instanceID
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let uncertain = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 40),
                                          id: "origin-uncertain-manifest-failure")
        try store.markTransmissionStarted(uncertain.id)
        try store.markUncertain(uncertain.id, reason: "test")
        try rig.manager.startIsolatedBench()
        let benchID = rig.manager.instanceID
        let event = PumpEvent(id: "apex:\(benchID.uuidString):op:manifest-failure", kind: .bolus,
            startDate: Date(), endDate: Date(), valueSteps: 40, deliveredSteps: 20)
        try rig.manager.pumpStore?.publish(event, expected: false)
        try rig.manager.pumpStore?.acknowledgeEvents(rig.manager.pumpStore?.pendingEvents().map(\.receipt) ?? [])
        let benchDirectory = rig.folder.appendingPathComponent("Bench").appendingPathComponent(benchID.uuidString)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: benchDirectory.path)

        XCTAssertThrowsError(try rig.manager.finishIsolatedBench())
        XCTAssertTrue(rig.manager.isBenchActive,
                      "A failed final manifest must not destroy the active bench boundary")
        XCTAssertEqual(rig.manager.instanceID, benchID)
        await assertBolusRejected(rig)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let unfinished = try decoder.decode(WalnutBenchManifest.self,
            from: Data(contentsOf: benchDirectory.appendingPathComponent("manifest.json")))
        XCTAssertNil(unfinished.finishedAt)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: benchDirectory.path)
        try rig.manager.finishIsolatedBench()

        XCTAssertFalse(rig.manager.isBenchActive)
        XCTAssertEqual(rig.manager.instanceID, originID)
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.events.map(\.id), [event.id],
                       "Retrying the exit must not duplicate bench events")
        XCTAssertEqual(rig.manager.pumpStore?.operation(uncertain.id)?.phase, .uncertain)
        XCTAssertEqual(rig.manager.pumpStore?.operation(uncertain.id)?.id, uncertain.id)
        XCTAssertTrue(rig.transport.executions.isEmpty, "Exit recovery must never retransmit a command")
        let finished = try decoder.decode(WalnutBenchManifest.self,
            from: Data(contentsOf: benchDirectory.appendingPathComponent("manifest.json")))
        XCTAssertNotNil(finished.finishedAt)
        XCTAssertEqual(rig.delegate.rawStates.last?["instanceID"] as? String, originID.uuidString)
    }

    @MainActor
    func testColdRestoreAfterManifestWriteFailureKeepsRecoverableBenchBoundary() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rig.folder.path)
            rig.cleanup()
        }
        let originID = rig.manager.instanceID
        try rig.manager.startIsolatedBench()
        let benchID = rig.manager.instanceID
        let event = PumpEvent(id: "apex:\(benchID.uuidString):op:manifest-failure-restart", kind: .bolus,
            startDate: Date(), endDate: Date(), valueSteps: 40, deliveredSteps: 20)
        try rig.manager.pumpStore?.publish(event, expected: false)
        try rig.manager.pumpStore?.acknowledgeEvents(rig.manager.pumpStore?.pendingEvents().map(\.receipt) ?? [])
        let benchDirectory = rig.folder.appendingPathComponent("Bench").appendingPathComponent(benchID.uuidString)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: benchDirectory.path)
        XCTAssertThrowsError(try rig.manager.finishIsolatedBench())

        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState,
            transport: rig.transport, credentials: WalnutUICredentials(),
            storeURL: rig.folder.appendingPathComponent("missing-standard.json")))
        XCTAssertTrue(restored.isBenchActive,
                      "Restart between merge and final manifest must keep the bench boundary recoverable")
        XCTAssertNotNil(restored.storageError, "Read-only recovery must stay fail-closed until activation can be persisted")
        XCTAssertEqual(restored.instanceID, benchID)
        restored.delegateQueue = .main
        restored.pumpManagerDelegate = rig.delegate
        let attached = XCTestExpectation(description: "Restored delegate publication drained")
        DispatchQueue.main.async { attached.fulfill() }
        await fulfillment(of: [attached], timeout: 2)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: benchDirectory.path)
        try restored.finishIsolatedBench()
        XCTAssertEqual(restored.instanceID, originID)
        XCTAssertEqual(restored.pumpStore?.snapshot.events.map(\.id), [event.id])
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    @MainActor
    func testColdRestoreAdoptsOriginWhenFinishedManifestOutlivesBenchRawState() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let originID = rig.manager.instanceID
        try rig.manager.startIsolatedBench()
        let benchID = rig.manager.instanceID
        let event = PumpEvent(id: "apex:\(benchID.uuidString):op:finished-manifest-bench-rawstate", kind: .bolus,
            startDate: Date(), endDate: Date(), valueSteps: 40, deliveredSteps: 20)
        try rig.manager.pumpStore?.publish(event, expected: false)
        try rig.manager.pumpStore?.acknowledgeEvents(rig.manager.pumpStore?.pendingEvents().map(\.receipt) ?? [])
        rig.delegate.persistenceError = WalnutConnectionError.cancelled

        XCTAssertThrowsError(try rig.manager.finishIsolatedBench())
        XCTAssertTrue(rig.manager.isBenchActive,
                      "A failed rawState persistence must roll the exit back to the bench")

        rig.delegate.persistenceError = nil
        // Disk truth after the failed exit: finished manifest plus a persisted rawState still naming the bench.
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState,
            transport: rig.transport, credentials: WalnutUICredentials(),
            storeURL: rig.folder.appendingPathComponent("missing-standard.json")))
        XCTAssertFalse(restored.isBenchActive)
        XCTAssertNil(restored.storageError)
        XCTAssertNil(restored.lastError)
        XCTAssertNil(restored.snapshot)
        XCTAssertEqual(restored.instanceID, originID)
        XCTAssertEqual(restored.pumpStore?.snapshot.events.map(\.id), [event.id])
        XCTAssertNotEqual(restored.pumpStore?.snapshot.events.first?.isExternalUploadSuppressed, true)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    @MainActor
    func testColdRestoreReactivatesBenchWhenPersistedRawStateStillNamesOrigin() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let originID = rig.manager.instanceID
        rig.delegate.persistenceError = WalnutConnectionError.cancelled
        XCTAssertThrowsError(try rig.manager.startIsolatedBench())
        XCTAssertTrue(rig.manager.isBenchActive)
        let benchID = rig.manager.instanceID
        let event = PumpEvent(id: "apex:\(benchID.uuidString):op:origin-rawstate-pending-exit", kind: .bolus,
            startDate: Date(), endDate: Date(), valueSteps: 40, deliveredSteps: 20)
        try rig.manager.pumpStore?.publish(event, expected: false)
        try rig.manager.pumpStore?.acknowledgeEvents(rig.manager.pumpStore?.pendingEvents().map(\.receipt) ?? [])
        rig.delegate.persistenceError = nil
        let originRawState = try XCTUnwrap(rig.delegate.rawStates.first {
            $0["instanceID"] as? String == originID.uuidString
        }, "The simulated restart must start from the persisted origin rawState")

        let restored = try XCTUnwrap(WalnutPumpManager(rawState: originRawState,
            transport: rig.transport, credentials: WalnutUICredentials(),
            storeURL: rig.folder.appendingPathComponent("missing-standard.json")))
        XCTAssertTrue(restored.isBenchActive,
                      "An unfinished manifest whose origin matches the persisted rawState must reactivate the bench")
        XCTAssertEqual(restored.instanceID, benchID)
        restored.delegateQueue = .main
        restored.pumpManagerDelegate = rig.delegate
        let attached = XCTestExpectation(description: "Restored delegate publication drained")
        DispatchQueue.main.async { attached.fulfill() }
        await fulfillment(of: [attached], timeout: 2)
        try restored.finishIsolatedBench()
        XCTAssertEqual(restored.instanceID, originID)
        XCTAssertEqual(restored.pumpStore?.snapshot.events.map(\.id), [event.id])
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    @MainActor
    func testDosingStaysBlockedUntilReconciliationAndReconnectDoesNotRepeatUncertainDose() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let uncertain = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 40),
                                          id: "origin-uncertain-no-repeat")
        try store.markTransmissionStarted(uncertain.id)
        try store.markUncertain(uncertain.id, reason: "test")
        try rig.manager.startIsolatedBench()
        await assertBolusRejected(rig)

        try rig.manager.finishIsolatedBench()
        await assertBolusRejected(rig)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            rig.manager.refresh { result in continuation.resume(with: result.map { _ in () }) }
        }
        let drained = XCTestExpectation(description: "Reconnect callbacks drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
        XCTAssertTrue(rig.transport.executions.isEmpty, "Reconnecting must not retransmit the uncertain dose")
        await assertBolusRejected(rig)
        XCTAssertEqual(rig.manager.pumpStore?.operation(uncertain.id)?.phase, .uncertain)
        XCTAssertEqual(rig.manager.pumpStore?.operation(uncertain.id)?.id, uncertain.id)
    }

    @MainActor
    func testColdBenchRestoreCanReturnToOriginalWithoutRetransmission() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let originID = rig.manager.instanceID
        try rig.manager.startIsolatedBench()
        let missingStandardURL = rig.folder.appendingPathComponent("missing-standard.json")
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState,
            transport: rig.transport, credentials: WalnutUICredentials(), storeURL: missingStandardURL))

        XCTAssertTrue(restored.isBenchActive)
        XCTAssertNotNil(restored.pumpStore)
        XCTAssertNil(restored.storageError)
        XCTAssertNil(restored.lastError)
        let model = WalnutPumpViewModel(manager: restored)
        XCTAssertNil(model.state.snapshot)
        XCTAssertNil(model.state.error)
        XCTAssertFalse(model.state.deliveryIsUncertain)
        let overview = WalnutOverviewViewController(viewModel: model)
        overview.render()
        XCTAssertNotNil(overview.row(withID: "walnut.overview.refresh")?.action)
        restored.delegateQueue = .main
        restored.pumpManagerDelegate = rig.delegate
        let attached = XCTestExpectation(description: "Restored delegate publication drained")
        DispatchQueue.main.async { attached.fulfill() }
        await fulfillment(of: [attached], timeout: 2)
        try restored.finishIsolatedBench()

        XCTAssertEqual(restored.instanceID, originID)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }
}
