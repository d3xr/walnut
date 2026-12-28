// SPDX-License-Identifier: MIT
import Foundation
import LoopKit
import XCTest
import WalnutProtocol
import WalnutState
@testable import WalnutLoopKitAdapter

final class WalnutTBRRecoveryTests: XCTestCase {
    private func evidence(_ key: String, start: Date) -> PumpTempBasalEvidence {
        .init(rawClockKey: key, startDate: start, plannedDuration: 1800, rateSteps: 0,
              deliveredSteps: 0, actualEndDate: start.addingTimeInterval(1800), finality: .completed)
    }

    @MainActor
    func testFullReadAfterTwelveDaysKeepsUncertainWriteBlocked() async throws {
        let readAt = Date().addingTimeInterval(-60)
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let commandAt = readAt.addingTimeInterval(-12 * 86400)
        let operation = try store.prepare(kind: .tempBasal,
                                          parameters: .init(rateSteps: 0, durationSeconds: 1800),
                                          at: commandAt, pumpTime: commandAt, automatic: true)
        try store.markTransmissionStarted(operation.id, at: commandAt.addingTimeInterval(10))
        try store.recordLatestPossibleStart(operation.id, at: commandAt.addingTimeInterval(20))
        try store.markUncertain(operation.id, reason: "test restart")
        try store.recoverAfterRestart()

        rig.transport.result = try makeWalnutUIResult(readAt: readAt.addingTimeInterval(10))
        rig.manager.refresh()
        try await drainMain()
        XCTAssertNil(rig.manager.lastError)
        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)
        XCTAssertNil(store.operation(operation.id)?.historyKey)
        XCTAssertNil(store.operation(operation.id)?.dosingBlockReleasedAt)
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
        XCTAssertNil(rig.manager.lastSync)
        rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 0.8, for: 1800) { _ in }
        try await drainMain()
        XCTAssertTrue(rig.transport.executions.isEmpty)
        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain,
                       "The old command is never retransmitted or resolved by the new one")
    }

    @MainActor
    func testMatchingTerminalReconcilesTrioAndSendsExactlyOneNewCommand() async throws {
        let readAt = Date().addingTimeInterval(-60)
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let commandAt = readAt.addingTimeInterval(-6 * 3600)
        let operation = try store.prepare(kind: .tempBasal,
                                          parameters: .init(rateSteps: 0, durationSeconds: 1800),
                                          at: commandAt, pumpTime: commandAt, automatic: true)
        try store.markTransmissionStarted(operation.id, at: commandAt.addingTimeInterval(10))
        try store.recordLatestPossibleStart(operation.id, at: commandAt.addingTimeInterval(20))
        try store.markUncertain(operation.id, reason: "test restart")
        let spy = RecoveryDelegateSpy()
        rig.manager.pumpManagerDelegate = spy
        try await drainMain() // let the attach-time publication finish before the close

        let inactiveAt = readAt.addingTimeInterval(20)
        try store.reconcileTempBasalStatus(activeKey: nil, at: inactiveAt, pumpDate: inactiveAt)
        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)
        let matched = evidence("matched-terminal", start: commandAt)
        try store.ingestTempBasals([matched], receivedAt: inactiveAt)
        XCTAssertEqual(store.operation(operation.id)?.historyKey, matched.key)
        XCTAssertEqual(store.operation(operation.id)?.phase, .confirmed)

        rig.transport.result = try makeWalnutUIResult(readAt: readAt.addingTimeInterval(30))
        rig.manager.refresh()
        try await drainMain()
        XCTAssertNil(rig.manager.lastError)
        XCTAssertFalse(rig.manager.status.deliveryIsUncertain)
        XCTAssertNotNil(spy.reconciliations.last ?? nil,
                        "reconciliations=\(spy.reconciliations) issues=\(store.activeHistoryIssues().map(\.kind.rawValue)) readAt=\(String(describing: store.snapshot.lastHistoryReadAt)) uncertain=\(store.snapshot.hasUncertainDelivery)")
        XCTAssertNotNil(rig.manager.lastSync)

        rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 0.8, for: 1800) { _ in }
        try await drainMain()
        XCTAssertEqual(rig.transport.executions.count, 1)
        XCTAssertEqual(rig.transport.executions.first?.command, .tempBasal(unitsPerHour: 0.8, duration: 1800))
        XCTAssertEqual(store.operation(operation.id)?.phase, .confirmed,
                       "The old command is never retransmitted")
        let newOperations = store.snapshot.operations.filter { $0.kind == .tempBasal && $0.id != operation.id }
        XCTAssertEqual(newOperations.count, 1)
    }

    @MainActor
    func testRestartAndLateRecordCreateNoDuplicate() async throws {
        let readAt = Date().addingTimeInterval(-60)
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let commandAt = readAt.addingTimeInterval(-6 * 3600)
        let operation = try store.prepare(kind: .tempBasal,
                                          parameters: .init(rateSteps: 60, durationSeconds: 1800),
                                          at: commandAt, pumpTime: commandAt, automatic: true)
        try store.markTransmissionStarted(operation.id, at: commandAt.addingTimeInterval(10))
        try store.recordLatestPossibleStart(operation.id, at: commandAt.addingTimeInterval(20))
        try store.markUncertain(operation.id, reason: "test restart")
        let revisionBeforeClose = store.snapshot.decisionRevision
        let inactiveAt = readAt.addingTimeInterval(20)
        try store.reconcileTempBasalStatus(activeKey: nil, at: inactiveAt, pumpDate: inactiveAt)
        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)

        // The journal is reloaded as after an app restart; nothing changes.
        let storeURL = rig.folder.appendingPathComponent("pump.json")
        let restored = try PumpStore(file: storeURL, deviceID: rig.manager.instanceID.uuidString)
        XCTAssertEqual(restored.operation(operation.id)?.phase, .uncertain)

        // A late factual record confirms the same command with the same event ID.
        let base = try makeWalnutUIResult(readAt: readAt.addingTimeInterval(30))
        let record = try makeWalnutUITempBasal(at: commandAt, rate: 60, delivered: 0)
        let finished = try XCTUnwrap(makeWalnutUIFinishedTempBasal(at: commandAt, resultCode: 1, rate: 60, delivered: 0))
        rig.transport.result = WalnutReadResult(version: base.version, status: base.status,
            statusV2: base.statusV2, profiles: base.profiles, boluses: base.boluses,
            tempBasals: [record], issues: base.issues, readAt: base.readAt,
            bolusRecordCount: base.bolusRecordCount, tempBasalRecordCount: 1,
            fullBoluses: base.fullBoluses, fullBolusRecordCount: base.fullBolusRecordCount,
            fullBolusHistoryComplete: base.fullBolusHistoryComplete,
            finishedTempBasal: finished, readRequestsCompleted: base.readRequestsCompleted)
        rig.transport.result.dailyCounterAnchor = base.dailyCounterAnchor
        rig.manager.refresh()
        try await drainMain()
        let confirmed = try XCTUnwrap(store.operation(operation.id))
        XCTAssertEqual(confirmed.phase, .confirmed)
        XCTAssertNotNil(confirmed.historyKey)
        let eventID = "apex:\(rig.manager.instanceID.uuidString):op:\(operation.id)"
        XCTAssertEqual(store.snapshot.events.filter { $0.id == eventID }.count, 1)
        XCTAssertGreaterThan(store.snapshot.decisionRevision, revisionBeforeClose,
                             "A late record invalidates calculations made after the resolution")

        let reloaded = try PumpStore(file: storeURL, deviceID: rig.manager.instanceID.uuidString)
        XCTAssertEqual(reloaded.snapshot.events.filter { $0.id == eventID }.count, 1,
                       "Restart after the late record must not duplicate the event")
    }

    @MainActor
    func testUncertain0921SurvivesManagerRestartAndLateRecordInvalidatesDecision() async throws {
        let readAt = Date().addingTimeInterval(-60)
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let commandAt = readAt.addingTimeInterval(-12 * 86400)
        let operation = try store.prepare(kind: .tempBasal,
            parameters: .init(rateSteps: 0, durationSeconds: 1800),
            at: commandAt, pumpTime: commandAt, automatic: true, id: "tbr-0921")
        try store.markTransmissionStarted(operation.id, at: commandAt.addingTimeInterval(10))
        try store.recordLatestPossibleStart(operation.id, at: commandAt.addingTimeInterval(20))
        try store.markUncertain(operation.id, reason: "test restart")
        let spy = RecoveryDelegateSpy()
        rig.manager.pumpManagerDelegate = spy
        try await drainMain()

        rig.transport.result = try makeWalnutUIResult(readAt: readAt.addingTimeInterval(10))
        rig.manager.refresh()
        try await drainMain()
        let releasedRevision = store.snapshot.decisionRevision
        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)
        XCTAssertNil(store.operation(operation.id)?.dosingBlockReleasedAt)
        XCTAssertNil(rig.manager.lastSync)

        let restoredTransport = WalnutUITransport(result: rig.transport.result)
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState,
            transport: restoredTransport, credentials: WalnutUICredentials(),
            storeURL: rig.folder.appendingPathComponent("pump.json")))
        XCTAssertEqual(restored.pumpStore?.operation(operation.id)?.phase, .uncertain)
        XCTAssertNil(restored.pumpStore?.operation(operation.id)?.dosingBlockReleasedAt)
        XCTAssertTrue(try XCTUnwrap(restored.pumpStore).snapshot.hasUncertainDelivery)
        XCTAssertNil(restored.lastSync)
        XCTAssertTrue(restoredTransport.executions.isEmpty)

        let base = try makeWalnutUIResult(readAt: readAt.addingTimeInterval(30))
        let record = try makeWalnutUITempBasal(at: commandAt, rate: 0, delivered: 0)
        let finished = try XCTUnwrap(makeWalnutUIFinishedTempBasal(at: commandAt, resultCode: 1,
                                                                   rate: 0, delivered: 0))
        restoredTransport.result = WalnutReadResult(version: base.version, status: base.status,
            statusV2: base.statusV2, profiles: base.profiles, boluses: base.boluses,
            tempBasals: [record], issues: base.issues, readAt: base.readAt,
            bolusRecordCount: base.bolusRecordCount, tempBasalRecordCount: 1,
            fullBoluses: base.fullBoluses, fullBolusRecordCount: base.fullBolusRecordCount,
            fullBolusHistoryComplete: base.fullBolusHistoryComplete,
            finishedTempBasal: finished, readRequestsCompleted: base.readRequestsCompleted,
            readRequestsPlanned: base.readRequestsPlanned)
        restoredTransport.result.dailyCounterAnchor = base.dailyCounterAnchor
        restored.trioBasalScheduleProvider = {
            BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 0, value: 1.0)])
        }
        restored.delegateQueue = .main
        restored.pumpManagerDelegate = spy
        restored.refresh()
        try await drainMain()

        let restoredStore = try XCTUnwrap(restored.pumpStore)
        XCTAssertEqual(restoredStore.operation(operation.id)?.phase, .confirmed)
        XCTAssertGreaterThan(restoredStore.snapshot.decisionRevision, releasedRevision)
        let eventID = "apex:\(restored.instanceID.uuidString):op:\(operation.id)"
        XCTAssertEqual(restoredStore.snapshot.events.filter { $0.id == eventID }.count, 1)
        XCTAssertNotNil(restored.lastSync)

        XCTAssertNil(restoredStore.operation(operation.id)?.dosingBlockReleasedAt)
        XCTAssertTrue(restoredStore.snapshot.pendingOperations.isEmpty)
        XCTAssertTrue(restoredTransport.executions.isEmpty, "Late terminal history must not reissue the old order")

        restored.refresh()
        try await drainMain()
        XCTAssertEqual(restoredStore.snapshot.events.filter { $0.id == eventID }.count, 1)
        XCTAssertTrue(restoredTransport.executions.isEmpty)
    }

    @MainActor
    func testClockChangeAfterCommandKeepsBlock() async throws {
        let readAt = Date().addingTimeInterval(-60)
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let commandAt = readAt.addingTimeInterval(-6 * 3600)
        let operation = try store.prepare(kind: .tempBasal,
                                          parameters: .init(rateSteps: 0, durationSeconds: 1800),
                                          at: commandAt, pumpTime: commandAt, automatic: true)
        try store.markTransmissionStarted(operation.id, at: commandAt.addingTimeInterval(10))
        try store.recordLatestPossibleStart(operation.id, at: commandAt.addingTimeInterval(20))
        try store.markUncertain(operation.id, reason: "test restart")
        try store.advanceClockEpoch(timeZoneIdentifier: store.snapshot.timeZoneIdentifier,
                                    at: commandAt.addingTimeInterval(3600))

        let inactiveAt = readAt.addingTimeInterval(20)
        try store.reconcileTempBasalStatus(activeKey: nil, at: inactiveAt, pumpDate: inactiveAt)
        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain,
                       "After a clock change pump records cannot be ordered against the command")
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
    }

    @MainActor
    func testContradictoryActiveRegisterCannotReleaseUnknownTempBasal() async throws {
        let readAt = Date()
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let commandAt = readAt.addingTimeInterval(-12 * 86400)
        let operation = try store.prepare(kind: .tempBasal,
            parameters: .init(rateSteps: 0, durationSeconds: 1800), at: commandAt,
            pumpTime: commandAt, automatic: true, id: "contradictory-tbr")
        try store.markTransmissionStarted(operation.id, at: commandAt.addingTimeInterval(10))
        try store.recordLatestPossibleStart(operation.id, at: commandAt.addingTimeInterval(20))
        try store.markUncertain(operation.id, reason: "test")
        let base = try makeWalnutUIResult(readAt: readAt.addingTimeInterval(10))
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: readAt)
        var payload = [UInt8](repeating: 0, count: 22)
        payload[0] = 0x0A
        payload.replaceSubrange(2..<8, with: [UInt8(c.year! - 2000), UInt8(c.month!), UInt8(c.day!),
            UInt8(c.hour!), UInt8(c.minute!), UInt8(c.second!)])
        payload[15] = 1
        payload[16] = 2
        let active = try WalnutActiveTempBasal.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: payload))
        rig.transport.result = WalnutReadResult(version: base.version, status: base.status,
            statusV2: base.statusV2, profiles: base.profiles, boluses: base.boluses,
            tempBasals: base.tempBasals, readAt: base.readAt, bolusRecordCount: base.bolusRecordCount,
            tempBasalRecordCount: base.tempBasalRecordCount, fullBoluses: base.fullBoluses,
            fullBolusRecordCount: base.fullBolusRecordCount, fullBolusHistoryComplete: true,
            activeTempBasal: active, readRequestsCompleted: base.readRequestsCompleted,
            readRequestsPlanned: base.readRequestsPlanned)
        rig.transport.result.dailyCounterAnchor = base.dailyCounterAnchor

        rig.manager.refresh()
        try await drainMain()

        XCTAssertNotNil(rig.manager.lastError)
        XCTAssertNil(store.operation(operation.id)?.dosingBlockReleasedAt)
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
    }

    @MainActor
    private func drainMain() async throws {
        let done = XCTestExpectation(description: "Main queue drained")
        DispatchQueue.main.async { done.fulfill() }
        await fulfillment(of: [done], timeout: 2)
    }
}

