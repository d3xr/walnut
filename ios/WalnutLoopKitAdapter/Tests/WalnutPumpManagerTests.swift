// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import WalnutProtocol
import Foundation
import LoopKit
import XCTest
import Security
@testable import WalnutLoopKitAdapter

final class WalnutPumpManagerTests: XCTestCase {
    func testKeychainReadsLegacyServiceWithoutChangingOtherAccounts() throws {
        let service = "org.trioplus.walnut.tests.\(UUID().uuidString).apex-bp"
        let serial = "12345678", other = "87654321"
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: service, kSecAttrSynchronizable as String: false]
        defer { SecItemDelete(base as CFDictionary) }
        for (account, password) in [(serial, "001234"), (other, "005678")] {
            var item = base
            item[kSecAttrAccount as String] = account
            item[kSecValueData as String] = Data(password.utf8)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        }
        let store = WalnutKeychainStore(service: service)
        XCTAssertEqual(try store.password(for: serial), "001234")
        try store.save(password: "009876", for: serial)
        let reopened = WalnutKeychainStore(service: service)
        XCTAssertEqual(try reopened.password(for: serial), "009876")
        XCTAssertEqual(try reopened.password(for: other), "005678")
        try reopened.deletePassword(for: serial)
        XCTAssertNil(try store.password(for: serial))
        XCTAssertEqual(try store.password(for: other), "005678")
    }
    private func snapshot(issues: [String] = [], at date: Date = Date()) throws -> WalnutReadResult {
        let version = try WalnutVersion.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3,
                                                           payload: [0x31,0,0,0,0,1,1,1,4,12]))
        var p = [UInt8](repeating: 0, count: 90)
        p[0] = 0; p[1] = 0xAA
        p.replaceSubrange(46..<52, with: [26,11,9,23,18,4])
        p.replaceSubrange(54..<57, with: [0xA0,0x86,1]) // 100 U, synthetic fixture.
        p[78] = 40
        let counter = try makeTestDailyCounter(version: version, statusPayload: &p, archive: [], capturedAt: date)
        let status = try WalnutStatus.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: p))
        let requests = WalnutReadRequest.requests(for: version)
        let completed = issues.isEmpty ? requests : requests.filter { $0 != .boluses && $0 != .fullBoluses }
        return WalnutReadResult(version: version, status: status, issues: issues, readAt: date,
            bolusRecordCount: issues.isEmpty ? 0 : 11, tempBasalRecordCount: issues.isEmpty ? 0 : 4,
            fullBoluses: issues.isEmpty ? [] : nil, fullBolusRecordCount: issues.isEmpty ? 0 : nil,
            fullBolusHistoryComplete: issues.isEmpty, readRequestsCompleted: completed.map(\.rawValue),
            readRequestsPlanned: requests.map(\.rawValue), dailyCounterAnchor: counter)
    }

    func testConfigureValidatesBeforeTouchingTheCredentialStoreOrPump() throws {
        let transport = NativeReadSpy()
        let credentials = NativeCredentialSpy()
        let manager = WalnutPumpManager(transport: transport, credentials: credentials)
        XCTAssertThrowsError(try manager.configure(serialNumber: "123", password: "012345"))
        XCTAssertThrowsError(try manager.configure(serialNumber: "12345678", password: "１２３４５６"))
        XCTAssertEqual(credentials.saves.count, 0)
        XCTAssertEqual(transport.reads.count, 0)
        XCTAssertFalse(manager.isOnboarded)
    }

    func testRefreshUsesOnlyInjectedTransportAndKeychainPassword() throws {
        let transport = NativeReadSpy()
        let credentials = NativeCredentialSpy()
        let manager = WalnutPumpManager(transport: transport, credentials: credentials)
        try manager.configure(serialNumber: "12345678", password: "001234")
        let done = expectation(description: "Read completed")
        manager.refresh { result in
            if case .failure(let error) = result { XCTFail("Read failed: \(error)") }
            done.fulfill()
        }
        XCTAssertEqual(transport.reads.count, 1)
        XCTAssertEqual(transport.reads[0].serial, "12345678")
        XCTAssertEqual(transport.reads[0].password, "001234")
        let observed = try snapshot()
        transport.reads[0].completion(.success(observed))
        wait(for: [done], timeout: 1)
        XCTAssertEqual(manager.snapshot, observed)
        XCTAssertFalse(manager.isReading)
        XCTAssertNil(manager.lastSync, "A status read does not reconcile the host's insulin history")
        XCTAssertFalse(manager.status.deliveryIsUncertain, "No uncertain delivery command exists; freshness is represented by lastSync")
        XCTAssertTrue(manager.pumpStore?.snapshot.pendingOperations.isEmpty == true)
        XCTAssertEqual(credentials.saves.count, 1)
    }

    func testConcurrentRefreshesCoalesceAndCompleteEachCallerOnce() throws {
        let transport = NativeReadSpy()
        let manager = WalnutPumpManager(transport: transport, credentials: NativeCredentialSpy())
        try manager.configure(serialNumber: "12345678")
        let done = expectation(description: "Both observers complete")
        done.expectedFulfillmentCount = 2
        manager.refresh { _ in done.fulfill() }
        manager.refresh { _ in done.fulfill() }
        XCTAssertEqual(transport.reads.count, 1)
        transport.reads[0].completion(.success(try snapshot()))
        wait(for: [done], timeout: 1)
    }

    func testDisconnectCompletesWaitersAndRejectsStaleProgressAndSuccess() throws {
        let transport = NativeReadSpy()
        let manager = WalnutPumpManager(transport: transport, credentials: NativeCredentialSpy())
        try manager.configure(serialNumber: "12345678")
        let stopped = expectation(description: "Cancelled read completes once")
        manager.refresh { result in
            if case .success = result { XCTFail("A cancelled read cannot become successful") }
            stopped.fulfill()
        }
        let old = try XCTUnwrap(transport.reads.first)
        manager.disconnect()
        wait(for: [stopped], timeout: 1)
        XCTAssertEqual(transport.cancellations, 1)
        XCTAssertFalse(manager.isReading)
        XCTAssertEqual(manager.connectionState, .idle)

        let fresh = expectation(description: "New read")
        manager.refresh { result in
            if case .failure(let error) = result { XCTFail("Read failed: \(error)") }
            fresh.fulfill()
        }
        XCTAssertEqual(transport.reads.count, 2)
        transport.reads[1].progress(.authenticating)
        old.progress(.complete)
        old.completion(.success(try snapshot(at: Date(timeIntervalSince1970: 1))))
        XCTAssertNil(manager.snapshot)
        XCTAssertTrue(manager.isReading)
        XCTAssertEqual(manager.connectionState, .authenticating)
        let current = try snapshot()
        transport.reads[1].completion(.success(current))
        wait(for: [fresh], timeout: 1)
        XCTAssertEqual(manager.snapshot, current)
    }

    func testOptionalHistoryFailurePreservesObservedStateAndIncompleteCounts() throws {
        let transport = NativeReadSpy()
        let manager = WalnutPumpManager(transport: transport, credentials: NativeCredentialSpy())
        try manager.configure(serialNumber: "12345678")
        let done = expectation(description: "Partial read")
        manager.refresh { result in
            if case .success = result { XCTFail("Partial history advanced the heartbeat") }
            done.fulfill()
        }
        transport.reads[0].completion(.success(try snapshot(issues: ["История болюсов: ответ не получен"])))
        wait(for: [done], timeout: 1)
        XCTAssertEqual(manager.snapshot?.status.reservoirUnits, 100)
        XCTAssertEqual(manager.snapshot?.bolusRecordCount, 11)
        XCTAssertEqual(manager.snapshot?.issues.count, 1)
        XCTAssertTrue(manager.snapshot?.boluses.isEmpty == true)
        XCTAssertNil(manager.lastSync)
    }

    func testRequiredReadFailureKeepsPreviousObservationWithoutClaimingFreshness() throws {
        let transport = NativeReadSpy()
        let manager = WalnutPumpManager(transport: transport, credentials: NativeCredentialSpy())
        try manager.configure(serialNumber: "12345678")
        let first = expectation(description: "First read")
        manager.refresh { _ in first.fulfill() }
        let observed = try snapshot()
        transport.reads[0].completion(.success(observed))
        wait(for: [first], timeout: 1)
        let failed = expectation(description: "Second read failed")
        manager.refresh { result in
            if case .success = result { XCTFail("Disconnected session must fail") }
            failed.fulfill()
        }
        transport.reads[1].completion(.failure(WalnutConnectionError.disconnected))
        wait(for: [failed], timeout: 1)
        XCTAssertEqual(manager.snapshot?.readAt, observed.readAt)
        XCTAssertNotNil(manager.lastError)
        XCTAssertNil(manager.lastSync)
        XCTAssertFalse(manager.isReading)
    }

    func testOnboardingRequiresAReadAndRestoreCannotRestoreConnectionOrPassword() throws {
        let transport = NativeReadSpy()
        let credentials = NativeCredentialSpy()
        let manager = WalnutPumpManager(transport: transport, credentials: credentials)
        try manager.configure(serialNumber: "12345678", password: "007321")
        XCTAssertThrowsError(try manager.confirmOnboarding())
        let done = expectation(description: "First real-path read")
        manager.refresh { _ in done.fulfill() }
        transport.reads[0].completion(.success(try snapshot()))
        wait(for: [done], timeout: 1)
        try manager.confirmOnboarding()
        XCTAssertTrue(manager.isOnboarded)

        let plist = try PropertyListSerialization.data(fromPropertyList: manager.rawState, format: .xml, options: 0)
        let text = try XCTUnwrap(String(data: plist, encoding: .utf8))
        XCTAssertFalse(text.contains("007321"))
        XCTAssertFalse(manager.debugDescription.contains("007321"))
        let state = try XCTUnwrap(PropertyListSerialization.propertyList(from: plist, options: [], format: nil) as? [String: Any])
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: state))
        XCTAssertEqual(restored.serialNumber, "12345678")
        XCTAssertEqual(restored.connectionState, .idle)
        XCTAssertFalse(restored.isReading)
        XCTAssertEqual(restored.snapshot?.readAt, manager.snapshot?.readAt)
        XCTAssertTrue(restored.isOnboarded)
        XCTAssertNil(restored.lastSync)
        XCTAssertFalse(restored.status.deliveryIsUncertain, "Restoring an idle journal does not invent an uncertain dose")
        XCTAssertTrue(restored.pumpStore?.snapshot.pendingOperations.isEmpty == true)
    }

    func testSchemaOneObservationWithoutNewerFieldsSurvivesRestore() throws {
        let transport = NativeReadSpy(), credentials = NativeCredentialSpy()
        let manager = WalnutPumpManager(transport: transport, credentials: credentials)
        try manager.configure(serialNumber: "12345678", password: "001234")
        let read = expectation(description: "Read before schema-one restore")
        manager.refresh { _ in read.fulfill() }
        let observed = try snapshot()
        transport.reads[0].completion(.success(observed))
        wait(for: [read], timeout: 1)
        try manager.confirmOnboarding()

        let data = try JSONEncoder().encode(observed)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["fullBolusHistoryComplete", "alarms", "refills", "readRequestsCompleted"] {
            object.removeValue(forKey: key)
        }
        var legacy = manager.rawState
        legacy["schemaVersion"] = 1
        legacy["managerIdentifier"] = ["org", "d3xr", "apex.native.v1"].joined(separator: ".")
        legacy["observation"] = try JSONSerialization.data(withJSONObject: object)
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: legacy, transport: NativeReadSpy(),
                                                      credentials: credentials, storeURL: nil))
        let result = try XCTUnwrap(restored.snapshot)
        XCTAssertEqual(result.status, observed.status)
        XCTAssertEqual(result.version, observed.version)
        XCTAssertEqual(result.readAt, observed.readAt)
        XCTAssertEqual(result.profiles, observed.profiles)
        XCTAssertEqual(result.fullBoluses, observed.fullBoluses)
        XCTAssertFalse(result.fullBolusHistoryComplete)
        XCTAssertTrue(result.readRequestsCompleted.isEmpty)
        XCTAssertTrue(restored.pumpStore?.snapshot.pendingOperations.isEmpty == true)
    }

    func testForeignStateCannotRestoreTheNativeManager() {
        let offlineState: [String: Any] = [
            "schemaVersion": 1, "managerIdentifier": ["org", "d3xr", "apex.lab.offline.v1"].joined(separator: "."), "mode": "offline",
            "instanceID": "00000000-0000-0000-0000-000000000001", "displayAlias": "Стенд Walnut"
        ]
        XCTAssertNil(WalnutPumpManager(rawState: offlineState))
        XCTAssertNil(WalnutPumpManager(rawState: ["serialNumber": "12345678", "password": "000000"]))
    }

    func testCancellationWhileLoadingPasswordCannotStartAnAbandonedBLERead() throws {
        let transport = NativeReadSpy()
        let credentials = BlockingCredentials()
        let manager = WalnutPumpManager(transport: transport, credentials: credentials)
        try manager.configure(serialNumber: "12345678")
        let cancelled = expectation(description: "Abandoned refresh completes")
        let workerReturned = expectation(description: "Credential lookup returned")
        DispatchQueue.global().async {
            manager.refresh { result in
                if case .success = result { XCTFail("Cancelled refresh cannot become successful") }
                cancelled.fulfill()
            }
            workerReturned.fulfill()
        }
        XCTAssertEqual(credentials.entered.wait(timeout: .now() + 2), .success)
        manager.disconnect()
        credentials.release.signal()
        wait(for: [cancelled, workerReturned], timeout: 2)
        XCTAssertTrue(transport.reads.isEmpty, "Cancellation must invalidate the start, not only ignore its result")
        XCTAssertFalse(manager.isReading)
    }

    func testStaleOrFutureObservationCannotCompleteOnboarding() throws {
        for date in [Date().addingTimeInterval(-3600), Date().addingTimeInterval(3600)] {
            let transport = NativeReadSpy()
            let manager = WalnutPumpManager(transport: transport, credentials: NativeCredentialSpy())
            try manager.configure(serialNumber: "12345678")
            let done = expectation(description: "Observation timestamp")
            manager.refresh { _ in done.fulfill() }
            transport.reads[0].completion(.success(try snapshot(at: date)))
            wait(for: [done], timeout: 1)
            XCTAssertThrowsError(try manager.confirmOnboarding())
            XCTAssertFalse(manager.isOnboarded)
        }
    }

    func testTrioAttachesDelegateBeforeProcessQueueWithoutMainQueueCallbacks() throws {
        // Trio's BaseDeviceDataManager performs these assignments in this exact
        // order. A premature .main callback crashes dispatchPrecondition.
        let manager = WalnutPumpManager(transport: NativeReadSpy(), credentials: NativeCredentialSpy())
        let delegate = NativePumpDelegateSpy()
        let queue = DispatchQueue(label: "WalnutPumpManagerTests.hostProcessQueue")
        let queueKey = DispatchSpecificKey<Bool>()
        queue.setSpecific(key: queueKey, value: true)
        let publication = expectation(description: "History callback on host process queue")
        delegate.onEvents = {
            XCTAssertEqual(DispatchQueue.getSpecific(key: queueKey), true,
                           "Pump events must never be published on the default main queue")
            publication.fulfill()
        }

        manager.pumpManagerDelegate = delegate
        XCTAssertEqual(delegate.eventCalls, 0, "No event callbacks before the host sets delegateQueue")
        manager.delegateQueue = queue
        wait(for: [publication], timeout: 3)
        XCTAssertEqual(delegate.eventCalls, 1, "Attaching the queue must flush only one event batch")
    }

    func testSignalLossAllowsNormalHeartbeatButNotTwoMissedCycles() throws {
        let manager = WalnutPumpManager(transport: NativeReadSpy(), credentials: NativeCredentialSpy())
        manager.onboarded = true
        manager.heartbeatMinutes = 5
        manager.storedSnapshot = try snapshot(at: Date().addingTimeInterval(-299))
        XCTAssertFalse(manager.inSignalLoss)
        manager.storedSnapshot = try snapshot(at: Date().addingTimeInterval(-721))
        XCTAssertTrue(manager.inSignalLoss)
        manager.heartbeatMinutes = 10
        XCTAssertFalse(manager.inSignalLoss)
    }

    func testAsyncDeleteWaitsForOutstandingHostRemoval() throws {
        let manager = WalnutPumpManager(transport: NativeReadSpy(), credentials: NativeCredentialSpy())
        let delegate = NativePumpDelegateSpy()
        let queue = DispatchQueue(label: "Walnut.tests.removal")
        queue.suspend()
        manager.delegateQueue = queue
        manager.pumpManagerDelegate = delegate
        let first = expectation(description: "UI removal completed")
        let second = expectation(description: "Async removal completed")
        manager.deactivate { error in
            XCTAssertNil(error)
            first.fulfill()
        }
        Task {
            await manager.delete()
            XCTAssertEqual(delegate.deactivations, 1)
            second.fulfill()
        }
        queue.resume()
        wait(for: [first, second], timeout: 3)
        XCTAssertEqual(delegate.deactivations, 1)
    }

    func testHostDeactivationCancelsReadAndRemovesOnlyThisPumpsPassword() throws {
        let transport = NativeReadSpy()
        let credentials = NativeCredentialSpy()
        credentials.values["87654321"] = "123456"
        let manager = WalnutPumpManager(transport: transport, credentials: credentials)
        let delegate = NativePumpDelegateSpy()
        manager.pumpManagerDelegate = delegate
        manager.delegateQueue = .main
        try manager.configure(serialNumber: "12345678", password: "001234")
        let cancelled = expectation(description: "Pending read cancelled on removal")
        manager.refresh { result in
            if case .success = result { XCTFail("Removed manager cannot finish reading") }
            cancelled.fulfill()
        }
        let removed = expectation(description: "LoopKit deactivation completion")
        let hostPump: PumpManager = manager
        Task {
            await hostPump.delete()
            removed.fulfill()
        }
        wait(for: [cancelled, removed], timeout: 1)
        XCTAssertEqual(transport.cancellations, 1)
        XCTAssertNil(credentials.values["12345678"])
        XCTAssertEqual(credentials.values["87654321"], "123456")
        XCTAssertEqual(delegate.deactivations, 1)
    }

    func testOnboardingReadinessUsesTheVisibleIdentityAndPassword() throws {
        let transport = NativeReadSpy()
        let manager = WalnutPumpManager(transport: transport, credentials: NativeCredentialSpy())
        try manager.configure(serialNumber: "12345678")
        let read = expectation(description: "Connection verified")
        manager.refresh { _ in read.fulfill() }
        transport.reads[0].completion(.success(try snapshot()))
        wait(for: [read], timeout: 1)
        XCTAssertTrue(manager.canCompleteOnboarding(serialNumber: "12345678", pendingPassword: nil))
        XCTAssertTrue(manager.canCompleteOnboarding(serialNumber: "12345678", pendingPassword: ""))
        XCTAssertFalse(manager.canCompleteOnboarding(serialNumber: "87654321", pendingPassword: nil))
        XCTAssertFalse(manager.canCompleteOnboarding(serialNumber: "12345678", pendingPassword: "001234"))
        try manager.configure(serialNumber: "12345678", password: "001234")
        XCTAssertFalse(manager.canCompleteOnboarding(serialNumber: "12345678", pendingPassword: nil))
        XCTAssertThrowsError(try manager.confirmOnboarding(), "Saving a new password is not successful authentication")
    }

    func testRestoredUnfinishedSetupAndCancellationRequireAnotherReadBeforeOnboarding() throws {
        let transport = NativeReadSpy()
        let manager = WalnutPumpManager(transport: transport, credentials: NativeCredentialSpy())
        try manager.configure(serialNumber: "12345678")
        let read = expectation(description: "Read before restart")
        manager.refresh { _ in read.fulfill() }
        transport.reads[0].completion(.success(try snapshot()))
        wait(for: [read], timeout: 1)
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: manager.rawState))
        XCTAssertNotNil(restored.snapshot)
        XCTAssertFalse(restored.canCompleteOnboarding(serialNumber: "12345678", pendingPassword: nil))
        XCTAssertThrowsError(try restored.confirmOnboarding())
        manager.disconnect()
        XCTAssertFalse(manager.canCompleteOnboarding(serialNumber: "12345678", pendingPassword: nil))
        XCTAssertThrowsError(try manager.confirmOnboarding())
    }

    func testRawStateCachesObservationEncodingAndEmpty0x0BRequiresEmpty0x27ForUnacknowledgedCancel() throws {
        let transport = NativeReadSpy()
        let manager = WalnutPumpManager(transport: transport, credentials: NativeCredentialSpy())
        try manager.configure(serialNumber: "12345678")
        let read = expectation(description: "Read populates observation")
        manager.refresh { _ in read.fulfill() }
        let snap = try snapshot(at: Date())
        transport.reads[0].completion(.success(snap))
        wait(for: [read], timeout: 1)

        // Repeated rawState reads reuse the cached encoded observation payload.
        let firstData = try XCTUnwrap(manager.rawState["observation"] as? Data)
        let secondData = try XCTUnwrap(manager.rawState["observation"] as? Data)
        XCTAssertEqual(firstData, secondData)

        // Unacknowledged cancel (requireTerminalEvidenceForHistory: true): empty 0x0B requires empty 0x27.
        let sentAt = Date().addingTimeInterval(-30)
        let emptyTBRRead = try snapshot(at: Date())
        let storeSnapshot = try XCTUnwrap(manager.pumpStore?.snapshot)
        XCTAssertTrue(manager.readConfirmsTempBasalCancellation(
            emptyTBRRead, journal: storeSnapshot, sentAt: sentAt, requireTerminalEvidenceForHistory: true
        ))

        let nonEmptyArchiveMissing0x0B = WalnutReadResult(
            version: emptyTBRRead.version,
            status: emptyTBRRead.status,
            issues: [],
            readAt: emptyTBRRead.readAt,
            bolusRecordCount: 0,
            tempBasalRecordCount: 2,
            fullBoluses: [],
            fullBolusRecordCount: 0,
            fullBolusHistoryComplete: true,
            finishedTempBasal: nil,
            readRequestsCompleted: emptyTBRRead.readRequestsCompleted,
            readRequestsPlanned: emptyTBRRead.readRequestsPlanned,
            dailyCounterAnchor: emptyTBRRead.dailyCounterAnchor
        )
        XCTAssertFalse(manager.readConfirmsTempBasalCancellation(
            nonEmptyArchiveMissing0x0B, journal: storeSnapshot, sentAt: sentAt, requireTerminalEvidenceForHistory: true
        ))
        // Accepted cancel post-write verification allows empty 0x0B when activeTempBasal is nil.
        XCTAssertTrue(manager.readConfirmsTempBasalCancellation(
            nonEmptyArchiveMissing0x0B, journal: storeSnapshot, sentAt: sentAt, requireTerminalEvidenceForHistory: false
        ))
    }

}

