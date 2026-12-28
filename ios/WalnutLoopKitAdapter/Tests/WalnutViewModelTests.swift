// SPDX-License-Identifier: MIT
import Foundation
import HealthKit
import LoopKit
import UIKit
import XCTest
import WalnutProtocol
import WalnutState
@testable import WalnutLoopKitAdapter

final class WalnutViewModelTests: XCTestCase {
    @MainActor
    func testProfileRestoreIsAvailableWhileDosingRemainsBlocked() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        try rig.manager.configure(serialNumber: "12345678", password: "001234")
        let store = try XCTUnwrap(rig.manager.pumpStore)
        try store.recordProfileReadback(steps: Array(repeating: 0, count: 48), at: Date())
        let model = WalnutPumpViewModel(manager: rig.manager)
        let controller = WalnutSettingsViewController(viewModel: model)
        controller.loadViewIfNeeded()

        XCTAssertFalse(model.state.canStartNewCommand)
        XCTAssertEqual(model.state.profileMatchesTrio, false)
        XCTAssertNotNil(controller.row(withID: "walnut.settings.upload-profile")?.action)
    }

    @MainActor
    func testFreshStaleFutureAndDisconnectedStatesRemainDistinct() async throws {
        let readAt = Date().addingTimeInterval(-10)
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        var now = readAt.addingTimeInterval(10)
        let model = WalnutPumpViewModel(manager: rig.manager, now: { now })
        XCTAssertTrue(model.state.isFresh)
        XCTAssertFalse(model.state.isStale)
        XCTAssertTrue(model.state.canStartNewCommand)

        now = readAt.addingTimeInterval(120)
        model.reload()
        XCTAssertTrue(model.state.isStale)
        XCTAssertFalse(model.state.deliveryIsUncertain)
        XCTAssertFalse(model.state.canStartNewCommand)
        let overview = WalnutOverviewViewController(viewModel: model)
        overview.render()
        XCTAssertNotNil(overview.row(withID: "walnut.overview.refresh")?.action)

        now = readAt.addingTimeInterval(-1)
        model.reload()
        XCTAssertTrue(model.state.isStale)
        XCTAssertFalse(model.state.canStartNewCommand)

        now = readAt.addingTimeInterval(10)
        rig.manager.disconnect()
        model.reload()
        XCTAssertFalse(model.state.hasVerifiedConnection)
        XCTAssertFalse(model.state.canStartNewCommand)
        XCTAssertEqual(model.state.connection, .idle)
    }

    @MainActor
    func testStaleAndUncertainAreNotMerged() async throws {
        let readAt = Date()
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        try rig.manager.pumpStore?.setExpectedProfile(Array(repeating: 41, count: 48))
        let model = WalnutPumpViewModel(manager: rig.manager, now: { readAt.addingTimeInterval(120) })
        XCTAssertTrue(model.state.isStale)
        XCTAssertTrue(model.state.deliveryIsUncertain)
        XCTAssertFalse(model.state.canStartNewCommand)
        XCTAssertNil(model.state.lastSync)
    }

    @MainActor
    func testCancelBolusRequiresConfirmationAndRunsOnlyOnce() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
        XCTAssertEqual(rig.transport.executions.count, 1)
        let controller = WalnutPumpViewController(manager: rig.manager, onboarding: false)
        let (window, original) = try makeWalnutUIWindow(controller)
        defer { window.isHidden = true; original?.makeKeyAndVisible() }
        let overview = try XCTUnwrap(controller.topViewController as? WalnutOverviewViewController)
        overview.render()
        XCTAssertNotNil(overview.row(withID: "walnut.overview.cancel-bolus")?.action)

        overview.requestCancelBolus()
        try await drainMain()
        var alert = try XCTUnwrap(overview.presentedViewController as? WalnutConfirmationController)
        alert.performAction(at: 0)
        alert.dismiss(animated: false)
        try await waitForDismissal(overview)
        try await drainMain()
        XCTAssertEqual(rig.transport.executions.count, 1)

        overview.requestCancelBolus()
        try await drainMain()
        alert = try XCTUnwrap(overview.presentedViewController as? WalnutConfirmationController)
        alert.performAction(at: 1)
        alert.dismiss(animated: false)
        try await waitForDismissal(overview)
        try await drainMain()
        XCTAssertEqual(rig.transport.executions.filter { $0.command == .cancelBolus }.count, 1)
        XCTAssertEqual(rig.transport.executions.count, 2)

        overview.requestCancelBolus()
        try await drainMain()
        XCTAssertNil(overview.presentedViewController)
        XCTAssertEqual(rig.transport.executions.count, 2)
        XCTAssertTrue(rig.manager.isExecuting)
    }

    @MainActor
    func testRepeatedAppearanceDoesNotDuplicateObserverOrVisibilityCount() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let model = WalnutPumpViewModel(manager: rig.manager)
        let screen = WalnutHistoryViewController(viewModel: model)
        screen.loadViewIfNeeded()
        screen.viewWillAppear(false)
        screen.viewWillAppear(false)
        XCTAssertEqual(model.observerCount, 1)
        XCTAssertEqual(model.visibleScreenCount, 1)
        screen.viewDidDisappear(false)
        XCTAssertEqual(model.observerCount, 0)
        XCTAssertEqual(model.visibleScreenCount, 0)
        screen.viewWillAppear(false)
        screen.viewDidDisappear(false)
        XCTAssertEqual(model.observerCount, 0)
        XCTAssertEqual(model.visibleScreenCount, 0)
    }

    @MainActor
    func testNavigationKeepsOnlyViewModelAsManagerObserver() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let controller = WalnutPumpViewController(manager: rig.manager, onboarding: false)
        let (window, original) = try makeWalnutUIWindow(controller)
        defer { window.isHidden = true; original?.makeKeyAndVisible() }
        XCTAssertNotNil(rig.manager.onChange)
        let overview = try XCTUnwrap(controller.topViewController as? WalnutOverviewViewController)
        overview.row(withID: "walnut.overview.connection")?.action?()
        try await drainMain()
        XCTAssertNotNil(rig.manager.onChange)
        XCTAssertTrue(controller.topViewController is WalnutConnectionViewController)
        controller.navigationController?.popViewController(animated: false)
        try await drainMain()
        XCTAssertNotNil(rig.manager.onChange)
    }

    @MainActor
    func testHistoryUsesFullRecordsAndDiagnosticsDoNotExposeInternalIdentifiers() async throws {
        let previous = UserDefaults.standard.object(forKey: "AppleLanguages")
        UserDefaults.standard.set(["en"], forKey: "AppleLanguages")
        defer { UserDefaults.standard.set(previous, forKey: "AppleLanguages") }
        let full = try makeWalnutUIBolus(requested: 40, delivered: 20, extendedRequested: 30, extendedDelivered: 10)
        let recent = try makeWalnutUIBolus(requested: 80, delivered: 80)
        let tbr = try makeWalnutUITempBasal()
        let result = try makeWalnutUIResult(boluses: [recent], fullBoluses: [full], tempBasals: [tbr])
        let rig = try await makeWalnutUIRig(onboarding: true, result: result)
        defer { rig.cleanup() }
        try rig.manager.pumpStore?.setExpectedProfile(Array(repeating: 41, count: 48))
        let model = WalnutPumpViewModel(manager: rig.manager)
        let history = WalnutHistoryViewController(viewModel: model)
        let sections = history.makeSections()
        let bolusText = try XCTUnwrap(sections[0].rows.first?.detail)
        XCTAssertTrue(bolusText.contains(WalnutFormat.units(0.75, WalnutLocalized("ЕД"))))
        XCTAssertTrue(bolusText.contains(WalnutFormat.units(0.25, WalnutLocalized("ЕД"))))
        XCTAssertFalse(bolusText.contains(WalnutFormat.units(2, WalnutLocalized("ЕД"))))
        let tbrText = try XCTUnwrap(sections[1].rows.first?.detail)
        XCTAssertTrue(tbrText.contains(WalnutFormat.units(1.5, WalnutLocalized("ЕД/ч"))))
        XCTAssertTrue(tbrText.contains("30"))
        XCTAssertTrue(sections.flatMap(\.rows).allSatisfy { $0.action == nil })

        let diagnostics = WalnutDiagnosticsViewController(viewModel: model)
        let text = diagnostics.makeSections().flatMap(\.rows).flatMap { [$0.title, $0.detail ?? ""] }.joined(separator: "\n")
        for internalName in ["profileUnknown", "profileMismatch", "pendingOutbox", "decisionRevision"] {
            XCTAssertFalse(text.contains(internalName), internalName)
        }
        XCTAssertFalse(text.contains("12345678"))
        let report = try XCTUnwrap(String(data: model.diagnosticData(), encoding: .utf8))
        XCTAssertFalse(report.contains("12345678"))
        XCTAssertFalse(report.contains("001234"))
        XCTAssertFalse(report.localizedCaseInsensitiveContains("password"))
        XCTAssertFalse(report.localizedCaseInsensitiveContains("gattWrite"))
    }

    @MainActor
    func testProfileEditorHasFortyEightAccessibleSlots() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let model = WalnutPumpViewModel(manager: rig.manager)
        let editor = WalnutProfileEditorViewController(viewModel: model, rates: Array(repeating: 1, count: 48))
        editor.loadViewIfNeeded()
        XCTAssertEqual(editor.tableView.numberOfRows(inSection: 0), 48)
        let cell = editor.tableView(editor.tableView, cellForRowAt: IndexPath(row: 47, section: 0))
        let field = try XCTUnwrap(cell.accessoryView as? UITextField)
        XCTAssertEqual(field.accessibilityIdentifier, "walnut.profile.slot.47")
        XCTAssertEqual(field.accessibilityLabel, "23:30")
        XCTAssertEqual(field.accessibilityHint, WalnutLocalized("Скорость, ЕД/ч"))
        XCTAssertTrue(field.adjustsFontForContentSizeCategory)
        XCTAssertGreaterThanOrEqual(field.frame.height, 44)
    }

    @MainActor
    func testProfileWriteIsDisabledForStaleSnapshot() async throws {
        let rig = try await makeWalnutUIRig(readAt: Date().addingTimeInterval(-180))
        defer { rig.cleanup() }
        let model = WalnutPumpViewModel(manager: rig.manager)
        let editor = WalnutProfileEditorViewController(viewModel: model, rates: Array(repeating: 1, count: 48))
        editor.loadViewIfNeeded()
        editor.viewWillAppear(false)
        XCTAssertFalse(editor.navigationItem.rightBarButtonItem?.isEnabled ?? true)
        editor.viewDidDisappear(false)
    }

    @MainActor
    func testLongBolusRemainsCancellableAt119And120And121SecondsAndUncertainRefusesCancel() async throws {
        let readAt = Date()
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        rig.manager.enactBolus(decisionId: nil, units: 2, activationType: .manualRecommendationAccepted) { _ in }
        try await drainMain()
        let bolusExec = try XCTUnwrap(rig.transport.executions.last)
        try bolusExec.beforeWrite()
        bolusExec.event(.accepted)
        bolusExec.event(.progress(deliveredUnits: 0.5, extended: false))
        try await drainMain()
        let targetID = try XCTUnwrap(rig.manager.activeBolusOperationID)
        let eventID = rig.manager.eventID(targetID)

        // At 119s, 120s, and 121s past the snapshot readAt, cancel remains available for the active session.
        var now = readAt.addingTimeInterval(119)
        let model = WalnutPumpViewModel(manager: rig.manager, now: { now })
        for seconds in [119.0, 120.0, 121.0] {
            now = readAt.addingTimeInterval(seconds)
            model.reload()
            XCTAssertTrue(model.state.canCancelBolus, "seconds=\(seconds)")
            XCTAssertEqual(model.state.activeBolusOperationID, targetID)
            if case .inProgress = rig.manager.status.bolusState { } else {
                XCTFail("Expected .inProgress at \(seconds)s")
            }
        }

        // Cancel targets the exact active operation and records partial volume under the same eventID.
        let cancelled = expectation(description: "Long bolus cancelled at 121s")
        rig.manager.cancelBolus { result in
            if case .failure(let error) = result { XCTFail("Cancel failed: \(error)") }
            cancelled.fulfill()
        }
        try await drainMain()
        let cancelExec = try XCTUnwrap(rig.transport.executions.last)
        XCTAssertEqual(cancelExec.command, .cancelBolus)
        try cancelExec.beforeWrite()
        cancelExec.event(.accepted)
        cancelExec.event(.completed(deliveredUnits: 0.75))
        let partialRecord = try makeWalnutUIBolus(at: readAt, requested: 80, delivered: 30)
        let postflight = try makeWalnutUIResult(readAt: readAt.addingTimeInterval(122),
                                                boluses: [partialRecord], fullBoluses: [partialRecord])
        cancelExec.completion(.success(.init(command: .cancelBolus, snapshot: postflight, wasSent: true, accepted: true, deliveredUnits: 0.75)))
        await fulfillment(of: [cancelled], timeout: 2)
        try await drainMain()
        let finalEvent = try XCTUnwrap(store.snapshot.events.first { $0.id == eventID })
        XCTAssertEqual(finalEvent.deliveredSteps, 30)
        XCTAssertEqual(finalEvent.isMutable, false)

        // Disconnect (.uncertain) at age < 120s disables cancel and refuses transport write.
        let rig2 = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig2.cleanup() }
        rig2.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
        try await drainMain()
        let dropped = try XCTUnwrap(rig2.transport.executions.last)
        try dropped.beforeWrite()
        dropped.completion(.failure(WalnutCommandFailure(kind: .unknown, underlyingError: WalnutConnectionError.disconnected, wasSent: true)))
        try await drainMain()
        let model2 = WalnutPumpViewModel(manager: rig2.manager, now: { readAt.addingTimeInterval(15) })
        XCTAssertTrue(model2.state.isFresh)
        XCTAssertFalse(model2.state.canCancelBolus)
        XCTAssertNil(model2.state.activeBolusOperationID)
        if case .noBolus = rig2.manager.status.bolusState { } else {
            XCTFail("Uncertain bolus must report .noBolus")
        }
        let refused = expectation(description: "Uncertain bolus refuses cancel")
        rig2.manager.cancelBolus { result in
            if case .success = result { XCTFail("Must refuse cancel on uncertain bolus") }
            refused.fulfill()
        }
        await fulfillment(of: [refused], timeout: 2)
        XCTAssertEqual(rig2.transport.executions.count, 1)
    }

    @MainActor
    func testConfirmationDialogCapturesTargetIDAndDoesNotCancelReplacementBolus() async throws {
        let readAt = Date()
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
        try await drainMain()
        let firstExec = try XCTUnwrap(rig.transport.executions.last)
        let firstID = try XCTUnwrap(rig.manager.activeBolusOperationID)
        let controller = WalnutPumpViewController(manager: rig.manager, onboarding: false)
        let (window, original) = try makeWalnutUIWindow(controller)
        defer { window.isHidden = true; original?.makeKeyAndVisible() }
        let overview = try XCTUnwrap(controller.topViewController as? WalnutOverviewViewController)
        overview.render()
        overview.requestCancelBolus()
        try await drainMain()
        let alert = try XCTUnwrap(overview.presentedViewController as? WalnutConfirmationController)

        // First bolus fails before send (notSent), then a second bolus starts while the alert is still open.
        firstExec.completion(.failure(WalnutCommandFailure(kind: .notSent, underlyingError: WalnutConnectionError.cancelled, wasSent: false)))
        try await drainMain()
        rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { _ in }
        try await drainMain()
        let secondID = try XCTUnwrap(rig.manager.activeBolusOperationID)
        XCTAssertNotEqual(firstID, secondID)

        // Confirming the stale alert must not send cancelBolus for the replacement bolus.
        alert.performAction(at: 1)
        alert.dismiss(animated: false)
        try await waitForDismissal(overview)
        try await drainMain()
        XCTAssertFalse(rig.transport.executions.contains { $0.command == .cancelBolus })
        XCTAssertEqual(rig.manager.activeBolusOperationID, secondID)
    }

    @MainActor
    func testDiagnosticsCountUnknownEndsSeparatelyFromReconciliation() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        try store.setExpectedProfile(try XCTUnwrap(store.snapshot.lastProfileReadback))
        let model = WalnutPumpViewModel(manager: rig.manager)
        let diagnostics = WalnutDiagnosticsViewController(viewModel: model)
        let now = Date()
        let plans = (1...10).map { index in
            PumpTempBasalEvidence(rawClockKey: "unknown-\(index)",
                startDate: now.addingTimeInterval(-3600 * Double(index)), plannedDuration: 1800, rateSteps: 40)
        }
        for count in [0, 10, 10, 9, 0] {
            if count == 10 {
                try store.ingestTempBasals(plans, receivedAt: now)
            } else if !store.snapshot.tempBasals.isEmpty {
                let late = plans.dropFirst(count).map { plan in
                    PumpTempBasalEvidence(rawClockKey: plan.rawClockKey, startDate: plan.startDate,
                        plannedDuration: plan.plannedDuration, rateSteps: plan.rateSteps, deliveredSteps: 3,
                        actualEndDate: plan.startDate.addingTimeInterval(300), finality: .cancelled)
                }
                try store.ingestTempBasals(late, receivedAt: now)
                try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
            }
            try store.finishPicture(at: now)
            model.reload()
            let before = store.snapshot
            XCTAssertNotNil(before.lastReconciledAt)
            let rows = diagnostics.makeSections().flatMap(\.rows)
            let info = rows.filter { $0.id == "walnut.diagnostics.unknown-temp-basal-ends" }
            XCTAssertEqual(info.count, count == 0 ? 0 : 1)
            if count > 0 { XCTAssertEqual(info.first?.detail, String(count)) }
            let data = try rig.manager.diagnosticData()
            let report = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let sync = try XCTUnwrap(report["reconciliation"] as? [String: Any])
            XCTAssertEqual(sync["unknownTempBasalEndCount"] as? Int, count)
            XCTAssertTrue(try XCTUnwrap(sync["activeIssues"] as? [[String: Any]]).isEmpty)
            XCTAssertEqual(store.snapshot, before)
            XCTAssertTrue(rig.transport.executions.isEmpty)
        }
    }

    @MainActor
    func testUnavailableJournalDoesNotExportAnObservedZero() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        rig.manager.pumpStore = nil
        let data = try rig.manager.diagnosticData()
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let sync = try XCTUnwrap(report["reconciliation"] as? [String: Any])
        XCTAssertTrue(sync["unknownTempBasalEndCount"] is NSNull)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    @MainActor
    func testDiagnosticsDistinguishProfileMismatchFromMissingHistory() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let actual = try XCTUnwrap(store.snapshot.lastProfileReadback)
        XCTAssertEqual(actual.count, 48)
        let model = WalnutPumpViewModel(manager: rig.manager)
        let diagnostics = WalnutDiagnosticsViewController(viewModel: model)
        let overview = WalnutOverviewViewController(viewModel: model)
        let settings = WalnutSettingsViewController(viewModel: model)
        for count in [48, 1, 0] {
            var expected = actual
            for index in 0..<count { expected[index] += 1 }
            try store.setExpectedProfile(expected)
            try store.finishPicture(at: Date())
            model.reload()
            let before = store.snapshot
            XCTAssertNotNil(before.lastHistoryReadAt)
            XCTAssertTrue(before.outbox.isEmpty)
            XCTAssertTrue(before.operations.isEmpty)
            let sync = try XCTUnwrap(diagnostics.makeSections().flatMap(\.rows).first { $0.title == WalnutLocalized("Синхронизация") })
            let row = try XCTUnwrap(overview.makeSections().flatMap(\.rows).first { $0.id == "walnut.overview.history-sync" })
            let profile = try XCTUnwrap(settings.makeSections().flatMap(\.rows).first { $0.title == WalnutLocalized("Базальный график") })
            if count > 0 {
                XCTAssertTrue(before.historyIssues.contains { $0.kind == .profileMismatch })
                XCTAssertNil(before.lastReconciledAt)
                XCTAssertNil(rig.manager.lastSync)
                XCTAssertNil(rig.manager.lastHistorySync)
                XCTAssertTrue(model.state.deliveryIsUncertain)
                XCTAssertNotNil(rig.manager.pumpStatusHighlight)
                let reopened = try PumpStore(file: rig.folder.appendingPathComponent("pump.json"),
                                             deviceID: before.deviceID, requireExisting: true, recoverOnLoad: false)
                XCTAssertEqual(reopened.snapshot, before)
                XCTAssertEqual(sync.detail, WalnutLocalized("История прочитана. Сверка не завершена. Базальные профили различаются в \(count) из 48 интервалов."))
                XCTAssertEqual(row.title, WalnutLocalized("Сверка истории с Trio"))
                XCTAssertEqual(profile.symbol, "exclamationmark.triangle")
            } else {
                XCTAssertEqual(sync.detail, before.lastReconciledAt.map(WalnutFormat.date))
                XCTAssertNotNil(before.lastReconciledAt)
                XCTAssertEqual(profile.symbol, "checkmark.shield")
            }
            XCTAssertEqual(store.snapshot, before)
            XCTAssertTrue(rig.transport.executions.isEmpty)
        }
    }

    @MainActor
    func testRestoredManagerShowsProfileMismatchWithoutRequestingAnotherRead() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let actual = try XCTUnwrap(store.snapshot.lastProfileReadback)
        let url = rig.folder.appendingPathComponent("pump.json")
        for different in [true, false] {
            try store.setExpectedProfile(different ? actual.map { $0 + 1 } : actual)
            let bytes = try Data(contentsOf: url)
            let transport = WalnutUITransport(result: try makeWalnutUIResult())
            let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState, transport: transport,
                credentials: WalnutUICredentials(), storeURL: url))
            let model = WalnutPumpViewModel(manager: restored)
            let diagnostics = WalnutDiagnosticsViewController(viewModel: model).makeSections().flatMap(\.rows)
            let settings = WalnutSettingsViewController(viewModel: model).makeSections().flatMap(\.rows)
            let overview = WalnutOverviewViewController(viewModel: model).makeSections().flatMap(\.rows)
            let sync = try XCTUnwrap(diagnostics.first { $0.title == WalnutLocalized("Синхронизация") })
            let row = try XCTUnwrap(overview.first { $0.id == "walnut.overview.history-sync" })
            let profile = try XCTUnwrap(settings.first { $0.title == WalnutLocalized("Базальный график") })
            if different {
                XCTAssertEqual(sync.detail, WalnutLocalized("История прочитана. Сверка не завершена. Базальные профили различаются в \(48) из 48 интервалов."))
                XCTAssertEqual(profile.symbol, "exclamationmark.triangle")
                XCTAssertEqual(row.title, WalnutLocalized("Сверка истории с Trio"))
                XCTAssertEqual(row.detail, WalnutLocalized("Не сверена"))
                XCTAssertNil(restored.lastSync)
                XCTAssertNil(restored.lastHistorySync)
                XCTAssertTrue(restored.status.deliveryIsUncertain)
            } else {
                let read = try XCTUnwrap(store.snapshot.lastReconciledAt)
                XCTAssertEqual(sync.detail, WalnutFormat.date(read))
                XCTAssertEqual(profile.symbol, "checkmark.shield")
                XCTAssertEqual(row.title, WalnutLocalized("История сверена с Trio"))
                XCTAssertEqual(row.detail, WalnutFormat.date(read))
            }
            XCTAssertEqual(transport.reads, 0)
            XCTAssertTrue(transport.executions.isEmpty)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    @MainActor
    func testDiagnosticsKeepPendingWorkAheadOfProfileDifferences() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let model = WalnutPumpViewModel(manager: rig.manager)
        let screen = WalnutDiagnosticsViewController(viewModel: model)
        func syncDetail() throws -> String {
            model.reload()
            let rows = screen.makeSections().flatMap(\.rows)
            return try XCTUnwrap(rows.first { $0.title == WalnutLocalized("Синхронизация") }?.detail)
        }
        try store.clearExpectedProfile()
        XCTAssertNil(model.manager.lastSync)
        XCTAssertEqual(try syncDetail(), WalnutLocalized("История прочитана. Сверка не завершена."))
        let settings = WalnutSettingsViewController(viewModel: model)
        let unknown = settings.makeSections().flatMap(\.rows).first { $0.title == WalnutLocalized("Базальный график") }
        XCTAssertEqual(unknown?.symbol, "questionmark.circle")

        let actual = try XCTUnwrap(store.snapshot.lastProfileReadback)
        try store.setExpectedProfile(actual.map { $0 + 1 })
        let date = Date()
        let record = PumpBolusEvidence(rawClockKey: "synthetic", date: date, requestedSteps: 4,
                                        deliveredSteps: 4, finality: .completed)
        try store.ingestBoluses([record], receivedAt: date, fullHistory: true)
        XCTAssertFalse(store.snapshot.outbox.isEmpty)
        XCTAssertEqual(try syncDetail(), WalnutLocalized("Прочитанные записи передаются в Trio."))
        let pending = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 8), at: date)
        try store.markTransmissionStarted(pending.id, at: date)
        try store.markUncertain(pending.id, reason: "Synthetic response lost")
        XCTAssertEqual(try syncDetail(), WalnutLocalized("Есть команда с неизвестным итогом — сверка не завершена."))
        XCTAssertNil(store.snapshot.lastReconciledAt)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    @MainActor
    func testProfileImportAndEditorRemainEnabledUnderProfileMismatchAndProfileUnknown() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)

        // Under profileMismatch: configurationVerified is false, yet import-profile & profile editor stay enabled.
        try store.setExpectedProfile(Array(repeating: 48, count: 48))
        let model = WalnutPumpViewModel(manager: rig.manager)
        XCTAssertEqual(model.state.profileMatchesTrio, false)
        XCTAssertTrue(model.state.canImportPumpProfile)
        XCTAssertTrue(model.state.canEditOrSelectProfile)
        let settings = WalnutSettingsViewController(viewModel: model)
        settings.loadViewIfNeeded()
        XCTAssertNotNil(settings.row(withID: "walnut.settings.import-profile")?.action)
        let editor = WalnutProfileEditorViewController(viewModel: model, rates: Array(repeating: 1, count: 48))
        editor.loadViewIfNeeded()
        editor.viewWillAppear(false)
        XCTAssertTrue(editor.navigationItem.rightBarButtonItem?.isEnabled == true)
        editor.viewDidDisappear(false)

        // Under profileUnknown: import-profile remains available and clears mismatch on import.
        try store.clearExpectedProfile()
        model.reload()
        settings.render()
        XCTAssertNil(model.state.profileMatchesTrio)
        XCTAssertTrue(model.state.canImportPumpProfile)
        XCTAssertNotNil(settings.row(withID: "walnut.settings.import-profile")?.action)
        let imported = expectation(description: "Import clears profileUnknown")
        model.importPumpProfile(Array(repeating: 1.0, count: 48)) { error in
            XCTAssertNil(error); imported.fulfill()
        }
        await fulfillment(of: [imported], timeout: 2)
        model.reload()
        XCTAssertEqual(model.state.profileMatchesTrio, true)
    }

    @MainActor
    func testClockDriftNoticeMatchesActionableSyncThresholdAndExportsSeconds() async throws {
        let readAt = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let model = WalnutPumpViewModel(manager: rig.manager, now: { readAt })
        let overview = WalnutOverviewViewController(viewModel: model)
        let diagnostics = WalnutDiagnosticsViewController(viewModel: model)

        for drift in [0, -120, -307] {
            rig.transport.result = try makeWalnutUIResult(
                readAt: readAt,
                pumpClockDate: readAt.addingTimeInterval(TimeInterval(drift))
            )
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                rig.manager.refresh { continuation.resume(with: $0.map { _ in () }) }
            }
            model.reload()
            let overviewRow = overview.makeSections().flatMap(\.rows).first { $0.id == "walnut.overview.clock-drift" }
            let diagRow = diagnostics.makeSections().flatMap(\.rows).first { $0.id == "walnut.diagnostics.clock-drift" }
            let report = try XCTUnwrap(JSONSerialization.jsonObject(with: rig.manager.diagnosticData()) as? [String: Any])
            let sync = try XCTUnwrap(report["reconciliation"] as? [String: Any])
            XCTAssertEqual(sync["clockDriftSeconds"] as? Int, drift)
            if abs(drift) >= 180 {
                XCTAssertEqual(overviewRow?.title, WalnutLocalized("Часы помпы расходятся с iPhone"))
                XCTAssertEqual(overviewRow?.detail, WalnutLocalized("Разница около \(5) мин. Проверь синхронизацию времени в настройках помпы."))
                XCTAssertNotNil(overviewRow?.action)
                XCTAssertEqual(diagRow?.detail, WalnutLocalized("\(5) мин"))
            } else {
                XCTAssertNil(overviewRow)
                XCTAssertNil(diagRow)
            }
            XCTAssertTrue(rig.transport.executions.isEmpty)
        }

        let empty = WalnutPumpManager(transport: rig.transport, credentials: WalnutUICredentials(),
                                      storeURL: rig.folder.appendingPathComponent("empty.json"))
        let emptyReport = try XCTUnwrap(JSONSerialization.jsonObject(with: empty.diagnosticData()) as? [String: Any])
        let emptySync = try XCTUnwrap(emptyReport["reconciliation"] as? [String: Any])
        XCTAssertTrue(emptySync["clockDriftSeconds"] is NSNull)
    }

    @MainActor
    func testDeliveryLimitRowsExplainEffectiveSourceAndStatusTime() async throws {
        let readAt = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let model = WalnutPumpViewModel(manager: rig.manager, now: { readAt })
        let settings = WalnutSettingsViewController(viewModel: model)

        // Default UI fixture: pump bolus max 20.0 U, pump basal max 10.0 U/h, Trio limits not synced yet.
        model.reload()
        var sections = settings.makeSections()
        let limitsSection = try XCTUnwrap(sections.first { $0.title == WalnutLocalized("Настройки") })
        XCTAssertEqual(limitsSection.footer, WalnutLocalized("Действует минимум лимитов Trio и помпы (статус помпы от \(WalnutFormat.date(readAt))). Лимит самой помпы меняется в меню помпы, затем обнови данные."))
        var bolusRow = try XCTUnwrap(limitsSection.rows.first { $0.id == "walnut.settings.max-bolus" })
        XCTAssertTrue(bolusRow.detail?.contains(WalnutLocalized("По данным помпы (в Trio не задан)")) == true)

        // Trio requests bolus 6.0 U (< pump 20.0 U) and basal 12.0 U/h (> pump 10.0 U/h).
        let synced = expectation(description: "Limits synced locally")
        rig.manager.syncDeliveryLimits(limits: .init(
            maximumBasalRate: LoopQuantity(unit: DoseEntry.unitsPerHour, doubleValue: 12.0),
            maximumBolus: LoopQuantity(unit: .internationalUnit, doubleValue: 6.0)
        )) { result in
            if case .failure(let error) = result { XCTFail("\(error)") }
            synced.fulfill()
        }
        await fulfillment(of: [synced], timeout: 2)
        model.reload()
        sections = settings.makeSections()
        bolusRow = try XCTUnwrap(sections.flatMap(\.rows).first { $0.id == "walnut.settings.max-bolus" })
        let basalRow = try XCTUnwrap(sections.flatMap(\.rows).first { $0.id == "walnut.settings.max-basal" })
        let unitU = WalnutLocalized("ЕД")
        let unitUh = WalnutLocalized("ЕД/ч")
        XCTAssertEqual(bolusRow.detail, "\(WalnutFormat.units(6.0, unitU))\n" +
                       WalnutLocalized("Ограничено Trio (в помпе: \(WalnutFormat.units(20.0, unitU)))"))
        XCTAssertEqual(basalRow.detail, "\(WalnutFormat.units(10.0, unitUh))\n" +
                       WalnutLocalized("Ограничено помпой (в Trio: \(WalnutFormat.units(12.0, unitUh)))"))
        XCTAssertEqual(basalRow.color, .systemOrange)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    @MainActor
    func testSupportedBasalRatesPreserveAll1201ExactDecimalStepsAndCeilingLimit() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let table = WalnutPumpManager.onboardingSupportedBasalRates
        XCTAssertEqual(table.count, 1201)
        for step in 0...1200 {
            let exact = Decimal(step) / Decimal(40)
            var d = exact
            let nearest = try XCTUnwrap(Double(NSDecimalString(&d, Locale(identifier: "en_US_POSIX"))))
            XCTAssertEqual(table[step], nearest)
            XCTAssertEqual(Decimal(table[step]), exact)
            XCTAssertEqual( try WalnutCommand.rawAmount(nearest), UInt16(step))
        }
        // A limit of 1.2 U/h (48 steps) must retain 1.2 U/h itself in supportedBasalRates and roundToSupportedBasalRate.
        let synced = expectation(description: "1.2 U/h limit synced")
        rig.manager.syncDeliveryLimits(limits: .init(
            maximumBasalRate: LoopQuantity(unit: DoseEntry.unitsPerHour, doubleValue: 1.2),
            maximumBolus: nil
        )) { _ in synced.fulfill() }
        await fulfillment(of: [synced], timeout: 2)
        XCTAssertEqual(rig.manager.supportedBasalRates.last, 1.2)
        XCTAssertEqual(rig.manager.roundToSupportedBasalRate(unitsPerHour: 0.3), 0.3)
        XCTAssertEqual(rig.manager.roundToSupportedBasalRate(unitsPerHour: 0.38), 0.375)
        XCTAssertEqual(rig.manager.roundToSupportedBasalRate(unitsPerHour: 1.2), 1.2)
    }

    @MainActor
    func testProfileImportAndSelectionRemainEnabledAfterIncrementalHeartbeatRead() async throws {
        let t0 = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: t0)
        defer { rig.cleanup() }
        let profile0 = try WalnutBasalProfile.decode(.init(type: 0xAA, commandID: 0xA3,
            payload: [8, 0] + Array(repeating: [40, 0] as [UInt8], count: 48).flatMap { $0 }))
        let profile1 = try WalnutBasalProfile.decode(.init(type: 0xAA, commandID: 0xA3,
            payload: [8, 1] + Array(repeating: [32, 0] as [UInt8], count: 48).flatMap { $0 }))
        let firstBase = try makeWalnutUIResult(readAt: t0)
        var firstRead = WalnutReadResult(
            version: firstBase.version, status: firstBase.status, profiles: [profile0, profile1],
            boluses: [], tempBasals: [], readAt: t0, bolusRecordCount: 0, tempBasalRecordCount: 0,
            fullBoluses: [], fullBolusRecordCount: 0, fullBolusHistoryComplete: true,
            readRequestsCompleted: WalnutReadRequest.allCases.map(\.rawValue),
            readRequestsPlanned: WalnutReadRequest.allCases.map(\.rawValue)
        )
        firstRead.dailyCounterAnchor = firstBase.dailyCounterAnchor
        firstRead.quietBolusStatus = true
        rig.transport.result = firstRead
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            rig.manager.refresh { continuation.resume(with: $0.map { _ in () }) }
        }

        let t1 = t0.addingTimeInterval(60)
        let incrementalPlan: [UInt8] = [
            WalnutReadRequest.version.rawValue,
            WalnutReadRequest.status.rawValue,
            WalnutReadRequest.dailyStatistics.rawValue,
            WalnutReadRequest.statusV2.rawValue
        ]
        let secondBase = try makeWalnutUIResult(readAt: t1)
        var incrementalRead = WalnutReadResult(
            version: secondBase.version, status: secondBase.status, profiles: [],
            boluses: [], tempBasals: [], readAt: t1, bolusRecordCount: 0, tempBasalRecordCount: 0,
            readRequestsCompleted: incrementalPlan,
            readRequestsPlanned: incrementalPlan
        )
        incrementalRead.dailyCounterAnchor = secondBase.dailyCounterAnchor
        incrementalRead.quietBolusStatus = true
        rig.transport.result = incrementalRead
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            rig.manager.refresh { continuation.resume(with: $0.map { _ in () }) }
        }

        let model = WalnutPumpViewModel(manager: rig.manager, now: { t1.addingTimeInterval(5) })
        XCTAssertFalse(model.state.completedReadRequests.contains(WalnutReadRequest.profiles.rawValue))
        XCTAssertTrue(model.state.canImportPumpProfile)
        XCTAssertTrue(model.state.canEditOrSelectProfile)

        let settings = WalnutSettingsViewController(viewModel: model)
        settings.loadViewIfNeeded()
        XCTAssertNotNil(settings.row(withID: "walnut.settings.import-profile")?.action)

        let list = WalnutProfileListViewController(viewModel: model)
        list.loadViewIfNeeded()
        XCTAssertNotNil(list.row(withID: "walnut.profile.1")?.action)

        let t2 = t1.addingTimeInterval(60)
        let thirdBase = try makeWalnutUIResult(readAt: t2)
        var interruptedRead = WalnutReadResult(
            version: thirdBase.version, status: thirdBase.status, profiles: [],
            boluses: [], tempBasals: [], readAt: t2, bolusRecordCount: 0, tempBasalRecordCount: 0,
            readRequestsCompleted: incrementalPlan,
            readRequestsPlanned: incrementalPlan
        )
        interruptedRead.dailyCounterAnchor = thirdBase.dailyCounterAnchor
        interruptedRead.quietBolusStatus = true
        interruptedRead.interruptedRead = .init(
            request: WalnutReadRequest.boluses.rawValue,
            stage: "read",
            reason: "Synthetic interruption",
            frames: 0,
            declared: 1,
            hasIncompleteFrame: false
        )
        rig.transport.result = interruptedRead
        _ = try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            rig.manager.refresh { continuation.resume(with: $0.map { _ in () }) }
        }
        model.reload()
        XCTAssertFalse(model.state.canImportPumpProfile)
        XCTAssertFalse(model.state.canEditOrSelectProfile)
    }

    @MainActor
    func testStatusShadowOnlySuppressesTheCancelledMinute() async throws {
        let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60 - 120)
        let rig = try await makeWalnutUIRig(readAt: start)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let finished = try XCTUnwrap(makeWalnutUIFinishedTempBasal(at: start.addingTimeInterval(31),
            resultCode: 2, rate: 15, endingAt: start.addingTimeInterval(45)))
        for offset in [50.0, 70.0] {
            let time = start.addingTimeInterval(offset)
            let base = try makeWalnutUIResult(readAt: time)
            var payload = [UInt8](repeating: 0, count: 90)
            payload.replaceSubrange(46..<52, with: base.status.pumpClock.rawStamp)
            payload[53] = 1
            payload[78] = 40
            payload[82] = 15
            payload[84] = 1
            payload[86] = 30
            let status = try WalnutStatus.decode(.init(type: 0xAA, commandID: 0xA3, payload: payload))
            var read = WalnutReadResult(version: base.version, status: status, readAt: time,
                finishedTempBasal: finished, readRequestsCompleted: [WalnutReadRequest.status.rawValue,
                                                                      WalnutReadRequest.finishedTempBasal.rawValue])
            read.quietBolusStatus = true
            try rig.manager.ingest(read)
            let active = store.snapshot.tempBasals.filter(\.active)
            XCTAssertEqual(active.count, offset < 60 ? 0 : 1)
            if offset > 60 { XCTAssertEqual(active.first?.startDate, start.addingTimeInterval(60)) }
        }
    }

    @MainActor
    func testCancelledTempBasalKeepsMeasuredStepAcrossArchiveAndRegisterReplays() async throws {
        let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 600)
        let rig = try await makeWalnutUIRig(readAt: start)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let end = start.addingTimeInterval(240)
        var finished = try XCTUnwrap(makeWalnutUIFinishedTempBasal(at: start, resultCode: 2, rate: 15, endingAt: end))
        let one = try makeWalnutUITempBasal(at: start, rate: 15, delivered: 1)
        let zero = try makeWalnutUITempBasal(at: start, rate: 15, delivered: 0)
        func read(_ rows: [WalnutTempBasalRecord], offset: TimeInterval) throws -> WalnutReadResult {
            let time = end.addingTimeInterval(offset)
            let base = try makeWalnutUIResult(readAt: time)
            return WalnutReadResult(version: base.version, status: base.status, profiles: base.profiles,
                boluses: [], tempBasals: rows, readAt: time, bolusRecordCount: 0, tempBasalRecordCount: rows.count,
                finishedTempBasal: finished, readRequestsCompleted: [WalnutReadRequest.finishedTempBasal.rawValue] +
                    (rows.isEmpty ? [] : [WalnutReadRequest.tempBasals.rawValue]))
        }
        try rig.manager.ingest(read([one, zero], offset: 1))
        let before = store.snapshot.tempBasals
        XCTAssertEqual(before.count, 1)
        XCTAssertEqual(before.first?.deliveredSteps, 1)
        XCTAssertEqual(before.first?.actualEndDate, end)
        try rig.manager.ingest(read([zero, one], offset: 2))
        try rig.manager.ingest(read([], offset: 3))
        XCTAssertEqual(store.snapshot.tempBasals, before)
        let two = try makeWalnutUITempBasal(at: start, rate: 15, delivered: 2)
        XCTAssertThrowsError(try rig.manager.ingest(read([two, zero], offset: 4)))

        // A separate physical start in the second clock slot also needs the
        // reconciled amount when there is no prior journal entry.
        let physical = start.addingTimeInterval(-1200)
        let atPump = try makeWalnutUITempBasal(at: physical, rate: 15, delivered: 2)
        let empty = try makeWalnutUITempBasal(at: physical, rate: 15, delivered: 0)
        let origin = try makeWalnutUITempBasal(at: physical.addingTimeInterval(-60))
        var bytes = [UInt8](repeating: 0, count: 28)
        bytes[0] = 0x0B
        bytes[2] = 2
        bytes.replaceSubrange(3..<9, with: origin.pumpClock.rawStamp)
        bytes.replaceSubrange(9..<15, with: atPump.pumpClock.rawStamp)
        bytes[15] = 1
        bytes[16] = 2
        bytes[18] = 15
        bytes.replaceSubrange(20..<26, with: one.pumpClock.rawStamp)
        bytes[26] = 1
        finished = try XCTUnwrap(WalnutFinishedTempBasal.decode(.init(type: 0xAA, commandID: 0xA3, payload: bytes)))
        let evidence = rig.manager.terminalTempBasalEvidence(try read([atPump, empty], offset: 5), journal: store.snapshot)
        XCTAssertEqual(evidence?.startDate, physical)
        XCTAssertEqual(evidence?.deliveredSteps, 2)
    }

    @MainActor
    func testSuspendAndResumeMidTempBasalWithRetainedActiveFlagConfirmCleanly() async throws {
        let t0 = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60)
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: t0)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)

        // Build Apex 4.12 register state after suspending mid-TBR:
        // status.suspended == true AND status.tempBasalActive == true, while 0x0A retains the program
        // and 0x0B records resultCode == 2 (cancelled at suspend time).
        let base = try makeWalnutUIResult(readAt: t0.addingTimeInterval(15), pumpClockDate: t0, suspended: true)
        var statusPayload = [UInt8](repeating: 0, count: 90)
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: t0)
        statusPayload.replaceSubrange(46..<52, with: [UInt8(c.year! - 2000), UInt8(c.month!),
            UInt8(c.day!), UInt8(c.hour!), UInt8(c.minute!), UInt8(c.second!)])
        statusPayload[26] = 0x90; statusPayload[27] = 1
        statusPayload[28] = 0x20; statusPayload[29] = 3
        statusPayload[53] = 1 // tempBasalActive remains true while suspended on Apex 4.12
        statusPayload.replaceSubrange(54..<57, with: [0x40, 0x0D, 3])
        statusPayload[78] = 0xFF; statusPayload[79] = 0xFF // suspended
        statusPayload[82] = 15; statusPayload[83] = 0 // 0.375 U/h (15 steps)
        statusPayload[84] = 1 // absolute rate mode
        statusPayload[86] = 30; statusPayload[87] = 0 // 30 minutes
        let suspendedStatus = try WalnutStatus.decode(.init(type: 0xAA, commandID: 0xA3, payload: statusPayload))

        let finished = try XCTUnwrap(makeWalnutUIFinishedTempBasal(at: t0, resultCode: 2, rate: 15, delivered: 0, endingAt: t0))
        var activePayload = [UInt8](repeating: 0, count: 22)
        activePayload[0] = 0x0A
        activePayload.replaceSubrange(2..<8, with: finished.pumpClock.rawStamp)
        activePayload[15] = 1; activePayload[16] = 2; activePayload[18] = 15
        let activeRecord = try XCTUnwrap(WalnutActiveTempBasal.decode(.init(type: 0xAA, commandID: 0xA3, payload: activePayload)))

        var suspendedRead = WalnutReadResult(
            version: base.version, status: suspendedStatus, profiles: base.profiles,
            boluses: [], tempBasals: [], readAt: t0.addingTimeInterval(15),
            bolusRecordCount: 0, tempBasalRecordCount: 0,
            fullBoluses: [], fullBolusRecordCount: 0, fullBolusHistoryComplete: true,
            activeTempBasal: activeRecord, finishedTempBasal: finished,
            readRequestsCompleted: WalnutReadRequest.allCases.map(\.rawValue),
            readRequestsPlanned: WalnutReadRequest.allCases.map(\.rawValue)
        )
        suspendedRead.dailyCounterAnchor = base.dailyCounterAnchor
        suspendedRead.quietBolusStatus = true
        rig.transport.result = suspendedRead
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            rig.manager.refresh { continuation.resume(with: $0.map { _ in () }) }
        }

        XCTAssertTrue(rig.manager.snapshot?.status.suspended == true)
        XCTAssertTrue(rig.manager.snapshot?.status.tempBasalActive == true)
        XCTAssertEqual(store.snapshot.tempBasals.last?.finality, .cancelled)
        XCTAssertEqual(store.snapshot.tempBasals.last?.active, false)

        let controller = WalnutPumpViewController(manager: rig.manager, onboarding: false)
        let overview = try XCTUnwrap(controller.topViewController as? WalnutOverviewViewController)
        overview.render()
        XCTAssertNil(overview.row(withID: "walnut.overview.cancel-tbr"))
        XCTAssertNotNil(overview.row(withID: "walnut.overview.delivery")?.action)

        // Resuming even if postflight still reports tempBasalActive == true alongside 0x0B resultCode == 2 must not throw invalidEvidence.
        statusPayload[78] = 40; statusPayload[79] = 0 // resumed
        let resumedStatus = try WalnutStatus.decode(.init(type: 0xAA, commandID: 0xA3, payload: statusPayload))
        let resumedBase = try makeWalnutUIResult(readAt: t0.addingTimeInterval(30), pumpClockDate: t0)
        var resumedRead = WalnutReadResult(
            version: resumedBase.version, status: resumedStatus, profiles: resumedBase.profiles,
            boluses: [], tempBasals: [], readAt: t0.addingTimeInterval(30),
            bolusRecordCount: 0, tempBasalRecordCount: 0,
            fullBoluses: [], fullBolusRecordCount: 0, fullBolusHistoryComplete: true,
            activeTempBasal: activeRecord, finishedTempBasal: finished,
            readRequestsCompleted: WalnutReadRequest.allCases.map(\.rawValue),
            readRequestsPlanned: WalnutReadRequest.allCases.map(\.rawValue)
        )
        resumedRead.dailyCounterAnchor = resumedBase.dailyCounterAnchor
        resumedRead.quietBolusStatus = true
        rig.transport.result = resumedRead
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            rig.manager.refresh { continuation.resume(with: $0.map { _ in () }) }
        }
        XCTAssertEqual(rig.manager.snapshot?.status.suspended, false)

        // Same-minute TBR + suspend on Apex 4.12 emits two identical zero-delivery 0x27 rows;
        // deduplication heals any prior zero-delivery quarantine while still rejecting non-zero duplicates.
        let zeroRow = try makeWalnutUITempBasal(at: t0, rate: 15, delivered: 0)
        let rawEvidence = PumpTempBasalEvidence(
            rawClockKey: finished.pumpClock.rawStamp.map { String(format: "%02x", $0) }.joined(),
            startDate: t0, plannedDuration: 1800, rateSteps: 15, deliveredSteps: 0
        )
        try store.ingestTempBasals([rawEvidence, rawEvidence], receivedAt: t0.addingTimeInterval(35))
        XCTAssertEqual(store.snapshot.ambiguousTempBasals.count, 2)

        let dupZeroBase = try makeWalnutUIResult(readAt: t0.addingTimeInterval(40), pumpClockDate: t0,
                                                 tempBasals: [zeroRow, zeroRow])
        var dupZeroRead = dupZeroBase
        dupZeroRead.quietBolusStatus = true
        rig.transport.result = dupZeroRead
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            rig.manager.refresh { continuation.resume(with: $0.map { _ in () }) }
        }
        XCTAssertTrue(store.snapshot.ambiguousTempBasals.isEmpty)
        XCTAssertFalse(store.snapshot.historyIssues.contains { $0.kind == .ambiguousIdentity })

        // A later TBR postflight (where the new pending TBR already captured rawEvidence.key in tempBasalVersion)
        // must keep historical zero-delivery 0x27 duplicates deduplicated instead of re-quarantining them.
        let laterTbrOp = try store.prepare(
            kind: .tempBasal,
            parameters: .init(rateSteps: 15, durationSeconds: 1800),
            at: t0.addingTimeInterval(300),
            pumpTime: t0.addingTimeInterval(300)
        )
        try store.markTransmissionStarted(laterTbrOp.id, at: t0.addingTimeInterval(300))
        var postflightWithHistoricalDup = try makeWalnutUIResult(
            readAt: t0.addingTimeInterval(301),
            pumpClockDate: t0.addingTimeInterval(300),
            tempBasals: [zeroRow, zeroRow]
        )
        postflightWithHistoricalDup.quietBolusStatus = true
        _ = try rig.manager.ingest(postflightWithHistoricalDup, operationID: laterTbrOp.id)
        try store.confirm(laterTbrOp.id, at: t0.addingTimeInterval(301))
        XCTAssertTrue(store.snapshot.ambiguousTempBasals.isEmpty)
        XCTAssertFalse(store.snapshot.historyIssues.contains { $0.kind == .ambiguousIdentity })

        let nonZeroRow = try makeWalnutUITempBasal(at: t0.addingTimeInterval(-3600), rate: 15, delivered: 4)
        var dupNonZeroRead = try makeWalnutUIResult(readAt: t0.addingTimeInterval(350), pumpClockDate: t0.addingTimeInterval(350),
                                                    tempBasals: [nonZeroRow, nonZeroRow])
        dupNonZeroRead.quietBolusStatus = true
        rig.transport.result = dupNonZeroRead
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                rig.manager.refresh { continuation.resume(with: $0.map { _ in () }) }
            }
            XCTFail("Expected non-zero duplicate 0x27 rows to remain quarantined")
        } catch {
            XCTAssertEqual(store.snapshot.ambiguousTempBasals.count, 2)
        }
    }

    @MainActor
    private func waitForDismissal(_ controller: UIViewController) async throws {
        let predicate = NSPredicate { _, _ in
            guard let presented = controller.presentedViewController else { return true }
            if !presented.isBeingPresented && !presented.isBeingDismissed {
                controller.dismiss(animated: false)
            }
            return controller.presentedViewController == nil
        }
        let dismissed = expectation(for: predicate, evaluatedWith: nil)
        await fulfillment(of: [dismissed], timeout: 5)
    }

    @MainActor
    private func drainMain() async throws {
        let done = XCTestExpectation(description: "Main queue drained")
        DispatchQueue.main.async { done.fulfill() }
        await fulfillment(of: [done], timeout: 2)
    }

    @MainActor
    func testDeinitOfSecondaryViewModelPreservesPrimaryObserverAndAlarmBeatsWarning() async throws {
        let alarmRead = try makeWalnutUIResult(alarm: 4)
        let rig = try await makeWalnutUIRig(onboarding: true, result: alarmRead)
        defer { rig.cleanup() }

        let primary = WalnutPumpViewModel(manager: rig.manager)
        var primaryUpdates = 0
        _ = primary.addObserver { primaryUpdates += 1 }
        var secondary: WalnutPumpViewModel? = WalnutPumpViewModel(manager: rig.manager)
        XCTAssertNotNil(secondary)
        secondary = nil
        XCTAssertNotNil(rig.manager.onChange)

        rig.manager.recordDiagnosticActionError(WalnutConnectionError.disconnected)
        rig.manager.changed()
        try await drainMain()

        XCTAssertGreaterThanOrEqual(primaryUpdates, 1)
        let highlight = try XCTUnwrap(rig.manager.pumpStatusHighlight)
        XCTAssertEqual(highlight.state, .critical)
        XCTAssertTrue(highlight.localizedMessage.contains("4"))
    }
}
