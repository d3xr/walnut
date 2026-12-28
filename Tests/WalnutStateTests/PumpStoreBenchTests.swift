// SPDX-License-Identifier: MIT
import XCTest
import WalnutState

final class PumpStoreBenchTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("walnut-bench-" + UUID().uuidString)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    func testBenchStartsWithoutPendingCommandsAndPreservesHistoryIdentity() throws {
        let original = try PumpStore(file: directory.appendingPathComponent("original.json"), deviceID: "origin")
        let event = PumpEvent(id: "apex:origin:bolus:old", kind: .bolus,
            startDate: Date().addingTimeInterval(-3600), endDate: Date().addingTimeInterval(-3600),
            valueSteps: 40, deliveredSteps: 20, isMutable: false)
        try original.publish(event, expected: false)
        try original.acknowledgeEvents(original.pendingEvents().map(\.receipt))
        let operation = try original.prepare(kind: .tempBasal,
            parameters: .init(rateSteps: 0, durationSeconds: 1800), id: "uncertain-origin")
        try original.markTransmissionStarted(operation.id)
        try original.markUncertain(operation.id, reason: "test")
        let originalData = try Data(contentsOf: directory.appendingPathComponent("original.json"))

        let benchSnapshot = original.snapshot.benchSnapshot(deviceID: "bench")
        let bench = try PumpStore(file: directory.appendingPathComponent("bench.json"), snapshot: benchSnapshot)