private final class NativeReadSpy: WalnutReadTransport {
    struct Read {
        let serial: String
        let password: String?
        let progress: (WalnutConnectionState) -> Void
        let completion: (Result<WalnutReadResult, Error>) -> Void
    }
    var reads: [Read] = []
    var cancellations = 0
    func read(serialNumber: String, password: String?, progress: @escaping (WalnutConnectionState) -> Void,
              completion: @escaping (Result<WalnutReadResult, Error>) -> Void) {
        reads.append(Read(serial: serialNumber, password: password, progress: progress, completion: completion))
    }
    func cancel() { cancellations += 1 }
}

private final class NativeCredentialSpy: WalnutCredentialStore {
    var values: [String: String] = [:]
    var saves: [(String, String)] = []
    func password(for serialNumber: String) throws -> String? { values[serialNumber] }
    func save(password: String, for serialNumber: String) throws {
        saves.append((serialNumber, password)); values[serialNumber] = password
    }
    func deletePassword(for serialNumber: String) throws { values.removeValue(forKey: serialNumber) }
}

private final class BlockingCredentials: WalnutCredentialStore {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    func password(for serialNumber: String) throws -> String? {
        entered.signal()
        _ = release.wait(timeout: .now() + 3)
        return nil
    }
    func save(password: String, for serialNumber: String) throws {}
    func deletePassword(for serialNumber: String) throws {}
}

