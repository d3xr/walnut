// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import WalnutProtocol
import WalnutState
import Foundation
import HealthKit
import LoopKit
import XCTest
@testable import WalnutLoopKitAdapter

final class WalnutControlManagerTests: XCTestCase {
    func testReviewReplacedTempBasalCannotBeCancelledAsTheOldOne() throws {
        // Part A: preflight sees replacement program B instead of A and rejects cancellation.
        let old = try observation(tbrRate: 1.5, duration: 30, tempBasalElapsedMinutes: 5)
        let rig = try makeRig(initialObservation: old)
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let a = try XCTUnwrap(store.snapshot.tempBasals.first { $0.active })
        let execution = try begin(rig, expected: .cancelTempBasal) {
            rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 0, for: 0) { _ in }
        }
        let op = try XCTUnwrap(store.snapshot.operations.last { $0.kind == .cancelTempBasal })
        XCTAssertEqual(op.parameters.targetTempBasalKey, a.key)
        let fresh = try observation(tbrRate: 0.5, duration: 60, fullHistory: false,
                                    completed: [.version, .status], includeProfile: false,
                                    includeActiveRegister: false, tempBasalElapsedMinutes: 0)
        let check = try XCTUnwrap(execution.validatePreflight)
        XCTAssertThrowsError(try check(fresh))

        // Part A2: when tempBasalActive is true and 0x0A was NOT read, preflight throws notRead (not staleDecision).
        let baseStart = try XCTUnwrap(old.activeTempBasal?.actualStartClock ?? old.activeTempBasal?.pumpClock)
            .date(in: .current) ?? Date()
        let sameParamsOneMinuteLaterNo0A = try observation(
            tbrRate: 1.5, duration: 30, fullHistory: false,
            completed: [.version, .status], includeProfile: false,
            includeActiveRegister: false, tempBasalElapsedMinutes: 4
        )
        XCTAssertThrowsError(try check(sameParamsOneMinuteLaterNo0A)) { error in
            if case WalnutConnectionError.notRead = error {} else {
                XCTFail("Expected WalnutConnectionError.notRead when 0x0A is missing, got \(error)")
            }
        }

        // Part A3: replacement B with IDENTICAL rate & duration started just 1 minute later than A (within old <=90s window)
        // is rejected via 0x0A, ingests B into store, bumps decisionRevision, and finish triggers refresh().
        let sameParamsOneMinuteLaterWith0A = try observation(
            tbrRate: 1.5, duration: 30, fullHistory: false,
            completed: [.version, .status, .activeTempBasal], includeProfile: false,
            includeActiveRegister: true, tempBasalElapsedMinutes: 4,
            activeStart: baseStart.addingTimeInterval(60)
        )
        let revBeforeMismatch = store.snapshot.decisionRevision
        let readsBeforeMismatch = rig.transport.reads.count
        var capturedCancelError: Error?
        XCTAssertThrowsError(try check(sameParamsOneMinuteLaterWith0A)) { error in
            capturedCancelError = error
            if case WalnutConnectionError.notRead = error {
                XCTFail("Expected staleDecision when 0x0A proves a different active program, got notRead")
            }
        }
        XCTAssertGreaterThan(store.snapshot.decisionRevision, revBeforeMismatch)
        XCTAssertTrue(store.snapshot.tempBasals.contains { $0.active && $0.key != a.key },
                      "Replacement program B from 0x0A must be ingested into store before throwing staleDecision")
        execution.completion(.failure(WalnutCommandFailure(kind: .notSent,
                                                           underlyingError: try XCTUnwrap(capturedCancelError),
                                                           wasSent: false)))
        drain()
        XCTAssertEqual(rig.transport.reads.count, readsBeforeMismatch + 1,
                       "staleCancelPreflight must trigger refresh() on command finish")

        // Part A4: when tempBasalActive is already false in cancel preflight, decisionRevision still bumps and refresh() runs.
        let rigInactive = try makeRig(initialObservation: old)
        let storeInactive = try XCTUnwrap(rigInactive.manager.pumpStore)
        let cancelDone = expectation(description: "stale cancel against inactive pump finishes")
        let execInactive = try begin(rigInactive, expected: .cancelTempBasal) {
            rigInactive.manager.enactTempBasal(decisionId: nil, unitsPerHour: 0, for: 0) { error in
                XCTAssertNotNil(error)
                cancelDone.fulfill()
            }
        }
        let revBeforeInactive = storeInactive.snapshot.decisionRevision
        let readsBeforeInactive = rigInactive.transport.reads.count
        let alreadyOffPreflight = try observation(fullHistory: false, completed: [.version, .status], includeProfile: false)
        var inactivePreflightError: Error?
        XCTAssertThrowsError(try XCTUnwrap(execInactive.validatePreflight)(alreadyOffPreflight)) {
            inactivePreflightError = $0
        }
        XCTAssertGreaterThan(storeInactive.snapshot.decisionRevision, revBeforeInactive)
        execInactive.completion(.failure(WalnutCommandFailure(kind: .notSent,
                                                              underlyingError: try XCTUnwrap(inactivePreflightError),
                                                              wasSent: false)))
        wait(for: [cancelDone], timeout: 2)
        drain()
        XCTAssertEqual(rigInactive.transport.reads.count, readsBeforeInactive + 1)