nonisolated final class RecoveryDelegateSpy: PumpManagerDelegate {
    var reconciliations: [Date?] = []
    var rawStates: [PumpManager.RawStateValue] = []
    var events: [[NewPumpEvent]] = []
    var publicationError: Error?
    var persistenceError: Error?
    var detectedSystemTimeOffset: TimeInterval { 0 }
    var automaticDosingEnabled: Bool { true }
    func pumpManagerBLEHeartbeatDidFire(_ pumpManager: PumpManager) {}
    func pumpManagerMustProvideBLEHeartbeat(_ pumpManager: PumpManager) -> Bool { false }
    var automatedTreatmentState: AutomatedTreatmentState? { nil }
    func pumpManagerWantsDeletion(_ pumpManager: PumpManager) async {}
    func pumpManagerPumpWasReplaced(_ pumpManager: PumpManager) {}
    func pumpManager(_ pumpManager: PumpManager, didUpdatePumpRecordsBasalProfileStartEvents value: Bool) {}
    func pumpManager(_ pumpManager: PumpManager, didError error: PumpManagerError) {}
    func pumpManager(_ pumpManager: PumpManager, hasNewPumpEvents newEvents: [NewPumpEvent], lastReconciliation: Date?,
                     replacePendingEvents: Bool, completion: @escaping (Error?) -> Void) {
        events.append(newEvents); reconciliations.append(lastReconciliation); completion(publicationError)
    }
    func pumpManager(_ pumpManager: PumpManager, didReadReservoirValue units: Double, at date: Date,
                     completion: @escaping (Result<(newValue: ReservoirValue, lastValue: ReservoirValue?, areStoredValuesContinuous: Bool), Error>) -> Void) {
        completion(.failure(WalnutConnectionError.notRead))
    }
    func pumpManager(_ pumpManager: PumpManager, didAdjustPumpClockBy adjustment: TimeInterval) {}
    func pumpManagerDidUpdateState(_ pumpManager: PumpManager) {
        rawStates.append(pumpManager.rawState)
        guard persistenceError == nil else { return }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let root = ["state": pumpManager.rawState]
        if let data = try? PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0) {
            try? data.write(to: documents.appendingPathComponent("PumpManagerState.plist"), options: .atomic)
        }
    }
    func pumpManager(_ pumpManager: PumpManager, didRequestBasalRateScheduleChange basalRateSchedule: BasalRateSchedule,
                     completion: @escaping (Error?) -> Void) { completion(nil) }
    func startDateToFilterNewPumpEvents(for manager: PumpManager) -> Date { .distantPast }
    /// Trio stamps "last pump communication" on every status update it receives.
    var statusUpdates: [PumpManagerStatus] = []
    func pumpManager(_ pumpManager: PumpManager, didUpdate status: PumpManagerStatus, oldStatus: PumpManagerStatus) {
        statusUpdates.append(status)
    }
    func deviceManager(_ manager: DeviceManager, logEventForDeviceIdentifier deviceIdentifier: String?, type: DeviceLogEntryType,
                       message: String, completion: ((Error?) -> Void)?) { completion?(nil) }
    func issueAlert(_ alert: Alert) {}
    func retractAlert(identifier: Alert.Identifier) {}
    func doesIssuedAlertExist(identifier: Alert.Identifier) async throws -> Bool { false }
    func lookupAllUnretracted(managerIdentifier: String) async throws -> [PersistedAlert] { [] }
    func lookupAllUnacknowledgedUnretracted(managerIdentifier: String) async throws -> [PersistedAlert] { [] }
    func recordRetractedAlert(_ alert: Alert, at date: Date) {}
}