private nonisolated final class NativePumpDelegateSpy: PumpManagerDelegate {
    var eventCalls = 0
    var reservoirCalls = 0
    var stateCalls = 0
    var deactivations = 0
    var onEvents: (() -> Void)?
    var detectedSystemTimeOffset: TimeInterval { 0 }
    var automaticDosingEnabled: Bool { false }
    func pumpManagerBLEHeartbeatDidFire(_ pumpManager: PumpManager) {}
    func pumpManagerMustProvideBLEHeartbeat(_ pumpManager: PumpManager) -> Bool { false }
    var automatedTreatmentState: AutomatedTreatmentState? { nil }
    func pumpManagerWantsDeletion(_ pumpManager: PumpManager) async { deactivations += 1 }
    func pumpManagerPumpWasReplaced(_ pumpManager: PumpManager) {}
    func pumpManager(_ pumpManager: PumpManager, didUpdatePumpRecordsBasalProfileStartEvents value: Bool) {}
    func pumpManager(_ pumpManager: PumpManager, didError error: PumpManagerError) {}
    func pumpManager(_ pumpManager: PumpManager, hasNewPumpEvents newEvents: [NewPumpEvent], lastReconciliation: Date?,
                     replacePendingEvents: Bool, completion: @escaping (Error?) -> Void) {
        eventCalls += 1; onEvents?(); completion(nil)
    }
    func pumpManager(_ pumpManager: PumpManager, didReadReservoirValue units: Double, at date: Date,
                     completion: @escaping (Result<(newValue: ReservoirValue, lastValue: ReservoirValue?, areStoredValuesContinuous: Bool), Error>) -> Void) {
        reservoirCalls += 1
        completion(.failure(WalnutConnectionError.notRead))
    }
    func pumpManager(_ pumpManager: PumpManager, didAdjustPumpClockBy adjustment: TimeInterval) {}
    func pumpManagerDidUpdateState(_ pumpManager: PumpManager) { stateCalls += 1 }
    func pumpManager(_ pumpManager: PumpManager, didRequestBasalRateScheduleChange basalRateSchedule: BasalRateSchedule,
                     completion: @escaping (Error?) -> Void) { completion(WalnutConnectionError.readFailed("Тестовый делегат не записывает профиль")) }
    func startDateToFilterNewPumpEvents(for manager: PumpManager) -> Date { .distantPast }
    func pumpManager(_ pumpManager: PumpManager, didUpdate status: PumpManagerStatus, oldStatus: PumpManagerStatus) {}
    func deviceManager(_ manager: DeviceManager, logEventForDeviceIdentifier deviceIdentifier: String?, type: DeviceLogEntryType,
                       message: String, completion: ((Error?) -> Void)?) { completion?(nil) }
    func issueAlert(_ alert: Alert) {}
    func retractAlert(identifier: Alert.Identifier) {}
    func doesIssuedAlertExist(identifier: Alert.Identifier) async throws -> Bool { false }
    func lookupAllUnretracted(managerIdentifier: String) async throws -> [PersistedAlert] { [] }
    func lookupAllUnacknowledgedUnretracted(managerIdentifier: String) async throws -> [PersistedAlert] { [] }
    func recordRetractedAlert(_ alert: Alert, at date: Date) {}
}