        // Part B: even if preflight matched A and the cancel write went out, empty 0x0B postflight
        // cannot confirm A as cancelled without terminal evidence for A.
        let failed = expectation(description: "Cancel without 0x0B terminal evidence stays uncertain")
        let rigB = try makeRig(initialObservation: old)
        let storeB = try XCTUnwrap(rigB.manager.pumpStore)
        let executionB = try begin(rigB, expected: .cancelTempBasal) {
            rigB.manager.enactTempBasal(decisionId: nil, unitsPerHour: 0, for: 0) { error in
                XCTAssertNotNil(error)
                failed.fulfill()
            }
        }
        let opB = try XCTUnwrap(storeB.snapshot.operations.last { $0.kind == .cancelTempBasal })
        try XCTUnwrap(executionB.validatePreflight)(old)
        try executionB.beforeWrite()
        executionB.event(.accepted)
        let post = try observation(fullHistory: false, completed: [.status, .finishedTempBasal, .tempBasals], includeProfile: false)
        finish(executionB, snapshot: post)
        wait(for: [failed], timeout: 2)
        XCTAssertEqual(storeB.operation(opB.id)?.phase, .uncertain, "no terminal record for A")
    }

    func testManagerCapturesPreflightActiveKeyAndUnlocksNightIncidentOnlineAndPostExpiry() throws {
        // 1) Verify preflightActiveTempBasalKey is recorded on new TBR starts when an existing TBR is active,
        // and online refresh settles an unacknowledged replacement to .notExecuted.
        let now = Date()
        let baseOnline = now.addingTimeInterval(-900)
        var initialOnline = try observation(at: now.addingTimeInterval(-30), tbrRate: 0, duration: 120,
                                            pumpDate: baseOnline.addingTimeInterval(300),
                                            tempBasalElapsedMinutes: 5, activeStart: baseOnline)
        initialOnline.quietBolusStatus = true
        let rigOnline = try makeRig(initialObservation: initialOnline)
        let storeOnline = try XCTUnwrap(rigOnline.manager.pumpStore)
        let baselineKey = try XCTUnwrap(storeOnline.snapshot.tempBasals.first(where: \.active)?.key)

        let failedStart = expectation(description: "lost TBR reply marks uncertain")
        let exec = try begin(rigOnline, expected: .tempBasal(unitsPerHour: 0.3, duration: 1800)) {
            rigOnline.manager.enactTempBasal(decisionId: nil, unitsPerHour: 0.3, for: 1800) { error in
                XCTAssertNotNil(error)
                failedStart.fulfill()
            }
        }
        var preflightRead = try observation(at: now.addingTimeInterval(-10), tbrRate: 0, duration: 120,
                                            pumpDate: baseOnline.addingTimeInterval(320),
                                            tempBasalElapsedMinutes: 5, activeStart: baseOnline)
        preflightRead.quietBolusStatus = true
        try XCTUnwrap(exec.validatePreflight)(preflightRead)
        try exec.beforeWrite()
        try exec.writeCompleted()
        let startOp = try XCTUnwrap(storeOnline.snapshot.operations.last { $0.kind == .tempBasal })
        XCTAssertEqual(startOp.preflightActiveTempBasalKey, baselineKey)
        exec.completion(.failure(WalnutCommandFailure(kind: .unknown,
                                                      underlyingError: WalnutConnectionError.disconnected,
                                                      wasSent: true)))
        wait(for: [failedStart], timeout: 2)
        drain()
        XCTAssertEqual(storeOnline.operation(startOp.id)?.phase, .uncertain)

        Thread.sleep(forTimeInterval: 0.02)
        var onlineRead = try observation(at: Date(), tbrRate: 0, duration: 120,
                                         pumpDate: baseOnline.addingTimeInterval(335),
                                         tempBasalElapsedMinutes: 5, activeStart: baseOnline)
        onlineRead.quietBolusStatus = true
        try XCTUnwrap(rigOnline.transport.reads.last).completion(.success(onlineRead))
        drain(); drain()
        XCTAssertEqual(storeOnline.operation(startOp.id)?.phase, .notExecuted)
        XCTAssertNotNil(storeOnline.operation(startOp.id)?.unconfirmedStartBefore)
        XCTAssertFalse(rigOnline.manager.status.deliveryIsUncertain)
        XCTAssertNotNil(rigOnline.manager.lastSync)

        // Immediate same-minute retry (+25s after startOp) of the exact same 0.3 U/h 30m TBR confirms cleanly without ambiguity.
        let retrySucceeded = expectation(description: "immediate same-minute TBR retry confirms cleanly")
        let retryExec = try begin(rigOnline, expected: .tempBasal(unitsPerHour: 0.3, duration: 1800)) {
            rigOnline.manager.enactTempBasal(decisionId: nil, unitsPerHour: 0.3, for: 1800) { error in
                XCTAssertNil(error)
                retrySucceeded.fulfill()
            }
        }
        Thread.sleep(forTimeInterval: 0.02)
        var retryPreflight = try observation(at: Date(), tbrRate: 0, duration: 120,
                                             pumpDate: baseOnline.addingTimeInterval(340),
                                             tempBasalElapsedMinutes: 5, activeStart: baseOnline)
        retryPreflight.quietBolusStatus = true
        try XCTUnwrap(retryExec.validatePreflight)(retryPreflight)
        try retryExec.beforeWrite()
        try retryExec.writeCompleted()
        let retryOp = try XCTUnwrap(storeOnline.snapshot.operations.last { $0.kind == .tempBasal && $0.id != startOp.id })
        retryExec.event(.accepted)
        let newActiveStart = baseOnline.addingTimeInterval(300) // same 5-minute mark as startOp!
        Thread.sleep(forTimeInterval: 0.02)
        var retryPostflight = try observation(at: Date(), tbrRate: 0.3, duration: 30,
                                              pumpDate: baseOnline.addingTimeInterval(345),
                                              tempBasalElapsedMinutes: 0, activeStart: newActiveStart)
        retryPostflight.quietBolusStatus = true
        finish(retryExec, snapshot: retryPostflight)
        wait(for: [retrySucceeded], timeout: 2)
        drain()
        XCTAssertEqual(storeOnline.operation(retryOp.id)?.phase, .confirmed)
        XCTAssertEqual(storeOnline.operation(startOp.id)?.phase, .notExecuted)
        XCTAssertNil(storeOnline.operation(startOp.id)?.historyKey)
        XCTAssertFalse(storeOnline.snapshot.historyIssues.contains { $0.kind == .ambiguousOperation })
        XCTAssertFalse(rigOnline.manager.status.deliveryIsUncertain)

        // 2) Legacy XR journal compatibility (preflightActiveTempBasalKey == nil) after 2h TBR expires with retained == false (activeTempBasal == nil).
        let basePost = now.addingTimeInterval(-7600)
        var initialPost = try observation(at: now.addingTimeInterval(-30), tbrRate: 0, duration: 120,
                                          pumpDate: basePost.addingTimeInterval(300),
                                          tempBasalElapsedMinutes: 5, activeStart: basePost)
        initialPost.quietBolusStatus = true
        let rigPost = try makeRig(initialObservation: initialPost)
        let storePost = try XCTUnwrap(rigPost.manager.pumpStore)
        let legacyID = "0A5BD329-843D-4856-8B77-835FA913607F"
        _ = try storePost.prepare(kind: .tempBasal, parameters: .init(rateSteps: 12, durationSeconds: 1800),
                                  at: now.addingTimeInterval(-26), pumpTime: basePost.addingTimeInterval(304),
                                  automatic: true, id: legacyID)
        try storePost.markTransmissionStarted(legacyID, freshPumpTime: basePost.addingTimeInterval(304),
                                              at: now.addingTimeInterval(-25))
        try storePost.recordLatestPossibleStart(legacyID, at: now.addingTimeInterval(-24))
        try storePost.markUncertain(legacyID, reason: "BLE drop")
        XCTAssertNil(storePost.operation(legacyID)?.preflightActiveTempBasalKey)

        var finishedPayload = [UInt8](repeating: 0, count: 28)
        finishedPayload[0] = 0x0B; finishedPayload[1] = 0xAA; finishedPayload[2] = 1
        finishedPayload.replaceSubrange(3..<9, with: clock(basePost))
        finishedPayload[15] = 1; finishedPayload[16] = 8; finishedPayload[18] = 0
        finishedPayload.replaceSubrange(20..<26, with: clock(basePost.addingTimeInterval(7200)))
        finishedPayload[26] = 1
        let finishedReg = try XCTUnwrap(WalnutFinishedTempBasal.decode(
            ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: finishedPayload)
        ))
        var postExpiryRead = try observation(
            at: Date().addingTimeInterval(2),
            pumpDate: basePost.addingTimeInterval(7380),
            completed: [.version, .status, .dailyStatistics, .statusV2, .finishedTempBasal, .boluses, .fullBoluses, .profiles, .activeTempBasal, .tempBasals],
            finishedTempBasal: finishedReg,
            includeActiveRegister: false,
            planned: [.version, .status, .dailyStatistics, .statusV2, .finishedTempBasal, .boluses, .fullBoluses, .profiles, .activeTempBasal, .tempBasals]
        )
        postExpiryRead.quietBolusStatus = true
        try refresh(rigPost, postExpiryRead)
        XCTAssertEqual(storePost.operation(legacyID)?.phase, .unconfirmed)
        XCTAssertFalse(rigPost.manager.status.deliveryIsUncertain)
        XCTAssertNotNil(rigPost.manager.lastSync)
    }

    func testLegacyStateRoundTripPreservesUncertainDoseAndReceipt() throws {
        let rig = try makeRig(), store = try XCTUnwrap(rig.manager.pumpStore), start = Date()
        let operation = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 40), at: start,
                                          automatic: true, id: "legacy-dose")
        try store.markTransmissionStarted(operation.id, at: start)
        try store.markAccepted(operation.id, at: start)
        try store.observeProgress(operation.id, deliveredSteps: 12, at: start.addingTimeInterval(10))
        let oldID = "apex:\(rig.manager.instanceID.uuidString):op:legacy-dose"
        try store.publish(.init(id: oldID, kind: .bolus, startDate: start, endDate: start.addingTimeInterval(10),
                                valueSteps: 40, deliveredSteps: 12, isMutable: true, automatic: true))
        let pending = try XCTUnwrap(store.pendingEvents().first { $0.event.id == oldID })
        let savedEvents = store.snapshot.events
        var legacy = rig.manager.rawState
        legacy["managerIdentifier"] = ["org", "d3xr", "apex.native.v1"].joined(separator: ".")
        let bytes = try PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0)
        let state = try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, options: [], format: nil) as? [String: Any])
        let firstTransport = ControlTransportSpy()
        let first = try XCTUnwrap(WalnutPumpManager(rawState: state, transport: firstTransport,
                                                   credentials: rig.credentials, storeURL: rig.file))
        XCTAssertEqual(first.rawState["managerIdentifier"] as? String, ["org", "d3xr", "walnut.native.v1"].joined(separator: "."))
        let secondTransport = ControlTransportSpy()
        let second = try XCTUnwrap(WalnutPumpManager(rawState: first.rawState, transport: secondTransport,
                                                    credentials: rig.credentials, storeURL: rig.file))
        for restored in [first, second] {
            let reopened = try XCTUnwrap(restored.pumpStore)
            XCTAssertEqual(restored.instanceID, rig.manager.instanceID)
            XCTAssertEqual(restored.serialNumber, rig.manager.serialNumber)
            XCTAssertTrue(restored.isOnboarded)
            XCTAssertTrue(restored.hasSavedPassword)
            let persistedObservation = try JSONDecoder().decode(WalnutReadResult.self,
                from: JSONEncoder().encode(XCTUnwrap(rig.manager.snapshot)))
            XCTAssertEqual(restored.snapshot, persistedObservation)
            XCTAssertEqual(reopened.snapshot.dailyCounterAnchor, store.snapshot.dailyCounterAnchor)
            XCTAssertNil(restored.lastSync)
            XCTAssertTrue(restored.status.deliveryIsUncertain)
            XCTAssertEqual(reopened.operation(operation.id)?.phase, .uncertain)
            XCTAssertEqual(reopened.operation(operation.id)?.observedSteps, 12)
            XCTAssertNil(reopened.operation(operation.id)?.confirmedSteps)
            XCTAssertEqual(reopened.snapshot.events, savedEvents)
            XCTAssertEqual(reopened.pendingEvents().map(\.receipt), [pending.receipt])
            XCTAssertEqual(restored.eventID(operation.id), oldID)
            XCTAssertEqual(restored.newPumpEvent(pending.event).raw, Data(oldID.utf8))
        }
        XCTAssertTrue(firstTransport.reads.isEmpty && firstTransport.executions.isEmpty)
        XCTAssertTrue(secondTransport.reads.isEmpty && secondTransport.executions.isEmpty)
        try XCTUnwrap(second.pumpStore).acknowledgeEvents([pending.receipt])
        let thirdTransport = ControlTransportSpy()
        let third = try XCTUnwrap(WalnutPumpManager(rawState: second.rawState, transport: thirdTransport,
                                                   credentials: rig.credentials, storeURL: rig.file))
        XCTAssertTrue(third.pumpStore?.pendingEvents().isEmpty == true)
        XCTAssertEqual(third.pumpStore?.snapshot.events, savedEvents)
        XCTAssertEqual(third.pumpStore?.operation(operation.id)?.phase, .uncertain)
        XCTAssertTrue(thirdTransport.executions.isEmpty)
    }

    func testLegacyRegisteredStateDoesNotCreateAReplacementJournal() throws {
        let rig = try makeRig()
        var state = rig.manager.rawState
        state["managerIdentifier"] = ["org", "d3xr", "apex.native.v1"].joined(separator: ".")
        let missing = rig.file.deletingLastPathComponent().appendingPathComponent("missing.json")
        let transport = ControlTransportSpy()
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: state, transport: transport,
                                                      credentials: rig.credentials, storeURL: missing))
        XCTAssertNil(restored.pumpStore)
        XCTAssertEqual(restored.storageError as? PumpStoreError, .missingStore)
        XCTAssertTrue(restored.status.deliveryIsUncertain)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        XCTAssertTrue(transport.executions.isEmpty)
        state["managerIdentifier"] = ["org", "d3xr", "apex.native.v2"].joined(separator: ".")
        XCTAssertNil(WalnutPumpManager(rawState: state, transport: transport, credentials: rig.credentials, storeURL: missing))
    }

    func testLegacySchemaOneWithMissingJournalFailsClosed() throws {
        let rig = try makeRig()
        var state = rig.manager.rawState
        state["schemaVersion"] = 1
        state["managerIdentifier"] = ["org", "d3xr", "apex.native.v1"].joined(separator: ".")
        state.removeValue(forKey: "storeRegistered")
        let missing = rig.file.deletingLastPathComponent().appendingPathComponent("schema-one-missing.json")
        let transport = ControlTransportSpy()
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: state, transport: transport,
                                                      credentials: rig.credentials, storeURL: missing))
        XCTAssertNil(restored.pumpStore)
        XCTAssertEqual(restored.storageError as? PumpStoreError, .missingStore)
        XCTAssertTrue(restored.status.deliveryIsUncertain)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        XCTAssertTrue(transport.reads.isEmpty)
        XCTAssertTrue(transport.executions.isEmpty)
    }

    func testRestoredProfileIsReadyBeforeTheFirstHostHistoryPublication() throws {
        let rig = try makeRig()
        rig.delegate.failure = TestControlError.host
        let readAt = Date()
        try refresh(rig, observation(at: readAt, boluses: [bolus(at: readAt, requested: 40, delivered: 40)]))
        XCTAssertFalse(try XCTUnwrap(rig.manager.pumpStore).pendingEvents().isEmpty)

        let transport = ControlTransportSpy(), delegate = ControlDelegateSpy()
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState, transport: transport,
                                                      credentials: rig.credentials, storeURL: rig.file))
        restored.trioBasalScheduleProvider = {
            BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 0, value: 1.0)])
        }
        restored.pumpManagerDelegate = delegate
        restored.delegateQueue = .main
        drain()
        XCTAssertEqual(delegate.reconciliations.count, 1)
        XCTAssertNil(delegate.reconciliations.first ?? nil, "The restored event is published before a fresh pump comparison")
        XCTAssertTrue(restored.pumpStore?.pendingEvents().isEmpty == true)
        XCTAssertFalse(restored.status.deliveryIsUncertain)
        XCTAssertTrue(transport.executions.isEmpty)
    }

    func testSchemaTwoOnboardedStateCannotCreateReplacementJournalWhenRegistrationIsInvalid() throws {
        let rig = try makeRig()
        let invalidValues: [Any?] = [nil, false, "false"]
        for (index, invalid) in invalidValues.enumerated() {
            var state = rig.manager.rawState
            if let invalid { state["storeRegistered"] = invalid } else { state.removeValue(forKey: "storeRegistered") }
            let missing = rig.file.deletingLastPathComponent().appendingPathComponent("schema-two-missing-\(index).json")
            let transport = ControlTransportSpy()
            let restored = try XCTUnwrap(WalnutPumpManager(rawState: state, transport: transport,
                                                          credentials: rig.credentials, storeURL: missing))
            XCTAssertNil(restored.pumpStore)
            XCTAssertEqual(restored.storageError as? PumpStoreError, .missingStore)
            XCTAssertTrue(restored.status.deliveryIsUncertain)
            XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
            XCTAssertTrue(transport.reads.isEmpty)
            XCTAssertTrue(transport.executions.isEmpty)
        }
    }

    func testTrioBasalComparisonDoesNotClampRoundOrRetainMalformedMatch() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("WalnutBasalValidation-" + UUID().uuidString)
        folders.append(folder)
        let transport = ControlTransportSpy()
        let manager = WalnutPumpManager(transport: transport, credentials: ControlCredentials(),
                                        storeURL: folder.appendingPathComponent("pump.json"))
        let store = try XCTUnwrap(manager.pumpStore)
        try store.setLocalLimits(maximumBolusSteps: 400, maximumBasalSteps: 200)
        try store.recordProfileReadback(steps: Array(repeating: 40, count: 48), at: Date())

        manager.trioBasalScheduleProvider = {
            BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 0, value: 10.0)])
        }
        XCTAssertTrue(store.snapshot.historyIssues.contains { $0.kind == .profileMismatch })
        XCTAssertNotEqual(store.snapshot.expectedProfileSteps, Array(repeating: 200, count: 48))

        manager.trioBasalScheduleProvider = {
            BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 0, value: 1.01)])
        }
        XCTAssertTrue(store.snapshot.historyIssues.contains { $0.kind == .profileMismatch })
        XCTAssertNotEqual(store.snapshot.expectedProfileSteps, Array(repeating: 40, count: 48))

        manager.trioBasalScheduleProvider = {
            BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 0, value: 1.0)])
        }
        XCTAssertFalse(store.snapshot.historyIssues.contains { [.profileUnknown, .profileMismatch].contains($0.kind) })

        manager.trioBasalScheduleProvider = {
            BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 1800, value: 1.0)])
        }
        XCTAssertNil(store.snapshot.expectedProfileSteps)
        XCTAssertTrue(store.snapshot.historyIssues.contains { $0.kind == .profileUnknown })
        XCTAssertTrue(transport.executions.isEmpty)
    }

    func testRestoredManagerMatchesTrioBasalScheduleWithoutWritingToPump() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("WalnutBasalMatch-" + UUID().uuidString)
        folders.append(folder)
        let transport = ControlTransportSpy()
        let manager = WalnutPumpManager(transport: transport, credentials: ControlCredentials(),
                                        storeURL: folder.appendingPathComponent("pump.json"))
        let store = try XCTUnwrap(manager.pumpStore)
        let rates = Array(repeating: 40, count: 48) // 1.000 U/h, half-hour slots.
        try store.recordProfileReadback(steps: rates, at: Date())
        XCTAssertNil(store.snapshot.expectedProfileSteps)
        XCTAssertTrue(store.snapshot.historyIssues.contains { $0.kind == .profileUnknown })

        let matchingSchedule = try XCTUnwrap(BasalRateSchedule(dailyItems: [
            RepeatingScheduleValue(startTime: 0, value: 1.0)
        ]))
        manager.trioBasalScheduleProvider = { matchingSchedule }
        XCTAssertEqual(store.snapshot.expectedProfileSteps, rates)
        XCTAssertFalse(store.snapshot.historyIssues.contains { $0.kind == .profileUnknown })
        XCTAssertFalse(store.snapshot.historyIssues.contains { $0.kind == .profileMismatch })
        XCTAssertTrue(transport.executions.isEmpty,
                      "Comparing a schedule must never send a command to the pump")

        let differentSchedule = try XCTUnwrap(BasalRateSchedule(dailyItems: [
            RepeatingScheduleValue(startTime: 0, value: 1.025)
        ]))
        manager.trioBasalScheduleProvider = { differentSchedule }
        XCTAssertTrue(store.snapshot.historyIssues.contains { $0.kind == .profileMismatch })
        XCTAssertTrue(transport.executions.isEmpty,
                      "Mismatched schedules must remain blocked; never auto-write")

        manager.trioBasalScheduleProvider = { nil }
        XCTAssertNil(store.snapshot.expectedProfileSteps)
        XCTAssertTrue(store.snapshot.historyIssues.contains { $0.kind == .profileUnknown })
        XCTAssertNil(store.snapshot.lastReconciledAt)
        XCTAssertTrue(manager.status.deliveryIsUncertain)
        XCTAssertTrue(transport.executions.isEmpty)
    }

    private var folders: [URL] = []
    override func tearDownWithError() throws {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders.removeAll()
    }
    private struct Rig {
        let manager: WalnutPumpManager
        let transport: ControlTransportSpy
        let delegate: ControlDelegateSpy
        let credentials: ControlCredentials
        let file: URL
    }
    private func makeRig(onboard: Bool = true, initialObservation: WalnutReadResult? = nil) throws -> Rig {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WalnutControlTests-" + UUID().uuidString)
        folders.append(directory)
        let file = directory.appendingPathComponent("pump.json")
        let transport = ControlTransportSpy(), delegate = ControlDelegateSpy(), credentials = ControlCredentials()
        let manager = WalnutPumpManager(transport: transport, credentials: credentials, storeURL: file)
        manager.delegateQueue = .main; manager.pumpManagerDelegate = delegate
        try manager.configure(serialNumber: "12345678", password: "001234")
        manager.setInsulinType(.novolog)
        let rig = Rig(manager: manager, transport: transport, delegate: delegate, credentials: credentials, file: file)
        if let initialObservation { try refresh(rig, initialObservation) }
        else { try refresh(rig, observation()) }
        try XCTUnwrap(manager.pumpStore).setLocalLimits(maximumBolusSteps: 400, maximumBasalSteps: 200)
        try XCTUnwrap(manager.pumpStore).setExpectedProfile(Array(repeating: 40, count: 48))
        try refresh(rig, initialObservation ?? observation())
        if onboard { try manager.confirmOnboarding() }
        return rig
    }
    private func refresh(_ rig: Rig, _ snapshot: WalnutReadResult, expectingFailure: Bool = false,
                         file: StaticString = #filePath, line: UInt = #line) throws {
        let completed = expectation(description: "Pump data returned")
        let before = rig.transport.reads.count
        rig.manager.refresh { result in
            switch result {
            case .success: XCTAssertFalse(expectingFailure, "Incomplete refresh unexpectedly succeeded", file: file, line: line)
            case .failure(let error): XCTAssertTrue(expectingFailure, "Read failed: \(error)", file: file, line: line)
            }
            completed.fulfill()
        }
        XCTAssertEqual(rig.transport.reads.count, before + 1)
        try XCTUnwrap(rig.transport.reads.last).completion(.success(snapshot))
        wait(for: [completed], timeout: 2)
        drain()
    }
    private func drain() {
        let done = expectation(description: "Queued callbacks completed")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
    }
    private func begin(_ rig: Rig, expected: WalnutCommand, action: () -> Void) throws -> ControlTransportSpy.Execution {
        let sent = expectation(description: "Transport receives \(expected.title)")
        rig.transport.onExecute = { sent.fulfill() }
        action()
        wait(for: [sent], timeout: 2)
        rig.transport.onExecute = nil
        let execution = try XCTUnwrap(rig.transport.executions.last)
        XCTAssertEqual(execution.command, expected)
        XCTAssertEqual(execution.serial, "12345678")
        XCTAssertEqual(execution.password, "001234")
        return execution
    }
    private func finish(_ execution: ControlTransportSpy.Execution, snapshot: WalnutReadResult, amount: Double? = nil) {
        execution.completion(.success(WalnutCommandResult(command: execution.command, snapshot: snapshot,
                                                        wasSent: true, accepted: true, deliveredUnits: amount)))
    }
    private func clock(_ date: Date) -> [UInt8] {
        let c = Calendar(identifier: .gregorian).dateComponents(in: .current, from: date)
        return [UInt8(c.year! - 2000), UInt8(c.month!), UInt8(c.day!), UInt8(c.hour!), UInt8(c.minute!), UInt8(c.second!)]
    }
    private func bolus(at date: Date = Date(), position: UInt8 = 59,
                       requested: UInt16, delivered: UInt16) throws -> WalnutBolusRecord {
        var stamp = clock(date); stamp[5] = position
        let p: [UInt8] = [1,0] + stamp + [UInt8(requested & 255),UInt8(requested >> 8),UInt8(delivered & 255),UInt8(delivered >> 8),0,0,0,0]
        return try WalnutBolusRecord.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: p))
    }
    private func observation(at date: Date = Date(), boluses: [WalnutBolusRecord] = [],
                             suspended: Bool = false, tbrRate: Double? = nil, duration: Int = 30,
                             profileRate: Double = 1, pumpDate: Date? = nil,
                             fullHistory: Bool = true, completed: [WalnutReadRequest] = WalnutReadRequest.allCases,
                             declaredBolusCount: Int? = nil, includeProfile: Bool = true,
                             activeProfileIndex: Int = 0, profileIndices: [Int] = [0],
                             inactiveStatusConfirmedAt: Date? = nil,
                             finishedTempBasal: WalnutFinishedTempBasal? = nil,
                             includeActiveRegister: Bool = true,
                             tempBasalElapsedMinutes: UInt8 = 0, statusPercent: Int? = nil, activeStart: Date? = nil, actualActiveStart: Date? = nil,
                             planned: [WalnutReadRequest]? = nil, basalCounter: UInt16 = 4, alarm: UInt8 = 0,
                             extendedBolusAllowed: Bool = false) throws -> WalnutReadResult {
        let version = try WalnutVersion.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: [0x31,0,0,0,0,1,1,1,4,12]))
        var p = [UInt8](repeating: 0, count: 90)
        p[1] = 0xAA; p[6] = extendedBolusAllowed ? 0x02 : 0x00; p[14] = UInt8(activeProfileIndex); p[58] = alarm
        p.replaceSubrange(46..<52, with: clock(pumpDate ?? date))
        p.replaceSubrange(54..<57, with: [0xA0,0x86,1])
        p[26] = 0x90; p[27] = 1; p[28] = 0x20; p[29] = 3 // Hardware limits 10 U/h, 20 U.
        let basal: UInt16 = suspended ? 0xFFFF : UInt16(try WalnutCommand.rawAmount(profileRate))
        p[78] = UInt8(basal & 255); p[79] = UInt8(basal >> 8)
        var active: WalnutActiveTempBasal?
        if let tbrRate = statusPercent.map(Double.init) ?? tbrRate {
            let raw = try WalnutCommand.rawAmount(tbrRate)
            p[53] = 1; p[82] = UInt8(raw & 255); p[83] = UInt8(raw >> 8); p[84] = statusPercent == nil ? 1 : 0
            p[86] = UInt8(duration & 255); p[87] = UInt8(duration >> 8)
            p[88] = tempBasalElapsedMinutes
            if includeActiveRegister {
                var a = [UInt8](repeating: 0, count: 22); a[0] = 0x0A; a[1] = 0xAA
                a.replaceSubrange(2..<8, with: clock(activeStart ?? pumpDate ?? date)); a[15] = statusPercent == nil ? 1 : 0; a[16] = UInt8(duration / 15)
                if let actualActiveStart { a.replaceSubrange(9..<15, with: clock(actualActiveStart)) }
                let registerValue = statusPercent.map(UInt16.init) ?? raw
                a[18] = UInt8(registerValue & 255); a[19] = UInt8(registerValue >> 8)
                active = try WalnutActiveTempBasal.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: a))
            }
        }
        let rawProfile = try WalnutCommand.rawAmount(profileRate)
        let profiles = try profileIndices.map { index in
            try WalnutBasalProfile.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3,
                payload: [8,UInt8(index)] + Array(repeating: [UInt8(rawProfile & 255),UInt8(rawProfile >> 8)], count: 48).flatMap { $0 }))
        }
        let counter = completed.contains(.dailyStatistics) ? try makeTestDailyCounter(
            version: version, statusPayload: &p, archive: boluses, capturedAt: date, basalSteps: basalCounter) : nil
        var result = WalnutReadResult(version: version, status: try WalnutStatus.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: p)),
            profiles: includeProfile ? profiles : [], boluses: boluses, readAt: date, bolusRecordCount: declaredBolusCount ?? boluses.count,
            fullBoluses: fullHistory ? boluses : nil, fullBolusRecordCount: fullHistory ? boluses.count : nil,
            fullBolusHistoryComplete: fullHistory, activeTempBasal: active, finishedTempBasal: finishedTempBasal,
            readRequestsCompleted: completed.map(\.rawValue), readRequestsPlanned: planned?.map(\.rawValue),
            inactiveTempBasalStatusConfirmedAt: inactiveStatusConfirmedAt)
        result.dailyCounterAnchor = counter
        return result
    }

    @MainActor
    func testBuild32OverviewLabelsTheProfileRateDuringAZeroTempBasal() throws {
        struct Capture: Decodable {
            struct Status: Decodable { let scheduledBasalRate, tempBasalRate: Double; let tempBasalActive: Bool; let tempBasalDurationMinutes: Int }
            struct Active: Decodable { let rate: Double; let durationMinutes: Int }
            let status: Status
            let activeTempBasal: Active
            let readRequestsCompleted: [UInt8]
        }
        // Projected from the decoded 0x00 and 0x0A in build 32's 2573 hardware snapshot.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let capture = try JSONDecoder().decode(Capture.self, from: Data(contentsOf:
            root.appendingPathComponent("Tests/Fixtures/Apex412/trio-32-2573-basal.json")))
        XCTAssertTrue(capture.readRequestsCompleted.contains(WalnutReadRequest.activeTempBasal.rawValue))
        XCTAssertTrue(capture.status.tempBasalActive)
        XCTAssertEqual(capture.activeTempBasal.rate, 0)
        XCTAssertEqual(capture.activeTempBasal.durationMinutes, 30)
        XCTAssertEqual(capture.status.tempBasalRate, capture.activeTempBasal.rate)
        XCTAssertEqual(capture.status.tempBasalDurationMinutes, capture.activeTempBasal.durationMinutes)
        XCTAssertEqual(capture.status.scheduledBasalRate, 1)
        let read = try observation(tbrRate: capture.activeTempBasal.rate, duration: capture.activeTempBasal.durationMinutes,
                                   profileRate: capture.status.scheduledBasalRate)
        let rig = try makeRig(initialObservation: read)
        let controller = WalnutPumpViewController(manager: rig.manager, onboarding: false)
        let overview = try XCTUnwrap(controller.topViewController as? WalnutOverviewViewController)
        overview.render()
        XCTAssertNotNil(overview.row(withID: "walnut.overview.cancel-tbr"))
        let status = try XCTUnwrap(overview.sections.first { $0.title == WalnutLocalized("Состояние помпы") })
        let rate = WalnutFormat.units(capture.status.scheduledBasalRate, WalnutLocalized("ЕД/ч"))
        XCTAssertEqual(status.rows.filter { $0.detail == rate }.map(\.title), [WalnutLocalized("Базал по профилю")])
    }

    func testApex412ReplayIncompleteReadAndEmptyFinishedRegister() throws {
        struct Row: Decodable {
            struct Readback: Decodable {
                struct Interrupted: Decodable {
                    let request: UInt8
                    let reason, stage: String
                    let frames, declared: Int
                }
                let statusClock, actualStart, outcome, stage: String?
                let statusActive, finishedRead: Bool?
                let inactiveStatusConfirmedAt: Double?
                let completed: [UInt8]?
                let interrupted: Interrupted?
            }
            let sourceLine: Int
            let at: String
            let readback: Readback?
        }
        struct Fixture: Decodable { let readbacks: [Row] }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let rows = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf:
            root.appendingPathComponent("Tests/Fixtures/Apex412/trio-28.json"))).readbacks
        let dateFormat = DateFormatter()
        dateFormat.locale = Locale(identifier: "en_US_POSIX")
        dateFormat.timeZone = TimeZone(identifier: "Europe/Moscow")
        dateFormat.dateFormat = "dd.MM.yyyy HH:mm:ss"
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let before = store.snapshot.operations

        for line in [1529, 1806, 1808] {
            let row = try XCTUnwrap(rows.first { $0.sourceLine == line })
            let read = try XCTUnwrap(row.readback)
            let pumpDate = try XCTUnwrap(dateFormat.date(from: XCTUnwrap(read.statusClock)))
            let hostDate = try XCTUnwrap(ISO8601DateFormatter().date(from: row.at))
            let requests = try XCTUnwrap(read.completed).map { try XCTUnwrap(WalnutReadRequest(rawValue: $0)) }
            let confirmedAt = read.inactiveStatusConfirmedAt.map(Date.init(timeIntervalSince1970:))
            // The JSONL records register presence, pump clock and the completed request list.
            // observation supplies unrelated profile/status fields for this manager fixture.
            var result = try observation(at: confirmedAt ?? hostDate, tbrRate: read.statusActive == true ? 0 : nil,
                duration: 120, pumpDate: pumpDate, fullHistory: requests.contains(.fullBoluses), completed: requests,
                inactiveStatusConfirmedAt: confirmedAt, includeActiveRegister: false)
            if let stop = read.interrupted {
                XCTAssertEqual(stop.frames, 0)
                XCTAssertEqual(stop.reason, "timeout")
                result.interruptedRead = .init(request: stop.request, stage: stop.stage, reason: stop.reason,
                    frames: stop.frames, declared: stop.declared, hasIncompleteFrame: false)
                XCTAssertFalse(result.confirmsInactiveTempBasal)
                XCTAssertFalse(rig.manager.readContainsControlState(result))
                if line == 1529 {
                    XCTAssertEqual(stop.request, WalnutReadRequest.activeTempBasal.rawValue)
                    XCTAssertFalse(WalnutBLEConnection.mayContinueOrdinaryRead(afterTimeoutOf: .activeTempBasal,
                                                                              status: result.status))
                } else {
                    XCTAssertEqual(stop.request, WalnutReadRequest.status.rawValue)
                    XCTAssertTrue(try XCTUnwrap(read.finishedRead))
                }
            } else {
                XCTAssertEqual(line, 1808)
                XCTAssertTrue(try XCTUnwrap(read.finishedRead))
                XCTAssertNil(read.actualStart)
                XCTAssertNil(result.finishedTempBasal)
                XCTAssertTrue(result.confirmsInactiveTempBasal)
                XCTAssertTrue(rig.manager.readContainsControlState(result))
                let elapsed = hostDate.timeIntervalSince(try XCTUnwrap(result.status.pumpClock.date(in: .current)))
                XCTAssertEqual(Int(elapsed / 60), 7 * 60 + 18)
            }
        }

        // JSONL 169 records a connection timeout. Inject that recorded outcome at the
        // transport callback, since the capture does not contain a CoreBluetooth packet.
        let stop = try XCTUnwrap(rows.first { $0.sourceLine == 169 }?.readback)
        XCTAssertEqual(stop.stage, "connection")
        XCTAssertEqual(stop.outcome, "stop-timeout")
        let done = expectation(description: "Timed-out read completes with an error")
        rig.manager.refresh { outcome in
            if case .success = outcome { XCTFail("Connection timeout reported as a successful read") }
            done.fulfill()
        }
        try XCTUnwrap(rig.transport.reads.last).completion(.failure(WalnutConnectionError.timeout("connection")))
        wait(for: [done], timeout: 2)
        drain()
        XCTAssertThrowsError(try rig.manager.validateDelivery())
        XCTAssertEqual(store.snapshot.operations, before)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    func testBolusPersistsBeforeWriteAndAcknowledgementDoesNotCreateFinalDelivery() throws {
        let rig = try makeRig()
        let complete = expectation(description: "LoopKit receives confirmed SMB once")
        var callbackCount = 0
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .automatic) { error in XCTAssertNil(error); callbackCount += 1; complete.fulfill() }
        }
        let op = try XCTUnwrap(rig.manager.pumpStore?.snapshot.pendingOperations.last)
        XCTAssertEqual(op.phase, .prepared)
        try execution.beforeWrite()
        XCTAssertEqual(rig.manager.pumpStore?.operation(op.id)?.phase, .transmissionStarted)
        execution.event(.accepted)
        drain()
        XCTAssertEqual(callbackCount, 0)
        XCTAssertFalse(rig.delegate.events.contains { $0.dose?.type == .bolus })
        XCTAssertNil(rig.manager.pumpStore?.operation(op.id)?.confirmedSteps)
        execution.event(.progress(deliveredUnits: 0.3, extended: false))
        drain(); drain()
        let pending = try XCTUnwrap(rig.delegate.events.first { $0.dose?.type == .bolus })
        XCTAssertEqual(try XCTUnwrap(pending.dose?.deliveredUnits), 0.3, accuracy: 1e-9)
        execution.event(.completed(deliveredUnits: 0.3))
        finish(execution, snapshot: try observation(boluses: [bolus(requested: 40, delivered: 12)]), amount: 0.3)
        drain(); drain()
        XCTAssertEqual(rig.manager.pumpStore?.operation(op.id)?.confirmedSteps, 12)
        let final = try XCTUnwrap(rig.delegate.events.last(where: { $0.dose?.type == .bolus && $0.dose?.isMutable == false }))
        XCTAssertEqual(try XCTUnwrap(final.dose?.deliveredUnits), 0.3, accuracy: 1e-9)
        XCTAssertEqual(final.raw, pending.raw, "Mutable and final versions must share identity")
        XCTAssertEqual(final.dose?.automatic, true)
        wait(for: [complete], timeout: 2)
        XCTAssertEqual(callbackCount, 1)
    }

    func testTempBasalRecordsDurableBoundaryAfterLastBluetoothWrite() throws {
        let rig = try makeRig()
        let execution = try begin(rig, expected: .tempBasal(unitsPerHour: 0.8, duration: 1800)) {
            rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 0.8, for: 1800) { _ in }
        }
        let operation = WalnutBLEOperation(command: execution.command, beforeWrite: execution.beforeWrite,
            writeCompleted: execution.writeCompleted, event: execution.event, completion: execution.completion)
        let connection = WalnutBLEConnection(queue: .main, serial: execution.serial, password: execution.password,
            progress: { _ in }, operation: operation) { result in
            operation.finish(snapshot: try? result.get(), error: result.failure)
        }
        let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil, capacity: { 20 },
            isReady: { true }, write: { _ in })
        let id = try XCTUnwrap(rig.manager.pumpStore?.snapshot.pendingOperations.last?.id)
        XCTAssertNil(rig.manager.pumpStore?.operation(id)?.latestPossibleStartAt)

        try connection.beginCommand(preflight: observation(), writingTo: endpoint)

        let recorded = try XCTUnwrap(rig.manager.pumpStore?.operation(id))
        XCTAssertEqual(recorded.phase, .transmissionStarted)
        XCTAssertNotNil(recorded.latestPossibleStartAt)
        XCTAssertEqual(recorded.latestPossibleEndAt, recorded.latestPossibleStartAt?.addingTimeInterval(1800))
    }

    func testCancellationRemovesUnwrittenBolusFromLiveGATTQueue() throws {
        let rig = try makeRig()
        let bolusDone = expectation(description: "Bolus fails as not sent")
        let cancelDone = expectation(description: "Cancellation succeeds locally")
        let command = WalnutCommand.bolus(units: 1)
        let bolus = try begin(rig, expected: command) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .automatic) { error in
                XCTAssertNotNil(error); bolusDone.fulfill()
            }
        }
        let operation = WalnutBLEOperation(command: command, beforeWrite: bolus.beforeWrite, event: bolus.event, completion: bolus.completion)
        let connection = WalnutBLEConnection(queue: .main, serial: bolus.serial, password: nil, progress: { _ in }, operation: operation) { result in
            operation.finish(snapshot: try? result.get(), error: result.failure)
        }
        var ready = false
        var writes: [Data] = []
        let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil, capacity: { 20 }, isReady: { ready }, write: { writes.append($0) })
        try connection.beginCommand(preflight: observation(), writingTo: endpoint)
        XCTAssertFalse(operation.boundary.wasSent)
        let cancellation = try begin(rig, expected: .cancelBolus) {
            rig.manager.cancelBolus { result in
                switch result {
                case .success(let dose): XCTAssertNil(dose)
                case .failure(let error): XCTFail("Local cancellation failed: \(error)")
                }
                cancelDone.fulfill()
            }
        }
        let cancel = WalnutBLEOperation(command: .cancelBolus, beforeWrite: cancellation.beforeWrite, event: cancellation.event,
                                     completion: cancellation.completion)
        XCTAssertTrue(connection.requestBolusCancellation(cancel, serial: bolus.serial))
        ready = true
        try connection.drainWriteJob()
        wait(for: [bolusDone, cancelDone], timeout: 2)
        XCTAssertTrue(writes.isEmpty)
        let operations = try XCTUnwrap(rig.manager.pumpStore?.snapshot.operations)
        XCTAssertEqual(operations.map(\.phase), [.notSent, .notSent])
        XCTAssertTrue(operations.allSatisfy { $0.sentAt == nil })
    }

    func testCancellationWithoutBolusAcknowledgementTimesOutAndCompletesBothOperations() throws {
        let rig = try makeRig()
        let bolusDone = expectation(description: "Sent bolus returns an uncertain result")
        let cancelDone = expectation(description: "Unsent cancellation returns an error")
        let command = WalnutCommand.bolus(units: 1)
        let bolus = try begin(rig, expected: command) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .automatic) { error in
                XCTAssertNotNil(error); bolusDone.fulfill()
            }
        }
        var bolusCallbacks = 0, cancelCallbacks = 0
        let operation = WalnutBLEOperation(command: command, beforeWrite: bolus.beforeWrite, event: bolus.event) { result in
            bolusCallbacks += 1
            XCTAssertEqual((result.failure as? WalnutCommandFailure)?.kind, .unknown)
            bolus.completion(result)
        }
        let connection = WalnutBLEConnection(queue: .main, serial: bolus.serial, password: nil, progress: { _ in }, operation: operation) { result in
            operation.finish(snapshot: try? result.get(), error: result.failure)
        }
        defer { connection.stop(with: WalnutConnectionError.cancelled) }
        var writes: [Data] = []
        let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil, capacity: { 64 }, isReady: { true }, write: { writes.append($0) })
        try connection.beginCommand(preflight: observation(), writingTo: endpoint)
        let cancellation = try begin(rig, expected: .cancelBolus) {
            rig.manager.cancelBolus { result in
                if case .success = result { XCTFail("Cancellation must fail when the bolus reply is missing") }
                cancelDone.fulfill()
            }
        }
        let cancel = WalnutBLEOperation(command: .cancelBolus, beforeWrite: cancellation.beforeWrite, event: cancellation.event) { result in
            cancelCallbacks += 1
            let failure = result.failure as? WalnutCommandFailure
            XCTAssertEqual(failure?.kind, .notSent)
            if let error = failure?.underlyingError, case WalnutConnectionError.cancellationAwaitingBolusReply = error {} else {
                XCTFail("Cancellation must report that the original bolus reply never arrived")
            }
            cancellation.completion(result)
        }
        XCTAssertTrue(connection.requestBolusCancellation(cancel, serial: bolus.serial))
        // Exercise the production 9-second DispatchWorkItem; no synthetic stop or shortened timer.
        wait(for: [bolusDone, cancelDone], timeout: 20)
        drain()
        XCTAssertEqual(bolusCallbacks, 1)
        XCTAssertEqual(cancelCallbacks, 1)
        XCTAssertEqual(writes, [try command.packet(serialNumber: bolus.serial)])
        XCTAssertFalse(cancel.boundary.wasSent)
        let saved = try XCTUnwrap(rig.manager.pumpStore).snapshot
        XCTAssertEqual(saved.operations.map(\.phase), [.uncertain, .notSent])
        XCTAssertNotNil(saved.operations.first?.sentAt)
        XCTAssertNil(saved.operations.last?.sentAt)
        XCTAssertFalse(saved.events.contains { $0.kind == .bolus })
        XCTAssertFalse(rig.manager.isExecuting)
        XCTAssertEqual(rig.transport.executions.filter { $0.command.isBolus }.count, 1)
    }

    func testProgressCannotConsumeOriginalBolusAcknowledgementOrHideCancelRejection() throws {
        let command = WalnutCommand.bolus(units: 1)
        let operation = WalnutBLEOperation(command: command, beforeWrite: {}, event: { _ in }, completion: { _ in })
        let connection = WalnutBLEConnection(queue: .main, serial: "12345678", password: nil, progress: { _ in }, operation: operation) { _ in }
        defer { connection.stop(with: WalnutConnectionError.cancelled) }
        var writes: [Data] = []
        let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil, capacity: { 64 }, isReady: { true }, write: { writes.append($0) })
        try connection.beginCommand(preflight: observation(), writingTo: endpoint)
        let rejected = expectation(description: "Cancel rejection reaches its callback")
        let cancel = WalnutBLEOperation(command: .cancelBolus, beforeWrite: {}, event: { _ in XCTFail("Unexpected cancel observation") }) { result in
            XCTAssertEqual((result.failure as? WalnutCommandFailure)?.kind, .rejected); rejected.fulfill()
        }
        connection.receivedControl(.progress(deliveredUnits: 0.3, extended: false))
        XCTAssertTrue(connection.requestBolusCancellation(cancel, serial: "12345678"))
        XCTAssertEqual(writes, [try command.packet(serialNumber: "12345678")])
        connection.receivedControl(.accepted)
        XCTAssertEqual(writes, [try command.packet(serialNumber: "12345678"), try WalnutCommand.cancelBolus.packet(serialNumber: "12345678")])
        XCTAssertFalse(cancel.accepted)
        connection.receivedControl(.rejected)
        wait(for: [rejected], timeout: 2)
        XCTAssertTrue(operation.accepted)
        XCTAssertEqual(operation.deliveredUnits, 0.3)
    }

    func testCompletedBolusRemovesCancelPacketWaitingForGATTReadiness() throws {
        let command = WalnutCommand.bolus(units: 1)
        let operation = WalnutBLEOperation(command: command, beforeWrite: {}, event: { _ in }, completion: { _ in })
        let connection = WalnutBLEConnection(queue: .main, serial: "12345678", password: nil, progress: { _ in }, operation: operation) { _ in }
        defer { connection.stop(with: WalnutConnectionError.cancelled) }
        var ready = true
        var writes: [Data] = []
        let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil, capacity: { 64 }, isReady: { ready }, write: { writes.append($0) })
        try connection.beginCommand(preflight: observation(), writingTo: endpoint)
        connection.receivedControl(.accepted)
        ready = false
        let cancel = WalnutBLEOperation(command: .cancelBolus, beforeWrite: { XCTFail("Cancellation crossed write boundary") }, event: { _ in }, completion: { _ in })
        XCTAssertTrue(connection.requestBolusCancellation(cancel, serial: "12345678"))
        connection.receivedControl(.completed(deliveredUnits: 1))
        ready = true
        try connection.drainWriteJob()
        XCTAssertFalse(cancel.boundary.wasSent)
        XCTAssertEqual(writes, [try command.packet(serialNumber: "12345678")])
    }

    func testNaturalCompletionDoesNotHideRejectionOfCancellationAlreadyWritten() throws {
        let command = WalnutCommand.bolus(units: 1)
        let operation = WalnutBLEOperation(command: command, beforeWrite: {}, event: { _ in }, completion: { _ in })
        let connection = WalnutBLEConnection(queue: .main, serial: "12345678", password: nil, progress: { _ in }, operation: operation) { _ in }
        defer { connection.stop(with: WalnutConnectionError.cancelled) }
        let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil, capacity: { 64 }, isReady: { true }, write: { _ in })
        try connection.beginCommand(preflight: observation(), writingTo: endpoint)
        connection.receivedControl(.accepted)
        let rejected = expectation(description: "Cancellation remains subject to its own response")
        let cancel = WalnutBLEOperation(command: .cancelBolus, beforeWrite: {}, event: { _ in XCTFail("Unexpected cancel observation") }) { result in
            XCTAssertEqual((result.failure as? WalnutCommandFailure)?.kind, .rejected); rejected.fulfill()
        }
        XCTAssertTrue(connection.requestBolusCancellation(cancel, serial: "12345678"))
        XCTAssertTrue(cancel.boundary.wasSent)
        connection.receivedControl(.completed(deliveredUnits: 1))
        XCTAssertTrue(operation.terminalObserved)
        XCTAssertFalse(cancel.terminalObserved)
        connection.receivedControl(.rejected)
        wait(for: [rejected], timeout: 2)
    }

    func testCancelCanInterruptBolusAndReturnsTheObservedPartialAmount() throws {
        let rig = try makeRig()
        let accepted = expectation(description: "Bolus accepted")
        let bolusExecution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { error in XCTAssertNil(error); accepted.fulfill() }
        }
        try bolusExecution.beforeWrite(); bolusExecution.event(.accepted)
        wait(for: [accepted], timeout: 2)
        let stopped = expectation(description: "Cancellation readback completes")
        let cancel = try begin(rig, expected: .cancelBolus) {
            rig.manager.cancelBolus { result in
                switch result {
                case .failure(let error): XCTFail("Cancel failed: \(error)")
                case .success(let dose): XCTAssertEqual(dose?.deliveredUnits ?? -1, 0.3, accuracy: 1e-9)
                }
                stopped.fulfill()
            }
        }
        try cancel.beforeWrite(); cancel.event(.accepted)
        cancel.event(.completed(deliveredUnits: 0.3))
        finish(cancel, snapshot: try observation(boluses: [bolus(requested: 40, delivered: 12)]), amount: 0.3)
        wait(for: [stopped], timeout: 2)
        XCTAssertEqual(rig.transport.executions.count, 2)
        XCTAssertEqual(rig.transport.executions.filter { $0.command.isBolus }.count, 1)
        let saved = try XCTUnwrap(rig.manager.pumpStore).snapshot
        let target = try XCTUnwrap(saved.operations.first { $0.kind == .bolus })
        let cancellation = try XCTUnwrap(saved.operations.first { $0.kind == .cancelBolus })
        XCTAssertEqual(target.confirmedSteps, 12)
        XCTAssertEqual(cancellation.phase, .confirmed)
        XCTAssertFalse(saved.events.contains { $0.kind == .bolus && $0.id.hasSuffix(":" + cancellation.id) },
                       "A cancel completion belongs to the original bolus, not to another dose")
    }

    func testCancelAcknowledgementWithoutMatchingHistoryKeepsTheBolusUnresolved() throws {
        let rig = try makeRig()
        let accepted = expectation(description: "Bolus accepted")
        let bolusExecution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { error in XCTAssertNil(error); accepted.fulfill() }
        }
        try bolusExecution.beforeWrite(); bolusExecution.event(.accepted)
        wait(for: [accepted], timeout: 2)
        let target = try XCTUnwrap(rig.manager.pumpStore?.snapshot.pendingOperations.first { $0.kind == .bolus })
        let uncertain = expectation(description: "Cancel cannot invent a delivered quantity")
        let cancel = try begin(rig, expected: .cancelBolus) {
            rig.manager.cancelBolus { result in
                if case .success = result { XCTFail("Cancel ACK without matching history cannot finalize the bolus") }
                uncertain.fulfill()
            }
        }
        try cancel.beforeWrite(); cancel.event(.accepted)
        finish(cancel, snapshot: try observation())
        wait(for: [uncertain], timeout: 2); drain()
        let saved = try XCTUnwrap(rig.manager.pumpStore?.operation(target.id))
        XCTAssertFalse(saved.phase.isTerminal)
        XCTAssertNil(saved.confirmedSteps)
        XCTAssertFalse(rig.delegate.events.contains { $0.dose?.type == .bolus && $0.dose?.isMutable == false })
        XCTAssertEqual(rig.transport.executions.filter { $0.command.isBolus }.count, 1)
    }

    func testSuspendAfterCancellationDoesNotWaitForTheOriginalBolusCallbackOrAcceptItsStaleSnapshot() throws {
        let rig = try makeRig()
        let accepted = expectation(description: "Bolus accepted")
        let original = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { error in XCTAssertNil(error); accepted.fulfill() }
        }
        try original.beforeWrite(); original.event(.accepted)
        wait(for: [accepted], timeout: 2)
        let stopped = expectation(description: "Suspend completes after priority cancellation")
        let cancel = try begin(rig, expected: .cancelBolus) {
            rig.manager.suspendDelivery { error in XCTAssertNil(error); stopped.fulfill() }
        }
        let suspendSent = expectation(description: "Suspend reaches the transport while the original callback is still pending")
        rig.transport.onExecute = { suspendSent.fulfill() }
        let partial = try bolus(requested: 40, delivered: 12)
        let cancelReadback = try observation(boluses: [partial])
        try cancel.beforeWrite(); cancel.event(.accepted)
        finish(cancel, snapshot: cancelReadback, amount: 0.3)
        wait(for: [suspendSent], timeout: 2)
        rig.transport.onExecute = nil
        let suspend = try XCTUnwrap(rig.transport.executions.last)
        XCTAssertEqual(suspend.command, .suspend)
        try suspend.beforeWrite(); suspend.event(.accepted)
        finish(suspend, snapshot: try observation(boluses: [partial], suspended: true))
        wait(for: [stopped], timeout: 2); drain()
        let historyTime = rig.manager.pumpStore?.snapshot.lastHistoryReadAt
        XCTAssertTrue(rig.manager.snapshot?.status.suspended == true)
        original.event(.completed(deliveredUnits: 0.3))
        finish(original, snapshot: cancelReadback, amount: 0.3)
        drain(); drain()
        XCTAssertTrue(rig.manager.snapshot?.status.suspended == true)
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.lastHistoryReadAt, historyTime)
        XCTAssertNil(rig.manager.lastError)
        XCTAssertFalse(rig.manager.isExecuting)
        XCTAssertFalse(rig.manager.pumpStore?.snapshot.historyIssues.contains { $0.kind == .basalTransitionUnknown } ?? true)
    }

    func testUnknownTransmissionIsNotRetriedAndSuspendRecoveryRemainsAvailable() throws {
        let rig = try makeRig()
        let failed = expectation(description: "Lost bolus reply")
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .automatic) { error in XCTAssertNotNil(error); failed.fulfill() }
        }
        try execution.beforeWrite()
        execution.completion(.failure(WalnutCommandFailure(kind: .unknown, underlyingError: TestControlError.link, wasSent: true)))
        wait(for: [failed], timeout: 2); drain()
        XCTAssertEqual(rig.transport.executions.count, 1)
        XCTAssertTrue(rig.manager.pumpStore?.snapshot.hasUncertainDelivery == true)
        if case .noBolus = rig.manager.status.bolusState { } else {
            XCTFail("Disconnected uncertain bolus must not report active bolus state")
        }
        let cancelDenied = expectation(description: "Cannot send 0x55/0x02 to a dead uncertain bolus")
        rig.manager.cancelBolus { result in
            if case .success = result { XCTFail("Must not cancel a disconnected uncertain bolus") }
            cancelDenied.fulfill()
        }
        wait(for: [cancelDenied], timeout: 2)
        XCTAssertEqual(rig.transport.executions.count, 1)
        // Manual suspend remains available as recovery without retrying the bolus.
        let suspended = expectation(description: "Recovery suspend")
        let stop = try begin(rig, expected: .suspend) {
            rig.manager.suspendDelivery { error in XCTAssertNil(error); suspended.fulfill() }
        }
        try stop.beforeWrite(); stop.event(.accepted)
        finish(stop, snapshot: try observation(boluses: [bolus(requested: 40, delivered: 8)], suspended: true))
        wait(for: [suspended], timeout: 2)
        XCTAssertEqual(rig.transport.executions.filter { $0.command.isBolus }.count, 1)
    }

    private func startBuild33LostReply(bolus: Bool = false) throws -> (rig: Rig, original: PumpOperation, first: WalnutReadResult, second: WalnutReadResult) {
        struct Capture: Decodable {
            struct Read: Decodable {
                let sourceLine: Int
                let at: Date
                let pumpClock: WalnutPumpClock
                let active: Bool
                let completed: [UInt8]
                let quiet: Bool
                let inactiveStatusConfirmedAt: Date?
            }
            let rateSteps: Int
            let duration: TimeInterval
            let sentAt: Date
            let priorTerminal: WalnutFinishedTempBasal
            let reads: [Read]
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let capture = try JSONDecoder().decode(Capture.self, from: Data(contentsOf:
            root.appendingPathComponent("Tests/Fixtures/Apex412/trio-33-uncertain-tbr.json")))
        XCTAssertEqual(capture.reads.map(\.sourceLine), [2607, 2609, 2611])
        XCTAssertTrue(capture.reads.allSatisfy { !$0.active && $0.completed.contains(WalnutReadRequest.finishedTempBasal.rawValue) })
        XCTAssertTrue(capture.reads.dropFirst().allSatisfy { !$0.completed.contains(WalnutReadRequest.activeTempBasal.rawValue) })
        XCTAssertEqual(capture.priorTerminal.rate, 0)
        let host = Date()
        // Keep the captured pump minutes, elapsed host times, and the unchanged decoded 0x0B.
        // The successful profile/bolus/counter data unrelated to this failure use the standard test rig.
        func read(_ row: Capture.Read) throws -> WalnutReadResult {
            let completed = try row.completed.map { try XCTUnwrap(WalnutReadRequest(rawValue: $0)) }
            var result = try observation(at: host.addingTimeInterval(row.at.timeIntervalSince(capture.sentAt)),
                pumpDate: XCTUnwrap(row.pumpClock.date(in: .current)), fullHistory: false,
                completed: completed, inactiveStatusConfirmedAt: row.inactiveStatusConfirmedAt.map { host.addingTimeInterval($0.timeIntervalSince(capture.sentAt)) },
                finishedTempBasal: capture.priorTerminal, planned: completed)
            result.quietBolusStatus = row.quiet
            return result
        }
        let initial = try observation(at: host.addingTimeInterval(-2), pumpDate: XCTUnwrap(capture.reads[0].pumpClock.date(in: .current)),
                                      finishedTempBasal: capture.priorTerminal)
        let rig = try makeRig(initialObservation: initial)
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let rate = Double(capture.rateSteps) * 0.025
        let failed = expectation(description: "The original decision ends with a lost reply")
        let command = bolus ? WalnutCommand.bolus(units: 0.1) : .tempBasal(unitsPerHour: rate, duration: capture.duration)
        let start = try begin(rig, expected: command) {
            if bolus { // Injected counterexample. The physical build 33 attempt was a temporary basal.
                rig.manager.enactBolus(decisionId: nil, units: 0.1, activationType: .automatic) { error in
                    XCTAssertNotNil(error, "The injected bolus answer was lost")
                    failed.fulfill()
                }
            } else {
                rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: rate, for: capture.duration) { error in
                    XCTAssertNotNil(error)
                    failed.fulfill()
                }
            }
        }
        try XCTUnwrap(start.validatePreflight)(read(capture.reads[0]))
        try start.beforeWrite()
        try start.writeCompleted()
        start.completion(.failure(WalnutCommandFailure(kind: .unknown, underlyingError: WalnutConnectionError.timeout("control acknowledgement"), wasSent: true)))
        wait(for: [failed], timeout: 2)
        let original = try XCTUnwrap(store.snapshot.operations.last)
        XCTAssertEqual(original.phase, .uncertain)
        XCTAssertNotNil(original.sentAt)
        return (rig, original, try read(capture.reads[1]), try read(capture.reads[2]))
    }

    func testBuild33TwoFreshOffReadsAfterLostTempBasalReplyReleaseTheNextDecision() throws {
        let (rig, original, first, second) = try startBuild33LostReply()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        try XCTUnwrap(rig.transport.reads.last).completion(.success(first))
        drain(); drain()
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain, "The first OFF alone cannot settle the attempt")
        let ensured = expectation(description: "The next ordinary LoopKit determination receives its own current read")
        rig.manager.ensureCurrentPumpData { date in
            XCTAssertEqual(date, second.readAt)
            ensured.fulfill()
        }
        try XCTUnwrap(rig.transport.reads.last).completion(.success(second))
        wait(for: [ensured], timeout: 2)
        let final = try XCTUnwrap(store.operation(original.id))
        XCTAssertEqual(final.sentAt, original.sentAt)
        XCTAssertNil(final.confirmedSteps)
        XCTAssertNil(final.historyKey)
        XCTAssertFalse(store.snapshot.events.contains { $0.id.contains(original.id) })
        XCTAssertEqual(rig.transport.executions.count, 1)
        XCTAssertFalse(rig.manager.status.deliveryIsUncertain, "Two independent OFF statuses during the requested run keep no global hold")
        XCTAssertEqual(final.phase.rawValue, "unconfirmed")

        let link = ControlTransportSpy()
        let reopened = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState, transport: link,
                                                     credentials: rig.credentials, storeURL: rig.file))
        let recovered = try XCTUnwrap(reopened.pumpStore)
        XCTAssertEqual(recovered.operation(original.id)?.phase, final.phase)
        XCTAssertNil(recovered.operation(original.id)?.confirmedSteps)
        XCTAssertFalse(reopened.status.deliveryIsUncertain)
        XCTAssertTrue(link.executions.isEmpty)
    }

    func testBuild33SilenceOrRepeatedPumpMinuteDoesNotSettleAnUnknownStart() throws {
        for lostFirstRead in [true, false] {
            let (rig, op, first, second) = try startBuild33LostReply()
            let read = try XCTUnwrap(rig.transport.reads.last)
            if lostFirstRead { read.completion(.failure(WalnutConnectionError.disconnected)) }
            else { read.completion(.success(first)) }
            drain(); drain()
            // Inject an absent first V1 or a later callback still reporting the first pump minute.
            if lostFirstRead { try refresh(rig, second) }
            else {
                var repeated = try observation(at: second.readAt, pumpDate: XCTUnwrap(first.status.pumpClock.date(in: .current)),
                    finishedTempBasal: first.finishedTempBasal)
                repeated.quietBolusStatus = true
                try refresh(rig, repeated)
            }
            XCTAssertEqual(rig.manager.pumpStore?.operation(op.id)?.phase, .uncertain)
            XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
            XCTAssertEqual(rig.transport.executions.count, 1)
        }
    }

    func testBuild33MatchingAndForeignProgramsAfterLostReplyKeepSeparateIdentities() throws {
        for sameRate in [true, false] {
            let (rig, op, first, _) = try startBuild33LostReply()
            let store = try XCTUnwrap(rig.manager.pumpStore)
            let time = try XCTUnwrap(first.status.pumpClock.date(in: .current))
            let rate = sameRate ? 2.0 : 0.5
            // Neither running program was in the capture; this replaces the first OFF with a real-shaped V1 + 0x0A.
            var running = try observation(at: first.readAt, tbrRate: rate, duration: 30, pumpDate: time,
                finishedTempBasal: first.finishedTempBasal, activeStart: time, actualActiveStart: time)
            running.quietBolusStatus = true
            try XCTUnwrap(rig.transport.reads.last).completion(.success(running))
            drain(); drain()
            let active = try XCTUnwrap(store.snapshot.events.last { $0.kind == .tempBasal && $0.isMutable })
            XCTAssertEqual(active.valueSteps, Int(rate * 40))
            XCTAssertNil(active.deliveredSteps)
            XCTAssertEqual(active.id.contains(op.id), sameRate)
            XCTAssertEqual(store.operation(op.id)?.historyKey != nil, sameRate)
            XCTAssertEqual(rig.transport.executions.count, 1)
        }
    }

    func testBuild33OffEvidenceDoesNotReleaseAnUnknownBolus() throws {
        let (rig, op, first, second) = try startBuild33LostReply(bolus: true)
        try XCTUnwrap(rig.transport.reads.last).completion(.success(first))
        drain(); drain()
        // First OFF read (+17s, inside bolus settlement window) keeps the bolus uncertain.
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
        XCTAssertEqual(rig.manager.pumpStore?.operation(op.id)?.phase, .uncertain)

        // Second OFF read (+230s) carrying only TBR OFF + 0x0B + daily counters (without a fresh full bolus history read)
        // would settle an unknown TBR via settleInactiveTempBasal, but must never release an unknown bolus.
        let tbrOffOnlyCompleted = second.readRequestsCompleted.filter {
            $0 != WalnutReadRequest.boluses.rawValue && $0 != WalnutReadRequest.fullBoluses.rawValue
        }
        var tbrOffOnly = WalnutReadResult(
            version: second.version, status: second.status, statusV2: second.statusV2,
            profiles: second.profiles, boluses: [], tempBasals: second.tempBasals,
            issues: second.issues, readAt: second.readAt, bolusRecordCount: 0,
            tempBasalRecordCount: second.tempBasalRecordCount,
            activeTempBasal: second.activeTempBasal, finishedTempBasal: second.finishedTempBasal,
            alarms: second.alarms, refills: second.refills,
            readRequestsCompleted: tbrOffOnlyCompleted, readRequestsPlanned: tbrOffOnlyCompleted,
            inactiveTempBasalStatusConfirmedAt: second.inactiveTempBasalStatusConfirmedAt
        )
        tbrOffOnly.quietBolusStatus = true
        tbrOffOnly.dailyCounterAnchor = second.dailyCounterAnchor
        try refresh(rig, tbrOffOnly)
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
        XCTAssertEqual(rig.manager.pumpStore?.operation(op.id)?.phase, .uncertain)
        XCTAssertNil(rig.manager.pumpStore?.operation(op.id)?.confirmedSteps)
        XCTAssertNil(rig.manager.lastSync)
        XCTAssertEqual(rig.transport.executions.count, 1)

        // When a quiet full bolus history read ALSO confirms 0 archive rows and 0 daily counter delta past the window,
        // the preserved pre-send baseline cleanly settles the unacknowledged bolus as .notExecuted.
        let fullReadAt = second.readAt.addingTimeInterval(5)
        var fullQuiet = WalnutReadResult(
            version: second.version, status: second.status, statusV2: second.statusV2,
            profiles: second.profiles, boluses: second.boluses, tempBasals: second.tempBasals,
            issues: second.issues, readAt: fullReadAt, bolusRecordCount: second.bolusRecordCount,
            tempBasalRecordCount: second.tempBasalRecordCount,
            fullBoluses: second.fullBoluses, fullBolusRecordCount: second.fullBolusRecordCount,
            fullBolusHistoryComplete: second.fullBolusHistoryComplete,
            activeTempBasal: second.activeTempBasal, finishedTempBasal: second.finishedTempBasal,
            alarms: second.alarms, refills: second.refills,
            readRequestsCompleted: second.readRequestsCompleted, readRequestsPlanned: second.readRequestsPlanned,
            inactiveTempBasalStatusConfirmedAt: second.inactiveTempBasalStatusConfirmedAt
        )
        fullQuiet.quietBolusStatus = true
        if let priorAnchor = second.dailyCounterAnchor {
            fullQuiet.dailyCounterAnchor = PumpDailyCounterAnchor(
                days: priorAnchor.retainedDays, status: second.status, capturedAt: fullReadAt
            )
        }
        try refresh(rig, fullQuiet)
        XCTAssertEqual(rig.manager.pumpStore?.operation(op.id)?.phase, .notExecuted)
        XCTAssertNil(rig.manager.pumpStore?.operation(op.id)?.confirmedSteps)
        XCTAssertEqual(rig.manager.lastSync, fullReadAt)
    }

    func testBuild33LateHistoryOnlyMatchesAStartBeforeTheObservedOffBoundary() throws {
        for earlier in [true, false] {
            let (rig, op, first, second) = try startBuild33LostReply()
            let store = try XCTUnwrap(rig.manager.pumpStore)
            try XCTUnwrap(rig.transport.reads.last).completion(.success(first))
            drain(); drain()
            try refresh(rig, second)
            XCTAssertEqual(store.operation(op.id)?.phase, .unconfirmed)
            let pumpMinute = try XCTUnwrap(first.status.pumpClock.date(in: .current))
            // Both synthetic terminals fit the old ±2 minute rate/duration matching window.
            // A 22:27 start is after the first observed OFF and cannot belong to the 22:25 START.
            let start = pumpMinute.addingTimeInterval(earlier ? 0 : 120)
            let late = PumpTempBasalEvidence(rawClockKey: clock(start).map { String(format: "%02x", $0) }.joined(),
                startDate: start, plannedDuration: 1800, rateSteps: 80, deliveredSteps: earlier ? 0 : 1,
                actualEndDate: start.addingTimeInterval(earlier ? 0 : 60), finality: .cancelled)
            try store.ingestTempBasals([late], receivedAt: second.readAt.addingTimeInterval(60))
            let lateEvent = try XCTUnwrap(store.snapshot.events.last { $0.kind == .tempBasal && $0.startDate == start })
            XCTAssertEqual(lateEvent.id.contains(op.id), earlier)
            XCTAssertEqual(lateEvent.automatic, earlier)
            XCTAssertEqual(lateEvent.deliveredSteps, earlier ? 0 : 1)
            XCTAssertEqual(store.operation(op.id)?.phase, earlier ? .confirmed : .unconfirmed)
            XCTAssertEqual(store.operation(op.id)?.sentAt, op.sentAt)
            if !earlier { XCTAssertNil(store.operation(op.id)?.confirmedSteps) }
            try store.ingestTempBasals([late], receivedAt: second.readAt.addingTimeInterval(120))
            XCTAssertEqual(store.snapshot.events.filter { $0.startDate == start }, [lateEvent])
            XCTAssertEqual(rig.transport.executions.count, 1)
        }
    }

    func testBuild33LegacyJournalNeedsTheRetainedRegisterAfterTheRequestedRun() throws {
        let relative = "reviews/trio-plus-32-acceptance-2026-12-02/device-logs/33-accept-192537Z-2609-journal.json"
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while root.path != "/", !FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path) {
            root.deleteLastPathComponent()
        }
        let legacy: Data
        let state: [String: Any]
        let originalRead: Data
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Tests/Fixtures/Apex412/trio-33-uncertain-tbr.json")
        let projection = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: Any])
        let captureFolder = ProcessInfo.processInfo.environment["APEX412_33_READ_DIR"].map { URL(fileURLWithPath: $0) }
            ?? root.appendingPathComponent("build/trio-plus-33-bench-2026-12-02/private-state")
        if FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path),
           FileManager.default.fileExists(atPath: captureFolder.appendingPathComponent("33-accept-192908Z-2611.plist").path) {
            legacy = try Data(contentsOf: root.appendingPathComponent(relative))
            let raw = try PropertyListSerialization.propertyList(from: Data(contentsOf: captureFolder.appendingPathComponent(
                "33-accept-192908Z-2611.plist")), format: nil) as? [String: Any]
            var loaded = try XCTUnwrap(raw?["state"] as? [String: Any])
            originalRead = try XCTUnwrap(loaded["observation"] as? Data)
            loaded["serialNumber"] = "12345678"
            state = loaded
        } else {
            let stateFixture = fixture.deletingLastPathComponent().appendingPathComponent("trio-33-uncertain-state.json")
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: stateFixture)) as? [String: Any])
            legacy = try JSONSerialization.data(withJSONObject: XCTUnwrap(raw["journal"]))
            originalRead = try JSONSerialization.data(withJSONObject: XCTUnwrap(raw["observation"]))
            state = [
                "schemaVersion": 2,
                "managerIdentifier": WalnutPumpManager.pluginIdentifier,
                "instanceID": "00000000-0000-0000-0000-000000000033",
                "serialNumber": "12345678",
                "onboarded": true,
                "observation": originalRead,
            ]
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        folders.append(dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("pump.json")
        try legacy.write(to: file)
        let link = ControlTransportSpy(), delegate = ControlDelegateSpy(), credentials = ControlCredentials()
        credentials.password = "001234"
        let manager = try XCTUnwrap(WalnutPumpManager(rawState: state, transport: link, credentials: credentials, storeURL: file))
        manager.delegateQueue = .main
        manager.pumpManagerDelegate = delegate
        let rig = Rig(manager: manager, transport: link, delegate: delegate, credentials: credentials, file: file)
        let store = try XCTUnwrap(manager.pumpStore)
        let op = try XCTUnwrap(store.snapshot.operations.last)
        XCTAssertEqual(op.phase, .uncertain)
        XCTAssertNil(op.preflightInactiveTempBasalKey)
        let captured = try JSONDecoder().decode(WalnutReadResult.self, from: originalRead)
        try refresh(rig, captured)
        XCTAssertNil(manager.lastSync)
        XCTAssertEqual(store.operation(op.id)?.phase, .uncertain)
        for (minutes, hasSlot, retained) in [(30, false, false), (31, true, false), (60, true, true)] {
            // Advance beyond the requested duration. A cached 0x0A value does not mean this read fetched it.
            // Only the last synthetic reply reads 0x0A. Its contents come from physical snapshot 2573.
            let shift = Double(minutes * 60)
            var input = try XCTUnwrap(JSONSerialization.jsonObject(with: originalRead) as? [String: Any])
            input["readAt"] = captured.readAt.addingTimeInterval(shift).timeIntervalSinceReferenceDate
            var status = try XCTUnwrap(input["status"] as? [String: Any])
            var clock = try XCTUnwrap(status["pumpClock"] as? [String: Int])
            let wallDate = try XCTUnwrap(captured.status.pumpClock.date(in: .current)).addingTimeInterval(shift)
            let parts = Calendar.current.dateComponents([.hour, .minute], from: wallDate)
            clock["hour"] = parts.hour
            clock["minute"] = parts.minute
            status["pumpClock"] = clock
            input["status"] = status
            var daily = try XCTUnwrap(input["dailyCounterAnchor"] as? [String: Any])
            daily["capturedAt"] = input["readAt"]
            daily["pumpClock"] = try XCTUnwrap(daily["pumpClock"] as? Double) + shift
            if hasSlot { input["activeTempBasal"] = try XCTUnwrap(projection["priorActive"]) }
            if retained {
                try store.setExactBasal(true)
                daily["repeatedBroken"] = true
                let completed = captured.readRequestsCompleted + [WalnutReadRequest.activeTempBasal.rawValue]
                input["readRequestsCompleted"] = completed
                input["readRequestsPlanned"] = completed
            }
            input["dailyCounterAnchor"] = daily
            let before = store.snapshot.lastMeasuredDeliveryInterval
            let projected = try JSONDecoder().decode(WalnutReadResult.self, from: JSONSerialization.data(withJSONObject: input))
            try refresh(rig, projected)
            XCTAssertEqual(store.operation(op.id)?.phase.rawValue, retained ? "unconfirmed" : "uncertain")
            XCTAssertEqual(manager.status.deliveryIsUncertain, !retained)
            if retained { XCTAssertEqual(store.snapshot.lastMeasuredDeliveryInterval, before) }
        }
        XCTAssertNil(store.operation(op.id)?.confirmedSteps)
        XCTAssertEqual(store.operation(op.id)?.sentAt, op.sentAt)
        XCTAssertFalse(store.snapshot.events.contains { $0.id.contains(op.id) })
        // A much later retained OFF cannot make a different START two minutes after the last write byte our dose.
        let originalMinute = try XCTUnwrap(op.pumpTime)
        for (seconds, delivered) in [(120, 1), (0, 0)] {
            let start = originalMinute.addingTimeInterval(Double(seconds))
            let terminal = PumpTempBasalEvidence(rawClockKey: clock(start).map { String(format: "%02x", $0) }.joined(),
                startDate: start, plannedDuration: 1800, rateSteps: 80, deliveredSteps: delivered,
                actualEndDate: start.addingTimeInterval(seconds == 0 ? 0 : 60), finality: .cancelled)
            try store.ingestTempBasals([terminal], receivedAt: captured.readAt.addingTimeInterval(3700))
            let event = try XCTUnwrap(store.snapshot.events.first { $0.kind == .tempBasal && $0.startDate == start })
            XCTAssertEqual(event.id.contains(op.id), seconds == 0)
            XCTAssertEqual(event.automatic, seconds == 0)
            XCTAssertEqual(event.deliveredSteps, delivered)
            XCTAssertEqual(store.operation(op.id)?.phase, seconds == 0 ? .confirmed : .unconfirmed)
            XCTAssertEqual(store.operation(op.id)?.sentAt, op.sentAt)
        }
        XCTAssertTrue(link.executions.isEmpty)
    }

    func testTemporaryBasalAndZeroDurationCancellationUseRealCommandsAndReadback() throws {
        let rig = try makeRig()
        let revision = rig.manager.decisionRevision
        let enacted = expectation(description: "Temporary basal verified")
        let execution = try begin(rig, expected: .tempBasal(unitsPerHour: 1.5, duration: 1800)) {
            rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 1.5, for: 1800) { error in XCTAssertNil(error); enacted.fulfill() }
        }
        try execution.beforeWrite(); execution.event(.accepted)
        let startedAt = Date()
        finish(execution, snapshot: try observation(at: startedAt, tbrRate: 1.5))
        wait(for: [enacted], timeout: 2)
        guard case .tempBasal(let dose) = rig.manager.status.basalDeliveryState else { return XCTFail("Expected an active temporary basal") }
        XCTAssertEqual(dose.automatic, true)
        XCTAssertEqual(rig.manager.decisionRevision, revision, "An expected TBR must not invalidate the SMB from the same decision")
        let cancelled = expectation(description: "Temporary basal cancellation verified")
        let stop = try begin(rig, expected: .cancelTempBasal) {
            rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 0, for: 0) { error in XCTAssertNil(error); cancelled.fulfill() }
        }
        var payload: [UInt8] = Array(repeating: 0, count: 28)
        payload[0] = 0x0B; payload[1] = 0xAA; payload[2] = 2
        payload.replaceSubrange(3..<9, with: clock(startedAt))
        payload[15] = 1; payload[16] = 2; payload[18] = 60
        payload.replaceSubrange(20..<26, with: clock(Date()))
        payload[26] = 1
        let finished = try XCTUnwrap(WalnutFinishedTempBasal.decode(.init(type: 0xAA, commandID: 0xA3, payload: payload)))
        try stop.beforeWrite(); stop.event(.accepted); finish(stop, snapshot: try observation(finishedTempBasal: finished))
        wait(for: [cancelled], timeout: 2)
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.tempBasals.last?.deliveredSteps, 1)
        XCTAssertFalse(rig.manager.pumpStore?.snapshot.tempBasals.last?.active ?? true)
    }

    func testSuspendAndResumeRequireMatchingPumpStatus() throws {
        let rig = try makeRig()
        let suspended = expectation(description: "Suspended")
        let stop = try begin(rig, expected: .suspend) { rig.manager.suspendDelivery { error in XCTAssertNil(error); suspended.fulfill() } }
        try stop.beforeWrite(); stop.event(.accepted); finish(stop, snapshot: try observation(suspended: true))
        wait(for: [suspended], timeout: 2)
        let resumed = expectation(description: "Resumed")
        let start = try begin(rig, expected: .resume) { rig.manager.resumeDelivery { error in XCTAssertNil(error); resumed.fulfill() } }
        try start.beforeWrite(); start.event(.accepted); finish(start, snapshot: try observation())
        wait(for: [resumed], timeout: 2)
        XCTAssertTrue(rig.delegate.events.contains { $0.dose?.type == .suspend })
        XCTAssertTrue(rig.delegate.events.contains { $0.dose?.type == .resume })
        let store = try XCTUnwrap(rig.manager.pumpStore)
        XCTAssertFalse(store.snapshot.historyIssues.contains { $0.kind == .basalTransitionUnknown },
                       "A command with acknowledged timing must not become an unexplained basal transition")
        for kind in [PumpOperationKind.suspend, .resume] {
            let operation = try XCTUnwrap(store.snapshot.operations.last { $0.kind == kind })
            let event = try XCTUnwrap(store.snapshot.events.last { $0.id.hasSuffix(":" + operation.id) })
            XCTAssertEqual(event.startDate, operation.acceptedAt)
            XCTAssertEqual(operation.phase, .confirmed)
        }
    }

    func testProfileOnlyReadbackDoesNotAdvanceTheHistoryReadTime() throws {
        let rig = try makeRig()
        let before = try XCTUnwrap(rig.manager.pumpStore).snapshot
        let completed = expectation(description: "Profile readback verified")
        let execution = try begin(rig, expected: .writeProfile(rates: Array(repeating: 1.25, count: 48))) {
            rig.manager.syncBasalRateSchedule(items: [RepeatingScheduleValue(startTime: 0, value: 1.25)]) { result in
                if case .failure(let error) = result { XCTFail("Profile failed: \(error)") }
                completed.fulfill()
            }
        }
        try execution.beforeWrite(); execution.event(.accepted)
        let readAt = Date()
        finish(execution, snapshot: try observation(at: readAt, profileRate: 1.25, fullHistory: false,
                                                    completed: [.version, .status, .profiles]))
        wait(for: [completed], timeout: 2); drain()
        let after = try XCTUnwrap(rig.manager.pumpStore).snapshot
        XCTAssertEqual(after.lastHistoryReadAt, before.lastHistoryReadAt)
        XCTAssertEqual(after.lastFullBolusHistoryAt, before.lastFullBolusHistoryAt)
        XCTAssertEqual(rig.manager.lastReadTime, readAt)
        let lastHistoryDate = try XCTUnwrap(before.lastHistoryReadAt)
        XCTAssertTrue(rig.delegate.reconciliations.compactMap { $0 }.allSatisfy { $0 <= lastHistoryDate },
                      "A missing reconciliation is allowed; an invented newer history reconciliation is not")
        XCTAssertFalse(after.historyIssues.contains { $0.kind == .incompleteHistory })
    }

    func testSerialChangeBeforeOnboardingCreatesAnEmptyIndependentStore() throws {
        let rig = try makeRig(onboard: false)
        try refresh(rig, observation(boluses: [bolus(requested: 40, delivered: 40)]))
        let previousID = rig.manager.instanceID
        let previousStore = try XCTUnwrap(rig.manager.pumpStore)
        let saved = try Data(contentsOf: rig.file)
        XCTAssertFalse(previousStore.snapshot.events.isEmpty)
        try rig.manager.configure(serialNumber: "87654321", password: "009876")
        let replacement = try XCTUnwrap(rig.manager.pumpStore)
        XCTAssertNotEqual(rig.manager.instanceID, previousID)
        XCTAssertNotEqual(replacement.snapshot.deviceID, previousStore.snapshot.deviceID)
        XCTAssertTrue(replacement.snapshot.events.isEmpty)
        XCTAssertTrue(replacement.snapshot.operations.isEmpty)
        XCTAssertTrue(replacement.pendingEvents().isEmpty)
        XCTAssertNil(replacement.snapshot.lastHistoryReadAt)
        XCTAssertNil(rig.manager.snapshot)
        XCTAssertNil(rig.manager.lastSync)
        XCTAssertEqual(replacement.snapshot.localMaximumBolusSteps, previousStore.snapshot.localMaximumBolusSteps)
        XCTAssertEqual(replacement.snapshot.localMaximumBasalSteps, previousStore.snapshot.localMaximumBasalSteps)
        XCTAssertEqual(replacement.snapshot.expectedProfileSteps, previousStore.snapshot.expectedProfileSteps)
        XCTAssertEqual(replacement.snapshot.insulinActionDuration, previousStore.snapshot.insulinActionDuration)
        XCTAssertEqual(try Data(contentsOf: rig.file), saved, "Changing identity must preserve the old pump's journal")

        let replacementFile = rig.file.deletingLastPathComponent().appendingPathComponent(rig.manager.instanceID.uuidString + ".json")
        let transport = ControlTransportSpy()
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState, transport: transport,
                                                      credentials: rig.credentials, storeURL: replacementFile))
        XCTAssertEqual(restored.serialNumber, "87654321")
        XCTAssertEqual(restored.pumpStore?.snapshot.localMaximumBolusSteps, previousStore.snapshot.localMaximumBolusSteps)
        XCTAssertEqual(restored.pumpStore?.snapshot.localMaximumBasalSteps, previousStore.snapshot.localMaximumBasalSteps)
        XCTAssertEqual(restored.pumpStore?.snapshot.expectedProfileSteps, previousStore.snapshot.expectedProfileSteps)
        XCTAssertTrue(transport.executions.isEmpty)
    }

    func testClockTimeoutIsRecoveredByReadbackWithoutSendingTheClockAgain() throws {
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let originalEpoch = store.snapshot.clockEpoch
        let targetDate = Date().addingTimeInterval(3600)
        let failed = expectation(description: "Clock reply was lost")
        let execution = try begin(rig, expected: .clock(date: targetDate, timeZone: .current)) {
            rig.manager.synchronizeClock(to: targetDate, timeZone: .current) { error in XCTAssertNotNil(error); failed.fulfill() }
        }
        try XCTUnwrap(execution.validatePreflight)(observation())
        try execution.beforeWrite()
        let operation = try XCTUnwrap(store.snapshot.operations.last { $0.kind == .clock })
        execution.completion(.failure(WalnutCommandFailure(kind: .unknown, underlyingError: TestControlError.link, wasSent: true)))
        wait(for: [failed], timeout: 2); drain()
        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)
        XCTAssertEqual(store.snapshot.clockEpoch, originalEpoch)
        XCTAssertTrue(rig.manager.isReading)
        let transport = ControlTransportSpy()
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState, transport: transport,
            credentials: rig.credentials, storeURL: rig.file))
        restored.delegateQueue = .main
        restored.pumpManagerDelegate = rig.delegate
        let restoredRig = Rig(manager: restored, transport: transport, delegate: rig.delegate,
                              credentials: rig.credentials, file: rig.file)
        let restoredStore = try XCTUnwrap(restored.pumpStore)
        let unchanged = expectation(description: "Old clock rejected after restart")
        restored.refresh { result in
            if case .success = result { XCTFail("Old clock must leave the archive unreconciled") }
            unchanged.fulfill()
        }
        try XCTUnwrap(transport.reads.last).completion(.success(observation()))
        wait(for: [unchanged], timeout: 2)
        XCTAssertEqual(restoredStore.operation(operation.id)?.phase, .uncertain,
            "The old clock after a restart cannot prove the previously sent write")
        let partial = expectation(description: "Partial read cannot establish the archive epoch")
        restored.refresh { result in
            if case .success = result { XCTFail("Partial read must leave the archive unreconciled") }
            partial.fulfill()
        }
        let unmapped = try observation(boluses: [bolus(at: targetDate, requested: 4, delivered: 4)],
            pumpDate: targetDate, fullHistory: false, completed: [.version, .status, .boluses])
        try XCTUnwrap(transport.reads.last).completion(.failure(WalnutReadWithUnverifiedStatus(
            observation: unmapped, reason: WalnutConnectionError.readbackMismatch)))
        wait(for: [partial], timeout: 2)
        XCTAssertTrue(restoredStore.snapshot.boluses.isEmpty)
        XCTAssertTrue(restoredStore.snapshot.events.isEmpty)
        try refresh(restoredRig, observation(pumpDate: targetDate))
        XCTAssertEqual(restoredStore.operation(operation.id)?.phase, .confirmed)
        XCTAssertEqual(restoredStore.snapshot.clockEpoch, originalEpoch + 1)
        XCTAssertEqual(rig.transport.executions.count, 1, "An unknown clock write is resolved by reading, not retransmission")
        XCTAssertTrue(transport.executions.isEmpty)
        try refresh(restoredRig, observation(pumpDate: targetDate))
        XCTAssertEqual(restoredStore.snapshot.clockEpoch, originalEpoch + 1, "The same recovery must not create another clock epoch")
    }

    func testClockWriteWaitsForFullHistoryAfterTheClockReadback() throws {
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let oldAt = Date().addingTimeInterval(-36 * 3600)
        let oldTBR = PumpTempBasalEvidence(rawClockKey: "old-unfinished", startDate: oldAt,
            plannedDuration: 7200, rateSteps: 0, active: true)
        try store.ingestTempBasals([oldTBR], receivedAt: oldAt)
        try refresh(rig, observation())
        XCTAssertNotNil(store.snapshot.tempBasals.first { $0.key == oldTBR.key }?.estimatedEndDate)
        XCTAssertNotNil(rig.manager.lastSync)
        XCTAssertTrue(rig.manager.canSynchronizeClock(at: Date()))
        let originalEpoch = store.snapshot.clockEpoch
        let targetDate = Date().addingTimeInterval(3600)
        let completed = expectation(description: "Clock and following history read completed")
        var callbackCount = 0
        let execution = try begin(rig, expected: .clock(date: targetDate, timeZone: .current)) {
            rig.manager.synchronizeClock(to: targetDate, timeZone: .current) { error in
                XCTAssertNil(error); callbackCount += 1; completed.fulfill()
            }
        }
        XCTAssertThrowsError(try XCTUnwrap(execution.validatePreflight)(observation(tbrRate: 0)),
            "Do not adjust time if the pump reports an active program just before the write")
        XCTAssertThrowsError(try XCTUnwrap(execution.validatePreflight)(
            observation(boluses: [bolus(requested: 4, delivered: 4)])),
            "Do not rebase the archive if an independently delivered bolus has appeared")
        try XCTUnwrap(execution.validatePreflight)(observation())
        try execution.beforeWrite(); execution.event(.accepted)
        finish(execution, snapshot: try observation(pumpDate: targetDate, fullHistory: false,
                                                    completed: [.version, .status]))
        drain(); drain()
        XCTAssertEqual(callbackCount, 0, "Clock ACK and status alone do not complete history reconciliation")
        XCTAssertEqual(store.snapshot.clockEpoch, originalEpoch)
        XCTAssertNotNil(store.snapshot.lastFullBolusHistoryAt)
        XCTAssertNil(rig.manager.lastSync)
        XCTAssertTrue(rig.manager.isReading)
        try XCTUnwrap(rig.transport.reads.last).completion(.success(observation(pumpDate: targetDate)))
        wait(for: [completed], timeout: 2)
        XCTAssertEqual(callbackCount, 1)
        XCTAssertEqual(rig.transport.executions.count, 1)
        XCTAssertEqual(store.snapshot.clockEpoch, originalEpoch + 1)
        XCTAssertNil(store.snapshot.tempBasals.first { $0.key == oldTBR.key }?.actualEndDate)
        XCTAssertNotNil(store.snapshot.tempBasals.first { $0.key == oldTBR.key }?.estimatedEndDate)
    }

    func testBackpressuredClockBuildsItsPacketAndDurableDateAtTheFirstByte() throws {
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let initial = Date(timeIntervalSince1970: 1_800_000_000)
        let delayed = initial.addingTimeInterval(121)
        let intent = try store.prepare(kind: .clock, parameters: .init(clockDate: initial, clockTimeZone: zone.identifier))
        let command = WalnutCommand.clock(date: initial, timeZone: zone)
        var physicalTime = initial
        var encoded: Date?
        var builds = 0
        let operation = WalnutBLEOperation(command: command, beforeWrite: {
            try store.markTransmissionStarted(intent.id, clockDateAtWrite: XCTUnwrap(encoded), at: physicalTime)
        }, event: { _ in }, completion: { _ in })
        operation.clockPacket = {
            builds += 1
            encoded = physicalTime
            return try WalnutCommand.clock(date: physicalTime, timeZone: zone).packet(serialNumber: "12345678")
        }
        let link = WalnutBLEConnection(queue: .main, serial: "12345678", password: nil,
                                       progress: { _ in }, operation: operation) { _ in }
        var ready = false
        var bytes = Data()
        let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil, capacity: { 7 },
            isReady: { ready }, write: { chunk in
                XCTAssertEqual(store.operation(intent.id)?.parameters.clockDate, delayed)
                XCTAssertEqual(store.operation(intent.id)?.sentAt, delayed)
                bytes.append(chunk)
                physicalTime = physicalTime.addingTimeInterval(1)
            })
        try link.beginCommand(preflight: observation(), writingTo: endpoint)
        XCTAssertEqual(builds, 0)
        XCTAssertTrue(bytes.isEmpty)
        XCTAssertNil(store.operation(intent.id)?.sentAt)
        physicalTime = delayed; ready = true
        try link.drainWriteJob()
        XCTAssertEqual(builds, 1)
        XCTAssertEqual(bytes, try WalnutCommand.clock(date: delayed, timeZone: zone).packet(serialNumber: "12345678"))
        XCTAssertNotEqual(bytes, try command.packet(serialNumber: "12345678"))
        XCTAssertEqual(store.snapshot.clockEpoch, 0)
        XCTAssertEqual(store.operation(intent.id)?.phase, .transmissionStarted)
    }

    func testSettledRunningTempBasalDoesNotBlockClockWorkflow() throws {
        // Donor ApexPumpClock.write: ordinary drift leaves the running order in
        // place. A timezone change ends it before the time write.
        let now = Date()
        let (_, recordedDifference) = try capturedBolusesAndClockDrift()
        let observation = try observation(at: now, tbrRate: 1, duration: 30,
            pumpDate: now.addingTimeInterval(-recordedDifference), tempBasalElapsedMinutes: 14)
        let rig = try makeRig(initialObservation: observation)
        XCTAssertNotNil(rig.manager.lastSync)
        XCTAssertTrue(try XCTUnwrap(rig.manager.pumpStore).snapshot.pendingOperations.isEmpty)
        XCTAssertTrue(rig.manager.canSynchronizeClock(at: Date()), "An active, reconciled temp basal must enter the clock workflow")
    }

    func testSameOffsetClockDriftKeepsRunningProgramIDThroughFirstTerminalRead() throws {
        for direction in [-1, 1] {
            try replayRunningClock(direction: direction)
        }
    }

    func testAppliedClockWithSameAppOriginAndDifferentPhysicalProgramDoesNotBindOldID() throws {
        try replayRunningClock(direction: -1, replacedAtReadback: true)
    }

    private func replayRunningClock(direction: Int, replacedAtReadback: Bool = false) throws {
        // Same 7h18 offset as readback 1808. The active 0x0A and terminal below are donor vectors.
        let target = Date()
        let (_, drift) = try capturedBolusesAndClockDrift()
        let oldClock = target.addingTimeInterval(Double(direction) * drift)
        let start = Date(timeIntervalSince1970: floor(oldClock.timeIntervalSince1970 / 60) * 60 - 14 * 60)
        let before = try observation(tbrRate: 1.5, pumpDate: oldClock, tempBasalElapsedMinutes: 14, activeStart: start, actualActiveStart: start)
        let rig = try makeRig(initialObservation: before)
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let first = try XCTUnwrap(store.snapshot.events.first { $0.kind == .tempBasal })
        let done = expectation(description: "Correction published while the same TBR is running")
        let command = try begin(rig, expected: .clock(date: target, timeZone: .current)) {
            rig.manager.synchronizeClock(to: target, timeZone: .current) { error in
                XCTAssertNil(error); done.fulfill()
            }
        }
        let sameLookDifferentKey = try observation(tbrRate: 1.5, pumpDate: oldClock, tempBasalElapsedMinutes: 14,
                                                   activeStart: start, actualActiveStart: start.addingTimeInterval(60))
        XCTAssertThrowsError(try XCTUnwrap(command.validatePreflight)(sameLookDifferentKey))
        try XCTUnwrap(command.validatePreflight)(before)
        try command.beforeWrite()
        command.event(.accepted)
        let actualAfter = replacedAtReadback ? start.addingTimeInterval(60) : start
        let corrected = try observation(tbrRate: 1.5, pumpDate: target, tempBasalElapsedMinutes: 14,
                                        activeStart: start, actualActiveStart: actualAfter)
        finish(command, snapshot: corrected)
        drain(); drain()
        try XCTUnwrap(rig.transport.reads.last).completion(.success(corrected))
        wait(for: [done], timeout: 2)
        XCTAssertEqual(rig.transport.executions.map(\.command), [.clock(date: target, timeZone: .current)])
        XCTAssertEqual(store.snapshot.operations.filter { $0.kind == .clock }.map(\.phase), [.confirmed])
        XCTAssertEqual(store.snapshot.clockEpoch, 1)
        if replacedAtReadback {
            XCTAssertNil(store.snapshot.clockRunningBasal)
            let preserved = try XCTUnwrap(store.snapshot.events.first { $0.id == first.id })
            XCTAssertNil(preserved.deliveredSteps)
            XCTAssertEqual(preserved.startDate, first.startDate)
            XCTAssertEqual(store.snapshot.operations.map(\.kind), [.clock])
            return
        }
        XCTAssertEqual(store.snapshot.events.filter { $0.kind == .tempBasal }.map(\.id), [first.id])
        let link = ControlTransportSpy()
        let reopened = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState, transport: link,
                                                       credentials: rig.credentials, storeURL: rig.file))
        reopened.pumpManagerDelegate = rig.delegate; reopened.delegateQueue = .main
        let restored = Rig(manager: reopened, transport: link, delegate: rig.delegate, credentials: rig.credentials, file: rig.file)
        let reopenedStore = try XCTUnwrap(reopened.pumpStore)
        let stop = Date(timeIntervalSince1970: floor(target.timeIntervalSince1970 / 60) * 60 + 300)
        func terminal(actual: Date, steps: UInt8) throws -> WalnutFinishedTempBasal {
            var p = [UInt8](repeating: 0, count: 28)
            p[0] = 0x0B; p[1] = 0xAA; p[2] = 3
            p.replaceSubrange(3..<9, with: clock(start))
            p.replaceSubrange(9..<15, with: clock(actual))
            p[15] = 1; p[16] = 2; p[18] = 60
            p.replaceSubrange(20..<26, with: clock(stop)); p[26] = steps
            return try XCTUnwrap(WalnutFinishedTempBasal.decode(.init(type: 0xAA, commandID: 0xA3, payload: p)))
        }
        let terminalRead = try observation(pumpDate: stop, finishedTempBasal: terminal(actual: start, steps: 18))
        try refresh(restored, terminalRead)
        let saved = try XCTUnwrap(reopenedStore.snapshot.events.first { $0.id == first.id })
        XCTAssertEqual(saved.deliveredSteps, 18)
        XCTAssertFalse(saved.isMutable)
        XCTAssertEqual(saved.startDate, first.startDate)
        XCTAssertEqual(saved.endDate.timeIntervalSince(saved.startDate), 19 * 60, accuracy: 60)
        let record = try XCTUnwrap(reopenedStore.snapshot.tempBasals.first { $0.rawClockKey == store.snapshot.tempBasals.first?.rawClockKey })
        XCTAssertEqual(record.actualEndDate, stop)
        try refresh(restored, terminalRead)
        XCTAssertEqual(reopenedStore.snapshot.events.filter { $0.kind == .tempBasal }, [saved])
        XCTAssertTrue(reopenedStore.pendingEvents().isEmpty)
        // The app-origin stamp is reused; the actual pump start belongs to a different order.
        try refresh(restored, observation(pumpDate: stop, finishedTempBasal: terminal(actual: start.addingTimeInterval(60), steps: 9)), expectingFailure: true)
        XCTAssertEqual(reopenedStore.snapshot.events.first { $0.id == first.id }, saved)
        try refresh(restored, observation(pumpDate: stop, finishedTempBasal: terminal(actual: start, steps: 18)))
        XCTAssertNotNil(reopened.lastSync)
        XCTAssertEqual(reopenedStore.snapshot.events.first { $0.id == first.id }, saved)
        XCTAssertTrue(link.executions.isEmpty)
    }

    private enum ZoneOutcome {
        case success, cancelRefused, clockRefused, restartRefused
        case cancelUncertain, clockUncertain, restartUncertain, changedBeforeCancel, changedBeforeRestore
    }

    private func replayZoneChange(elapsed: UInt8 = 14, finalElapsed: UInt8? = nil, percent: Int? = nil, outcome: ZoneOutcome) throws {
        let target = Date()
        let offset = TimeZone.current.secondsFromGMT(for: target)
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: offset + 3600))
        let start = Date(timeIntervalSince1970: floor(target.timeIntervalSince1970 / 60) * 60 - Double(elapsed) * 60)
        let before = try observation(tbrRate: 0, pumpDate: target, tempBasalElapsedMinutes: elapsed,
                                     statusPercent: percent, activeStart: start)
        let rig = try makeRig(initialObservation: before)
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let epoch = store.snapshot.clockEpoch
        let first = store.snapshot.events.first { $0.kind == .tempBasal }
        let startingRecord = try XCTUnwrap(store.snapshot.tempBasals.first)
        if percent == nil { XCTAssertNotNil(first) }
        else { XCTAssertEqual(startingRecord.percent, percent); XCTAssertNil(startingRecord.rateSteps) }
        let done = expectation(description: "Timezone workflow returns its final outcome once")
        var completions = 0
        let cancel = try begin(rig, expected: .cancelTempBasal) {
            rig.manager.synchronizeClock(to: target, timeZone: zone) { error in
                XCTAssertEqual(error == nil, outcome == .success, error?.localizedDescription ?? "")
                completions += 1; done.fulfill()
            }
        }
        func fail(_ command: ControlTransportSpy.Execution, uncertain: Bool) {
            command.completion(.failure(WalnutCommandFailure(kind: uncertain ? .unknown : .rejected,
                underlyingError: uncertain ? WalnutConnectionError.timeout("injected missing acknowledgement") : .commandRejected,
                wasSent: true)))
        }
        let cancelValidate = try XCTUnwrap(cancel.validatePreflight)
        if outcome == .changedBeforeCancel {
            let replaced = try observation(tbrRate: 0, pumpDate: target, tempBasalElapsedMinutes: elapsed,
                                           statusPercent: 0, activeStart: start.addingTimeInterval(60))
            XCTAssertThrowsError(try cancelValidate(replaced))
            XCTAssertThrowsError(try cancelValidate(observation(pumpDate: target)))
            cancel.completion(.failure(WalnutCommandFailure(kind: .notSent,
                underlyingError: WalnutConnectionError.readbackMismatch, wasSent: false)))
            wait(for: [done], timeout: 2)
            XCTAssertTrue(store.snapshot.operations.allSatisfy { $0.sentAt == nil })
            XCTAssertEqual(store.snapshot.clockEpoch, epoch)
            XCTAssertEqual(rig.transport.executions.count, 1)
            return
        }
        if let finalElapsed {
            try cancelValidate(observation(tbrRate: 0, pumpDate: target.addingTimeInterval(60),
                                           tempBasalElapsedMinutes: finalElapsed, activeStart: start))
        } else { try cancelValidate(before) }
        try cancel.beforeWrite()
        if outcome == .cancelRefused || outcome == .cancelUncertain {
            fail(cancel, uncertain: outcome == .cancelUncertain); wait(for: [done], timeout: 2)
            if outcome == .cancelUncertain {
                try XCTUnwrap(rig.transport.reads.last).completion(.success(before))
                drain(); drain()
                XCTAssertEqual(store.snapshot.operations.last?.phase, .uncertain)
            }
            XCTAssertEqual(rig.transport.executions.map(\.command), [.cancelTempBasal])
            XCTAssertEqual(store.snapshot.clockEpoch, epoch)
            return
        }
        let off = try observation(pumpDate: target)
        cancel.event(.accepted); finish(cancel, snapshot: off)
        drain(); drain()
        try XCTUnwrap(rig.transport.reads.last).completion(.success(off))
        drain(); drain()
        let clock = try XCTUnwrap(rig.transport.executions.dropFirst().first)
        XCTAssertEqual(clock.command, .clock(date: target, timeZone: zone))
        try XCTUnwrap(clock.validatePreflight)(off)
        try clock.beforeWrite()
        if outcome == .clockRefused || outcome == .clockUncertain {
            fail(clock, uncertain: outcome == .clockUncertain); wait(for: [done], timeout: 2)
            if outcome == .clockUncertain { XCTAssertEqual(store.snapshot.operations.last?.phase, .uncertain) }
            XCTAssertEqual(rig.transport.executions.count, 2)
            XCTAssertEqual(store.snapshot.clockEpoch, epoch)
            return
        }
        clock.event(.accepted)
        // The helper encodes civil fields in the current zone; add an hour to emit the new zone's wall clock.
        let corrected = try observation(pumpDate: target.addingTimeInterval(3600))
        finish(clock, snapshot: corrected)
        drain(); drain()
        try XCTUnwrap(rig.transport.reads.last).completion(.success(corrected))
        drain(); drain()
        let remaining = 30 - Int(finalElapsed ?? elapsed)
        if remaining > 0 && percent == nil {
            let duration = (remaining + 14) / 15 * 15
            let restart = try XCTUnwrap(rig.transport.executions.dropFirst(2).first)
            XCTAssertEqual(restart.command, .tempBasal(unitsPerHour: 0, duration: Double(duration * 60)))
            let validate = try XCTUnwrap(restart.validatePreflight)
            if outcome == .changedBeforeRestore {
                let replacement = try observation(tbrRate: 0, pumpDate: target.addingTimeInterval(3600), statusPercent: 0)
                XCTAssertThrowsError(try validate(replacement))
                restart.completion(.failure(WalnutCommandFailure(kind: .notSent,
                    underlyingError: WalnutConnectionError.readbackMismatch, wasSent: false)))
                wait(for: [done], timeout: 2)
                XCTAssertNil(store.snapshot.operations.last?.sentAt)
                XCTAssertEqual(store.snapshot.operations.filter { $0.sentAt != nil }.map(\.kind), [.cancelTempBasal, .clock])
                XCTAssertEqual(store.snapshot.clockEpoch, epoch + 1)
                return
            }
            try validate(corrected)
            try restart.beforeWrite()
            if outcome == .restartRefused || outcome == .restartUncertain {
                fail(restart, uncertain: outcome == .restartUncertain)
            }
            else {
                restart.event(.accepted)
                finish(restart, snapshot: try observation(tbrRate: 0, duration: duration, pumpDate: target.addingTimeInterval(3600)))
            }
            XCTAssertEqual(rig.transport.executions.count, 3)
        } else { XCTAssertEqual(rig.transport.executions.count, 2) }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(store.snapshot.clockEpoch, epoch + 1)
        XCTAssertEqual(store.snapshot.timeZoneIdentifier, zone.identifier)
        if outcome == .restartUncertain {
            XCTAssertEqual(store.snapshot.operations.last?.phase, .uncertain)
            XCTAssertNotNil(store.snapshot.operations.last?.sentAt)
            XCTAssertNil(store.snapshot.operations.last?.confirmedSteps)
        }
        let programs = store.snapshot.events.filter { $0.kind == .tempBasal }
        if let first { XCTAssertTrue(programs.contains { $0.id == first.id }) }
        XCTAssertTrue(store.snapshot.tempBasals.contains { $0.key == startingRecord.key })
        let restarts = remaining > 0 && percent == nil && outcome == .success ? 1 : 0
        XCTAssertEqual(Set(programs.map(\.id)).count, (first == nil ? 0 : 1) + restarts)
    }

    func testZoneChangeRestoresZeroRateForSixteenAndFifteenMinutesRemaining() throws {
        try replayZoneChange(outcome: .success)
        try replayZoneChange(elapsed: 15, outcome: .success)
        try replayZoneChange(elapsed: 14, finalElapsed: 15, outcome: .success)
    }
    func testZoneChangeDoesNotRestorePercentageOrExpiredProgram() throws {
        try replayZoneChange(percent: 100, outcome: .success)
        try replayZoneChange(elapsed: 30, outcome: .success)
    }
    func testZoneChangeStopsAtRefusedCancelClockOrRestoration() throws {
        for failure: ZoneOutcome in [.cancelRefused, .clockRefused, .restartRefused, .changedBeforeCancel, .changedBeforeRestore] {
            try replayZoneChange(outcome: failure)
        }
    }

    func testClockWorkflowLosingAnAcknowledgementNeverRepeatsAControlWrite() throws {
        for failure: ZoneOutcome in [.cancelUncertain, .clockUncertain, .restartUncertain] {
            try replayZoneChange(outcome: failure)
        }
    }

    private enum MoscowClockRecovery { case restored, unavailable, foreignBasal, foreignBeforeDrop, unknownStart }

    private func replayMoscowClock(afterDrop outcome: MoscowClockRecovery) throws {
        struct CapturedStatus: Decodable {
            struct Status: Decodable {
                let tempBasalRate: Double
                let tempBasalDurationMinutes, tempBasalElapsedMinutes: Int
            }
            let status: Status
        }
        struct Entry: Decodable {
            struct Readback: Decodable {
                struct Stop: Decodable { let request: UInt8; let frames, declared: Int; let reason, stage: String }
                let completed: [UInt8]?
                let interrupted: Stop?
                let outcome: String?
            }
            let event: String
            let operationID: String?
            let readback: Readback?
        }
        let relative = "reviews/trio-plus-32-acceptance-2026-12-02/device-logs"
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while root.path != "/", !FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path) {
            root.deleteLastPathComponent()
        }
        let source = ProcessInfo.processInfo.environment["APEX412_32_CAPTURE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? root.appendingPathComponent(relative)
        func load<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
            try JSONDecoder().decode(type, from: Data(contentsOf: source.appendingPathComponent(name)))
        }
        let start: CapturedStatus.Status
        let original: PumpStoreSnapshot
        let end: [Entry]
        if FileManager.default.fileExists(atPath: source.appendingPathComponent("32-before-moscow-readback.json").path) {
            start = try load(CapturedStatus.self, "32-before-moscow-readback.json").status
            original = try load(PumpStoreSnapshot.self, "32-accept-181643Z-2561-journal.json")
            let lines = try String(contentsOf: source.appendingPathComponent("32-accept-181809Z-2562-events.jsonl"),
                                   encoding: .utf8).split(separator: "\n")
            end = try lines.suffix(7).map { try JSONDecoder().decode(Entry.self, from: Data($0.utf8)) }
        } else {
            let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Tests/Fixtures/Apex412/trio-32-moscow-clock.json")
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: Any])
            start = try JSONDecoder().decode(CapturedStatus.Status.self,
                from: JSONSerialization.data(withJSONObject: XCTUnwrap(raw["status"])))
            original = try JSONDecoder().decode(PumpStoreSnapshot.self,
                from: JSONSerialization.data(withJSONObject: XCTUnwrap(raw["journal"])))
            end = try JSONDecoder().decode([Entry].self,
                from: JSONSerialization.data(withJSONObject: XCTUnwrap(raw["events"])))
        }
        let writes = original.operations.filter { $0.kind == .clock }
        let dubai = try XCTUnwrap(writes.dropLast().last)
        let moscow = try XCTUnwrap(writes.last)
        XCTAssertNotEqual(dubai.id, moscow.id)
        XCTAssertEqual(dubai.parameters.clockTimeZone, "Asia/Dubai")
        XCTAssertEqual(dubai.phase, .confirmed)
        XCTAssertEqual(moscow.parameters.clockTimeZone, "Europe/Moscow")
        XCTAssertEqual(moscow.phase, .accepted)
        XCTAssertEqual(original.timeZoneIdentifier, "Asia/Dubai")
        XCTAssertEqual(end.prefix(4).map(\.operationID), Array(repeating: moscow.id, count: 4))
        XCTAssertEqual(end.map(\.event), ["command-prepared", "transmission-started", "write-completed", "command-finished",
                                          "temp-basal-readback", "read-failed", "read-failed"])
        let partial = try XCTUnwrap(end[4].readback)
        let stop = try XCTUnwrap(partial.interrupted)
        XCTAssertEqual(partial.completed, [WalnutReadRequest.version.rawValue])
        XCTAssertEqual(stop.request, WalnutReadRequest.status.rawValue)
        XCTAssertEqual(stop.frames, 0)
        XCTAssertEqual(stop.declared, 0)
        XCTAssertEqual(stop.reason, "disconnected")
        XCTAssertEqual(end[6].readback?.outcome, "stop-notFound")

        // Replay the captured hour backwards relative to now so first-byte time checks remain real.
        // The successful recovery, foreign program and lost START acknowledgement are controlled inputs.
        let now = Date()
        let current = TimeZone.current.secondsFromGMT(for: now)
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: current - 3600))
        let duration = start.tempBasalDurationMinutes
        let elapsed = UInt8(start.tempBasalElapsedMinutes)
        let initial = try observation(tbrRate: start.tempBasalRate, duration: duration, pumpDate: now,
            tempBasalElapsedMinutes: elapsed, activeStart: now.addingTimeInterval(-Double(elapsed) * 60))
        let rig = try makeRig(initialObservation: initial)
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let oldEpoch = store.snapshot.clockEpoch
        let done = XCTestExpectation(description: "The original clock action finishes exactly once")
        done.assertForOverFulfill = true
        let cancel = try begin(rig, expected: .cancelTempBasal) {
            rig.manager.synchronizeClock(to: now, timeZone: zone) { error in
                XCTAssertEqual(error == nil, outcome == .restored)
                done.fulfill()
            }
        }
        try XCTUnwrap(cancel.validatePreflight)(initial)
        try cancel.beforeWrite()
        let off = try observation(pumpDate: now)
        cancel.event(.accepted)
        finish(cancel, snapshot: off)
        drain(); drain()
        try XCTUnwrap(rig.transport.reads.last).completion(.success(off))
        drain(); drain()
        let set = try XCTUnwrap(rig.transport.executions.last)
        XCTAssertEqual(set.command, .clock(date: now, timeZone: zone))
        try XCTUnwrap(set.validatePreflight)(off)
        try set.beforeWrite()
        set.event(.accepted)
        finish(set, snapshot: off)
        drain(); drain()
        let setID = try XCTUnwrap(store.snapshot.operations.last(where: { $0.kind == .clock })).id
        let first = rig.transport.reads.count
        let correctedClock = now.addingTimeInterval(-3600)
        let foreignStatusWasRead = outcome == .foreignBeforeDrop
        let completed: [WalnutReadRequest] = foreignStatusWasRead ? [.version, .status] : [.version]
        var dropped = try observation(tbrRate: foreignStatusWasRead ? 0.5 : nil, pumpDate: correctedClock,
                                      completed: completed, includeActiveRegister: false)
        dropped.interruptedRead = .init(request: foreignStatusWasRead ? WalnutReadRequest.dailyStatistics.rawValue : stop.request,
                                        stage: stop.stage, reason: stop.reason,
                                        frames: stop.frames, declared: stop.declared, hasIncompleteFrame: false)
        try XCTUnwrap(rig.transport.reads.last).completion(.failure(WalnutReadWithUnverifiedStatus(observation: dropped,
                                                                                                 reason: WalnutConnectionError.disconnected)))
        drain(); drain()
        XCTAssertEqual(store.operation(setID)?.phase, .accepted)
        XCTAssertEqual(rig.transport.executions.map(\.command), [.cancelTempBasal, set.command])
        if foreignStatusWasRead {
            wait(for: [done], timeout: 2)
            XCTAssertEqual(rig.transport.reads.count, first, "A foreign basal was seen before the link dropped")
            XCTAssertEqual(store.snapshot.operations.filter { $0.sentAt != nil }.map(\.kind), [.cancelTempBasal, .clock])
            return
        }
        guard rig.transport.reads.count == first + 1 else {
            XCTFail("An accepted SET with no START ever sent needs one independent read in this clock action")
            return
        }
        let corrected = try observation(pumpDate: correctedClock)
        let recovery = try XCTUnwrap(rig.transport.reads.last)
        switch outcome {
        case .unavailable: recovery.completion(.failure(WalnutConnectionError.notFound))
        case .foreignBasal, .foreignBeforeDrop: recovery.completion(.success(try observation(tbrRate: 0.5, pumpDate: correctedClock)))
        case .restored, .unknownStart: recovery.completion(.success(corrected))
        }
        drain(); drain()
        if outcome == .unavailable || outcome == .foreignBasal {
            wait(for: [done], timeout: 2)
            XCTAssertEqual(store.snapshot.operations.filter { $0.sentAt != nil }.map(\.kind), [.cancelTempBasal, .clock])
            try refresh(rig, observation(pumpDate: correctedClock))
            XCTAssertEqual(store.operation(setID)?.phase, .confirmed)
            XCTAssertEqual(rig.transport.executions.count, 2, "A later heartbeat must never resurrect the finished action")
            return
        }
        let restart = try XCTUnwrap(rig.transport.executions.dropFirst(2).first)
        let resumed = (duration - Int(elapsed) + 14) / 15 * 15
        XCTAssertEqual(restart.command, .tempBasal(unitsPerHour: start.tempBasalRate, duration: Double(resumed * 60)))
        try XCTUnwrap(restart.validatePreflight)(corrected)
        try restart.beforeWrite()
        if outcome == .unknownStart {
            restart.completion(.failure(WalnutCommandFailure(kind: .unknown, underlyingError: WalnutConnectionError.disconnected, wasSent: true)))
        } else {
            restart.event(.accepted)
            finish(restart, snapshot: try observation(tbrRate: start.tempBasalRate, duration: resumed, pumpDate: correctedClock))
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(store.operation(setID)?.phase, .confirmed)
        XCTAssertEqual(store.snapshot.clockEpoch, oldEpoch + 1)
        XCTAssertEqual(store.snapshot.operations.filter { $0.sentAt != nil }.map(\.kind), [.cancelTempBasal, .clock, .tempBasal])
        if outcome == .unknownStart {
            let uncertain = try XCTUnwrap(store.snapshot.operations.last)
            XCTAssertEqual(uncertain.phase, .uncertain)
            XCTAssertNil(uncertain.confirmedSteps)
            let link = ControlTransportSpy()
            let reopened = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState, transport: link,
                                                          credentials: rig.credentials, storeURL: rig.file))
            reopened.delegateQueue = .main
            reopened.pumpManagerDelegate = rig.delegate
            try refresh(Rig(manager: reopened, transport: link, delegate: rig.delegate, credentials: rig.credentials,
                            file: rig.file), observation(pumpDate: correctedClock))
            XCTAssertTrue(link.executions.isEmpty, "A relaunched manager may only reconcile the outstanding START")
            let saved = try XCTUnwrap(reopened.pumpStore?.operation(uncertain.id))
            XCTAssertEqual(saved.sentAt, uncertain.sentAt)
            XCTAssertEqual(saved.phase, .uncertain)
            XCTAssertNil(saved.confirmedSteps)
            XCTAssertEqual(reopened.pumpStore?.snapshot.operations.count, store.snapshot.operations.count)
        }
    }

    func testBuild32MoscowAcceptedClockWithLostStatusRetriesOnlyTheRead() throws {
        try replayMoscowClock(afterDrop: .restored)
    }

    func testBuild32MoscowClockRecoveryCannotDuplicateOrReplaceAnotherBasal() throws {
        for outcome: MoscowClockRecovery in [.unavailable, .foreignBasal, .foreignBeforeDrop, .unknownStart] {
            try replayMoscowClock(afterDrop: outcome)
        }
    }

    func testClockWithUnresolvedBolusOrAlarmMakesNoControlWrites() throws {
        for hasUnresolvedBolus in [true, false] {
            let rig = try makeRig()
            let store = try XCTUnwrap(rig.manager.pumpStore)
            if hasUnresolvedBolus {
                let op = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 4))
                try store.markTransmissionStarted(op.id)
                try store.markUncertain(op.id, reason: "injected missing acknowledgement")
            }
            let blocked = try observation(alarm: hasUnresolvedBolus ? 0 : 1)
            let denied = expectation(description: "Clock cannot change while the pump is not settled")
            rig.manager.locked { rig.manager.lastHeartbeatPicture = nil }
            rig.manager.synchronizeClock(to: Date().addingTimeInterval(3600)) { error in
                XCTAssertNotNil(error); denied.fulfill()
            }
            try XCTUnwrap(rig.transport.reads.last).completion(.success(blocked))
            wait(for: [denied], timeout: 2)
            XCTAssertTrue(rig.transport.executions.isEmpty)
            XCTAssertFalse(store.snapshot.operations.contains { $0.kind == .clock })
            if hasUnresolvedBolus { XCTAssertEqual(store.snapshot.pendingOperations.map(\.kind), [.bolus]) }
        }
    }

    private struct ClockCapture: Decodable {
        struct Record: Decodable { let rawClockKey: String; let requestedSteps, deliveredSteps: UInt16 }
        struct Row: Decodable {
            struct Read: Decodable { let statusClock: String? }
            let at: String
            let sourceLine: Int
            let readback: Read?
        }
        let boluses: [Record]
        let readbacks: [Row]
    }

    private func capturedBolusesAndClockDrift() throws -> (ClockCapture, TimeInterval) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try JSONDecoder().decode(ClockCapture.self, from: Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/Apex412/trio-28.json")))
        let before = try XCTUnwrap(fixture.readbacks.first { $0.sourceLine == 1808 })
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Europe/Moscow")
        format.dateFormat = "dd.MM.yyyy HH:mm:ss"
        let difference = try XCTUnwrap(ISO8601DateFormatter().date(from: before.at)).timeIntervalSince(
            XCTUnwrap(format.date(from: XCTUnwrap(before.readback?.statusClock))))
        XCTAssertEqual(Int(difference / 60), 7 * 60 + 18)
        return (fixture, difference)
    }

    func testSevenStoredBolusesSurviveClockRecoveryWhenShortReplyCoversBothArchives() throws {
        let (fixture, difference) = try capturedBolusesAndClockDrift()
        // The journal provides minutes and amounts. Positional indexes and second 59
        // below are synthetic framing for the complete short answer, never captured GATT bytes.
        let archive = try fixture.boluses.reversed().enumerated().map { index, record -> WalnutBolusRecord in
            let key = String(record.rawClockKey.prefix(10))
            let stamp = try stride(from: 0, to: 10, by: 2).map { offset -> UInt8 in
                let begin = key.index(key.startIndex, offsetBy: offset)
                return try XCTUnwrap(UInt8(key[begin..<key.index(begin, offsetBy: 2)], radix: 16))
            }
            let amount = [UInt8(truncatingIfNeeded: record.requestedSteps), UInt8(record.requestedSteps >> 8),
                          UInt8(truncatingIfNeeded: record.deliveredSteps), UInt8(record.deliveredSteps >> 8)]
            return try WalnutBolusRecord.decode(.init(type: 0xAA, commandID: 0xA3,
                payload: [0x21, UInt8(index)] + stamp + [59] + amount + [0,0,0,0]))
        }
        XCTAssertEqual(archive.count, 7)
        let plan: [WalnutReadRequest] = [.version, .status, .dailyStatistics, .profiles, .finishedTempBasal, .boluses]
        func short(at host: Date, clock: Date) throws -> WalnutReadResult {
            var value = try observation(at: host, boluses: archive, pumpDate: clock, fullHistory: false,
                completed: plan, declaredBolusCount: 7, planned: plan)
            value.quietBolusStatus = true
            return value
        }
        let target = Date()
        let oldPump = target.addingTimeInterval(-difference)
        let rig = try makeRig(initialObservation: short(at: target, clock: oldPump))
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let oldEvents = store.snapshot.events.filter { $0.kind == .bolus }
        XCTAssertEqual(oldEvents.count, 7)
        XCTAssertTrue(rig.manager.canSynchronizeClock(at: target))
        let epoch = store.snapshot.clockEpoch
        let done = expectation(description: "Postwrite status and complete short archive verified")
        let command = try begin(rig, expected: .clock(date: target, timeZone: .current)) {
            rig.manager.synchronizeClock(to: target, timeZone: .current) { error in
                XCTAssertNil(error)
                done.fulfill()
            }
        }
        try XCTUnwrap(command.validatePreflight)(short(at: target, clock: oldPump))
        try command.beforeWrite()
        command.event(.accepted)
        finish(command, snapshot: try observation(at: target, pumpDate: target, fullHistory: false, completed: [.status]))
        drain(); drain()
        let fresh = Date()
        try XCTUnwrap(rig.transport.reads.last).completion(.success(short(at: fresh, clock: fresh)))
        wait(for: [done], timeout: 2)
        XCTAssertEqual(store.snapshot.clockEpoch, epoch + 1)
        XCTAssertEqual(store.snapshot.events.filter { $0.kind == .bolus }, oldEvents)
        XCTAssertEqual(store.snapshot.operations.filter { $0.kind == .clock }.map(\.phase), [.confirmed])
        XCTAssertEqual(rig.transport.executions.count, 1)
    }

    func testExactBasalPublishesTwoStepsInFiveMinutesOnceAndIsDisabledByDefault() throws {
        // Apex v4 BasalPeriodRowsTest. Inject only the two independent daily totals.
        let end = Calendar.current.date(bySettingHour: 12, minute: 5, second: 0, of: Date())!
        let start = end.addingTimeInterval(-300)
        let origin = try observation(at: start, basalCounter: 40)
        let current = try observation(at: end, basalCounter: 42)
        for enabled in [false, true] {
            let rig = try makeRig(onboard: false, initialObservation: origin)
            let store = try XCTUnwrap(rig.manager.pumpStore)
            XCTAssertFalse(store.snapshot.exactBasalEnabled)
            if enabled {
                try store.setExactBasal(true)
                try refresh(rig, origin)
            }
            try refresh(rig, current)
            let periods = store.snapshot.events.filter { $0.id.contains(":basal-period:") }
            if !enabled {
                XCTAssertTrue(periods.isEmpty)
                continue
            }
            XCTAssertEqual(periods.count, 1)
            let event = try XCTUnwrap(periods.first)
            XCTAssertEqual(event.startDate, start)
            XCTAssertEqual(event.endDate, end)
            XCTAssertEqual(event.kind, .tempBasal)
            XCTAssertEqual(event.deliveredSteps, 2)
            let dose = rig.manager.dose(for: event)
            XCTAssertEqual(dose.type, .tempBasal)
            XCTAssertEqual(dose.unitsPerHour, 0.6, accuracy: 1e-8)
            XCTAssertEqual(try XCTUnwrap(dose.deliveredUnits), 0.05, accuracy: 1e-8)
            XCTAssertEqual(rig.delegate.events.filter { $0.dose?.startDate == start && $0.dose?.type == .tempBasal }.count, 1)
            let link = ControlTransportSpy()
            let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState, transport: link,
                credentials: rig.credentials, storeURL: rig.file))
            restored.pumpManagerDelegate = rig.delegate
            restored.delegateQueue = .main
            let reopened = try XCTUnwrap(restored.pumpStore)
            XCTAssertTrue(reopened.snapshot.exactBasalEnabled)
            XCTAssertTrue(reopened.pendingEvents().isEmpty)
            let next = Rig(manager: restored, transport: link, delegate: rig.delegate, credentials: rig.credentials, file: rig.file)
            try refresh(next, current)
            XCTAssertEqual(reopened.snapshot.events.filter { $0.id.contains(":basal-period:") }, [event])
            XCTAssertEqual(rig.delegate.events.filter { $0.dose?.startDate == start && $0.dose?.type == .tempBasal }.count, 1)
        }
    }

    func testExactBasalTrimsTheOrderAndPreservesWhoStartedItsContinuation() throws {
        let end = try XCTUnwrap(Calendar.current.date(bySettingHour: 12, minute: 5, second: 0, of: Date()))
        let start = end.addingTimeInterval(-300)
        for automatic in [false, true] {
            let rig = try makeRig(onboard: false, initialObservation: observation(at: start.addingTimeInterval(-1)))
            let store = try XCTUnwrap(rig.manager.pumpStore)
            try store.setExactBasal(true)
            if automatic {
                let op = try store.prepare(kind: .tempBasal, parameters: .init(rateSteps: 40, durationSeconds: 1800),
                    at: start, pumpTime: start, automatic: true)
                try store.markTransmissionStarted(op.id, at: start)
                try store.markAccepted(op.id, at: start)
            }
            try refresh(rig, observation(at: start, tbrRate: 1, basalCounter: 40))
            let target = rig.manager.automaticTempBasalTarget()
            XCTAssertEqual(target != nil, automatic)
            let initial = try XCTUnwrap(store.snapshot.events.first { $0.kind == .tempBasal })
            XCTAssertEqual(initial.automatic, automatic)
            var active = try observation(at: end, tbrRate: 1, includeActiveRegister: false,
                tempBasalElapsedMinutes: 5, basalCounter: 42)
            active.quietBolusStatus = true
            try refresh(rig, active)
            let measured = try XCTUnwrap(store.snapshot.events.first { $0.measuredBasalRate != nil })
            XCTAssertEqual(measured.deliveredSteps, 2)
            let overlapping = store.snapshot.events.filter {
                $0.kind == .tempBasal && $0.startDate < end && $0.endDate > start && $0.endDate > $0.startDate
            }
            XCTAssertEqual(overlapping.map(\.id), [measured.id])
            guard case .tempBasal(let live) = rig.manager.status.basalDeliveryState else {
                return XCTFail("Measured history must retain the running order after the last read")
            }
            XCTAssertEqual(live.startDate, end)
            XCTAssertEqual(live.endDate, start.addingTimeInterval(1800))
            XCTAssertEqual(live.automatic, automatic)
            XCTAssertEqual(rig.manager.automaticTempBasalTarget(matching: live), target)
        }
    }

    func testHeartbeatReusingProfileKeepsTimeOfActualRegisterRead() throws {
        let start = Date().addingTimeInterval(-5)
        let rig = try makeRig(initialObservation: observation(at: start))
        let store = try XCTUnwrap(rig.manager.pumpStore)
        XCTAssertEqual(store.snapshot.lastProfileReadAt, start)
        let plan: [WalnutReadRequest] = [.version, .status, .dailyStatistics]
        let later = Date()
        var reused = try observation(at: later, fullHistory: false, completed: plan, planned: plan)
        reused.quietBolusStatus = true
        try refresh(rig, reused)
        XCTAssertEqual(store.snapshot.lastProfileReadAt, start)
        XCTAssertEqual(store.snapshot.lastProfileReadback, Array(repeating: 40, count: 48))
        XCTAssertEqual(rig.manager.lastSync, later)
    }

    func testDelayedClockReadbackUsesTimeSinceTransmissionForBothChecks() throws {
        let offset: TimeInterval = 7 * 3600 + 18 * 60
        let before = Date()
        let rig = try makeRig(initialObservation: observation(at: before, pumpDate: before.addingTimeInterval(-offset)))
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let targetDate = Date()
        let completed = expectation(description: "Clock verified after delayed readback and refresh")
        let execution = try begin(rig, expected: .clock(date: targetDate, timeZone: .current)) {
            rig.manager.synchronizeClock(to: targetDate, timeZone: .current) { error in
                XCTAssertNil(error)
                completed.fulfill()
            }
        }
        let preflight = Date()
        try XCTUnwrap(execution.validatePreflight)(observation(at: preflight, pumpDate: preflight.addingTimeInterval(-offset)))
        try execution.beforeWrite()
        let operation = try XCTUnwrap(store.snapshot.operations.last { $0.kind == .clock })
        let sentAt = try XCTUnwrap(operation.sentAt)
        let readAt = sentAt.addingTimeInterval(110)
        func minute(_ date: Date) -> Date {
            Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / 60) * 60)
        }
        execution.event(.accepted)
        finish(execution, snapshot: try observation(at: readAt,
            pumpDate: minute(readAt.addingTimeInterval(-offset))))
        drain(); drain()
        XCTAssertNotEqual(store.operation(operation.id)?.phase, .confirmed)
        XCTAssertTrue(rig.manager.isReading)
        let checkedAt = readAt.addingTimeInterval(61)
        try XCTUnwrap(rig.transport.reads.last).completion(.success(observation(at: readAt.addingTimeInterval(1),
            pumpDate: minute(targetDate.addingTimeInterval(checkedAt.timeIntervalSince(sentAt))),
            inactiveStatusConfirmedAt: checkedAt)))
        wait(for: [completed], timeout: 2)
        XCTAssertEqual(store.operation(operation.id)?.phase, .confirmed)
    }

    func testAdjacentMinuteDoesNotSendAnUnverifiableClockWrite() throws {
        let minute = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60)
        let prior = minute.addingTimeInterval(-25)
        let target = minute.addingTimeInterval(5)
        let at = Date()
        let rig = try makeRig(initialObservation: observation(at: at, pumpDate: prior))
        let rejected = expectation(description: "Raw clock remained on the old reading")
        let execution = try begin(rig, expected: .clock(date: target, timeZone: .current)) {
            rig.manager.synchronizeClock(to: target, timeZone: .current) { error in
                XCTAssertNotNil(error)
                rejected.fulfill()
            }
        }
        try XCTUnwrap(execution.validatePreflight)(observation(pumpDate: prior))
        XCTAssertThrowsError(try execution.beforeWrite()) { error in
            execution.completion(.failure(error))
        }
        wait(for: [rejected], timeout: 2)
        let journal = try XCTUnwrap(rig.manager.pumpStore?.snapshot)
        XCTAssertEqual(journal.clockEpoch, 0)
        XCTAssertEqual(journal.operations.last?.phase, .notSent)
        XCTAssertNil(journal.operations.last?.sentAt)
        XCTAssertTrue(journal.pendingOperations.isEmpty)
        XCTAssertTrue(rig.manager.isReading, "The manager re-reads but never re-sends the request")
        try XCTUnwrap(rig.transport.reads.last).completion(.success(observation(pumpDate: prior)))
        drain()
        XCTAssertEqual(rig.transport.executions.count, 1)
    }

    func testClockRefreshDoesNotSucceedIfThePumpReturnsToItsOldClock() throws {
        let offset: TimeInterval = 7 * 3600 + 18 * 60
        let before = Date()
        let rig = try makeRig(initialObservation: observation(at: before, pumpDate: before.addingTimeInterval(-offset)))
        let target = Date()
        let rejected = expectation(description: "Refresh must corroborate the clock write")
        let execution = try begin(rig, expected: .clock(date: target, timeZone: .current)) {
            rig.manager.synchronizeClock(to: target, timeZone: .current) { error in
                XCTAssertNotNil(error)
                rejected.fulfill()
            }
        }
        try XCTUnwrap(execution.validatePreflight)(observation(pumpDate: Date().addingTimeInterval(-offset)))
        try execution.beforeWrite()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let pending = try XCTUnwrap(store.snapshot.operations.last)
        let sentAt = try XCTUnwrap(pending.sentAt)
        let originalPumpDate = try XCTUnwrap(pending.pumpTime)
        execution.event(.accepted)
        finish(execution, snapshot: try observation(pumpDate: target))
        drain(); drain()
        XCTAssertTrue(rig.manager.isReading)
        let first = sentAt.addingTimeInterval(95)
        let confirmed = first.addingTimeInterval(45)
        try XCTUnwrap(rig.transport.reads.last).completion(.success(observation(at: first,
            pumpDate: originalPumpDate.addingTimeInterval(confirmed.timeIntervalSince(sentAt)),
            inactiveStatusConfirmedAt: confirmed)))
        wait(for: [rejected], timeout: 2)
        XCTAssertEqual(store.snapshot.clockEpoch, 0)
        XCTAssertEqual(store.operation(pending.id)?.phase, .notExecuted)
        XCTAssertEqual(store.snapshot.lastFullBolusHistoryAt, first)
        XCTAssertTrue(store.snapshot.pendingOperations.isEmpty)
        XCTAssertEqual(rig.transport.executions.count, 1)
    }

    func testProfileWriteSucceedsOnlyAfterMatchingAllReadbackRates() throws {
        let rig = try makeRig()
        let completed = expectation(description: "Profile verified")
        let command = WalnutCommand.writeProfile(rates: Array(repeating: 0.30, count: 48))
        let execution = try begin(rig, expected: command) {
            rig.manager.syncBasalRateSchedule(items: [RepeatingScheduleValue(startTime: 0, value: 0.30)]) { result in
                if case .failure(let error) = result { XCTFail("Profile failed: \(error)") }
                completed.fulfill()
            }
        }
        try execution.beforeWrite(); execution.event(.accepted)
        XCTAssertNotEqual(rig.manager.pumpStore?.snapshot.expectedProfileSteps, Array(repeating: 12, count: 48))
        finish(execution, snapshot: try observation(profileRate: 0.30))
        wait(for: [completed], timeout: 2)
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.expectedProfileSteps, Array(repeating: 12, count: 48))
    }

    func testOrdinaryReadMayContinuePastTheMissingInactiveTempBasalRegister() throws {
        let inactive = try observation().status
        let active = try observation(tbrRate: 1).status
        XCTAssertTrue(WalnutBLEConnection.mayContinueOrdinaryRead(afterTimeoutOf: .activeTempBasal, status: inactive))
        XCTAssertFalse(WalnutBLEConnection.mayContinueOrdinaryRead(afterTimeoutOf: .activeTempBasal, status: active))
        XCTAssertFalse(WalnutBLEConnection.mayContinueOrdinaryRead(afterTimeoutOf: .activeTempBasal, status: nil))
        XCTAssertFalse(WalnutBLEConnection.mayContinueOrdinaryRead(afterTimeoutOf: .finishedTempBasal, status: inactive))
    }

    func testCachedConnectionRetryIsReadOnlyAndUsesOneAdvertisementAttempt() {
        let timeout = WalnutConnectionError.timeout("connection")
        XCTAssertTrue(WalnutBLEConnection.canRetryCachedReadConnection(ordinaryRead: true,
            connecting: true, cachedPeer: true, hasRetried: false, error: timeout))
        XCTAssertFalse(WalnutBLEConnection.canRetryCachedReadConnection(ordinaryRead: false,
            connecting: true, cachedPeer: true, hasRetried: false, error: timeout))
        XCTAssertFalse(WalnutBLEConnection.canRetryCachedReadConnection(ordinaryRead: true,
            connecting: true, cachedPeer: true, hasRetried: true, error: timeout))
        XCTAssertFalse(WalnutBLEConnection.canRetryCachedReadConnection(ordinaryRead: true,
            connecting: false, cachedPeer: true, hasRetried: false, error: timeout))
        XCTAssertFalse(WalnutBLEConnection.canRetryCachedReadConnection(ordinaryRead: true,
            connecting: true, cachedPeer: true, hasRetried: false, error: WalnutConnectionError.cancelled))
        XCTAssertTrue(WalnutBLEConnection.canRetryCachedReadConnection(ordinaryRead: false,
            connecting: true, cachedPeer: true, hasRetried: false, error: timeout, isUnsentPreflight: true))
        XCTAssertFalse(WalnutBLEConnection.canRetryCachedReadConnection(ordinaryRead: false,
            connecting: true, cachedPeer: true, hasRetried: true, error: timeout, isUnsentPreflight: true))
        XCTAssertFalse(WalnutBLEConnection.canRetryCachedReadConnection(ordinaryRead: false,
            connecting: false, cachedPeer: true, hasRetried: false, error: timeout, isUnsentPreflight: true))
    }

    func testCatchUpHeartbeatFiresOnlyAfterFullIntervalElapsed() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(WalnutBluetoothSession.shouldEmitCatchUpHeartbeat(
            lastCompletedReadOrCommandAt: nil, lastHeartbeatSignalAt: nil, minutes: 5, now: now))
        XCTAssertFalse(WalnutBluetoothSession.shouldEmitCatchUpHeartbeat(
            lastCompletedReadOrCommandAt: now.addingTimeInterval(-299), lastHeartbeatSignalAt: nil, minutes: 5, now: now))
        XCTAssertTrue(WalnutBluetoothSession.shouldEmitCatchUpHeartbeat(
            lastCompletedReadOrCommandAt: now.addingTimeInterval(-300), lastHeartbeatSignalAt: nil, minutes: 5, now: now))
        XCTAssertFalse(WalnutBluetoothSession.shouldEmitCatchUpHeartbeat(
            lastCompletedReadOrCommandAt: now.addingTimeInterval(-900),
            lastHeartbeatSignalAt: now.addingTimeInterval(-120), minutes: 5, now: now))
    }

    func testUncertainDeliveryRejectsAutomaticBasalCancelButLeavesExplicitRecoveryAvailable() throws {
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        try store.setExpectedProfile(Array(repeating: 41, count: 48))
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
        let count = store.snapshot.operations.count
        let rejected = expectation(description: "No automatic cancellation while profiles disagree")
        rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 0, for: 0) { error in
            XCTAssertNotNil(error)
            rejected.fulfill()
        }
        wait(for: [rejected], timeout: 2)
        XCTAssertTrue(rig.transport.executions.isEmpty)
        XCTAssertEqual(store.snapshot.operations.count, count)
        let manual = try begin(rig, expected: .cancelTempBasal) {
            rig.manager.enactTempBasal(unitsPerHour: 0, for: 0, automatic: false) { _ in }
        }
        XCTAssertNoThrow(try manual.beforeWrite())
        manual.completion(.failure(WalnutConnectionError.commandRejected))
        drain()
    }

    func testUnverifiedScheduleCannotAuthorizeAutomaticCancelFromCachedDirection() throws {
        for rate in [0.0, 3.0] {
            let time = Date()
            let active = try observation(at: time, tbrRate: rate, profileRate: 1,
                                         tempBasalElapsedMinutes: 5, activeStart: time.addingTimeInterval(-300))
            let rig = try makeRig(initialObservation: active)
            let store = try XCTUnwrap(rig.manager.pumpStore)
            try ensure(rig, active)
            XCTAssertFalse(rig.manager.status.deliveryIsUncertain)
            try store.setExpectedProfile(Array(repeating: 41, count: 48))
            XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
            let count = store.snapshot.operations.count
            let rejected = expectation(description: "No automatic cancel with an unverified schedule")
            rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 0, for: 0) { error in
                XCTAssertNotNil(error)
                rejected.fulfill()
            }
            wait(for: [rejected], timeout: 2)
            XCTAssertTrue(rig.transport.executions.isEmpty)
            XCTAssertEqual(store.snapshot.operations.count, count)
            let manual = try begin(rig, expected: .cancelTempBasal) {
                rig.manager.enactTempBasal(unitsPerHour: 0, for: 0, automatic: false) { _ in }
            }
            try XCTUnwrap(manual.validatePreflight)(active)
            try manual.beforeWrite()
            manual.completion(.failure(WalnutConnectionError.commandRejected))
            drain()
        }
    }

    func testAutomaticCancelRechecksUncertaintyAtWriteBoundary() throws {
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let execution = try begin(rig, expected: .cancelTempBasal) {
            rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 0, for: 0) { _ in }
        }
        let operation = try XCTUnwrap(store.snapshot.operations.last)
        XCTAssertNil(operation.sentAt)
        rig.manager.locked { rig.manager.storageError = PumpStoreError.missingStore }
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
        XCTAssertThrowsError(try execution.beforeWrite())
        XCTAssertNil(store.operation(operation.id)?.sentAt)
        rig.manager.locked { rig.manager.storageError = nil }
        execution.completion(.failure(WalnutConnectionError.notRead))
        drain()
    }

    func testCancelTempBasalUsesFreshPumpTimeFromPreflight() throws {
        let freshDate = Date()
        let start = freshDate.addingTimeInterval(-35 * 60)
        let staleDate = freshDate.addingTimeInterval(-30 * 60)
        let stale = try observation(at: freshDate, tbrRate: 1.5, duration: 60, pumpDate: staleDate,
                                    tempBasalElapsedMinutes: 5, activeStart: start)
        let fresh = try observation(at: freshDate, tbrRate: 1.5, duration: 60, pumpDate: freshDate,
                                    tempBasalElapsedMinutes: 35, activeStart: start)
        let rig = try makeRig(initialObservation: stale)
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let done = expectation(description: "cancelTempBasal completes")
        let execution = try begin(rig, expected: .cancelTempBasal) {
            rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 0, for: 0) { error in
                XCTAssertNil(error)
                done.fulfill()
            }
        }
        try XCTUnwrap(execution.validatePreflight)(fresh)
        try execution.beforeWrite()
        let op = try XCTUnwrap(store.snapshot.operations.last { $0.kind == .cancelTempBasal })
        let recorded = try XCTUnwrap(op.pumpTime)
        XCTAssertLessThan(abs(recorded.timeIntervalSince(freshDate)), 120)
        execution.event(.accepted)
        let postAt = Date()
        var payload: [UInt8] = Array(repeating: 0, count: 28)
        payload[0] = 0x0B; payload[1] = 0xAA; payload[2] = 2
        payload.replaceSubrange(3..<9, with: clock(start))
        payload[15] = 1; payload[16] = 4; payload[18] = 60
        payload.replaceSubrange(20..<26, with: clock(postAt))
        payload[26] = 1
        let finished = try XCTUnwrap(WalnutFinishedTempBasal.decode(.init(type: 0xAA, commandID: 0xA3, payload: payload)))
        finish(execution, snapshot: try observation(at: postAt, pumpDate: postAt, finishedTempBasal: finished))
        wait(for: [done], timeout: 2)
    }

    func testQuietV1DeterminesInactiveSlotAndCannotClearAnUnansweredOwnBolus() throws {
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let now = Date()
        let operation = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 40), at: now)
        try store.markTransmissionStarted(operation.id, at: now)
        try store.markUncertain(operation.id, reason: "Write callback lost")
        let plan: [WalnutReadRequest] = [.version, .status, .dailyStatistics]
        var status = try observation(at: now, fullHistory: false, completed: plan, planned: plan)
        status.quietBolusStatus = true
        XCTAssertTrue(status.confirmsInactiveTempBasal)
        try refresh(rig, status)
        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)
        XCTAssertNil(store.operation(operation.id)?.confirmedSteps)
        XCTAssertThrowsError(try rig.manager.validateDelivery())
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    func testFailedStatusCrossCheckAndMissingCountersDeferBolusPublicationUntilVerifiedRead() throws {
        let rig = try makeRig()
        let prior = try XCTUnwrap(rig.manager.snapshot)
        let date = Date().addingTimeInterval(-120)
        let record = try bolus(at: date, requested: 40, delivered: 40)
        let observed = try observation(boluses: [record], suspended: true, fullHistory: false,
            completed: [.version, .status, .profiles, .boluses])
        let failed = expectation(description: "Status verification failed")
        rig.manager.refresh { result in
            guard case .failure(WalnutConnectionError.readbackMismatch) = result else {
                XCTFail("An unverified status must fail the refresh")
                failed.fulfill()
                return
            }
            failed.fulfill()
        }
        try XCTUnwrap(rig.transport.reads.last).completion(.failure(
            WalnutReadWithUnverifiedStatus(observation: observed, reason: WalnutConnectionError.readbackMismatch)))
        wait(for: [failed], timeout: 2)
        XCTAssertNotEqual(rig.manager.snapshot?.readAt, prior.readAt)
        XCTAssertEqual(rig.manager.snapshot?.readAt, observed.readAt)
        XCTAssertFalse(rig.manager.configurationVerified)
        XCTAssertNil(rig.manager.lastSync)
        XCTAssertTrue(rig.manager.pumpStore?.snapshot.events.filter { $0.kind == .bolus }.isEmpty == true)
        XCTAssertFalse(rig.delegate.events.contains { $0.dose?.type == .bolus })
        try refresh(rig, observation(boluses: [record]))
        let confirmed = try XCTUnwrap(rig.manager.pumpStore?.snapshot.events.first { $0.kind == .bolus })
        XCTAssertEqual(confirmed.deliveredSteps, 40)
        XCTAssertEqual(rig.delegate.events.filter { $0.dose?.type == .bolus }.count, 1)
    }

    func testUncertainCancellationNeedsFreshCompletedBasalHistory() throws {
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let operation = try store.prepare(kind: .cancelTempBasal, parameters: .init(), at: Date())
        try store.markTransmissionStarted(operation.id)
        try store.markAccepted(operation.id)
        try store.markUncertain(operation.id, reason: "No postflight read")
        try refresh(rig, observation(completed: WalnutReadRequest.allCases.filter { $0 != .finishedTempBasal }), expectingFailure: true)
        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)
        try refresh(rig, observation())
        XCTAssertEqual(store.operation(operation.id)?.phase, .confirmed)
    }

    func testUncertainCancellationCannotUsePlannedHistoryAsActualEnd() throws {
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        try refresh(rig, observation(tbrRate: 1))
        let active = try XCTUnwrap(store.snapshot.tempBasals.last)
        let operation = try store.prepare(kind: .cancelTempBasal)
        try store.markTransmissionStarted(operation.id)
        try store.markUncertain(operation.id, reason: "No postflight read")
        let planned = PumpTempBasalEvidence(rawClockKey: active.rawClockKey, startDate: active.startDate,
            plannedDuration: active.plannedDuration, rateSteps: active.rateSteps,
            percent: active.percent, deliveredSteps: active.deliveredSteps + 2)
        try store.ingestTempBasals([planned], receivedAt: Date())
        XCTAssertTrue(try XCTUnwrap(store.snapshot.tempBasals.last).active)
        XCTAssertEqual(store.snapshot.tempBasals.last?.deliveredSteps, planned.deliveredSteps)
        try refresh(rig, observation())
        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain, "OFF alone does not establish that the written cancellation was accepted")
        XCTAssertFalse(try XCTUnwrap(rig.manager.snapshot).status.tempBasalActive)
        XCTAssertTrue(rig.transport.executions.isEmpty)
        let older = try XCTUnwrap(store.snapshot.tempBasals.first { $0.key == active.key })
        XCTAssertNil(older.actualEndDate)
        XCTAssertNil(store.snapshot.events.first { $0.kind == .tempBasal }?.deliveredSteps)
        XCTAssertNil(rig.manager.lastSync)
        XCTAssertFalse(rig.manager.configurationVerified)
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
        XCTAssertEqual(rig.manager.pumpStatusHighlight?.localizedMessage,
                       WalnutLocalized("Результат команды неизвестен: отмена временного базала."))
    }

    func testUnacknowledgedCancelTempBasalAfterRestartSettlesWithProvenFinishedRegister() throws {
        func finishedRegister(start: Date, end: Date, resultCode: UInt8, rateSteps: UInt8, deliveredSteps: UInt8) throws -> WalnutFinishedTempBasal {
            var payload = [UInt8](repeating: 0, count: 28)
            payload[0] = 0x0B; payload[1] = 0xAA; payload[2] = resultCode
            payload.replaceSubrange(3..<9, with: clock(start))
            payload[15] = 1; payload[16] = 2; payload[18] = rateSteps
            payload.replaceSubrange(20..<26, with: clock(end))
            payload[26] = deliveredSteps
            return try XCTUnwrap(WalnutFinishedTempBasal.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: payload)))
        }
        func retainedActiveRegister(start: Date, rateSteps: UInt8, deliveredSteps: UInt8) throws -> WalnutActiveTempBasal {
            var payload = [UInt8](repeating: 0, count: 22)
            payload[0] = 0x0A; payload[1] = 0xAA
            payload.replaceSubrange(2..<8, with: clock(start))
            payload[15] = 1; payload[16] = 2; payload[18] = rateSteps; payload[20] = deliveredSteps
            return try XCTUnwrap(WalnutActiveTempBasal.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: payload)))
        }

        // 1) Stale 0x0B / OFF alone keeps uncertain and blocks dosing; then 0x0B cancelled with retained 0x0A confirms.
        do {
            let initialAt = Date()
            let start = initialAt.addingTimeInterval(-300)
            let rig = try makeRig(initialObservation: observation(at: initialAt, tbrRate: 1,
                tempBasalElapsedMinutes: 5, activeStart: start))
            let store = try XCTUnwrap(rig.manager.pumpStore)
            let active = try XCTUnwrap(store.snapshot.tempBasals.last)
            let failed = expectation(description: "Cancel without reply fails uncertain")
            let stop = try begin(rig, expected: .cancelTempBasal) {
                rig.manager.enactTempBasal(unitsPerHour: 0, for: 0, automatic: false) { error in
                    XCTAssertNotNil(error); failed.fulfill()
                }
            }
            try stop.beforeWrite()
            let cancelOp = try XCTUnwrap(store.snapshot.operations.last { $0.kind == .cancelTempBasal })
            XCTAssertEqual(cancelOp.parameters.targetTempBasalKey, active.key)
            stop.completion(.failure(WalnutCommandFailure(kind: .unknown, underlyingError: WalnutConnectionError.disconnected, wasSent: true)))
            wait(for: [failed], timeout: 2)
            drain()

            // Simulate app restart.
            let transport = ControlTransportSpy(), delegate = ControlDelegateSpy()
            let restarted = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState, transport: transport,
                                                            credentials: rig.credentials, storeURL: rig.file))
            restarted.delegateQueue = .main; restarted.pumpManagerDelegate = delegate
            let restartedRig = Rig(manager: restarted, transport: transport, delegate: delegate,
                                   credentials: rig.credentials, file: rig.file)

            // OFF with unrelated older 0x0B must not settle the target cancel.
            let staleFinished = try finishedRegister(start: start.addingTimeInterval(-3600),
                                                     end: start.addingTimeInterval(-1800),
                                                     resultCode: 1, rateSteps: 40, deliveredSteps: 10)
            try refresh(restartedRig, observation(at: Date().addingTimeInterval(2), finishedTempBasal: staleFinished))
            XCTAssertEqual(restarted.pumpStore?.operation(cancelOp.id)?.phase, .uncertain)
            XCTAssertNil(restarted.lastSync)
            XCTAssertFalse(restarted.configurationVerified)
            XCTAssertTrue(restarted.status.deliveryIsUncertain)
            XCTAssertEqual(restarted.pumpStatusHighlight?.localizedMessage,
                           WalnutLocalized("Результат команды неизвестен: отмена временного базала."))

            // Now OFF + matching 0x0B (.cancelled) + retained 0x0A settles and restores lastSync.
            let confirmAt = Date().addingTimeInterval(10)
            let cancelled = try finishedRegister(start: start, end: confirmAt, resultCode: 2, rateSteps: 40, deliveredSteps: 4)
            let retained = try retainedActiveRegister(start: start, rateSteps: 40, deliveredSteps: 4)
            let base = try observation(at: confirmAt, finishedTempBasal: cancelled)
            var withRetained = WalnutReadResult(version: base.version, status: base.status, statusV2: base.statusV2,
                profiles: base.profiles, boluses: base.boluses, tempBasals: base.tempBasals, issues: base.issues,
                readAt: base.readAt, bolusRecordCount: base.bolusRecordCount, tempBasalRecordCount: base.tempBasalRecordCount,
                fullBoluses: base.fullBoluses, fullBolusRecordCount: base.fullBolusRecordCount,
                fullBolusHistoryComplete: base.fullBolusHistoryComplete,
                activeTempBasal: retained, finishedTempBasal: cancelled, alarms: base.alarms, refills: base.refills,
                readRequestsCompleted: base.readRequestsCompleted, readRequestsPlanned: base.readRequestsPlanned,
                inactiveTempBasalStatusConfirmedAt: base.inactiveTempBasalStatusConfirmedAt)
            withRetained.dailyCounterAnchor = base.dailyCounterAnchor
            try refresh(restartedRig, withRetained)
            XCTAssertEqual(restarted.pumpStore?.operation(cancelOp.id)?.phase, .confirmed)
            XCTAssertNotNil(restarted.pumpStore?.operation(cancelOp.id)?.resolutionNote)
            XCTAssertEqual(restarted.lastSync, confirmAt)
            XCTAssertTrue(restarted.configurationVerified)
            XCTAssertFalse(restarted.status.deliveryIsUncertain)
        }

        // 2) Target completed by plan (resultCode == 1) closes unacknowledged cancel as .notExecuted.
        do {
            let readAt = Date()
            let initialAt = readAt.addingTimeInterval(-90)
            let start = initialAt.addingTimeInterval(-29 * 60)
            let sentAt = initialAt.addingTimeInterval(15)
            let rig = try makeRig(initialObservation: observation(at: initialAt, tbrRate: 1,
                tempBasalElapsedMinutes: 29, activeStart: start))
            let store = try XCTUnwrap(rig.manager.pumpStore)
            let active = try XCTUnwrap(store.snapshot.tempBasals.last)
            let op = try store.prepare(kind: .cancelTempBasal,
                                       parameters: .init(targetTempBasalKey: active.key),
                                       at: sentAt, pumpTime: sentAt)
            try store.markTransmissionStarted(op.id, at: sentAt)
            try store.markUncertain(op.id, reason: "reply lost")
            try store.recoverAfterRestart()

            let completed = try finishedRegister(start: start, end: start.addingTimeInterval(1800),
                                                 resultCode: 1, rateSteps: 40, deliveredSteps: 20)
            try refresh(rig, observation(at: readAt, finishedTempBasal: completed))
            XCTAssertEqual(store.operation(op.id)?.phase, .notExecuted)
            XCTAssertNotNil(store.operation(op.id)?.resolutionNote)
            XCTAssertEqual(rig.manager.lastSync, readAt)
            XCTAssertTrue(rig.manager.configurationVerified)
            XCTAssertFalse(rig.manager.status.deliveryIsUncertain)
        }
    }

    func testBuild34UnacknowledgedSMBSettlesAsNotExecutedOnQuietFullRead() throws {
        try checkBuild34QuietRead(hour: 12, minute: 0, crossesMidnight: false)
    }

    func testBuild34MidnightQuietReadNeedsThePreviousDailyCounter() throws {
        try checkBuild34QuietRead(hour: 23, minute: 57, crossesMidnight: true)
    }

    func testBuild34MidnightQuietReadWithBothCountersCoversTheSendDay() throws {
        try checkBuild34QuietRead(hour: 23, minute: 57, crossesMidnight: true, includePreviousDay: true)
    }

    private func checkBuild34QuietRead(hour: Int, minute: Int, crossesMidnight: Bool,
                                       includePreviousDay: Bool = false) throws {
        // Onboard with a fresh observation. Only the subsequent simulated pump timeline
        // uses a fixed local hour, independent of when CI runs.
        let calendar = Calendar(identifier: .gregorian)
        let onboardingAt = Date().addingTimeInterval(-60)
        let sentAt = try XCTUnwrap(calendar.nextDate(after: onboardingAt.addingTimeInterval(60),
            matching: DateComponents(hour: hour, minute: minute, second: 0), matchingPolicy: .strict))
        let priorRow = try bolus(at: onboardingAt.addingTimeInterval(-86400), requested: 8, delivered: 8)
        let rig = try makeRig(initialObservation: observation(at: onboardingAt, boluses: [priorRow]))
        let store = try XCTUnwrap(rig.manager.pumpStore)
        try refresh(rig, observation(at: sentAt.addingTimeInterval(-60), boluses: [priorRow]))
        let baselineEvents = store.snapshot.events
        XCTAssertEqual(!calendar.isDate(sentAt, inSameDayAs: sentAt.addingTimeInterval(330)), crossesMidnight)
        let op = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 19),
                                   at: sentAt, pumpTime: sentAt, automatic: true, id: "adapter-smb-34")
        try store.markTransmissionStarted(op.id, at: sentAt)
        try store.markUncertain(op.id, reason: "The response to the sent command was lost.")
        try store.recoverAfterRestart()

        // Early quiet read (before 100.2s slow window) and non-quiet late read both stay uncertain.
        var earlyQuiet = try observation(at: sentAt.addingTimeInterval(60), boluses: [priorRow])
        earlyQuiet.quietBolusStatus = true
        try refresh(rig, earlyQuiet)
        XCTAssertEqual(store.operation(op.id)?.phase, .uncertain)
        XCTAssertNil(rig.manager.lastSync)
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)

        let lateAt = sentAt.addingTimeInterval(300)
        let nonQuietLate = try observation(at: lateAt, boluses: [priorRow])
        try refresh(rig, nonQuietLate)
        XCTAssertEqual(store.operation(op.id)?.phase, .uncertain)
        XCTAssertNil(rig.manager.lastSync)

        // Compare the same late read with and without evidence for the day of transmission.
        var quietLate = try observation(at: lateAt.addingTimeInterval(30), boluses: [priorRow])
        quietLate.quietBolusStatus = true
        if crossesMidnight && !includePreviousDay {
            // Today's empty counter says nothing about a command sent yesterday.
            try refresh(rig, quietLate)
            XCTAssertEqual(store.operation(op.id)?.phase, .uncertain)
            XCTAssertNil(store.operation(op.id)?.resolutionNote)
            XCTAssertNil(rig.manager.lastSync)
            XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
            XCTAssertEqual(store.snapshot.events, baselineEvents)
            XCTAssertTrue(rig.transport.executions.isEmpty)
            return
        }
        if includePreviousDay {
            let today = try XCTUnwrap(quietLate.dailyCounterAnchor?.today)
            let stamp = Array(clock(sentAt).prefix(3))
            let previous = try WalnutDailyStatistics.decode(.init(type: 0xAA, commandID: 0xA3,
                payload: [0x26, 1, 0, 0, 4, 0, 0, 0] + stamp + [0]), version: quietLate.version)
            quietLate.dailyCounterAnchor = try XCTUnwrap(PumpDailyCounterAnchor(
                days: [today, previous], status: quietLate.status, capturedAt: quietLate.readAt))
        }
        try refresh(rig, quietLate)
        XCTAssertEqual(store.operation(op.id)?.phase, .notExecuted)
        XCTAssertNil(store.operation(op.id)?.confirmedSteps)
        XCTAssertNotNil(store.operation(op.id)?.resolutionNote)
        XCTAssertEqual(store.snapshot.events, baselineEvents)
        XCTAssertEqual(rig.manager.lastSync, quietLate.readAt)
        XCTAssertTrue(rig.manager.configurationVerified)
        XCTAssertFalse(rig.manager.status.deliveryIsUncertain)
        if case .noBolus = rig.manager.status.bolusState { } else {
            XCTFail("Expected .noBolus after unacknowledged SMB settles as .notExecuted")
        }
    }

    func testAlarmAndExtendedBolusAllowedBlockDosingWhilePermittingCancelAndSuspend() throws {
        // 1) Active alarm (code 4) blocks manual bolus, SMB, auto/manual TBR, and resume before write;
        //    pumpStatusHighlight explains alarm; cancelTempBasal, suspend, and cancelBolus still reach transport.
        do {
            let rig = try makeRig(initialObservation: observation(alarm: 0x04))
            XCTAssertEqual(rig.manager.pumpStatusHighlight?.localizedMessage,
                           WalnutLocalized("Тревога помпы (коды: 4)."))
            XCTAssertEqual(rig.manager.pumpStatusHighlight?.state, .critical)

            let blocked = expectation(description: "Alarm blocks dosing commands")
            blocked.expectedFulfillmentCount = 4
            var errors: [Error] = []
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { if let e = $0 { errors.append(e) }; blocked.fulfill() }
            rig.manager.enactBolus(decisionId: nil, units: 0.5, activationType: .automatic) { if let e = $0 { errors.append(e) }; blocked.fulfill() }
            rig.manager.enactTempBasal(unitsPerHour: 0.5, for: 1800, automatic: true) { if let e = $0 { errors.append(e) }; blocked.fulfill() }
            rig.manager.enactTempBasal(unitsPerHour: 0.5, for: 1800, automatic: false) { if let e = $0 { errors.append(e) }; blocked.fulfill() }
            wait(for: [blocked], timeout: 2)
            XCTAssertEqual(errors.count, 4)
            XCTAssertTrue(errors.allSatisfy { $0.localizedDescription.contains("4") })
            XCTAssertTrue(rig.transport.executions.isEmpty)

            // Resume rejects in preflight and beforeWrite when alarm is active (0 bytes written).
            let resumeDone = expectation(description: "Resume rejected before write under alarm")
            let resumeExec = try begin(rig, expected: .resume) {
                rig.manager.resumeDelivery { error in XCTAssertNotNil(error); resumeDone.fulfill() }
            }
            let preflight = try XCTUnwrap(resumeExec.validatePreflight)
            XCTAssertThrowsError(try preflight(observation(suspended: true, alarm: 0x04)))
            XCTAssertThrowsError(try resumeExec.beforeWrite())
            resumeExec.completion(.failure(WalnutCommandFailure(kind: .notSent, underlyingError: WalnutConnectionError.readFailed("alarm"), wasSent: false)))
            wait(for: [resumeDone], timeout: 2)
            XCTAssertTrue(rig.manager.pumpStore?.snapshot.operations.allSatisfy { $0.sentAt == nil } == true)

            // Recovery commands (cancelTempBasal and suspend) still reach transport under alarm.
            let stopTBR = try begin(rig, expected: .cancelTempBasal) {
                rig.manager.enactTempBasal(unitsPerHour: 0, for: 0, automatic: false) { _ in }
            }
            try stopTBR.beforeWrite(); stopTBR.event(.accepted)
            finish(stopTBR, snapshot: try observation(alarm: 0x04))
            drain()

            let suspendExec = try begin(rig, expected: .suspend) {
                rig.manager.suspendDelivery { _ in }
            }
            try suspendExec.beforeWrite(); suspendExec.event(.accepted)
            finish(suspendExec, snapshot: try observation(suspended: true, alarm: 0x04))
            drain()
        }

        // 2) Extended bolus allowed blocks manual bolus, SMB, auto/manual TBR before transport;
        //    pumpStatusHighlight explains it; cancelBolus, cancelTempBasal, suspend remain available.
        do {
            let rig = try makeRig(initialObservation: observation(extendedBolusAllowed: true))
            XCTAssertEqual(rig.manager.pumpStatusHighlight?.localizedMessage,
                           WalnutLocalized("На помпе включён продлённый болюс. Отключи его в настройках помпы."))

            let blocked = expectation(description: "Extended bolus allowed blocks dosing")
            blocked.expectedFulfillmentCount = 4
            var errors: [Error] = []
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { if let e = $0 { errors.append(e) }; blocked.fulfill() }
            rig.manager.enactBolus(decisionId: nil, units: 0.5, activationType: .automatic) { if let e = $0 { errors.append(e) }; blocked.fulfill() }
            rig.manager.enactTempBasal(unitsPerHour: 0.5, for: 1800, automatic: true) { if let e = $0 { errors.append(e) }; blocked.fulfill() }
            rig.manager.enactTempBasal(unitsPerHour: 0.5, for: 1800, automatic: false) { if let e = $0 { errors.append(e) }; blocked.fulfill() }
            wait(for: [blocked], timeout: 2)
            XCTAssertEqual(errors.count, 4)
            XCTAssertTrue(rig.transport.executions.isEmpty)

            // Recovery cancelTempBasal and suspend still reach transport.
            let stopTBR = try begin(rig, expected: .cancelTempBasal) {
                rig.manager.enactTempBasal(unitsPerHour: 0, for: 0, automatic: false) { _ in }
            }
            try stopTBR.beforeWrite(); stopTBR.event(.accepted)
            finish(stopTBR, snapshot: try observation(extendedBolusAllowed: true))
            drain()

            let suspendExec = try begin(rig, expected: .suspend) {
                rig.manager.suspendDelivery { _ in }
            }
            try suspendExec.beforeWrite(); suspendExec.event(.accepted)
            finish(suspendExec, snapshot: try observation(suspended: true, extendedBolusAllowed: true))
            drain()
        }

        // 3) cancelBolus of an active bolus still reaches transport even when an alarm appears.
        do {
            let rig = try makeRig()
            let accepted = expectation(description: "Bolus accepted")
            let bolusExec = try begin(rig, expected: .bolus(units: 1)) {
                rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in accepted.fulfill() }
            }
            try bolusExec.beforeWrite(); bolusExec.event(.accepted)
            wait(for: [accepted], timeout: 2)
            let stopped = expectation(description: "cancelBolus succeeds despite alarm in postflight")
            let cancelExec = try begin(rig, expected: .cancelBolus) {
                rig.manager.cancelBolus { result in
                    if case .failure(let error) = result { XCTFail("cancelBolus failed: \(error)") }
                    stopped.fulfill()
                }
            }
            try cancelExec.beforeWrite(); cancelExec.event(.accepted)
            cancelExec.event(.completed(deliveredUnits: 0.25))
            finish(cancelExec, snapshot: try observation(boluses: [bolus(requested: 40, delivered: 10)], alarm: 0x04), amount: 0.25)
            wait(for: [stopped], timeout: 2)
        }
    }

    func testBasalProfileRejectsZeroSlotBeforeTransportAndRoundTripsDistinct48Slots() throws {
        // 1) Zero slot (47x0.5 + 1x0.0) and empty (48x0.0) are rejected before transport in writeActiveProfile,
        //    selectProfile, and syncBasalRateSchedule.
        let rig = try makeRig()
        let oneZero = Array(repeating: 0.5, count: 47) + [0.0]
        let allZero = Array(repeating: 0.0, count: 48)
        let writeRejected = expectation(description: "Zero-slot profile writes rejected")
        writeRejected.expectedFulfillmentCount = 2
        rig.manager.writeActiveProfile(rates: oneZero) { error in XCTAssertNotNil(error); writeRejected.fulfill() }
        rig.manager.writeActiveProfile(rates: allZero) { error in XCTAssertNotNil(error); writeRejected.fulfill() }
        wait(for: [writeRejected], timeout: 2)

        let syncRejected = expectation(description: "Zero-slot schedule sync rejected")
        syncRejected.expectedFulfillmentCount = 2
        rig.manager.syncBasalRateSchedule(items: [
            RepeatingScheduleValue(startTime: 0, value: 0.5),
            RepeatingScheduleValue(startTime: 47 * 1800, value: 0.0)
        ]) { result in
            if case .success = result { XCTFail("Zero slot must not pass syncBasalRateSchedule") }
            syncRejected.fulfill()
        }
        rig.manager.syncBasalRateSchedule(items: [RepeatingScheduleValue(startTime: 0, value: 0.0)]) { result in
            if case .success = result { XCTFail("All-zero schedule must not pass syncBasalRateSchedule") }
            syncRejected.fulfill()
        }
        wait(for: [syncRejected], timeout: 2)
        XCTAssertTrue(rig.transport.executions.isEmpty)

        // Pump has a profile with a zero slot -> selectProfile rejects before transport.
        let zeroProfile = try WalnutBasalProfile.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3,
            payload: [8, 1] + (Array(repeating: [20, 0] as [UInt8], count: 47) + [[0, 0] as [UInt8]]).flatMap { $0 }))
        let base = try observation(activeProfileIndex: 0, profileIndices: [0])
        var withZeroProfile = WalnutReadResult(version: base.version, status: base.status, statusV2: base.statusV2,
            profiles: base.profiles + [zeroProfile], boluses: base.boluses, tempBasals: base.tempBasals, issues: base.issues,
            readAt: base.readAt, bolusRecordCount: base.bolusRecordCount, tempBasalRecordCount: base.tempBasalRecordCount,
            fullBoluses: base.fullBoluses, fullBolusRecordCount: base.fullBolusRecordCount,
            fullBolusHistoryComplete: base.fullBolusHistoryComplete,
            activeTempBasal: base.activeTempBasal, finishedTempBasal: base.finishedTempBasal,
            alarms: base.alarms, refills: base.refills,
            readRequestsCompleted: base.readRequestsCompleted, readRequestsPlanned: base.readRequestsPlanned,
            inactiveTempBasalStatusConfirmedAt: base.inactiveTempBasalStatusConfirmedAt)
        withZeroProfile.dailyCounterAnchor = base.dailyCounterAnchor
        try refresh(rig, withZeroProfile)
        let selectRejected = expectation(description: "Selecting zero-slot profile rejected before transport")
        rig.manager.selectProfile(index: 1) { error in XCTAssertNotNil(error); selectRejected.fulfill() }
        wait(for: [selectRejected], timeout: 2)
        XCTAssertTrue(rig.transport.executions.isEmpty)

        // 2) Round-trip 48 distinct 0.025-step slots (including 0.075, 0.125, 0.375).
        let distinctSteps = (0..<48).map { 3 + $0 * 2 }
        let distinctRates = distinctSteps.map { Double($0) * 0.025 }
        XCTAssertEqual(Set(distinctSteps).count, 48)
        XCTAssertEqual(distinctRates[0], 0.075, accuracy: 1e-12)
        XCTAssertEqual(distinctRates[1], 0.125, accuracy: 1e-12)
        XCTAssertEqual(distinctRates[6], 0.375, accuracy: 1e-12)
        let distinctProfile = try WalnutBasalProfile.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3,
            payload: [8, 0] + distinctSteps.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] }))
        let done = expectation(description: "48 distinct slots written and imported")
        let writeExec = try begin(rig, expected: .writeProfile(rates: distinctRates)) {
            rig.manager.writeActiveProfile(rates: distinctRates) { error in XCTAssertNil(error); done.fulfill() }
        }
        try writeExec.beforeWrite(); writeExec.event(.accepted)
        let postBase = try observation()
        var postDistinct = WalnutReadResult(version: postBase.version, status: postBase.status, statusV2: postBase.statusV2,
            profiles: [distinctProfile], boluses: postBase.boluses, tempBasals: postBase.tempBasals, issues: postBase.issues,
            readAt: postBase.readAt, bolusRecordCount: postBase.bolusRecordCount, tempBasalRecordCount: postBase.tempBasalRecordCount,
            fullBoluses: postBase.fullBoluses, fullBolusRecordCount: postBase.fullBolusRecordCount,
            fullBolusHistoryComplete: postBase.fullBolusHistoryComplete,
            activeTempBasal: postBase.activeTempBasal, finishedTempBasal: postBase.finishedTempBasal,
            alarms: postBase.alarms, refills: postBase.refills,
            readRequestsCompleted: postBase.readRequestsCompleted, readRequestsPlanned: postBase.readRequestsPlanned,
            inactiveTempBasalStatusConfirmedAt: postBase.inactiveTempBasalStatusConfirmedAt)
        postDistinct.dailyCounterAnchor = postBase.dailyCounterAnchor
        finish(writeExec, snapshot: postDistinct)
        wait(for: [done], timeout: 2)
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.expectedProfileSteps, distinctSteps)
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.lastProfileReadback, distinctSteps)
        let imported = try XCTUnwrap(rig.delegate.requestedProfiles.last?.items)
        XCTAssertEqual(imported.map(\.startTime), (0..<48).map { Double($0) * 1800 })
        XCTAssertEqual(imported.map(\.value), distinctRates)

        // 3) Trio rejection after pump response preserves expectedProfileSteps and keeps profileMismatch until retry succeeds.
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let otherSteps = Array(repeating: 48, count: 48) // 1.2 U/h
        try store.setExpectedProfile(otherSteps)
        XCTAssertTrue(store.snapshot.historyIssues.contains { $0.kind == .profileMismatch })
        rig.delegate.profileChangeFailure = TestControlError.host
        let failedImport = expectation(description: "Trio rejects basal schedule change")
        rig.manager.acceptPumpProfileInTrio(rates: distinctRates) { error in
            XCTAssertNotNil(error); failedImport.fulfill()
        }
        wait(for: [failedImport], timeout: 2)
        XCTAssertEqual(store.snapshot.expectedProfileSteps, otherSteps)
        XCTAssertTrue(store.snapshot.historyIssues.contains { $0.kind == .profileMismatch })

        rig.delegate.profileChangeFailure = nil
        let retriedImport = expectation(description: "Retry import succeeds and clears mismatch")
        rig.manager.acceptPumpProfileInTrio(rates: distinctRates) { error in
            XCTAssertNil(error); retriedImport.fulfill()
        }
        wait(for: [retriedImport], timeout: 2)
        XCTAssertEqual(store.snapshot.expectedProfileSteps, distinctSteps)
        XCTAssertFalse(store.snapshot.historyIssues.contains { $0.kind == .profileMismatch })
    }

    func testInactiveStatusWithFinishedHistoryCanVerifyControlWithoutActiveRegister() throws {
        let rig = try makeRig()
        let requests = WalnutReadRequest.requests(for: try observation().version).filter { $0 != .activeTempBasal }
        let readAt = Date()
        let inactive = try observation(at: readAt, completed: requests, inactiveStatusConfirmedAt: Date())
        try refresh(rig, inactive)
        XCTAssertEqual(rig.manager.lastSync, readAt)
        XCTAssertTrue(rig.manager.readIsComplete(inactive))
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
        }
        let preflight = try XCTUnwrap(execution.validatePreflight)
        let nextReadAt = Date()
        XCTAssertThrowsError(try preflight(observation(at: nextReadAt,
            completed: requests.filter { $0 != .finishedTempBasal }, inactiveStatusConfirmedAt: nextReadAt)))
        XCTAssertNil(rig.manager.pumpStore?.snapshot.pendingOperations.last?.sentAt)
        try preflight(observation(at: nextReadAt, completed: requests, inactiveStatusConfirmedAt: nextReadAt))
        try execution.beforeWrite()
        XCTAssertNotNil(rig.manager.pumpStore?.snapshot.pendingOperations.last?.sentAt)
    }

    func testTerminalBasalUsesPhysicalStartAndKeepsKnownEventID() throws {
        try assertTerminalBasalKeepsKnownEventID(legacyStart: false)
        try assertTerminalBasalKeepsKnownEventID(legacyStart: true)
    }

    private func assertTerminalBasalKeepsKnownEventID(legacyStart: Bool) throws {
        let start = Date().addingTimeInterval(-10)
        let origin = start.addingTimeInterval(-60)
        let rig = try makeRig(initialObservation: observation(at: origin.addingTimeInterval(-5)))
        try refresh(rig, observation(at: legacyStart ? origin : start, tbrRate: 1))
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let original = try XCTUnwrap(store.snapshot.events.last(where: { $0.kind == .tempBasal }))
        var payload: [UInt8] = Array(repeating: 0, count: 28)
        payload[0] = 0x0B; payload[1] = 0xAA; payload[2] = 2
        payload.replaceSubrange(3..<9, with: clock(origin))
        payload.replaceSubrange(9..<15, with: clock(start))
        payload[15] = 1; payload[16] = 2; payload[18] = 40
        payload.replaceSubrange(20..<26, with: clock(Date()))
        payload[26] = 5
        let terminal = try XCTUnwrap(WalnutFinishedTempBasal.decode(.init(type: 0xAA, commandID: 0xA3, payload: payload)))
        XCTAssertNotEqual(terminal.pumpClock, terminal.actualStartClock)
        try refresh(rig, observation(finishedTempBasal: terminal))
        let events = store.snapshot.events.filter { $0.kind == .tempBasal }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.id, original.id)
        XCTAssertEqual(events.first?.deliveredSteps, 5)
        XCTAssertEqual(events.first?.isMutable, false)
    }

    func testStatusOnlyPercentBasalMatchesTerminalWithoutPublishingPercentAsUnitsPerHour() throws {
        // Synthetic V1 and 0x0B carry 100% with different wire scales.
        let now = Date()
        // A whole-minute start 50..110 s before now: the initial read at start - 1 stays younger than
        // the 120 s onboarding limit at any second of the minute, and the program runs 50..110 s.
        let start = Date(timeIntervalSince1970: floor((now.timeIntervalSince1970 - 50) / 60) * 60)
        let rig = try makeRig(initialObservation: observation(at: start.addingTimeInterval(-1)))
        var live = try observation(at: start, includeActiveRegister: false, statusPercent: 100)
        live.quietBolusStatus = true
        try refresh(rig, live)
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let order = try XCTUnwrap(store.snapshot.tempBasals.first)
        XCTAssertEqual(order.percent, 100)
        XCTAssertNil(order.rateSteps)
        XCTAssertNil(store.snapshot.events.first { $0.kind == .tempBasal }?.deliveredSteps)
        XCTAssertFalse(rig.delegate.events.contains { $0.dose?.type == .tempBasal && $0.dose?.unitsPerHour == 100 })

        var data = [UInt8](repeating: 0, count: 28)
        data[0] = 0x0B
        data[2] = 2
        data.replaceSubrange(3..<9, with: clock(start))
        data.replaceSubrange(9..<15, with: clock(start))
        data[16] = 2
        data[18] = 100
        data.replaceSubrange(20..<26, with: clock(now))
        data[26] = 1
        let terminal = try XCTUnwrap(WalnutFinishedTempBasal.decode(.init(type: 0xAA, commandID: 0xA3, payload: data)))
        try refresh(rig, observation(at: now, finishedTempBasal: terminal))
        XCTAssertEqual(store.snapshot.tempBasals.count, 1)
        let final = try XCTUnwrap(store.snapshot.tempBasals.first)
        XCTAssertEqual(final.key, order.key)
        XCTAssertEqual(final.percent, 100)
        XCTAssertNil(final.rateSteps)
        XCTAssertEqual(final.deliveredSteps, 1)
        XCTAssertNotNil(final.actualEndDate)
    }

    func testInactiveStatusBoundsPreviouslyRunningTempBasalWithoutInventingFinalVolume() throws {
        let start = Date().addingTimeInterval(-15 * 60)
        let rig = try makeRig(onboard: false, initialObservation: observation(at: start))
        try refresh(rig, observation(at: start, tbrRate: 1))
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let record = try XCTUnwrap(store.snapshot.tempBasals.last)
        let eventID = try XCTUnwrap(store.snapshot.events.last?.id)
        XCTAssertTrue(record.active)
        let now = Date()
        let requests = WalnutReadRequest.requests(for: try observation().version).filter { $0 != .activeTempBasal }
        try refresh(rig, observation(at: now, completed: requests, inactiveStatusConfirmedAt: now))
        let ordered = try XCTUnwrap(store.snapshot.tempBasals.first { $0.key == record.key })
        XCTAssertFalse(ordered.active)
        XCTAssertNil(ordered.actualEndDate)
        XCTAssertNotNil(ordered.estimatedEndDate)
        XCTAssertNil(store.snapshot.events.first { $0.id == eventID }?.deliveredSteps)
        XCTAssertEqual(rig.manager.lastSync, now)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    private func localManualBolusRig(at now: Date) throws -> (Rig, PumpTempBasalEvidence) {
        let oldStart = now.addingTimeInterval(-3 * 86400)
        let rig = try makeRig(onboard: false, initialObservation: observation(at: oldStart))
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let old = PumpTempBasalEvidence(rawClockKey: "1a0b19110b13", startDate: oldStart,
            plannedDuration: 5400, rateSteps: 80, deliveredSteps: 73, active: true)
        try store.ingestTempBasals([old], receivedAt: oldStart)
        let requests = WalnutReadRequest.requests(for: try observation().version).filter { $0 != .activeTempBasal }
        try refresh(rig, observation(at: now, completed: requests, inactiveStatusConfirmedAt: now))
        XCTAssertEqual(rig.manager.lastSync, now)
        let ended = try XCTUnwrap(store.snapshot.tempBasals.first { $0.key == old.key })
        XCTAssertNil(ended.actualEndDate)
        XCTAssertEqual(ended.estimatedEndDate, old.startDate.addingTimeInterval(old.plannedDuration))
        return (rig, ended)
    }

    func testLocalManualBolusUsesCompleteShortArchiveAndPreservesOrderedHistory() throws {
        let (rig, old) = try localManualBolusRig(at: Date())
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let accepted = expectation(description: "Local bolus accepted")
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            (rig.manager as PumpManager).enactBolus(decisionId: nil, units: 1, activationType: .manualNoRecommendation) { error in XCTAssertNil(error); accepted.fulfill() }
        }
        let validate = try XCTUnwrap(execution.validatePreflight)
        let preflightAt = Date()
        let requests = execution.command.preflightRequests.filter { $0 != .activeTempBasal }
        try validate(observation(at: preflightAt, fullHistory: false, completed: requests, inactiveStatusConfirmedAt: preflightAt))
        let operation = try XCTUnwrap(store.snapshot.pendingOperations.last)
        XCTAssertNil(operation.sentAt)
        XCTAssertEqual(store.snapshot.pendingOperations.map(\.id), [operation.id])
        try execution.beforeWrite()
        XCTAssertNotNil(store.operation(operation.id)?.sentAt)
        XCTAssertThrowsError(try execution.beforeWrite())
        execution.event(.accepted)
        wait(for: [accepted], timeout: 2)
        execution.event(.completed(deliveredUnits: 1))
        let finishAt = Date()
        finish(execution, snapshot: try observation(at: finishAt, boluses: [bolus(at: preflightAt, requested: 40, delivered: 40)],
            inactiveStatusConfirmedAt: finishAt), amount: 1)
        drain(); drain()
        XCTAssertEqual(store.operation(operation.id)?.phase, .confirmed)
        XCTAssertEqual(store.operation(operation.id)?.confirmedSteps, 40)
        XCTAssertEqual(store.snapshot.tempBasals, [old])
        XCTAssertTrue(store.pendingEvents().isEmpty)
        XCTAssertNotNil(rig.manager.lastSync)
        XCTAssertEqual(rig.transport.executions.count, 1)
    }

    func testLocalManualBolusCannotUseIncompleteArchiveOrChangedProfile() throws {
        let (rig, _) = try localManualBolusRig(at: Date())
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            (rig.manager as PumpManager).enactBolus(decisionId: nil, units: 1, activationType: .manualNoRecommendation) { _ in }
        }
        let validate = try XCTUnwrap(execution.validatePreflight)
        let at = Date()
        let requests = execution.command.preflightRequests.filter { $0 != .activeTempBasal }
        XCTAssertThrowsError(try validate(observation(at: at, fullHistory: false, completed: requests,
            declaredBolusCount: 11, inactiveStatusConfirmedAt: at)))
        XCTAssertThrowsError(try validate(observation(at: at, profileRate: 1.25, fullHistory: false,
            completed: requests, inactiveStatusConfirmedAt: at)))
        XCTAssertThrowsError(try execution.beforeWrite())
        XCTAssertNil(store.snapshot.pendingOperations.last?.sentAt)
        XCTAssertNil(rig.manager.lastSync)
    }

    func testLocalManualBolusCannotRepeatAnUnresolvedTransmission() throws {
        let (rig, _) = try localManualBolusRig(at: Date())
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let pending = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 40), automatic: false)
        try store.markTransmissionStarted(pending.id)

        let rejected = expectation(description: "Previous transmission still unresolved")
        let readCount = rig.transport.reads.count
        (rig.manager as PumpManager).enactBolus(decisionId: nil, units: 1, activationType: .manualNoRecommendation) { error in
            XCTAssertNotNil(error)
            rejected.fulfill()
        }
        XCTAssertEqual(rig.transport.reads.count, readCount)
        wait(for: [rejected], timeout: 2)
        XCTAssertTrue(rig.transport.executions.isEmpty)
        XCTAssertEqual(store.snapshot.pendingOperations.map(\.id), [pending.id])
        XCTAssertNotNil(store.operation(pending.id)?.sentAt)
    }

    func testLocalManualBolusRequiresAcknowledgementOfItsExactRead() throws {
        let (rig, _) = try localManualBolusRig(at: Date())
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let requests = WalnutReadRequest.requests(for: try observation().version).filter { $0 != .activeTempBasal }
        rig.delegate.holdsEventCompletions = true

        for _ in 0..<2 {
            rig.manager.refresh()
            let at = Date()
            try XCTUnwrap(rig.transport.reads.last).completion(.success(observation(at: at, completed: requests,
                inactiveStatusConfirmedAt: at)))
            drain()
        }
        let read = try XCTUnwrap(rig.manager.readCommit(for: rig.manager.generation))
        XCTAssertEqual(store.snapshot.lastReconciledAt, read.result.readAt)
        XCTAssertTrue(store.pendingEvents().isEmpty)
        XCTAssertEqual(rig.delegate.pendingEventCompletions.count, 1)
        XCTAssertThrowsError(try rig.manager.validateDelivery(localManualBolus: true))

        // Completing an older publication starts a separate receipt for the newer generation.
        rig.delegate.pendingEventCompletions[0](nil)
        drain(); drain()
        XCTAssertTrue(rig.manager.historyPublishing)
        XCTAssertEqual(rig.delegate.pendingEventCompletions.count, 2)
        XCTAssertNil(rig.manager.publicationError(for: read.generation))
        XCTAssertNotEqual(rig.manager.publishedReadReceipt?.generation, read.generation)
        XCTAssertThrowsError(try rig.manager.validateDelivery(localManualBolus: true))
        XCTAssertTrue(rig.transport.executions.isEmpty)

        try XCTUnwrap(rig.delegate.pendingEventCompletions.dropFirst().first)(nil)
        drain(); drain()
        XCTAssertEqual(try rig.manager.validateDelivery(localManualBolus: true),
                       .init(generation: read.generation, readAt: read.result.readAt))
        rig.delegate.holdsEventCompletions = false
        let next = Date()
        try refresh(rig, observation(at: next, completed: requests, inactiveStatusConfirmedAt: next))
        XCTAssertEqual(try rig.manager.validateDelivery(localManualBolus: true),
                       .init(generation: rig.manager.generation, readAt: next))
    }

    func testLocalManualBolusCannotWriteAfterItsVerifiedReadIsInvalidated() throws {
        let (rig, _) = try localManualBolusRig(at: Date())
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            (rig.manager as PumpManager).enactBolus(decisionId: nil, units: 1, activationType: .manualNoRecommendation) { _ in }
        }
        let at = Date()
        let requests = execution.command.preflightRequests.filter { $0 != .activeTempBasal }
        let preflight = try observation(at: at, fullHistory: false, completed: requests, inactiveStatusConfirmedAt: at)
        try XCTUnwrap(execution.validatePreflight)(preflight)
        rig.manager.disconnect()
        XCTAssertThrowsError(try execution.beforeWrite())
        XCTAssertNil(store.snapshot.pendingOperations.last?.sentAt)
    }

    func testInterruptedResetHistoryNeedsCompleteReadBeforeControl() throws {
        let now = Date(), start = now.addingTimeInterval(-4 * 3600)
        let rig = try makeRig(onboard: false, initialObservation: observation(at: start))
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let old = PumpTempBasalEvidence(rawClockKey: "1a0b19110b13", startDate: start,
            plannedDuration: 5400, rateSteps: 80, deliveredSteps: 73, active: true)
        try store.ingestTempBasals([old], receivedAt: start)
        let partial = try observation(at: now.addingTimeInterval(-45), fullHistory: false,
            completed: [.version, .status, .profiles, .boluses])
        try refresh(rig, partial, expectingFailure: true)
        XCTAssertNil(rig.manager.lastSync)
        XCTAssertTrue(try XCTUnwrap(store.snapshot.tempBasals.first).active)
        XCTAssertThrowsError(try rig.manager.validateDelivery())
        let planned = WalnutReadRequest.requests(for: partial.version).filter { $0 != .activeTempBasal }
        try refresh(rig, observation(at: now, completed: planned, inactiveStatusConfirmedAt: now))
        XCTAssertEqual(rig.manager.lastSync, now)
        XCTAssertEqual(store.snapshot.tempBasals.first?.estimatedEndDate, start.addingTimeInterval(5400))
        XCTAssertNil(store.snapshot.tempBasals.first?.actualEndDate)
        XCTAssertEqual(store.snapshot.tempBasals.first?.deliveredSteps, 73)
        XCTAssertNil(store.snapshot.events.first?.deliveredSteps)
        XCTAssertTrue(store.pendingEvents().isEmpty)
    }

    func testConfirmedLocalTempBasalTimeoutWaitsForTerminal() throws {
        try checkConfirmedLocalTempBasalTimeout(pumpClockShift: 0)
    }

    func testDifferentActiveTempBasalStartDoesNotAuthorizeOnPartialRead() throws {
        try checkConfirmedLocalTempBasalTimeout(pumpClockShift: 120)
    }

    func testIncompleteActiveTempBasalFrameDoesNotAuthorizeOnPartialRead() throws {
        try checkConfirmedLocalTempBasalTimeout(pumpClockShift: 0, hasIncompleteFrame: true)
    }

    private func checkConfirmedLocalTempBasalTimeout(pumpClockShift: TimeInterval,
                                                     hasIncompleteFrame: Bool = false) throws {
        let now = Date()
        let window: TimeInterval = 10 * 3600
        let first = now.addingTimeInterval(-window - 30)
        let oldStart = first.addingTimeInterval(-5 * 3600)
        let rig = try makeRig(onboard: false, initialObservation: observation(at: oldStart))
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let old = PumpTempBasalEvidence(rawClockKey: "1a0b19110b13", startDate: oldStart,
            plannedDuration: 90 * 60, rateSteps: 80, deliveredSteps: 73, active: true)
        try store.ingestTempBasals([old], receivedAt: oldStart)

        let requests = WalnutReadRequest.requests(for: try observation().version).filter { $0 != .activeTempBasal }
        func inactive(at date: Date, pumpDate: Date? = nil,
                      finished: WalnutFinishedTempBasal? = nil) throws -> WalnutReadResult {
            try observation(at: date, pumpDate: pumpDate, completed: requests,
                inactiveStatusConfirmedAt: date, finishedTempBasal: finished)
        }
        try refresh(rig, inactive(at: first))
        try refresh(rig, inactive(at: now))
        let historical = try XCTUnwrap(store.snapshot.tempBasals.first { $0.key == old.key })
        XCTAssertNotNil(historical.estimatedEndDate)
        XCTAssertNil(historical.actualEndDate)
        XCTAssertEqual(rig.manager.lastSync, now)
        let oldEvent = try XCTUnwrap(store.snapshot.events.last)
        try rig.manager.confirmOnboarding()

        let pumpStart = now.addingTimeInterval(-7 * 3600)
        let enacted = expectation(description: "Local temporary basal confirmed")
        let command = try begin(rig, expected: .tempBasal(unitsPerHour: 1, duration: 1800)) {
            rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 1, for: 1800) { error in
                XCTAssertNil(error)
                enacted.fulfill()
            }
        }
        try XCTUnwrap(command.validatePreflight)(inactive(at: Date(), pumpDate: pumpStart))
        try command.beforeWrite()
        try command.writeCompleted()
        command.event(.accepted)
        finish(command, snapshot: try observation(tbrRate: 1, pumpDate: pumpStart))
        wait(for: [enacted], timeout: 2)
        let operation = try XCTUnwrap(store.snapshot.operations.last)
        let localKey = try XCTUnwrap(operation.historyKey)
        let localEventID = rig.manager.eventID(operation.id)
        XCTAssertEqual(operation.phase, .confirmed)

        var partial = try observation(tbrRate: 1, pumpDate: pumpStart.addingTimeInterval(60 + pumpClockShift),
            fullHistory: false, completed: [.version, .status, .profiles, .boluses, .tempBasals],
            includeActiveRegister: false, tempBasalElapsedMinutes: 1)
        partial.interruptedRead = .init(request: WalnutReadRequest.activeTempBasal.rawValue,
            stage: "reading", reason: "timeout", frames: 0, declared: nil, hasIncompleteFrame: hasIncompleteFrame)
        try refresh(rig, partial, expectingFailure: true)
        XCTAssertFalse(rig.manager.readContainsControlState(partial))
        XCTAssertNil(rig.manager.lastSync)
        XCTAssertNil(store.snapshot.tempBasals.first { $0.key == localKey }?.actualEndDate)
        XCTAssertNil(try XCTUnwrap(rig.delegate.reconciliations.last))
        XCTAssertThrowsError(try rig.manager.validateDelivery())
        XCTAssertEqual(rig.transport.executions.count, 1)
        XCTAssertEqual(store.snapshot.tempBasals.first { $0.key == old.key }, historical)

        var payload = [UInt8](repeating: 0, count: 28)
        payload[0] = 0x0B; payload[1] = 0xAA; payload[2] = 1
        payload.replaceSubrange(3..<9, with: clock(pumpStart))
        payload[15] = 1; payload[16] = 2; payload[18] = 40
        let pumpEnd = pumpStart.addingTimeInterval(1800)
        payload.replaceSubrange(20..<26, with: clock(pumpEnd))
        payload[26] = 20
        let terminal = try XCTUnwrap(WalnutFinishedTempBasal.decode(.init(type: 0xAA, commandID: 0xA3, payload: payload)))
        let full = try inactive(at: Date(), pumpDate: pumpEnd, finished: terminal)
        try refresh(rig, full)
        XCTAssertEqual(store.snapshot.tempBasals.first { $0.key == old.key }, historical)
        XCTAssertEqual(store.snapshot.events.first { $0.id == oldEvent.id }, oldEvent)
        XCTAssertEqual(store.snapshot.tempBasals.first { $0.key == localKey }?.finality, .completed)
        XCTAssertEqual(store.snapshot.tempBasals.first { $0.key == localKey }?.deliveredSteps, 20)
        XCTAssertEqual(store.snapshot.events.filter { $0.id == localEventID && !$0.isMutable }.count, 1)
        XCTAssertTrue(store.pendingEvents().isEmpty)

        XCTAssertEqual(rig.manager.lastSync, full.readAt)
        let bolus = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
        }
        try XCTUnwrap(bolus.validatePreflight)(full)
        try bolus.beforeWrite()
        XCTAssertNotNil(store.snapshot.operations.last?.sentAt)
    }

    func testProfileMismatchReturnsAnErrorAndRetainsThePreviousExpectedProfile() throws {
        let rig = try makeRig()
        let failed = expectation(description: "Mismatched profile rejected")
        let execution = try begin(rig, expected: .writeProfile(rates: Array(repeating: 1.25, count: 48))) {
            rig.manager.syncBasalRateSchedule(items: [RepeatingScheduleValue(startTime: 0, value: 1.25)]) { result in
                if case .success = result { XCTFail("ACK with mismatched readback cannot be success") }
                failed.fulfill()
            }
        }
        try execution.beforeWrite(); execution.event(.accepted); finish(execution, snapshot: try observation(profileRate: 1))
        wait(for: [failed], timeout: 2)
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.expectedProfileSteps, Array(repeating: 40, count: 48))
    }

    func testSelectingAChangedPumpProfileImportsTheFreshReadbackInsteadOfCachedRates() throws {
        let rig = try makeRig()
        XCTAssertEqual(rig.manager.snapshot?.profiles.first?.rates, Array(repeating: 1, count: 48))
        let done = expectation(description: "Fresh selected profile imported into Trio")
        let execution = try begin(rig, expected: .selectProfile(index: 0)) {
            rig.manager.selectProfile(index: 0) { error in XCTAssertNil(error); done.fulfill() }
        }
        try execution.beforeWrite(); execution.event(.accepted)
        finish(execution, snapshot: try observation(profileRate: 1.25))
        wait(for: [done], timeout: 2)
        let schedule = try XCTUnwrap(rig.delegate.requestedProfiles.last)
        XCTAssertEqual(schedule.items.map(\.value), Array(repeating: 1.25, count: 48))
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.expectedProfileSteps, Array(repeating: 50, count: 48))
        XCTAssertFalse(rig.manager.status.deliveryIsUncertain)
    }

    func testUncertainProfileSelectionRequiresTargetIndexAfterRestart() throws {
        let initial = try observation(activeProfileIndex: 0, profileIndices: [0, 1])
        let rig = try makeRig(initialObservation: initial)
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let execution = try begin(rig, expected: .selectProfile(index: 1)) {
            rig.manager.selectProfile(index: 1) { _ in }
        }
        try execution.beforeWrite()
        let operation = try XCTUnwrap(store.snapshot.operations.last { $0.kind == .profile })
        execution.completion(.failure(WalnutCommandFailure(kind: .unknown,
            underlyingError: WalnutConnectionError.cancelled, wasSent: true)))
        drain()
        try XCTUnwrap(rig.transport.reads.last).completion(.success(initial))
        drain()

        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)
    }

    func testLocalLimitsAreEffectiveBeforeSendingWithoutPretendingToWriteHardware() throws {
        let rig = try makeRig()
        let saved = expectation(description: "Local limits saved")
        rig.manager.syncDeliveryLimits(limits: DeliveryLimits(maximumBasalRate: LoopQuantity(unit: DoseEntry.unitsPerHour, doubleValue: 2),
                                                               maximumBolus: LoopQuantity(unit: .internationalUnit, doubleValue: 3))) { result in
            switch result {
            case .failure(let error): XCTFail("Limits failed: \(error)")
            case .success(let limits): XCTAssertEqual(limits.maximumBolus?.doubleValue(for: .internationalUnit), 3)
            }
            saved.fulfill()
        }
        wait(for: [saved], timeout: 2)
        XCTAssertTrue(rig.transport.executions.isEmpty)
        let denied = expectation(description: "Over-limit bolus rejected")
        rig.manager.enactBolus(decisionId: nil, units: 3.025, activationType: .automatic) { error in XCTAssertNotNil(error); denied.fulfill() }
        wait(for: [denied], timeout: 2)
        XCTAssertTrue(rig.transport.executions.isEmpty)
        XCTAssertEqual(rig.manager.effectiveMaximumBolus, 3)
    }

    func testAutomaticTempBasalNeedsReconciledHistoryBeforeCreatingAnIntent() throws {
        let firstRead = try observation(fullHistory: false, completed: [.version, .status, .profiles])
        let rig = try makeRig(onboard: false)
        try refresh(rig, firstRead, expectingFailure: true)
        XCTAssertThrowsError(try rig.manager.validateDelivery())
        XCTAssertNil(rig.manager.lastSync)
        XCTAssertFalse(rig.manager.status.deliveryIsUncertain)

        let denied = expectation(description: "Automatic TBR rejected before transport")
        rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 1, for: 1800) { error in
            XCTAssertNotNil(error)
            denied.fulfill()
        }
        wait(for: [denied], timeout: 2)
        XCTAssertTrue(rig.transport.executions.isEmpty)
        XCTAssertTrue(try XCTUnwrap(rig.manager.pumpStore).snapshot.operations.isEmpty)

        try refresh(rig, observation())
        _ = try begin(rig, expected: .tempBasal(unitsPerHour: 1, duration: 1800)) {
            rig.manager.enactTempBasal(unitsPerHour: 1, for: 1800, automatic: false) { _ in }
        }
    }

    func testAutomaticHistoryTimeoutRereadsWithoutRepeatingTheDecision() throws {
        for request in [WalnutReadRequest.finishedTempBasal, .tempBasals] {
            let rig = try makeRig()
            let store = try XCTUnwrap(rig.manager.pumpStore)
            let finished = expectation(description: "Automatic command stopped before write")
            let command: WalnutCommand = request == .finishedTempBasal ? .bolus(units: 0.1) :
                .tempBasal(unitsPerHour: 1.2, duration: 1800)
            let execution = try begin(rig, expected: command) {
                let didFinish: (PumpManagerError?) -> Void = { error in
                    XCTAssertNotNil(error)
                    finished.fulfill()
                }
                if command.isBolus {
                    rig.manager.enactBolus(decisionId: nil, units: 0.1, activationType: .automatic, completion: didFinish)
                } else {
                    rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 1.2, for: 1800, completion: didFinish)
                }
            }
            let reads = rig.transport.reads.count
            let timeout = WalnutDosingPreflightTimeout(request: request,
                cause: WalnutConnectionError.timeout("history"), permitsManualBolusReconnect: command.isBolus)
            execution.completion(.failure(WalnutCommandFailure(kind: .notSent, underlyingError: timeout, wasSent: false)))
            wait(for: [finished], timeout: 2)
            XCTAssertEqual(rig.transport.reads.count, reads + 1)
            XCTAssertEqual(rig.transport.executions.count, 1)
            XCTAssertEqual(store.snapshot.operations.last?.phase, .notSent)
            XCTAssertNil(store.snapshot.operations.last?.sentAt)
            XCTAssertTrue(store.snapshot.events.isEmpty)

            let fresh = try observation()
            try XCTUnwrap(rig.transport.reads.last).completion(.success(fresh))
            drain()
            drain()
            XCTAssertEqual(rig.manager.lastSync, fresh.readAt)
            XCTAssertEqual(rig.transport.executions.count, 1)
            XCTAssertEqual(store.snapshot.operations.count, 1)
        }
    }

    func testClosedLoopSMBCompletesOnlyAfterTrioSavesConfirmedHistory() throws {
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let completed = expectation(description: "Trio saved the confirmed SMB")
        var callbackInvoked = false
        let execution = try begin(rig, expected: .bolus(units: 0.1)) {
            rig.manager.enactBolus(decisionId: nil, units: 0.1, activationType: .automatic) { error in
                XCTAssertNil(error)
                callbackInvoked = true
                completed.fulfill()
            }
        }
        try execution.beforeWrite()
        execution.event(.accepted)
        drain()
        XCTAssertFalse(callbackInvoked)
        XCTAssertEqual(store.snapshot.operations.last?.phase, .accepted)

        execution.event(.completed(deliveredUnits: 0.1))
        finish(execution, snapshot: try observation(boluses: [bolus(requested: 4, delivered: 4)]), amount: 0.1)
        wait(for: [completed], timeout: 2)
        XCTAssertEqual(store.snapshot.operations.last?.phase, .confirmed)
        XCTAssertEqual(store.snapshot.operations.last?.confirmedSteps, 4)
        XCTAssertTrue(store.pendingEvents().isEmpty)
    }

    func testInvalidAmountsNeverReachTheControlTransport() throws {
        let rig = try makeRig()
        let done = expectation(description: "Invalid inputs rejected")
        done.expectedFulfillmentCount = 5
        for amount in [Double.nan, Double.infinity, -1, 0, 0.01] {
            rig.manager.enactBolus(decisionId: nil, units: amount, activationType: .automatic) { error in XCTAssertNotNil(error); done.fulfill() }
        }
        wait(for: [done], timeout: 2)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    func testOverlappingReadPublicationsKeepErrorsWithTheirOwnGeneration() throws {
        let rig = try makeRig()
        rig.delegate.holdsEventCompletions = true
        let firstRecord = try bolus(at: Date().addingTimeInterval(-120), requested: 40, delivered: 40)
        let secondRecord = try bolus(at: Date().addingTimeInterval(-60), requested: 40, delivered: 40)

        rig.manager.refresh()
        let firstGeneration = rig.manager.generation
        try XCTUnwrap(rig.transport.reads.last).completion(.success(observation(boluses: [firstRecord])))
        drain()
        XCTAssertEqual(rig.delegate.pendingEventCompletions.count, 1)

        rig.manager.refresh()
        let secondGeneration = rig.manager.generation
        try XCTUnwrap(rig.transport.reads.last).completion(.success(observation(boluses: [secondRecord, firstRecord])))
        drain()
        XCTAssertEqual(rig.delegate.pendingEventCompletions.count, 1)

        rig.delegate.pendingEventCompletions[0](nil)
        drain()
        XCTAssertEqual(rig.delegate.pendingEventCompletions.count, 2)
        XCTAssertNil(rig.manager.publicationError(for: firstGeneration))
        try XCTUnwrap(rig.delegate.pendingEventCompletions.dropFirst().first)(TestControlError.host)
        drain()
        XCTAssertNil(rig.manager.publicationError(for: firstGeneration))
        XCTAssertEqual(rig.manager.publicationError(for: secondGeneration) as? TestControlError, .host)
    }

    func testOptionalDiagnosticsDoNotBlockVerifiedDelivery() throws {
        let rig = try makeRig()
        let date = Date()
        let completed = WalnutReadRequest.requests(for: try observation().version).filter { $0 != .alarms && $0 != .refills }
        let control = try observation(at: date, completed: completed)
        try refresh(rig, control)
        XCTAssertEqual(rig.manager.lastSync, date)
        XCTAssertTrue(rig.manager.readIsComplete(control))
        XCTAssertNoThrow(try rig.manager.validateDelivery())
    }

    func testManualBolusReadsStaleStatusBeforePreparingACommand() throws {
        let rig = try makeRig()
        let stale = try observation(at: Date().addingTimeInterval(-130))
        rig.manager.locked { rig.manager.storedSnapshot = stale }
        let readCount = rig.transport.reads.count
        let execution = expectation(description: "Fresh read permits a single command intent")
        rig.transport.onExecute = { execution.fulfill() }
        rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
        XCTAssertTrue(rig.transport.executions.isEmpty)
        XCTAssertEqual(rig.transport.reads.count, readCount + 1)
        try XCTUnwrap(rig.transport.reads.last).completion(.success(observation()))
        wait(for: [execution], timeout: 2)
        XCTAssertEqual(rig.transport.executions.map(\.command), [.bolus(units: 1)])
        XCTAssertNil(rig.manager.pumpStore?.snapshot.pendingOperations.last?.sentAt)
    }

    func testPartialReadBlocksManualBolusAndAutomaticTBR() throws {
        for automatic in [false, true] {
            let rig = try makeRig()
            let partial = try observation(completed: [.version, .status, .profiles, .boluses, .tempBasals])
            try refresh(rig, partial, expectingFailure: true)
            if automatic {
                rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 1, for: 1800) { _ in }
            } else {
                rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
            }
            drain()
            XCTAssertTrue(rig.transport.executions.isEmpty, "automatic=\(automatic)")
        }
    }

    func testPublicationFailureBlocksManualBolusAndAutomaticTBR() throws {
        for automatic in [false, true] {
            let rig = try makeRig()
            rig.delegate.failure = TestControlError.host
            try refresh(rig, observation())
            if automatic {
                rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 1, for: 1800) { _ in }
            } else {
                rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
            }
            drain()
            XCTAssertTrue(rig.transport.executions.isEmpty, "automatic=\(automatic)")
        }
    }

    func testCancelCompletionWaitsForFinalEventRevisionSavedByTrio() throws {
        let rig = try makeRig()
        rig.delegate.holdsEventCompletions = true
        var callbackCount = 0
        let done = expectation(description: "Cancel completion only after final revision")
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .automatic) { _ in }
        }
        try execution.beforeWrite()
        execution.event(.accepted)
        execution.event(.progress(deliveredUnits: 0.3, extended: false))
        let cancel = try begin(rig, expected: .cancelBolus) {
            rig.manager.cancelBolus { result in
                if case .failure(let error) = result { XCTFail("Cancel failed: \(error)") }
                callbackCount += 1
                done.fulfill()
            }
        }
        try cancel.beforeWrite()
        cancel.event(.accepted)
        finish(cancel, snapshot: try observation(boluses: [bolus(requested: 40, delivered: 12)]), amount: 0.3)
        drain()

        rig.delegate.pendingEventCompletions[0](nil)
        drain()
        XCTAssertEqual(callbackCount, 0, "A progress revision must not complete cancellation")

        rig.delegate.pendingEventCompletions[1](nil)
        drain()
        wait(for: [done], timeout: 2)
        let event = try XCTUnwrap(rig.manager.pumpStore?.snapshot.events.first { $0.kind == .bolus })
        XCTAssertEqual(event.deliveredSteps, 12)
        XCTAssertTrue(rig.manager.pumpStore?.pendingEvents().isEmpty == true)
    }

    func testLateTempBasalReachesDelegateOnceAfterRestartWithRejectedReceipt() throws {
        let rig = try makeRig()
        let journal = try XCTUnwrap(rig.manager.pumpStore)
        let now = Date()
        let start = now.addingTimeInterval(-3600)
        let plan = PumpTempBasalEvidence(rawClockKey: "late-host", startDate: start,
            plannedDuration: 1800, rateSteps: 40)
        let end = start.addingTimeInterval(300)
        let final = PumpTempBasalEvidence(rawClockKey: plan.rawClockKey, startDate: start,
            plannedDuration: plan.plannedDuration, rateSteps: plan.rateSteps,
            deliveredSteps: 3, actualEndDate: end, finality: .cancelled)
        try journal.ingestTempBasals([plan], receivedAt: now)
        let id = try XCTUnwrap(journal.snapshot.historyEventIDs["tbr:\(plan.key)"])
        let raw = Data(id.utf8)
        XCTAssertTrue(journal.pendingEvents().isEmpty)
        XCTAssertFalse(rig.delegate.events.contains { $0.raw == raw })

        try journal.ingestTempBasals([final], receivedAt: now.addingTimeInterval(1))
        let pending = try XCTUnwrap(journal.pendingEvents().first { $0.event.id == id })
        rig.delegate.failure = TestControlError.host
        let rejected = expectation(description: "Host rejected the completed record")
        rig.manager.publishPendingEvents(requiring: pending.receipt) { error in
            XCTAssertNotNil(error)
            rejected.fulfill()
        }
        wait(for: [rejected], timeout: 2)
        XCTAssertEqual(journal.pendingEvents().map(\.receipt), [pending.receipt])
        XCTAssertEqual(rig.delegate.events.filter { $0.raw == raw }.count, 1)
        XCTAssertTrue(rig.transport.executions.isEmpty)

        let transport = ControlTransportSpy()
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState, transport: transport,
            credentials: rig.credentials, storeURL: rig.file))
        let recovered = try XCTUnwrap(restored.pumpStore)
        XCTAssertEqual(recovered.pendingEvents().map(\.receipt), [pending.receipt])
        let host = ControlDelegateSpy()
        restored.pumpManagerDelegate = host
        XCTAssertTrue(host.events.isEmpty)
        restored.delegateQueue = .main
        let accepted = expectation(description: "Host accepted the original receipt")
        restored.publishPendingEvents(requiring: pending.receipt) { error in
            XCTAssertNil(error)
            accepted.fulfill()
        }
        wait(for: [accepted], timeout: 2)
        XCTAssertTrue(recovered.pendingEvents().isEmpty)

        try recovered.ingestTempBasals([plan], receivedAt: now.addingTimeInterval(2))
        try recovered.ingestTempBasals([final], receivedAt: now.addingTimeInterval(3))
        let repeated = expectation(description: "Repeated read did not requeue the event")
        restored.publishPendingEvents { error in
            XCTAssertNil(error)
            repeated.fulfill()
        }
        wait(for: [repeated], timeout: 2)
        let matches = host.events.filter { $0.raw == raw }
        XCTAssertEqual(matches.count, 1)
        let dose = try XCTUnwrap(matches.first?.dose)
        XCTAssertEqual(dose.type, .tempBasal)
        XCTAssertEqual(dose.endDate.timeIntervalSince1970, end.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertFalse(dose.isMutable)
        XCTAssertTrue(recovered.pendingEvents().isEmpty)
        XCTAssertTrue(transport.reads.isEmpty)
        XCTAssertTrue(transport.executions.isEmpty)
    }

    func testHostRejectionKeepsAnEventAndReplayKeepsItsIdentity() throws {
        let rig = try makeRig()
        rig.delegate.failure = TestControlError.host
        let history = try observation(boluses: [bolus(requested: 40, delivered: 40)])
        try refresh(rig, history)
        let first = try XCTUnwrap(rig.delegate.events.last(where: { $0.dose?.type == .bolus }))
        XCTAssertFalse(try XCTUnwrap(rig.manager.pumpStore).pendingEvents().isEmpty)
        rig.delegate.failure = nil
        try refresh(rig, history)
        let second = try XCTUnwrap(rig.delegate.events.last(where: { $0.dose?.type == .bolus }))
        XCTAssertEqual(first.raw, second.raw)
        XCTAssertTrue(try XCTUnwrap(rig.manager.pumpStore).pendingEvents().isEmpty)
    }

    func testRestoredUnknownBolusRefusesCancelBolusWithoutTransportWriteAndPermitsSuspend() throws {
        let rig = try makeRig()
        let execution = try begin(rig, expected: .bolus(units: 1)) { rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .automatic) { _ in } }
        try execution.beforeWrite()
        let restoredTransport = ControlTransportSpy()
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState, transport: restoredTransport,
                                                    credentials: rig.credentials, storeURL: rig.file))
        restored.pumpManagerDelegate = rig.delegate; restored.delegateQueue = .main
        XCTAssertTrue(restored.pumpStore?.snapshot.hasUncertainDelivery == true)
        if case .noBolus = restored.status.bolusState { } else {
            XCTFail("Restored uncertain bolus has no live session")
        }
        let denied = expectation(description: "Restored cancelBolus refused without transport write")
        restored.cancelBolus { result in
            if case .success = result { XCTFail("Must not send 0x55/0x02 on a restored uncertain bolus") }
            denied.fulfill()
        }
        wait(for: [denied], timeout: 2)
        XCTAssertTrue(restoredTransport.executions.isEmpty)

        // Manual suspend remains available without retrying the bolus.
        let received = expectation(description: "Recovery suspend sent")
        restoredTransport.onExecute = { received.fulfill() }
        let done = expectation(description: "Recovery suspend completed")
        restored.suspendDelivery { error in XCTAssertNil(error); done.fulfill() }
        wait(for: [received], timeout: 2)
        let stop = try XCTUnwrap(restoredTransport.executions.last)
        XCTAssertEqual(stop.command, .suspend)
        try stop.beforeWrite(); stop.event(.accepted)
        finish(stop, snapshot: try observation(boluses: [bolus(requested: 40, delivered: 12)], suspended: true))
        wait(for: [done], timeout: 2)
        XCTAssertFalse(restoredTransport.executions.contains { $0.command.isBolus })
    }

    func testHeartbeatWaitsForTheHostDelegateQueue() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WalnutHeartbeatQueue-" + UUID().uuidString)
        folders.append(directory)
        let transport = ControlTransportSpy()
        let delegate = ControlDelegateSpy()
        let manager = WalnutPumpManager(
            transport: transport,
            credentials: ControlCredentials(),
            storeURL: directory.appendingPathComponent("pump.json")
        )
        manager.pumpManagerDelegate = delegate
        try manager.configure(serialNumber: "12345678", password: "001234")
        manager.setMustProvideBLEHeartbeat(true)
        let heartbeat = try XCTUnwrap(transport.heartbeats.last)

        heartbeat.heartbeat(Date())
        drain()
        XCTAssertEqual(delegate.heartbeatCount, 0)

        manager.delegateQueue = .main
        heartbeat.heartbeat(Date())
        drain()
        XCTAssertEqual(delegate.heartbeatCount, 1)
    }

    func testHeartbeatUsesCurrentCredentialsAndOnlyAnIncomingNotificationCallsTheDelegate() throws {
        let rig = try makeRig()
        rig.manager.setMustProvideBLEHeartbeat(true)
        let configured = try XCTUnwrap(rig.transport.heartbeats.last)
        XCTAssertEqual(configured.serial, "12345678")
        XCTAssertEqual(configured.minutes, 5)
        XCTAssertEqual(try configured.passwordProvider(), "001234")
        rig.credentials.password = "007890"
        XCTAssertEqual(try configured.passwordProvider(), "007890", "A reconnect must obtain current credentials")
        drain()
        XCTAssertEqual(rig.delegate.heartbeatCount, 0)
        configured.heartbeat(Date())
        drain()
        XCTAssertEqual(rig.delegate.heartbeatCount, 1)
        XCTAssertTrue(rig.transport.executions.isEmpty, "A heartbeat callback must not invent a dosing command")
        let raw = try PropertyListSerialization.data(fromPropertyList: rig.manager.rawState, format: .xml, options: 0)
        XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains("007890"))
    }

    func testHeartbeatRequestRoundsTheCGMIntervalAndRejectsStaleCallbacksAfterDisable() throws {
        let rig = try makeRig()
        for (interval, expected) in [(1.0,1), (61.0,2), (3600.0 * 24,255)] {
            rig.manager.setBLEHeartbeatRequest(.init(lastCGMReadingDate: Date(), expectedCGMReadingInterval: interval))
            XCTAssertEqual(rig.transport.heartbeats.last?.minutes, expected)
        }
        let former = try XCTUnwrap(rig.transport.heartbeats.last)
        former.heartbeat(Date()) // Enqueued delegate notification must also be invalidated.
        rig.manager.setBLEHeartbeatRequest(nil)
        XCTAssertNil(rig.transport.heartbeats.last?.minutes)
        former.heartbeat(Date()); former.error(TestControlError.link)
        drain()
        XCTAssertEqual(rig.delegate.heartbeatCount, 0)
        XCTAssertNil(rig.manager.lastError)
        for invalid in [0.0, -1, Double.nan, Double.infinity] {
            rig.manager.setBLEHeartbeatRequest(.init(lastCGMReadingDate: nil, expectedCGMReadingInterval: invalid))
            XCTAssertNil(rig.transport.heartbeats.last?.minutes)
        }
    }

    func testDeactivationDisablesHeartbeatAndClearsTheCredentialProvider() throws {
        let rig = try makeRig()
        rig.manager.setMustProvideBLEHeartbeat(true)
        let former = try XCTUnwrap(rig.transport.heartbeats.last)
        let done = expectation(description: "Manager deactivated")
        rig.manager.prepareForDeactivation { error in XCTAssertNil(error); done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertNil(rig.transport.heartbeats.last?.minutes)
        XCTAssertNil(try former.passwordProvider())
        former.heartbeat(Date()); former.error(TestControlError.link)
        drain()
        XCTAssertEqual(rig.delegate.heartbeatCount, 0)
        XCTAssertNil(rig.manager.lastError)
        XCTAssertGreaterThan(rig.transport.cancelCount, 0)
    }

    func testFreshMatchingPreflightAllowsTheCommandAndRecordsTheWriteOnlyAfterValidation() throws {
        let rig = try makeRig()
        let done = expectation(description: "Validated bolus accepted")
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .automatic) { error in XCTAssertNil(error); done.fulfill() }
        }
        let operation = try XCTUnwrap(rig.manager.pumpStore?.snapshot.pendingOperations.first { $0.kind == .bolus })
        let validator = try XCTUnwrap(execution.validatePreflight)
        try validator(observation(fullHistory: false, completed: execution.command.preflightRequests))
        XCTAssertEqual(rig.manager.pumpStore?.operation(operation.id)?.phase, .prepared)
        XCTAssertNil(rig.manager.pumpStore?.operation(operation.id)?.sentAt)
        try execution.beforeWrite()
        XCTAssertEqual(rig.manager.pumpStore?.operation(operation.id)?.phase, .transmissionStarted)
        execution.event(.accepted)
        drain()
        XCTAssertNil(rig.manager.pumpStore?.operation(operation.id)?.confirmedSteps)
        execution.event(.completed(deliveredUnits: 1))
        finish(execution, snapshot: try observation(boluses: [bolus(requested: 40, delivered: 40)]), amount: 1)
        wait(for: [done], timeout: 2)
        drain(); drain()
        XCTAssertEqual(rig.manager.pumpStore?.operation(operation.id)?.phase, .confirmed)
    }

    func testProviderChangeIsRevalidatedBeforePreflightAndWrite() throws {
        let rig = try makeRig()
        var schedule: BasalRateSchedule? = BasalRateSchedule(dailyItems: [
            RepeatingScheduleValue(startTime: 0, value: 1.0)
        ])
        rig.manager.trioBasalScheduleProvider = { schedule }
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
        }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let operation = try XCTUnwrap(store.snapshot.pendingOperations.first(where: { $0.kind == .bolus }))
        let validator = try XCTUnwrap(execution.validatePreflight)

        schedule = nil
        XCTAssertThrowsError(try validator(observation(fullHistory: false)))
        XCTAssertNil(store.snapshot.expectedProfileSteps)
        XCTAssertTrue(store.snapshot.historyIssues.contains { $0.kind == .profileUnknown })
        XCTAssertNil(store.operation(operation.id)?.sentAt)

        schedule = BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 0, value: 1.025)])
        XCTAssertThrowsError(try execution.beforeWrite())
        XCTAssertNil(store.operation(operation.id)?.sentAt)
        XCTAssertTrue(store.snapshot.historyIssues.contains {
            [.profileUnknown, .profileMismatch].contains($0.kind)
        })
        XCTAssertEqual(rig.transport.executions.count, 1)
    }

    func testNewExternalBolusInPreflightRejectsAnObsoleteAutomaticDecisionBeforeAnyWrite() throws {
        let rig = try makeRig()
        let done = expectation(description: "Obsolete automatic decision rejected")
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .automatic) { error in XCTAssertNotNil(error); done.fulfill() }
        }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let operation = try XCTUnwrap(store.snapshot.pendingOperations.first { $0.kind == .bolus })
        let revision = store.snapshot.decisionRevision
        let validator = try XCTUnwrap(execution.validatePreflight)
        let external = try bolus(at: Date().addingTimeInterval(-120), requested: 4, delivered: 4)
        let read = try observation(boluses: [external], fullHistory: false, completed: execution.command.preflightRequests)
        do { try validator(read); XCTFail("A new external bolus must invalidate the earlier automatic decision") }
        catch { execution.completion(.failure(WalnutCommandFailure(kind: .notSent, underlyingError: error, wasSent: false))) }
        wait(for: [done], timeout: 2); drain()
        XCTAssertNil(store.operation(operation.id)?.sentAt)
        XCTAssertEqual(store.operation(operation.id)?.phase, .notSent)
        XCTAssertGreaterThan(store.snapshot.decisionRevision, revision)
        XCTAssertTrue(store.snapshot.events.contains { $0.kind == .bolus && $0.deliveredSteps == 4 })
        XCTAssertFalse(store.snapshot.events.contains { $0.id.hasSuffix(":" + operation.id) })
        XCTAssertFalse(rig.manager.isExecuting)
        XCTAssertEqual(rig.transport.executions.count, 1)
    }

    func testIncompletePreflightCannotCrossTheDurableWriteBoundary() throws {
        let rig = try makeRig()
        let done = expectation(description: "Incomplete preflight rejected")
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .automatic) { error in XCTAssertNotNil(error); done.fulfill() }
        }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let operation = try XCTUnwrap(store.snapshot.pendingOperations.first { $0.kind == .bolus })
        let validator = try XCTUnwrap(execution.validatePreflight)
        do {
            try validator(observation(fullHistory: false, completed: [.version,.status,.profiles,.boluses]))
            XCTFail("Missing active/finished TBR readback cannot be treated as a complete preflight")
        } catch { execution.completion(.failure(WalnutCommandFailure(kind: .notSent, underlyingError: error, wasSent: false))) }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(store.operation(operation.id)?.phase, .notSent)
        XCTAssertNil(store.operation(operation.id)?.sentAt)
        XCTAssertFalse(store.snapshot.hasUncertainDelivery)
        XCTAssertEqual(rig.transport.executions.count, 1)
    }

    func testPreflightCannotReuseEarlierProfileWhenActiveProfileIsMissing() throws {
        let rig = try makeRig()
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .automatic) { _ in }
        }
        let validator = try XCTUnwrap(execution.validatePreflight)
        XCTAssertThrowsError(try validator(observation(fullHistory: false, includeProfile: false)))
        XCTAssertNil(rig.manager.pumpStore?.snapshot.pendingOperations.first?.sentAt)
    }

    func testManualBolusCannotCrossWriteBoundaryAfterLocalLimitWasLowered() throws {
        let rig = try makeRig()
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
        }
        try XCTUnwrap(execution.validatePreflight)(observation(fullHistory: false))
        let store = try XCTUnwrap(rig.manager.pumpStore)
        try store.setLocalLimits(maximumBolusSteps: 20, maximumBasalSteps: 200)
        XCTAssertThrowsError(try execution.beforeWrite())
        XCTAssertNil(store.snapshot.pendingOperations.first?.sentAt)
    }

    func testExternalBolusBetweenStandardEnactAndFirstByteInvalidatesTheSMB() throws {
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            (rig.manager as PumpManager).enactBolus(decisionId: nil, units: 1, activationType: .automatic) { _ in }
        }
        let external = try bolus(at: Date().addingTimeInterval(-120), requested: 4, delivered: 4)
        let newPicture = try observation(boluses: [external], fullHistory: false)
        XCTAssertThrowsError(try XCTUnwrap(execution.validatePreflight)(newPicture))
        XCTAssertThrowsError(try execution.beforeWrite())
        XCTAssertNil(store.snapshot.operations.last?.sentAt)
        XCTAssertFalse(store.snapshot.events.contains { $0.id == rig.manager.eventID(store.snapshot.operations.last!.id) })
    }

    private func ensure(_ rig: Rig, _ read: WalnutReadResult) throws {
        let done = expectation(description: "Standard ensure returned the committed read")
        (rig.manager as PumpManager).ensureCurrentPumpData { at in XCTAssertEqual(at, read.readAt); done.fulfill() }
        try XCTUnwrap(rig.transport.reads.last).completion(.success(read))
        wait(for: [done], timeout: 2)
    }

    func testFailedEnsureFollowedByBackgroundRecoveryCannotAuthorizeOldSMB() throws {
        for hadSuccessfulEnsure in [false, true] {
            let rig = try makeRig()
            let manager: PumpManager = rig.manager
            let store = try XCTUnwrap(rig.manager.pumpStore)
            if hadSuccessfulEnsure { try ensure(rig, observation()) }
            let failed = expectation(description: "Failed ensure returns nil")
            manager.ensureCurrentPumpData { at in XCTAssertNil(at); failed.fulfill() }
            try XCTUnwrap(rig.transport.reads.last).completion(.failure(TestControlError.link))
            wait(for: [failed], timeout: 2)
            let physical = try bolus(at: Date().addingTimeInterval(-120), requested: 3, delivered: 3)
            try refresh(rig, observation(boluses: [physical]))
            XCTAssertNotNil(rig.manager.lastSync)
            XCTAssertEqual(store.snapshot.events.filter { $0.kind == .bolus }.map(\.deliveredSteps), [3])
            let denied = expectation(description: "A background refresh is not the failed cycle's input")
            manager.enactBolus(decisionId: nil, units: 0.1, activationType: .automatic) { error in
                XCTAssertNotNil(error); denied.fulfill()
            }
            wait(for: [denied], timeout: 2)
            XCTAssertTrue(rig.transport.executions.isEmpty)
            XCTAssertTrue(store.snapshot.operations.isEmpty)
            try ensure(rig, observation(boluses: [physical]))
            let newDecision = try begin(rig, expected: .bolus(units: 0.1)) {
                manager.enactBolus(decisionId: nil, units: 0.1, activationType: .automatic) { _ in }
            }
            try newDecision.beforeWrite()
            XCTAssertEqual(store.snapshot.operations.map(\.phase), [.transmissionStarted])
        }
    }

    private func waitForPublishedGeneration(_ generation: Int, rig: Rig, signal: DispatchSemaphore,
                                            file: StaticString = #filePath, line: UInt = #line) {
        let deadline = DispatchTime.now() + 2
        while rig.manager.locked({ rig.manager.publishedReadReceipt?.generation }) != generation {
            if signal.wait(timeout: deadline) == .timedOut { break }
        }
        XCTAssertEqual(rig.manager.locked { rig.manager.publishedReadReceipt?.generation }, generation,
                       file: file, line: line)
    }

    func testClockOwnsItsStoreWhileWaitingForPostCancellationStatus() throws {
        for startingOnBench in [false, true] {
            let time = Date()
            let active = try observation(tbrRate: 1.5, pumpDate: time, tempBasalElapsedMinutes: 10,
                                         activeStart: time.addingTimeInterval(-600))
            let rig = try makeRig(initialObservation: active)
            let sink = RecoveryDelegateSpy()
            rig.delegate.stateDidUpdate = sink.pumpManagerDidUpdateState
            if startingOnBench {
                try rig.manager.startIsolatedBench()
                try refresh(rig, active)
            }
            let store = try XCTUnwrap(rig.manager.pumpStore)
            let identity = rig.manager.instanceID
            let zone = try XCTUnwrap(TimeZone(secondsFromGMT: TimeZone.current.secondsFromGMT(for: time) + 3600))
            let cancel = try begin(rig, expected: .cancelTempBasal) {
                rig.manager.synchronizeClock(to: time, timeZone: zone) { _ in }
            }
            try XCTUnwrap(cancel.validatePreflight)(active)
            try cancel.beforeWrite(); cancel.event(.accepted)
            let off = try observation(pumpDate: time)
            let verificationStarted = expectation(description: "Clock requested a fresh read after cancelling the old TBR")
            rig.transport.onRead = { verificationStarted.fulfill() }
            finish(cancel, snapshot: off)
            wait(for: [verificationStarted], timeout: 2)
            rig.transport.onRead = nil
            let verifyRead = try XCTUnwrap(rig.transport.reads.last)
            XCTAssertTrue(rig.manager.isReading)
            XCTAssertEqual(store.snapshot.operations.map(\.phase), [.confirmed])
            XCTAssertThrowsError(try startingOnBench ? rig.manager.finishIsolatedBench() : rig.manager.startIsolatedBench()) { error in
                XCTAssertEqual(error.localizedDescription, WalnutConnectionError.busy.localizedDescription)
            }
            XCTAssertEqual(rig.manager.instanceID, identity)
            XCTAssertTrue(rig.manager.pumpStore === store)
            XCTAssertTrue(rig.manager.isReading, "Store switch cannot interrupt the clock's verified continuation")
            verifyRead.completion(.success(try observation(pumpDate: time)))
            drain(); drain()
            if rig.manager.pumpStore !== store {
                XCTAssertFalse(rig.manager.pumpStore?.snapshot.operations.contains { $0.kind == .clock } == true)
                continue
            }
            let clock = try XCTUnwrap(rig.transport.executions.dropFirst().first)
            XCTAssertEqual(clock.command, .clock(date: time, timeZone: zone))
            XCTAssertEqual(store.snapshot.pendingOperations.map(\.kind), [.clock])
            clock.completion(.failure(WalnutCommandFailure(kind: .notSent, underlyingError: TestControlError.link, wasSent: false)))
            drain()
        }
    }

    func testDirectLoopKitClientWithoutAnyEnsureCanUseVerifiedNewBench() throws {
        let rig = try makeRig()
        let sink = RecoveryDelegateSpy()
        rig.delegate.stateDidUpdate = sink.pumpManagerDidUpdateState
        let origin = try XCTUnwrap(rig.manager.pumpStore)
        try rig.manager.startIsolatedBench()
        try refresh(rig, observation())
        let bench = try XCTUnwrap(rig.manager.pumpStore)
        XCTAssertFalse(origin === bench)
        let command = try begin(rig, expected: .bolus(units: 0.1)) {
            (rig.manager as PumpManager).enactBolus(decisionId: nil, units: 0.1, activationType: .automatic) { _ in }
        }
        try XCTUnwrap(command.validatePreflight)(observation())
        try command.beforeWrite()
        XCTAssertEqual(bench.snapshot.operations.map(\.phase), [.transmissionStarted])
        XCTAssertTrue(origin.snapshot.operations.isEmpty)
    }

    func testChangingBenchStoreOnSameLoopKitManagerRequiresANewSuccessfulEnsure() throws {
        for delayOldCallback in [false, true] {
            let rig = try makeRig()
            let manager: PumpManager = rig.manager
            let origin = try XCTUnwrap(rig.manager.pumpStore)
            let identity = rig.manager.instanceID
            let stateSink = RecoveryDelegateSpy()
            let signal = DispatchSemaphore(value: 0)
            rig.delegate.stateDidUpdate = stateSink.pumpManagerDidUpdateState
            rig.delegate.publicationReturned = { signal.signal() }
            let hostQueue = DispatchQueue(label: "walnut.test.bench-publications")
            rig.manager.delegateQueue = hostQueue
            try ensure(rig, observation())
            let oldCallback: XCTestExpectation? = delayOldCallback ? expectation(description: "Old ensure cannot authorize new store") : nil
            let sameTime = Date()
            if let oldCallback {
                manager.ensureCurrentPumpData { at in XCTAssertNil(at); oldCallback.fulfill() }
                let g1 = rig.manager.generation
                try XCTUnwrap(rig.transport.reads.last).completion(.success(observation(at: sameTime)))
                waitForPublishedGeneration(g1, rig: rig, signal: signal)
            }
            try rig.manager.startIsolatedBench()
            let bench = try XCTUnwrap(rig.manager.pumpStore)
            XCTAssertFalse(bench === origin)
            XCTAssertNotEqual(rig.manager.instanceID, identity)
            XCTAssertTrue(manager === rig.manager)
            XCTAssertTrue(bench.snapshot.operations.isEmpty)
            rig.manager.refresh()
            let g2 = rig.manager.generation
            try XCTUnwrap(rig.transport.reads.last).completion(.success(observation(at: sameTime)))
            waitForPublishedGeneration(g2, rig: rig, signal: signal)
            if let oldCallback { wait(for: [oldCallback], timeout: 2) }
            XCTAssertEqual(rig.manager.lastSync, sameTime)
            let denied = expectation(description: "Origin decision cannot send automated bolus to bench")
            let count = rig.transport.executions.count
            manager.enactBolus(decisionId: nil, units: 0.1, activationType: .automatic) { error in
                XCTAssertNotNil(error); denied.fulfill()
            }
            let unexpected = rig.transport.executions.dropFirst(count)
            XCTAssertTrue(unexpected.isEmpty)
            XCTAssertTrue(bench.snapshot.operations.isEmpty)
            // Complete the spy if testing an older driver that incorrectly queued a command.
            if let queued = unexpected.first {
                queued.completion(.failure(WalnutCommandFailure(kind: .notSent,
                    underlyingError: TestControlError.link, wasSent: false)))
            }
            wait(for: [denied], timeout: 2)
            guard unexpected.isEmpty else { continue }
            try ensure(rig, observation())
            let allowed = try begin(rig, expected: .bolus(units: 0.1)) {
                manager.enactBolus(decisionId: nil, units: 0.1, activationType: .automatic) { _ in }
            }
            try allowed.beforeWrite()
            XCTAssertEqual(bench.snapshot.pendingOperations.map(\.kind), [.bolus])
            XCTAssertNotNil(bench.snapshot.pendingOperations.first?.sentAt)
            XCTAssertTrue(origin.snapshot.operations.isEmpty)
        }
    }

    func testOlderEnsureCallbackWithIdenticalTimestampCannotAdoptAnotherGenerationsFacts() throws {
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        try ensure(rig, observation())
        XCTAssertTrue(Thread.isMainThread)
        let signal = DispatchSemaphore(value: 0)
        rig.delegate.publicationReturned = { signal.signal() }
        let hostQueue = DispatchQueue(label: "walnut.test.duplicate-read-time")
        rig.manager.delegateQueue = hostQueue
        let date = Date()
        let original = try observation(at: date)
        let external = try bolus(at: date.addingTimeInterval(-120), requested: 5, delivered: 5)
        let replacement = try observation(at: date, boluses: [external])
        let first = expectation(description: "Earlier ensure does not receive later facts")
        let manager: PumpManager = rig.manager
        manager.ensureCurrentPumpData { at in XCTAssertNil(at); first.fulfill() }
        let g1 = rig.manager.generation
        try XCTUnwrap(rig.transport.reads.last).completion(.success(original))
        waitForPublishedGeneration(g1, rig: rig, signal: signal)
        let before = store.snapshot.decisionRevision
        // Both real publication callbacks run while this test occupies the main thread.
        // On return to its run loop, G1's application callback sees G2 already committed.
        rig.manager.refresh()
        try XCTUnwrap(rig.transport.reads.last).completion(.success(replacement))
        waitForPublishedGeneration(g1 + 1, rig: rig, signal: signal)
        XCTAssertGreaterThan(store.snapshot.decisionRevision, before)
        XCTAssertEqual(store.snapshot.events.filter { $0.kind == .bolus }.map(\.deliveredSteps), [5])
        wait(for: [first], timeout: 2)
        let denied = expectation(description: "Older callback did not renew automated delivery")
        manager.enactBolus(decisionId: nil, units: 0.1, activationType: .automatic) { error in
            XCTAssertNotNil(error); denied.fulfill()
        }
        wait(for: [denied], timeout: 2)
        XCTAssertTrue(rig.transport.executions.isEmpty)
        XCTAssertTrue(store.snapshot.operations.isEmpty)
    }

    func testExpectedReplacementOfRunningTempBasalAllowsSMBUnlessIndependentBolusIntervenes() throws {
        for external in [false, true] {
            let time = Date()
            let oldStart = time.addingTimeInterval(-600)
            let active = try observation(at: time, tbrRate: 1, duration: 30, tempBasalElapsedMinutes: 10, activeStart: oldStart)
            let rig = try makeRig(initialObservation: active)
            let store = try XCTUnwrap(rig.manager.pumpStore)
            try ensure(rig, active)
            let old = try XCTUnwrap(store.snapshot.events.first { $0.kind == .tempBasal })
            let revision = store.snapshot.decisionRevision
            let done = expectation(description: "Replacement saved to host")
            let replacement = try begin(rig, expected: .tempBasal(unitsPerHour: 1.5, duration: 1800)) {
                (rig.manager as PumpManager).enactTempBasal(decisionId: nil, unitsPerHour: 1.5, for: 1800) { error in
                    XCTAssertNil(error); done.fulfill()
                }
            }
            try replacement.beforeWrite(); replacement.event(.accepted)
            let newStart = Date()
            finish(replacement, snapshot: try observation(at: newStart, tbrRate: 1.5, activeStart: newStart))
            wait(for: [done], timeout: 2)
            let ordered = store.snapshot.events.filter { $0.kind == .tempBasal }.sorted { $0.startDate < $1.startDate }
            XCTAssertEqual(ordered.count, 2)
            XCTAssertEqual(ordered.first?.id, old.id)
            XCTAssertEqual(ordered.first?.endDate, ordered.last?.startDate)
            XCTAssertNil(ordered.first?.deliveredSteps)
            XCTAssertEqual(store.snapshot.decisionRevision, revision)
            let manager: PumpManager = rig.manager
            if external {
                let physical = try bolus(at: time.addingTimeInterval(-120), requested: 4, delivered: 4)
                try refresh(rig, observation(boluses: [physical], tbrRate: 1.5, activeStart: newStart))
                XCTAssertGreaterThan(store.snapshot.decisionRevision, revision)
                let stopped = expectation(description: "Independent bolus invalidated this cycle")
                manager.enactBolus(decisionId: nil, units: 0.1, activationType: .automatic) { error in XCTAssertNotNil(error); stopped.fulfill() }
                wait(for: [stopped], timeout: 2)
                XCTAssertEqual(rig.transport.executions.map(\.command), [.tempBasal(unitsPerHour: 1.5, duration: 1800)])
            } else {
                let smb = try begin(rig, expected: .bolus(units: 0.1)) {
                    manager.enactBolus(decisionId: nil, units: 0.1, activationType: .automatic) { _ in }
                }
                try smb.beforeWrite()
                XCTAssertNotNil(store.snapshot.operations.last?.sentAt)
                XCTAssertEqual(rig.transport.executions.map(\.command), [.tempBasal(unitsPerHour: 1.5, duration: 1800), .bolus(units: 0.1)])
            }
        }
    }

    func testAutomaticBolusMustUseFactsFromLastStandardEnsure() throws {
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let manager: PumpManager = rig.manager
        try ensure(rig, observation())
        let since = store.snapshot.decisionRevision
        let external = try bolus(at: Date().addingTimeInterval(-120), requested: 4, delivered: 4)
        try refresh(rig, observation(boluses: [external]))
        XCTAssertGreaterThan(store.snapshot.decisionRevision, since)
        XCTAssertEqual(store.snapshot.events.filter { $0.kind == .bolus }.map(\.deliveredSteps), [4])
        XCTAssertTrue(store.pendingEvents().isEmpty)
        let denied = expectation(description: "Earlier decision may not send an SMB")
        manager.enactBolus(decisionId: nil, units: 0.1, activationType: .automatic) { error in
            XCTAssertNotNil(error); denied.fulfill()
        }
        wait(for: [denied], timeout: 2)
        XCTAssertTrue(rig.transport.executions.isEmpty)
        XCTAssertTrue(store.snapshot.operations.isEmpty)
        try ensure(rig, observation(boluses: [external]))
        let accepted = expectation(description: "New decision saved its own SMB after terminal readback")
        let send = try begin(rig, expected: .bolus(units: 0.1)) {
            manager.enactBolus(decisionId: nil, units: 0.1, activationType: .automatic) { error in
                XCTAssertNil(error); accepted.fulfill()
            }
        }
        try send.beforeWrite(); send.event(.accepted); send.event(.completed(deliveredUnits: 0.1))
        finish(send, snapshot: try observation(boluses: [bolus(requested: 4, delivered: 4), external]), amount: 0.1)
        wait(for: [accepted], timeout: 2)
        XCTAssertEqual(store.snapshot.operations.map(\.confirmedSteps), [4])
        XCTAssertEqual(rig.transport.executions.count, 1)
    }

    func testTrioManualBolusDistinguishesLostResponseFromRejectionAndPreflightFailure() throws {
        for kind in [WalnutCommandFailure.Kind.unknown, .rejected, .notSent] {
            let rig = try makeRig()
            let answered = expectation(description: "LoopKit receives one outcome")
            answered.assertForOverFulfill = true
            let execution = try begin(rig, expected: .bolus(units: 1)) {
                (rig.manager as PumpManager).enactBolus(decisionId: nil, units: 1,
                                                       activationType: .manualRecommendationAccepted) { error in
                    XCTAssertNotNil(error)
                    if case .some(.uncertainDelivery) = error {
                        XCTAssertEqual(kind, .unknown)
                    } else {
                        XCTAssertNotEqual(kind, .unknown)
                    }
                    answered.fulfill()
                }
            }
            if kind != .notSent { try execution.beforeWrite() }
            execution.completion(.failure(WalnutCommandFailure(kind: kind, underlyingError: TestControlError.link,
                                                               wasSent: kind != .notSent)))
            wait(for: [answered], timeout: 2)
            XCTAssertEqual(rig.transport.executions.filter { $0.command.isBolus }.count, 1)
        }
    }

    func testStandardBolusAfterLostResponseAndReopenCannotWriteTwice() throws {
        // Inject a lost BOLUS response. JSONL 5–8 is an actual lost TBR response;
        // the only failed bolus in the capture (1027–1028) never reached the radio.
        let rig = try makeRig()
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            (rig.manager as PumpManager).enactBolus(decisionId: nil, units: 1, activationType: .automatic) { _ in }
        }
        try execution.beforeWrite()
        let original = try XCTUnwrap(rig.manager.pumpStore?.snapshot.pendingOperations.first)
        execution.completion(.failure(WalnutCommandFailure(kind: .unknown, underlyingError: TestControlError.link, wasSent: true)))
        drain()
        let link = ControlTransportSpy()
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState, transport: link,
                                                       credentials: rig.credentials, storeURL: rig.file))
        restored.pumpManagerDelegate = rig.delegate; restored.delegateQueue = .main
        let store = try XCTUnwrap(restored.pumpStore)
        let failed = expectation(description: "Unresolved dose withheld after restart")
        (restored as PumpManager).enactBolus(decisionId: nil, units: 1, activationType: .automatic) { error in
            XCTAssertNotNil(error); failed.fulfill()
        }
        wait(for: [failed], timeout: 2)
        XCTAssertTrue(link.executions.isEmpty)
        XCTAssertEqual(rig.transport.executions.filter { $0.command.isBolus }.count, 1)
        XCTAssertEqual(store.snapshot.pendingOperations.map(\.id), [original.id])
        XCTAssertEqual(store.operation(original.id)?.sentAt, original.sentAt)
        XCTAssertNil(store.operation(original.id)?.confirmedSteps)
        XCTAssertTrue(store.snapshot.events.isEmpty)
    }

    func testPreflightWindowOfTenOverlappingRecordsDoesNotBlockAPumpHoldingOneHundred() throws {
        let rig = try makeRig()
        let date = Date()
        let history = try (1...100).map { index in
            try bolus(at: date.addingTimeInterval(-Double(index) * 60), requested: 4, delivered: 4)
        }
        try refresh(rig, observation(boluses: history))
        let store = try XCTUnwrap(rig.manager.pumpStore)
        XCTAssertEqual(store.snapshot.boluses.count, 100)
        let accepted = expectation(description: "Normal recent-history window allows the next bolus")
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .automatic) { error in XCTAssertNil(error); accepted.fulfill() }
        }
        let operation = try XCTUnwrap(store.snapshot.pendingOperations.first { $0.kind == .bolus })
        let validator = try XCTUnwrap(execution.validatePreflight)
        let recent = try observation(boluses: Array(history.prefix(10)), fullHistory: false,
                                     completed: execution.command.preflightRequests, declaredBolusCount: 100)
        try validator(recent)
        XCTAssertFalse(store.snapshot.historyIssues.contains { $0.kind == .incompleteHistory || $0.kind == .missingHistoryOverlap })
        XCTAssertEqual(store.operation(operation.id)?.phase, .prepared)
        try execution.beforeWrite(); execution.event(.accepted)
        drain()
        XCTAssertNil(rig.manager.pumpStore?.operation(operation.id)?.confirmedSteps)
        execution.event(.completed(deliveredUnits: 1))
        finish(execution, snapshot: try observation(boluses: [bolus(requested: 40, delivered: 40)] + history), amount: 1)
        wait(for: [accepted], timeout: 2)
        drain(); drain()
        XCTAssertEqual(store.operation(operation.id)?.phase, .confirmed)
        XCTAssertEqual(store.snapshot.boluses.count, 101)
    }

    func testAsyncDeleteWaitsForActiveCommandAndJoinsConcurrentCallers() throws {
        let rig = try makeRig()
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
        }
        let done = expectation(description: "Both callers return after a single host removal")
        done.expectedFulfillmentCount = 2
        for _ in 0..<2 {
            Task {
                await rig.manager.delete()
                XCTAssertTrue(rig.manager.deactivated)
                XCTAssertEqual(rig.delegate.deactivationCount, 1)
                done.fulfill()
            }
        }
        let busy = expectation(description: "Interactive removal still reports busy")
        rig.manager.deactivate { error in
            guard case .some(WalnutConnectionError.busy) = error else { return XCTFail("Expected busy") }
            busy.fulfill()
        }
        wait(for: [busy], timeout: 2)
        drain()
        XCTAssertFalse(rig.manager.deactivated)
        XCTAssertEqual(rig.delegate.deactivationCount, 0)
        execution.completion(.failure(WalnutCommandFailure(kind: .notSent,
            underlyingError: WalnutConnectionError.cancelled, wasSent: false)))
        wait(for: [done], timeout: 3)
        XCTAssertEqual(rig.delegate.deactivationCount, 1)
        XCTAssertNil(rig.transport.heartbeats.last?.minutes)
    }

    func testDeferredDeletionSurvivesRejectedFinalPublicationAndReplaysOnce() throws {
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let command = expectation(description: "SMB reports a failed host receipt")
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .automatic) { error in
                guard case .some(.uncertainDelivery) = error else {
                    return XCTFail("Missing uncertain delivery after a failed receipt")
                }
                command.fulfill()
            }
        }
        try execution.beforeWrite()
        execution.event(.accepted)
        drain()
        drain()
        rig.delegate.holdsEventCompletions = true
        execution.event(.completed(deliveredUnits: 1))
        finish(execution, snapshot: try observation(boluses: [bolus(requested: 40, delivered: 40)]), amount: 1)
        drain()
        drain()
        let pending = try XCTUnwrap(store.pendingEvents().first { $0.event.kind == .bolus })
        XCTAssertFalse(pending.event.isMutable)
        XCTAssertEqual(pending.event.deliveredSteps, 40)
        let reject = try XCTUnwrap(rig.delegate.pendingEventCompletions.first)
        let waiting = expectation(description: "Both deferred removals receive the host error")
        waiting.expectedFulfillmentCount = 2
        var replies = 0
        for _ in 0..<2 {
            rig.manager.requestDeletion { error in
                XCTAssertEqual(error as? TestControlError, .host)
                replies += 1
                waiting.fulfill()
            }
        }
        drain()
        XCTAssertEqual(replies, 0)
        XCTAssertFalse(rig.manager.deactivated)
        reject(TestControlError.host)
        wait(for: [command, waiting], timeout: 3)
        XCTAssertEqual(replies, 2)
        XCTAssertEqual(rig.delegate.deactivationCount, 0)
        XCTAssertFalse(rig.manager.deactivated)
        XCTAssertNotNil(rig.credentials.password)
        XCTAssertTrue(store.pendingEvents().contains(pending))

        rig.delegate.holdsEventCompletions = false
        let replayed = expectation(description: "Host acknowledged the same final revision")
        rig.manager.publishPendingEvents(requiring: pending.receipt) { error in
            XCTAssertNil(error)
            replayed.fulfill()
        }
        wait(for: [replayed], timeout: 2)
        XCTAssertTrue(store.pendingEvents().isEmpty)
        XCTAssertEqual(store.snapshot.events.filter { $0.id == pending.event.id }, [pending.event])
        XCTAssertEqual(rig.transport.executions.count, 1)
        XCTAssertEqual(replies, 2)
    }

    func testAsyncDeleteKeepsConnectionWhenSentCommandHasUnknownOutcome() throws {
        let rig = try makeRig()
        let execution = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .automatic) { _ in }
        }
        try execution.beforeWrite()
        let done = expectation(description: "Removal refused until history is reconciled")
        Task {
            await rig.manager.delete()
            done.fulfill()
        }
        drain()
        execution.completion(.failure(WalnutCommandFailure(kind: .unknown,
            underlyingError: TestControlError.link, wasSent: true)))
        wait(for: [done], timeout: 3)
        XCTAssertFalse(rig.manager.deactivated)
        XCTAssertEqual(rig.delegate.deactivationCount, 0)
        XCTAssertTrue(try XCTUnwrap(rig.manager.pumpStore).snapshot.hasUncertainDelivery)
    }

    func testDeactivateAndCommandStartAreAtomic() throws {
        let rig = try makeRig()
        let bolusDone = expectation(description: "Concurrent bolus invocation returned")
        let deactivateDone = expectation(description: "Concurrent deactivation settled")
        var deactivationError: Error?
        DispatchQueue.global().async {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
            bolusDone.fulfill()
        }
        DispatchQueue.global().async {
            rig.manager.deactivate { error in
                deactivationError = error
                deactivateDone.fulfill()
            }
        }
        wait(for: [bolusDone, deactivateDone], timeout: 3)
        if rig.manager.deactivated {
            XCTAssertNil(deactivationError)
            XCTAssertTrue(rig.transport.executions.isEmpty)
        } else {
            guard case .some(WalnutConnectionError.busy) = deactivationError else {
                return XCTFail("Expected busy deactivation, got \(String(describing: deactivationError))")
            }
            XCTAssertEqual(rig.transport.executions.count, 1)
        }
    }

    func testKeychainFailureAllowsRetryAndOnlyOneSuccessfulHostDeactivation() throws {
        let rig = try makeRig()
        rig.credentials.deletionError = TestControlError.host
        let failed = expectation(description: "First deletion fails")
        rig.manager.deactivate { error in
            XCTAssertNotNil(error)
            failed.fulfill()
        }
        wait(for: [failed], timeout: 2)
        XCTAssertFalse(rig.manager.deactivated)
        XCTAssertEqual(rig.delegate.deactivationCount, 0)

        let removed = expectation(description: "Retry succeeds")
        rig.manager.deactivate { error in
            XCTAssertNil(error)
            removed.fulfill()
        }
        wait(for: [removed], timeout: 2)
        XCTAssertTrue(rig.manager.deactivated)
        XCTAssertEqual(rig.delegate.deactivationCount, 1)

        let repeated = expectation(description: "Repeated removal is idempotent")
        rig.manager.deactivate { error in
            XCTAssertNil(error)
            repeated.fulfill()
        }
        wait(for: [repeated], timeout: 2)
        XCTAssertEqual(rig.delegate.deactivationCount, 1)
    }

    func testQueuedHostCallbacksAreDroppedAfterDeactivation() throws {
        let rig = try makeRig()
        let store = try XCTUnwrap(rig.manager.pumpStore)
        try store.publish(.init(id: "deactivation-event", kind: .bolus, startDate: Date(), endDate: Date(),
                                valueSteps: 40, deliveredSteps: 40))
        rig.delegate.reconciliations.removeAll()
        rig.delegate.stateUpdates = 0
        let hostQueue = DispatchQueue(label: "Walnut.deactivation.review")
        hostQueue.suspend()
        rig.manager.delegateQueue = hostQueue
        let removed = expectation(description: "Deactivation finishes after queued callbacks")
        rig.manager.deactivate { error in
            XCTAssertNil(error)
            removed.fulfill()
        }
        let duplicate = expectation(description: "Removal still in flight")
        rig.manager.deactivate { error in
            guard case .some(WalnutConnectionError.busy) = error else {
                XCTFail("Expected busy deactivation, got \(String(describing: error))")
                duplicate.fulfill()
                return
            }
            duplicate.fulfill()
        }
        hostQueue.resume()
        wait(for: [removed, duplicate], timeout: 2)
        XCTAssertTrue(rig.delegate.reconciliations.isEmpty)
        XCTAssertEqual(rig.delegate.stateUpdates, 0)
        XCTAssertEqual(rig.delegate.deactivationCount, 1)
        XCTAssertFalse(store.pendingEvents().isEmpty)
    }

    func testLastSyncRequiresFreshVerificationAfterDisconnectAndRestore() throws {
        let rig = try makeRig()
        XCTAssertNotNil(rig.manager.lastSync)
        rig.manager.disconnect()
        XCTAssertNil(rig.manager.lastSync)
        let transport = ControlTransportSpy()
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState, transport: transport,
                                                      credentials: rig.credentials, storeURL: rig.file))
        XCTAssertNil(restored.lastSync)
        restored.delegateQueue = .main
        restored.pumpManagerDelegate = rig.delegate
        let read = expectation(description: "Restored pump read is verified")
        restored.refresh { _ in read.fulfill() }
        try XCTUnwrap(transport.reads.last).completion(.success(observation()))
        wait(for: [read], timeout: 2)
        XCTAssertNotNil(restored.lastSync)
    }

    func testStaleCancellationIDCannotCancelTheNextBolus() throws {
        let rig = try makeRig()
        let first = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
        }
        let firstID = try XCTUnwrap(rig.manager.pumpStore?.snapshot.operations.last(where: { $0.kind == .bolus })?.id)
        try first.beforeWrite()
        first.event(.accepted)
        finish(first, snapshot: try observation(boluses: [bolus(requested: 40, delivered: 40)]), amount: 1)
        drain(); drain()
        XCTAssertEqual(rig.manager.pumpStore?.operation(firstID)?.phase, .confirmed)

        _ = try begin(rig, expected: .bolus(units: 0.5)) {
            rig.manager.enactBolus(decisionId: nil, units: 0.5, activationType: .manualRecommendationAccepted) { _ in }
        }
        let secondID = try XCTUnwrap(rig.manager.pumpStore?.snapshot.pendingOperations.last(where: { $0.kind == .bolus })?.id)
        XCTAssertNotEqual(firstID, secondID)
        let denied = expectation(description: "Old confirmation cannot cancel the replacement bolus")
        rig.manager.cancelBolus(operationID: firstID) { result in
            if case .success = result { XCTFail("A stale cancellation must not succeed") }
            denied.fulfill()
        }
        wait(for: [denied], timeout: 2)
        XCTAssertEqual(rig.transport.executions.count, 2)
        XCTAssertFalse(rig.transport.executions.contains { $0.command == .cancelBolus })
        XCTAssertEqual(rig.manager.pumpStore?.snapshot.pendingOperations.last(where: { $0.kind == .bolus })?.id, secondID)
    }

    func testLateHistoryCompletionAfterDeactivationCannotNotifyHost() throws {
        let rig = try makeRig()
        rig.delegate.holdsEventCompletions = true
        rig.manager.refresh()
        try XCTUnwrap(rig.transport.reads.last).completion(.success(observation(boluses: [bolus(requested: 40, delivered: 40)])))
        drain(); drain()
        let completion = try XCTUnwrap(rig.delegate.pendingEventCompletions.first)
        let stateUpdates = rig.delegate.stateUpdates
        let reconciliationCalls = rig.delegate.reconciliations.count

        let removed = expectation(description: "Manager deactivated")
        rig.manager.deactivate { error in XCTAssertNil(error); removed.fulfill() }
        wait(for: [removed], timeout: 2)
        completion(nil)
        drain(); drain()

        XCTAssertEqual(rig.delegate.stateUpdates, stateUpdates)
        XCTAssertEqual(rig.delegate.reconciliations.count, reconciliationCalls)
        XCTAssertFalse(rig.manager.pumpStore?.pendingEvents().isEmpty == true)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    func testControlSnapshotReturnsCommandsAndVerificationTogether() throws {
        let rig = try makeRig()
        _ = try begin(rig, expected: .bolus(units: 1)) {
            rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
        }
        let snapshot = rig.manager.controlSnapshot
        XCTAssertTrue(snapshot.configurationVerified)
        XCTAssertEqual(Array(snapshot.commands.values), [.bolus(units: 1)])
        XCTAssertTrue(snapshot.commands.allSatisfy { $0.value.isBolus })
    }

    func testAdapterKeepsTheFirstBolusWhenMinutePositionMoves() throws {
        let rig = try makeRig()
        let firstRead = Date().addingTimeInterval(2)
        let minute = Date(timeIntervalSince1970: floor(firstRead.timeIntervalSince1970 / 60) * 60)
        try refresh(rig, observation(at: firstRead, boluses: [
            bolus(at: minute, position: 59, requested: 40, delivered: 40)
        ]))
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let firstID = try XCTUnwrap(store.snapshot.events.first?.id)
        try refresh(rig, observation(at: firstRead.addingTimeInterval(40), boluses: [
            bolus(at: minute, position: 59, requested: 40, delivered: 12),
            bolus(at: minute, position: 58, requested: 40, delivered: 40)
        ]))
        XCTAssertEqual(store.snapshot.events.map(\.deliveredSteps), [40, 12])
        XCTAssertEqual(store.snapshot.events.first?.id, firstID)
        XCTAssertFalse(store.snapshot.historyIssues.contains { $0.kind == .regressedDelivery })
    }

    func testIngestBatchesDiskWritesWithReconcilePicture() throws {
        let rig = try makeRig()
        let firstRead = Date().addingTimeInterval(2)
        let minute = Date(timeIntervalSince1970: floor(firstRead.timeIntervalSince1970 / 60) * 60)
        try refresh(rig, observation(at: firstRead))
        var writes = 0
        let instrumented = try PumpStore(file: rig.file, deviceID: rig.manager.instanceID.uuidString,
                                         requireExisting: true, faultInjector: { stage in
            if stage == .beforeWrite { writes += 1 }
        })
        rig.manager.pumpStore = instrumented
        let obs = try observation(at: firstRead.addingTimeInterval(5),
                                  boluses: [bolus(at: minute, position: 59, requested: 20, delivered: 20)],
                                  tbrRate: 0.3, duration: 30, pumpDate: minute.addingTimeInterval(30))
        try rig.manager.ingest(obs)
        XCTAssertLessThanOrEqual(writes, 2, "Expected batched ingest disk writes (<= 2), got \(writes)")
    }

    func testCommandReplyTimeoutStartsAfterBeforeWrite() throws {
        let command = WalnutCommand.tempBasal(unitsPerHour: 0.3, duration: 1800)
        let finished = expectation(description: "Command succeeds without pre-write timeout")
        var receivedResult: Result<WalnutReadResult, Error>?
        let operation = WalnutBLEOperation(command: command, beforeWrite: {
            Thread.sleep(forTimeInterval: 0.30)
        }, event: { _ in }, completion: { _ in })
        let connection = WalnutBLEConnection(queue: .main, serial: "12345678", password: nil,
                                             progress: { _ in }, operation: operation) { result in
            receivedResult = result
            finished.fulfill()
        }
        connection.commandReplyTimeoutOverride = 0.25
        defer { connection.stop(with: WalnutConnectionError.cancelled) }
        var sentPacket = false
        let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil, capacity: { 64 }, isReady: { true }, write: { _ in
            sentPacket = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                connection.receivedControl(.accepted)
            }
        })
        try connection.beginCommand(preflight: observation(), writingTo: endpoint)
        XCTAssertTrue(sentPacket)
        let runLoopUntil = Date().addingTimeInterval(0.15)
        RunLoop.main.run(until: runLoopUntil)
        XCTAssertNil(receivedResult, "Command must not fail before the post-write reply window expires")
        // Verify timeout did not fire; clean up before postflight BLE requests.
        connection.stop(with: WalnutConnectionError.cancelled)
        wait(for: [finished], timeout: 1.0)
        XCTAssertTrue(operation.accepted)
    }
}