        XCTAssertTrue(bench.snapshot.operations.isEmpty)
        XCTAssertTrue(bench.snapshot.outbox.isEmpty)
        XCTAssertEqual(bench.snapshot.events.map(\.id), [event.id])
        XCTAssertEqual(bench.snapshot.deviceID, "bench")
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("original.json")), originalData)
        XCTAssertNotNil(original.operation(operation.id))
    }

    func testBenchRetainsTerminalClockEvidenceButNoPendingCommands() throws {
        let original = try PumpStore(file: directory.appendingPathComponent("original.json"), deviceID: "origin")
        let clock = try original.prepare(kind: .clock,
            parameters: .init(clockDate: Date(), clockTimeZone: "UTC"), id: "clock-evidence")
        try original.markTransmissionStarted(clock.id)
        try original.confirm(clock.id)
        let uncertain = try original.prepare(kind: .tempBasal,
            parameters: .init(rateSteps: 0, durationSeconds: 1800), id: "uncertain-origin")
        try original.markTransmissionStarted(uncertain.id)
        try original.markUncertain(uncertain.id, reason: "test")

        let bench = original.snapshot.benchSnapshot(deviceID: "bench")

        XCTAssertEqual(bench.operations.map(\.id), [clock.id])
        XCTAssertTrue(bench.pendingOperations.isEmpty)
    }

    func testReturnMergesBenchClockEpochAndTimeZone() throws {
        let original = try PumpStore(file: directory.appendingPathComponent("original.json"), deviceID: "origin",
            timeZoneIdentifier: "UTC")
        var bench = original.snapshot.benchSnapshot(deviceID: "bench")
        bench.clockEpoch = 3
        bench.timeZoneIdentifier = "Europe/Moscow"

        try original.mergeBenchHistory(bench)

        XCTAssertEqual(original.snapshot.clockEpoch, 3)
        XCTAssertEqual(original.snapshot.timeZoneIdentifier, "Europe/Moscow")
    }

    func testReturnUpdatesExistingOperationWithCorrectedEvidence() throws {
        let original = try PumpStore(file: directory.appendingPathComponent("original.json"), deviceID: "origin")
        let operation = try original.prepare(kind: .bolus, parameters: .init(requestedSteps: 40), id: "bolus")
        try original.markTransmissionStarted(operation.id, at: Date().addingTimeInterval(-60))
        let record = PumpBolusEvidence(rawClockKey: "record", date: Date(), requestedSteps: 40,
            deliveredSteps: 20, finality: .completed)
        try original.ingestBoluses([record], receivedAt: Date(), fullHistory: true)
        try original.acknowledgeEvents(original.pendingEvents().map(\.receipt))
        var bench = original.snapshot.benchSnapshot(deviceID: "bench")
        bench.operations[0].confirmedSteps = 30
        bench.events[0].deliveredSteps = 30
        bench.boluses[0] = PumpBolusEvidence(rawClockKey: "record", date: record.date, requestedSteps: 40,
            deliveredSteps: 30, finality: .completed)

        try original.mergeBenchHistory(bench)

        XCTAssertEqual(original.operation(operation.id)?.confirmedSteps, 30)
        XCTAssertEqual(original.snapshot.events[0].deliveredSteps, 30)
    }

    func testBenchOriginSurvivesRestartAndLateCorrectionsWithoutChangingIDs() throws {
        let originURL = directory.appendingPathComponent("original.json")
        let original = try PumpStore(file: originURL, deviceID: "origin")
        let inherited = PumpEvent(id: "apex:origin:op:inherited", kind: .bolus,
            startDate: Date().addingTimeInterval(-100), endDate: Date().addingTimeInterval(-90),
            valueSteps: 40, deliveredSteps: 40)
        try original.publish(inherited, expected: false)
        try original.acknowledgeEvents(original.pendingEvents().map(\.receipt))
        let bench = try PumpStore(file: directory.appendingPathComponent("bench.json"),
            snapshot: original.snapshot.benchSnapshot(deviceID: "bench"))
        let bolus = PumpEvent(id: "apex:bench:op:bolus", kind: .bolus,
            startDate: Date().addingTimeInterval(-80), endDate: Date().addingTimeInterval(-70),
            valueSteps: 40, deliveredSteps: 12, isMutable: true)
        let tbr = PumpEvent(id: "apex:bench:op:tbr", kind: .tempBasal,
            startDate: Date().addingTimeInterval(-60), endDate: Date().addingTimeInterval(-30),
            valueSteps: 20, deliveredSteps: 8, isMutable: true)
        try bench.publish(bolus, expected: false)
        try bench.publish(tbr, expected: false)
        XCTAssertNotEqual(bench.snapshot.events.first { $0.id == inherited.id }?.isExternalUploadSuppressed, true)
        XCTAssertNotEqual(bench.snapshot.events.first { $0.id == bolus.id }?.isExternalUploadSuppressed, true)
        XCTAssertNotEqual(bench.snapshot.events.first { $0.id == tbr.id }?.isExternalUploadSuppressed, true)
        try bench.acknowledgeEvents(bench.pendingEvents().map(\.receipt))

        let restoredData = try JSONEncoder().encode(bench.snapshot)
        let restoredSnapshot = try JSONDecoder().decode(PumpStoreSnapshot.self, from: restoredData)
        let restoredBench = try PumpStore(file: directory.appendingPathComponent("restored-bench.json"), snapshot: restoredSnapshot)
        try original.mergeBenchHistory(restoredBench.snapshot)
        var correctedBolus = bolus
        correctedBolus.deliveredSteps = 20
        correctedBolus.isMutable = false
        var correctedTBR = tbr
        correctedTBR.deliveredSteps = 12
        correctedTBR.isMutable = false
        try original.publish(correctedBolus, expected: false)
        try original.publish(correctedTBR, expected: false)
        var correctedInherited = inherited
        correctedInherited.deliveredSteps = 30
        try original.publish(correctedInherited, expected: false)

        let reopened = try PumpStore(file: originURL, deviceID: "origin", recoverOnLoad: false)
        XCTAssertEqual(reopened.snapshot.events.first { $0.id == bolus.id }?.deliveredSteps, 20)
        XCTAssertEqual(reopened.snapshot.events.first { $0.id == tbr.id }?.deliveredSteps, 12)
        XCTAssertNotEqual(reopened.snapshot.events.first { $0.id == bolus.id }?.isExternalUploadSuppressed, true)
        XCTAssertNotEqual(reopened.snapshot.events.first { $0.id == tbr.id }?.isExternalUploadSuppressed, true)
        XCTAssertNotEqual(reopened.snapshot.events.first { $0.id == inherited.id }?.isExternalUploadSuppressed, true)
        XCTAssertEqual(Set(reopened.snapshot.events.map(\.id)), Set([inherited.id, bolus.id, tbr.id]))
    }

    func testOrdinaryCorrectionInsideBenchAndSequentialSessionsPreserveOrigin() throws {
        let original = try PumpStore(file: directory.appendingPathComponent("original.json"), deviceID: "origin")
        let inherited = PumpEvent(id: "apex:origin:op:inherited", kind: .tempBasal,
            startDate: Date(), endDate: Date().addingTimeInterval(1800), valueSteps: 20, deliveredSteps: 10)
        try original.publish(inherited, expected: false)
        try original.acknowledgeEvents(original.pendingEvents().map(\.receipt))
        let firstBench = try PumpStore(file: directory.appendingPathComponent("bench-a.json"),
            snapshot: original.snapshot.benchSnapshot(deviceID: "bench-a"))
        var correctedInherited = inherited
        correctedInherited.deliveredSteps = 12
        try firstBench.publish(correctedInherited, expected: false)
        let firstEvent = PumpEvent(id: "apex:bench-a:op:new", kind: .bolus,
            startDate: Date(), endDate: Date(), valueSteps: 40, deliveredSteps: 20)
        try firstBench.publish(firstEvent, expected: false)
        XCTAssertNotEqual(firstBench.snapshot.events.first { $0.id == inherited.id }?.isExternalUploadSuppressed, true)
        XCTAssertNotEqual(firstBench.snapshot.events.first { $0.id == firstEvent.id }?.isExternalUploadSuppressed, true)
        XCTAssertTrue(firstBench.snapshot.outbox.allSatisfy { pending in
            firstBench.snapshot.events.contains(pending.event)
        })
        try firstBench.acknowledgeEvents(firstBench.pendingEvents().map(\.receipt))
        try original.mergeBenchHistory(firstBench.snapshot)

        let secondBench = try PumpStore(file: directory.appendingPathComponent("bench-b.json"),
            snapshot: original.snapshot.benchSnapshot(deviceID: "bench-b"))
        try secondBench.activateBenchSession()
        try secondBench.activateBenchSession()
        XCTAssertNotEqual(secondBench.snapshot.events.first { $0.id == inherited.id }?.isExternalUploadSuppressed, true)
        XCTAssertNotEqual(secondBench.snapshot.events.first { $0.id == firstEvent.id }?.isExternalUploadSuppressed, true)
        XCTAssertEqual(secondBench.snapshot.events.first { $0.id == inherited.id }?.deliveredSteps, 12)
        XCTAssertEqual(secondBench.snapshot.events.first { $0.id == firstEvent.id }?.id, firstEvent.id)
    }

    func testLegacyBenchActivationMarksOnlyEventsCreatedByThatBench() throws {
        let original = try PumpStore(file: directory.appendingPathComponent("original.json"), deviceID: "origin")
        let inherited = PumpEvent(id: "apex:origin:op:inherited", kind: .bolus,
            startDate: Date(), endDate: Date(), valueSteps: 40, deliveredSteps: 40)
        try original.publish(inherited, expected: false)
        try original.acknowledgeEvents(original.pendingEvents().map(\.receipt))
        var legacy = original.snapshot.benchSnapshot(deviceID: "bench")
        legacy.isBenchSession = nil
        for index in legacy.events.indices { legacy.events[index].isExternalUploadSuppressed = nil }
        let createdByBench = PumpEvent(id: "apex:bench:op:legacy", kind: .tempBasal,
            startDate: Date(), endDate: Date(), valueSteps: 20, deliveredSteps: 10)
        legacy.events.append(createdByBench)
        let bench = try PumpStore(file: directory.appendingPathComponent("bench.json"), snapshot: legacy)

        try bench.activateBenchSession()

        XCTAssertEqual(bench.snapshot.isBenchSession, true)
        XCTAssertNotEqual(bench.snapshot.events.first { $0.id == createdByBench.id }?.isExternalUploadSuppressed, true)
        XCTAssertNotEqual(bench.snapshot.events.first { $0.id == inherited.id }?.isExternalUploadSuppressed, true)
        XCTAssertEqual(bench.snapshot.events.first { $0.id == createdByBench.id }?.id, createdByBench.id)
    }

    func testReturnMergesOnlyConfirmedBenchFactsWithoutDeletingOriginalOperation() throws {
        let original = try PumpStore(file: directory.appendingPathComponent("original.json"), deviceID: "origin")
        let operation = try original.prepare(kind: .tempBasal,
            parameters: .init(rateSteps: 0, durationSeconds: 1800), id: "uncertain-origin")
        try original.markTransmissionStarted(operation.id)
        try original.markUncertain(operation.id, reason: "test")
        var bench = original.snapshot.benchSnapshot(deviceID: "bench")
        let event = PumpEvent(id: "apex:bench:op:new", kind: .bolus,
            startDate: Date(), endDate: Date(), valueSteps: 40, deliveredSteps: 12, isMutable: false)
        bench.events.append(event)
        bench.historyEventIDs["bolus:new"] = event.id
        bench.decisionRevision += 1
        let revision = original.snapshot.decisionRevision

        try original.mergeBenchHistory(bench)

        XCTAssertEqual(original.operation(operation.id)?.phase, .uncertain)
        XCTAssertEqual(original.snapshot.events.map(\.id), [event.id])
        XCTAssertTrue(original.snapshot.outbox.isEmpty)
        XCTAssertEqual(original.snapshot.historyEventIDs["bolus:new"], event.id)
        XCTAssertGreaterThan(original.snapshot.decisionRevision, revision)
    }
}