private enum TestControlError: Error, Equatable { case link, host }
private final class ControlTransportSpy: WalnutPreflightTransport, WalnutHeartbeatTransport {
    struct Read { let completion: (Result<WalnutReadResult, Error>) -> Void }
    struct Execution {
        let serial: String, password: String?
        let command: WalnutCommand
        let validatePreflight: ((WalnutReadResult) throws -> Void)?
        let beforeWrite: () throws -> Void
        let writeCompleted: () throws -> Void
        let event: (WalnutCommandObservation) -> Void
        let completion: (Result<WalnutCommandResult, Error>) -> Void
    }
    struct Heartbeat {
        let serial: String, minutes: Int?
        let passwordProvider: () throws -> String?
        let heartbeat: (Date) -> Void
        let error: (Error) -> Void
    }
    var reads: [Read] = [], executions: [Execution] = []
    var heartbeats: [Heartbeat] = []
    var onRead: (() -> Void)?
    var onExecute: (() -> Void)?
    var cancelCount = 0
    func read(serialNumber: String, password: String?, progress: @escaping (WalnutConnectionState) -> Void,
              completion: @escaping (Result<WalnutReadResult, Error>) -> Void) { reads.append(Read(completion: completion)); onRead?() }
    func execute(serialNumber: String, password: String?, command: WalnutCommand, beforeWrite: @escaping () throws -> Void,
                 writeCompleted: @escaping () throws -> Void,
                 event: @escaping (WalnutCommandObservation) -> Void, completion: @escaping (Result<WalnutCommandResult, Error>) -> Void) {
        executions.append(Execution(serial: serialNumber, password: password, command: command, validatePreflight: nil,
                                    beforeWrite: beforeWrite, writeCompleted: writeCompleted, event: event, completion: completion))
        onExecute?()
    }
    func execute(serialNumber: String, password: String?, command: WalnutCommand,
                 validatePreflight: @escaping (WalnutReadResult) throws -> Void, beforeWrite: @escaping () throws -> Void,
                 writeCompleted: @escaping () throws -> Void,
                 event: @escaping (WalnutCommandObservation) -> Void, completion: @escaping (Result<WalnutCommandResult, Error>) -> Void) {
        executions.append(Execution(serial: serialNumber, password: password, command: command, validatePreflight: validatePreflight,
                                    beforeWrite: beforeWrite, writeCompleted: writeCompleted, event: event, completion: completion))
        onExecute?()
    }
    func cancel() { cancelCount += 1 }
    func configureHeartbeat(serialNumber: String, minutes: Int?, passwordProvider: @escaping () throws -> String?,
                            heartbeat: @escaping (Date) -> Void, error: @escaping (Error) -> Void) {
        heartbeats.append(Heartbeat(serial: serialNumber, minutes: minutes, passwordProvider: passwordProvider,
                                    heartbeat: heartbeat, error: error))
    }
}
private final class ControlCredentials: WalnutCredentialStore {
    var password: String?
    var deletionError: Error?
    func password(for serialNumber: String) throws -> String? { password }
    func save(password: String, for serialNumber: String) throws { self.password = password }
    func deletePassword(for serialNumber: String) throws {
        if let deletionError {
            self.deletionError = nil
            throw deletionError
        }
        password = nil
    }
}
private nonisolated final class ControlDelegateSpy: PumpManagerDelegate {
    var events: [NewPumpEvent] = []
    var reconciliations: [Date?] = []
    var heartbeatCount = 0
    var stateDidUpdate: ((PumpManager) -> Void)?
    var publicationReturned: (() -> Void)?
    var stateUpdates = 0
    var deactivationCount = 0
    var requestedProfiles: [BasalRateSchedule] = []
    var profileChangeFailure: Error?
    var failure: Error?
    var holdsEventCompletions = false
    var pendingEventCompletions: [(Error?) -> Void] = []
    var detectedSystemTimeOffset: TimeInterval { 0 }
    var automaticDosingEnabled: Bool { true }
    func pumpManagerBLEHeartbeatDidFire(_ pumpManager: PumpManager) { heartbeatCount += 1 }
    func pumpManagerMustProvideBLEHeartbeat(_ pumpManager: PumpManager) -> Bool { false }
    var automatedTreatmentState: AutomatedTreatmentState? { nil }
    func pumpManagerWantsDeletion(_ pumpManager: PumpManager) async { deactivationCount += 1 }
    func pumpManagerPumpWasReplaced(_ pumpManager: PumpManager) {}
    func pumpManager(_ pumpManager: PumpManager, didUpdatePumpRecordsBasalProfileStartEvents value: Bool) {}
    func pumpManager(_ pumpManager: PumpManager, didError error: PumpManagerError) {}
    func pumpManager(_ pumpManager: PumpManager, hasNewPumpEvents newEvents: [NewPumpEvent], lastReconciliation: Date?,
                     replacePendingEvents: Bool, completion: @escaping (Error?) -> Void) {
        XCTAssertFalse(replacePendingEvents, "A partial publication must not erase other pending events")
        events += newEvents
        reconciliations.append(lastReconciliation)
        if holdsEventCompletions { pendingEventCompletions.append(completion) } else { completion(failure); publicationReturned?() }
    }
    struct Reservoir: ReservoirValue { let startDate: Date; let unitVolume: Double }
    func pumpManager(_ pumpManager: PumpManager, didReadReservoirValue units: Double, at date: Date,
                     completion: @escaping (Result<(newValue: ReservoirValue, lastValue: ReservoirValue?, areStoredValuesContinuous: Bool), Error>) -> Void) {
        completion(.success((newValue: Reservoir(startDate: date, unitVolume: units), lastValue: nil, areStoredValuesContinuous: false)))
    }
    func pumpManager(_ pumpManager: PumpManager, didAdjustPumpClockBy adjustment: TimeInterval) {}
    func pumpManagerDidUpdateState(_ pumpManager: PumpManager) { stateUpdates += 1; stateDidUpdate?(pumpManager) }
    func pumpManager(_ pumpManager: PumpManager, didRequestBasalRateScheduleChange basalRateSchedule: BasalRateSchedule,
                     completion: @escaping (Error?) -> Void) { requestedProfiles.append(basalRateSchedule); completion(profileChangeFailure) }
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
