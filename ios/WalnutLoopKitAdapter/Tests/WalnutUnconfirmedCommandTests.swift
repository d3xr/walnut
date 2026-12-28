// SPDX-License-Identifier: MIT
import Foundation
import UIKit
import XCTest
import LoopKit
import WalnutProtocol
import WalnutState
@testable import WalnutLoopKitAdapter

final class WalnutUnconfirmedCommandTests: XCTestCase {
    @MainActor
    func testRestartedUncertainTempBasalSurvivesFullReadWithoutMatchingRecord() async throws {
        let readAt = Date()
        let yesterday = try makeWalnutUITempBasal(at: readAt.addingTimeInterval(-24 * 3600), rate: 0, delivered: 0)
        let result = try makeWalnutUIResult(readAt: readAt, tempBasals: [yesterday])
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt, result: result)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        // The commanded window has not ended yet, so no read can prove the
        // outcome: the command must stay unconfirmed even after a full read.
        let commandAt = readAt.addingTimeInterval(-600)
        let operation = try store.prepare(kind: .tempBasal,
                                          parameters: .init(rateSteps: 0, durationSeconds: 1800),
                                          at: commandAt, pumpTime: commandAt, automatic: true)
        try store.markTransmissionStarted(operation.id, at: commandAt.addingTimeInterval(10))
        try store.markUncertain(operation.id, reason: "test restart")
        try store.recoverAfterRestart()

        rig.manager.refresh()
        try await drainMain()

        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)
        XCTAssertNil(store.operation(operation.id)?.historyKey)
        XCTAssertNil(store.snapshot.lastReconciledAt)
        XCTAssertNil(rig.manager.lastSync)
        XCTAssertTrue(rig.transport.executions.isEmpty, "Refresh must not send dosing commands")
        XCTAssertEqual(rig.manager.pumpStatusHighlight?.localizedMessage,
                       WalnutLocalized("Результат команды неизвестен: временный базал."))

        let model = WalnutPumpViewModel(manager: rig.manager, now: { readAt.addingTimeInterval(30) })
        let overview = WalnutOverviewViewController(viewModel: model)
        overview.render()
        let notice = try XCTUnwrap(overview.sections.first { $0.title == WalnutLocalized("Требует проверки") })
        let texts = notice.rows.flatMap { [$0.title, $0.detail ?? ""] }.joined(separator: "\n")
        XCTAssertTrue(texts.contains(WalnutLocalized("Временный базал")), texts)
        let expectedDetail = WalnutLocalized("Данные прочитаны в \(WalnutFormat.time(readAt)). В прочитанных записях подтверждения этой команды нет.")
        XCTAssertTrue(texts.contains(expectedDetail), texts)
        XCTAssertNotNil(overview.row(withID: "walnut.overview.refresh")?.action)
        XCTAssertEqual(notice.footer, WalnutLocalized("Walnut сам не отправит эту команду повторно."))
    }

    @MainActor
    func testPartialReadIsShownAsPartialEvenWhenSessionCompleted() async throws {
        let firstRead = Date()
        let tbr = try makeWalnutUITempBasal(at: firstRead.addingTimeInterval(-3600))
        let full = try makeWalnutUIResult(readAt: firstRead, tempBasals: [tbr])
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: firstRead, result: full)
        defer { rig.cleanup() }

        let partialRead = Date()
        let complete = try makeWalnutUIResult(readAt: partialRead, tempBasals: [])
        // The session finished without some planned requests, including temp basal history.
        let partialRequests: [UInt8] = [0x31, 0x00, 0x0C, 0x08, 0x21, 0x01]
        let plannedRequests = try XCTUnwrap(complete.readRequestsPlanned)
        let partial = WalnutReadResult(version: complete.version, status: complete.status,
            statusV2: complete.statusV2, profiles: complete.profiles, boluses: complete.boluses,
            tempBasals: [], issues: complete.issues, readAt: partialRead,
            bolusRecordCount: complete.bolusRecordCount, tempBasalRecordCount: complete.tempBasalRecordCount,
            fullBoluses: complete.fullBoluses, fullBolusRecordCount: complete.fullBolusRecordCount,
            fullBolusHistoryComplete: complete.fullBolusHistoryComplete,
            activeTempBasal: nil, finishedTempBasal: nil, alarms: [], refills: [],
            readRequestsCompleted: partialRequests, readRequestsPlanned: plannedRequests)
        rig.transport.result = partial
        rig.manager.refresh()
        try await drainMain()

        // The merged snapshot keeps previously read temp basal records.
        XCTAssertEqual(rig.manager.snapshot?.tempBasals.count, 1)
        let model = WalnutPumpViewModel(manager: rig.manager, now: { partialRead.addingTimeInterval(30) })
        let diagnostics = WalnutDiagnosticsViewController(viewModel: model)
        let sections = diagnostics.makeSections()
        let readSection = try XCTUnwrap(sections.first { $0.title == WalnutLocalized("Чтение состояния") })
        let summary = try XCTUnwrap(readSection.rows.first?.detail)
        XCTAssertTrue(summary.contains(String(partialRequests.count)), summary)
        XCTAssertTrue(summary.contains(String(plannedRequests.count)), summary)
        XCTAssertTrue(summary.contains(WalnutConnectionState.reading(.tempBasals).title), summary)
        XCTAssertFalse(summary.contains(WalnutLocalized("Прочитаны все")), summary)
        // Per-request details stay available behind the collapsed technical section.
        let toggle = try XCTUnwrap(sections.flatMap(\.rows).first { $0.id == "walnut.diagnostics.toggle.requests" })
        XCTAssertNotNil(toggle.action)
    }

    @MainActor
    func testMatchingTempBasalRecordConfirmsOperationOnceWithStableEventID() async throws {
        let commandAt = Date().addingTimeInterval(-60)
        let firstRead = commandAt.addingTimeInterval(-30)
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: firstRead,
                                            result: try makeWalnutUIResult(readAt: firstRead))
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        // The command is prepared after the first read, so the later matching
        // history record is not part of its baseline.
        let operation = try store.prepare(kind: .tempBasal,
                                          parameters: .init(rateSteps: 60, durationSeconds: 1800),
                                          at: commandAt, pumpTime: commandAt, automatic: true)
        try store.markTransmissionStarted(operation.id, at: commandAt.addingTimeInterval(5))
        try store.markUncertain(operation.id, reason: "test restart")

        let readAt = Date()
        let record = try makeWalnutUITempBasal(at: commandAt, rate: 60, delivered: 5)
        let finished = try XCTUnwrap(makeWalnutUIFinishedTempBasal(at: commandAt, resultCode: 1, rate: 60, delivered: 5))
        let base = try makeWalnutUIResult(readAt: readAt, tempBasals: [record])
        var result = WalnutReadResult(version: base.version, status: base.status,
            statusV2: base.statusV2, profiles: base.profiles, boluses: base.boluses,
            tempBasals: base.tempBasals, issues: base.issues, readAt: base.readAt,
            bolusRecordCount: base.bolusRecordCount, tempBasalRecordCount: base.tempBasalRecordCount,
            fullBoluses: base.fullBoluses, fullBolusRecordCount: base.fullBolusRecordCount,
            fullBolusHistoryComplete: base.fullBolusHistoryComplete,
            activeTempBasal: nil, finishedTempBasal: finished, alarms: base.alarms, refills: base.refills,
            readRequestsCompleted: base.readRequestsCompleted)
        result.dailyCounterAnchor = base.dailyCounterAnchor
        rig.transport.result = result

        rig.manager.refresh()
        try await drainMain()

        let confirmed = try XCTUnwrap(store.operation(operation.id))
        XCTAssertEqual(confirmed.phase, .confirmed)
        XCTAssertNotNil(confirmed.historyKey)
        XCTAssertEqual(confirmed.confirmedSteps, 5)
        let eventID = "apex:\(rig.manager.instanceID.uuidString):op:\(operation.id)"
        XCTAssertEqual(store.snapshot.events.filter { $0.id == eventID }.count, 1)
        XCTAssertNil(rig.manager.pumpStatusHighlight,
                     "Highlight must clear once nothing is uncertain")

        rig.manager.refresh()
        try await drainMain()
        XCTAssertEqual(store.snapshot.events.filter { $0.id == eventID }.count, 1,
                       "Repeated reads must not duplicate the confirmed event")
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    @MainActor
    func testSingleRefreshTapStartsOneReadWithoutDosing() async throws {
        let readAt = Date()
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let operation = try store.prepare(kind: .tempBasal,
                                          parameters: .init(rateSteps: 0, durationSeconds: 1800),
                                          at: readAt.addingTimeInterval(-600),
                                          pumpTime: readAt.addingTimeInterval(-600), automatic: true)
        try store.markTransmissionStarted(operation.id, at: readAt.addingTimeInterval(-590))
        try store.markUncertain(operation.id, reason: "test restart")
        let model = WalnutPumpViewModel(manager: rig.manager, now: { readAt.addingTimeInterval(30) })
        let overview = WalnutOverviewViewController(viewModel: model)
        overview.render()

        let refresh = try XCTUnwrap(overview.row(withID: "walnut.overview.refresh"))
        XCTAssertNotNil(refresh.action)
        let readsBefore = rig.transport.reads
        refresh.action?()
        try await drainMain()
        XCTAssertEqual(rig.transport.reads, readsBefore + 1)
        XCTAssertTrue(rig.transport.executions.isEmpty, "One tap must not send dosing commands")
        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)

        let history = WalnutHistoryViewController(viewModel: model)
        history.render()
        let unconfirmed = try XCTUnwrap(history.sections.first { $0.title == WalnutLocalized("Не подтверждены") })
        let texts = unconfirmed.rows.flatMap { [$0.title, $0.detail ?? ""] }.joined(separator: "\n")
        XCTAssertTrue(texts.contains(WalnutLocalized("Итог неизвестен")), texts)
        XCTAssertTrue(texts.contains(WalnutLocalized("Подтверждение от помпы не получено.")), texts)
        XCTAssertEqual(unconfirmed.footer, WalnutLocalized("Walnut сам не отправит эту команду повторно."))
        XCTAssertNotNil(history.row(withID: "walnut.history.refresh")?.action)
    }

    @MainActor
    func testConnectionShowsSavedPasswordStateAndFieldOnlyWhenNeeded() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WalnutUI-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let credentials = WalnutUICredentials()
        credentials.password = "123456"
        let transport = WalnutUITransport(result: try makeWalnutUIResult())
        let manager = WalnutPumpManager(transport: transport, credentials: credentials,
                                        storeURL: folder.appendingPathComponent("pump.json"))
        try manager.configure(serialNumber: "12345678")
        manager.setInsulinType(.novolog)
        manager.delegateQueue = .main
        let delegate = RecoveryDelegateSpy()
        manager.pumpManagerDelegate = delegate
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.refresh { continuation.resume(with: $0.map { _ in () }) }
        }
        try manager.confirmOnboarding()

        let model = WalnutPumpViewModel(manager: manager)
        let screen = WalnutConnectionViewController(viewModel: model, onboarding: false)
        screen.loadViewIfNeeded()
        screen.render()
        XCTAssertNil(screen.row(withID: "walnut.connection.password-row"),
                     "Saved password must not render an input field")
        let statusRow = try XCTUnwrap(screen.sections.flatMap(\.rows).first {
            $0.title == WalnutLocalized("Пароль B/P")
        })
        XCTAssertEqual(statusRow.detail, WalnutLocalized("Пароль сохранён на iPhone"))
        let change = try XCTUnwrap(screen.row(withID: "walnut.connection.change-password"))
        XCTAssertNotNil(change.action)
        XCTAssertEqual(try? credentials.password(for: "12345678"), "123456",
                       "Saved digits stay in the credential store, never in the field")
        let passwordField = screen.view.findTextField("walnut.password")
        XCTAssertEqual(passwordField?.text ?? "", "", "Saved digits must not be substituted")

        change.action?()
        XCTAssertNotNil(screen.row(withID: "walnut.connection.password-row"),
                        "Explicit change reveals the password field")

        manager.reportCommandError(WalnutConnectionError.passwordRequired, operationID: "missing-op")
        model.reload()
        screen.render()
        XCTAssertNotNil(screen.row(withID: "walnut.connection.password-row"),
                        "A repeated pump password request reveals the field")
    }

    @MainActor
    func testReadTimesUseOne24HourFormatInEnglishAndRussian() throws {
        let previous = UserDefaults.standard.object(forKey: "AppleLanguages")
        defer { UserDefaults.standard.set(previous, forKey: "AppleLanguages") }
        let date = Date(timeIntervalSince1970: 1_763_757_060) // 2026-11-21 15:31:00 MSK
        for language in ["en", "ru"] {
            UserDefaults.standard.set([language], forKey: "AppleLanguages")
            let text = WalnutFormat.date(date)
            XCTAssertFalse(text.contains("AM"), text)
            XCTAssertFalse(text.contains("PM"), text)
            XCTAssertTrue(text.contains(WalnutFormat.time(date)), text)
            XCTAssertTrue(WalnutFormat.time(date).contains(":"), text)
        }
    }

    @MainActor
    func testEnglishOverviewShowsConcreteUnconfirmedWarning() async throws {
        let previous = UserDefaults.standard.object(forKey: "AppleLanguages")
        UserDefaults.standard.set(["en"], forKey: "AppleLanguages")
        defer { UserDefaults.standard.set(previous, forKey: "AppleLanguages") }
        let readAt = Date().addingTimeInterval(-7200)
        let rig = try await makeWalnutUIRig(onboarding: false, readAt: readAt)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        // The command was sent after the last successful read.
        let commandAt = readAt.addingTimeInterval(3600)
        let operation = try store.prepare(kind: .tempBasal,
                                          parameters: .init(rateSteps: 0, durationSeconds: 1800),
                                          at: commandAt, pumpTime: commandAt, automatic: true)
        try store.markTransmissionStarted(operation.id, at: commandAt.addingTimeInterval(10))
        try store.markUncertain(operation.id, reason: "test restart")
        let model = WalnutPumpViewModel(manager: rig.manager, now: { readAt.addingTimeInterval(7200) })
        let overview = WalnutOverviewViewController(viewModel: model)
        overview.render()
        let notice = try XCTUnwrap(overview.sections.first { $0.title == "Needs attention" })
        let texts = notice.rows.flatMap { [$0.title, $0.detail ?? ""] }.joined(separator: "\n")
        XCTAssertTrue(texts.contains("Temp basal at"), texts)
        XCTAssertTrue(texts.contains("Command outcome unknown."), texts)
        XCTAssertTrue(texts.contains("Refresh pump data"), texts)
        XCTAssertEqual(rig.manager.pumpStatusHighlight?.localizedMessage,
                       "Command outcome unknown: temp basal.")
    }

    @MainActor
    func testDiagnosticsCountsPlannedRequestsByProtocolVersion() async throws {
        let base = try makeWalnutUIResult()
        let version410 = try WalnutVersion.decode(.init(type: 0xAA, commandID: 0xA3,
            payload: [0x31, 0, 0, 0, 0, 1, 1, 1, 4, 10]))
        let planned = WalnutReadRequest.requests(for: version410)
        XCTAssertFalse(planned.contains(.statusV2))
        XCTAssertTrue(planned.contains(.dailyStatistics))
        let result = WalnutReadResult(version: version410, status: base.status,
            statusV2: nil, profiles: base.profiles, boluses: base.boluses, tempBasals: base.tempBasals,
            readAt: base.readAt, bolusRecordCount: base.bolusRecordCount,
            tempBasalRecordCount: base.tempBasalRecordCount,
            fullBoluses: base.fullBoluses, fullBolusRecordCount: base.fullBolusRecordCount,
            fullBolusHistoryComplete: base.fullBolusHistoryComplete,
            readRequestsCompleted: planned.map(\.rawValue), dailyCounterAnchor: base.dailyCounterAnchor)
        let rig = try await makeWalnutUIRig(onboarding: true, result: result)
        defer { rig.cleanup() }
        let model = WalnutPumpViewModel(manager: rig.manager)
        let sections = WalnutDiagnosticsViewController(viewModel: model).makeSections()
        let summary = try XCTUnwrap(sections.first { $0.title == WalnutLocalized("Чтение состояния") }
            .flatMap { $0.rows.first?.detail })
        XCTAssertEqual(summary, WalnutLocalized("Прочитаны все \(planned.count) запросов."), summary)
        let requestsSection = sections.flatMap(\.rows).first { $0.id == "walnut.diagnostics.toggle.requests" }
        XCTAssertNotNil(requestsSection?.action)
    }

    @MainActor
    func testTargetedCommandReadbackShowsAsTargeted() async throws {
        let base = try makeWalnutUIResult()
        let targeted: [UInt8] = [WalnutReadRequest.status.rawValue, WalnutReadRequest.activeTempBasal.rawValue,
                                 WalnutReadRequest.finishedTempBasal.rawValue, WalnutReadRequest.tempBasals.rawValue]
        let result = WalnutReadResult(version: base.version, status: base.status,
            statusV2: base.statusV2, profiles: base.profiles, boluses: base.boluses, tempBasals: base.tempBasals,
            readAt: base.readAt, bolusRecordCount: base.bolusRecordCount,
            tempBasalRecordCount: base.tempBasalRecordCount,
            fullBoluses: base.fullBoluses, fullBolusRecordCount: base.fullBolusRecordCount,
            fullBolusHistoryComplete: base.fullBolusHistoryComplete,
            readRequestsCompleted: targeted, readRequestsPlanned: targeted)
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        // This is a stored targeted command readback, not a complete polling operation.
        var rawState = rig.manager.rawState
        rawState["observation"] = try JSONEncoder().encode(result)
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rawState, transport: rig.transport,
            credentials: WalnutUICredentials(), storeURL: rig.folder.appendingPathComponent("pump.json")))
        let model = WalnutPumpViewModel(manager: restored)
        let sections = WalnutDiagnosticsViewController(viewModel: model).makeSections()
        let summary = try XCTUnwrap(sections.first { $0.title == WalnutLocalized("Чтение состояния") }
            .flatMap { $0.rows.first?.detail })
        XCTAssertEqual(summary, WalnutLocalized("Целевое чтение: прочитаны все \(4) запросов."), summary)
    }

    @MainActor
    func testAuthFailureShowsPasswordFieldWithReasonWithoutChangeTap() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WalnutUI-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let credentials = WalnutUICredentials()
        credentials.password = "123456"
        let transport = WalnutUITransport(result: try makeWalnutUIResult())
        let manager = WalnutPumpManager(transport: transport, credentials: credentials,
                                        storeURL: folder.appendingPathComponent("pump.json"))
        try manager.configure(serialNumber: "12345678")
        manager.setInsulinType(.novolog)
        // Match the fixture's active 40-step profile. The automatic command
        // must pass reconciliation before the transport can reject credentials.
        manager.trioBasalScheduleProvider = {
            BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 0, value: 1.0)])
        }
        manager.delegateQueue = .main
        let delegate = RecoveryDelegateSpy()
        manager.pumpManagerDelegate = delegate
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.refresh { continuation.resume(with: $0.map { _ in () }) }
        }
        try manager.confirmOnboarding()
        let model = WalnutPumpViewModel(manager: manager)
        let screen = WalnutConnectionViewController(viewModel: model, onboarding: false)
        screen.loadViewIfNeeded()
        screen.render()
        XCTAssertNil(screen.row(withID: "walnut.connection.password-row"))

        // The pump rejects the saved B/P on a plain refresh: the field and the
        // reason must appear without any "Change password" tap.
        transport.readError = WalnutConnectionError.passwordRejected
        manager.refresh()
        try await drainMain()
        model.reload()
        screen.render()
        XCTAssertTrue(manager.passwordRequestedByPump)
        XCTAssertNotNil(screen.row(withID: "walnut.connection.password-row"))
        let reason = try XCTUnwrap(screen.sections.flatMap(\.rows).first {
            $0.title == WalnutLocalized("Требуется пароль")
        })
        XCTAssertEqual(reason.detail, WalnutConnectionError.passwordRejected.errorDescription)
        let passwordField = screen.view.findTextField("walnut.password")
        XCTAssertEqual(passwordField?.text ?? "", "", "Saved digits must not be substituted")

        // A successful read clears the request and hides the field again.
        transport.readError = nil
        manager.refresh()
        try await drainMain()
        model.reload()
        screen.render()
        XCTAssertFalse(manager.passwordRequestedByPump)
        XCTAssertNil(screen.row(withID: "walnut.connection.password-row"))

        // The command path (preflight): an auth failure while sending a command.
        XCTAssertFalse(manager.status.deliveryIsUncertain)
        manager.enactTempBasal(decisionId: nil, unitsPerHour: 0, for: 0) { _ in }
        try await drainMain()
        let execution = try XCTUnwrap(transport.executions.last)
        execution.completion(.failure(WalnutConnectionError.passwordRequired))
        try await drainMain()
        model.reload()
        screen.render()
        XCTAssertTrue(manager.passwordRequestedByPump)
        XCTAssertNotNil(screen.row(withID: "walnut.connection.password-row"))

        // The heartbeat path: an auth failure from the retained BLE subscription.
        transport.readError = nil
        manager.refresh()
        try await drainMain()
        manager.setMustProvideBLEHeartbeat(true)
        let heartbeatError = try XCTUnwrap(transport.heartbeatErrorHandler)
        heartbeatError(WalnutConnectionError.passwordRequired)
        try await drainMain()
        model.reload()
        screen.render()
        XCTAssertTrue(manager.passwordRequestedByPump)
        XCTAssertNotNil(screen.row(withID: "walnut.connection.password-row"))
    }

    @MainActor
    func testDiagnosticsRecoveryShowsUnresolvedWriteAfterTwelveDays() async throws {
        let readAt = Date()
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
        let model = WalnutPumpViewModel(manager: rig.manager, now: { readAt.addingTimeInterval(30) })
        let diagnostics = WalnutDiagnosticsViewController(viewModel: model)
        let button = try XCTUnwrap(diagnostics.makeSections().flatMap(\.rows).first {
            $0.id == "walnut.diagnostics.recover-control"
        })

        button.action?()
        try await drainMain()

        XCTAssertEqual(model.controlRecovery?.succeeded, false)
        XCTAssertEqual(model.controlRecovery?.title, WalnutLocalized("Управление ещё заблокировано"))
        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)
        XCTAssertNil(store.operation(operation.id)?.dosingBlockReleasedAt)
        XCTAssertTrue(rig.transport.executions.isEmpty)
        XCTAssertFalse(model.state.unconfirmedOperations.isEmpty)
        XCTAssertThrowsError(try rig.manager.validateDelivery())
    }

    @MainActor
    func testDiagnosticsRecoveryButtonReportsPartialReadAndKeepsBlock() async throws {
        let readAt = Date()
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let commandAt = readAt.addingTimeInterval(-24 * 3600)
        let operation = try store.prepare(kind: .tempBasal,
            parameters: .init(rateSteps: 0, durationSeconds: 1800),
            at: commandAt, pumpTime: commandAt, automatic: true, id: "tbr-partial")
        try store.markTransmissionStarted(operation.id, at: commandAt.addingTimeInterval(10))
        try store.markUncertain(operation.id, reason: "test restart")
        let base = try makeWalnutUIResult(readAt: readAt.addingTimeInterval(60))
        let completed: [UInt8] = [0x31, 0x00, 0x0C, 0x08, 0x21, 0x27, 0x01]
        rig.transport.result = WalnutReadResult(version: base.version, status: base.status,
            statusV2: base.statusV2, profiles: base.profiles, boluses: base.boluses,
            tempBasals: base.tempBasals, issues: [WalnutLocalized("Нет ответа на чтение активного TBR")],
            readAt: base.readAt, bolusRecordCount: base.bolusRecordCount,
            tempBasalRecordCount: base.tempBasalRecordCount, fullBoluses: base.fullBoluses,
            fullBolusRecordCount: base.fullBolusRecordCount,
            fullBolusHistoryComplete: base.fullBolusHistoryComplete,
            readRequestsCompleted: completed, readRequestsPlanned: base.readRequestsPlanned)
        let model = WalnutPumpViewModel(manager: rig.manager, now: { base.readAt.addingTimeInterval(30) })
        let diagnostics = WalnutDiagnosticsViewController(viewModel: model)
        let button = try XCTUnwrap(diagnostics.makeSections().flatMap(\.rows).first {
            $0.id == "walnut.diagnostics.recover-control"
        })

        button.action?()
        try await drainMain()

        XCTAssertEqual(model.controlRecovery?.succeeded, false)
        XCTAssertEqual(model.controlRecovery?.title, WalnutLocalized("Управление ещё заблокировано"))
        XCTAssertTrue(model.controlRecovery?.detail.contains(WalnutConnectionState.reading(.activeTempBasal).title) == true)
        XCTAssertNil(store.operation(operation.id)?.dosingBlockReleasedAt)
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    @MainActor
    func testRecoveryCallbackUsesItsOwnReadWhenAnotherReadFinishesFirst() async throws {
        let readAt = Date()
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let model = WalnutPumpViewModel(manager: rig.manager, now: { readAt.addingTimeInterval(30) })
        rig.transport.completesReadsImmediately = false
        let partial = try makeWalnutUIResult(readAt: readAt.addingTimeInterval(10))
        rig.transport.result = WalnutReadResult(version: partial.version, status: partial.status,
            statusV2: partial.statusV2, profiles: partial.profiles, boluses: partial.boluses,
            tempBasals: partial.tempBasals, readAt: partial.readAt,
            bolusRecordCount: partial.bolusRecordCount, tempBasalRecordCount: partial.tempBasalRecordCount,
            fullBoluses: partial.fullBoluses, fullBolusRecordCount: partial.fullBolusRecordCount,
            fullBolusHistoryComplete: true,
            readRequestsCompleted: [0x31, 0x00, 0x0C, 0x08, 0x21, 0x27, 0x01],
            readRequestsPlanned: partial.readRequestsPlanned)

        model.recoverControl()
        rig.transport.completeNextRead()
        rig.transport.result = try makeWalnutUIResult(readAt: readAt.addingTimeInterval(20))
        rig.manager.refresh()
        rig.transport.completeNextRead()
        try await drainMain()

        XCTAssertEqual(model.controlRecovery?.succeeded, false)
        XCTAssertTrue(model.controlRecovery?.detail.contains(WalnutConnectionState.reading(.activeTempBasal).title) == true)
    }

    @MainActor
    func testRecoveryReportsTrioPublicationFailure() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let model = WalnutPumpViewModel(manager: rig.manager)
        rig.delegate.publicationError = WalnutConnectionError.readFailed("сохранение истории Trio")

        model.recoverControl()
        try await drainMain()

        XCTAssertEqual(model.controlRecovery?.succeeded, false)
        XCTAssertTrue(model.controlRecovery?.detail.contains("сохранение истории Trio") == true)
    }

    @MainActor
    func testRecoveryDoesNotClaimSuccessWhilePumpIsLocked() async throws {
        let result = try makeWalnutUIResult(locked: true)
        let rig = try await makeWalnutUIRig(onboarding: true, result: result)
        defer { rig.cleanup() }
        let model = WalnutPumpViewModel(manager: rig.manager)

        model.recoverControl()
        try await drainMain()

        XCTAssertEqual(model.controlRecovery?.succeeded, false)
        XCTAssertTrue(model.controlRecovery?.detail.contains(WalnutLocalized("меню помпы")) == true)
    }

    @MainActor
    func testNextReadClearsPreviousRecoveryResult() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let model = WalnutPumpViewModel(manager: rig.manager)
        model.recoverControl()
        try await drainMain()
        XCTAssertNotNil(model.controlRecovery)

        model.refreshPumpData()
        XCTAssertNil(model.controlRecovery)
        try await drainMain()
        XCTAssertNil(model.controlRecovery)
    }

    @MainActor
    func testDiagnosticsRecoveryDoesNotClaimSuccessForStaleCallback() async throws {
        let readAt = Date()
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        var now = readAt
        let model = WalnutPumpViewModel(manager: rig.manager, now: { now })
        let diagnostics = WalnutDiagnosticsViewController(viewModel: model)
        let button = try XCTUnwrap(diagnostics.makeSections().flatMap(\.rows).first {
            $0.id == "walnut.diagnostics.recover-control"
        })

        button.action?()
        now = readAt.addingTimeInterval(121)
        try await drainMain()

        XCTAssertEqual(model.controlRecovery?.succeeded, false)
        XCTAssertEqual(model.controlRecovery?.detail, WalnutLocalized("Данные этого чтения уже устарели. Повтори проверку."))
    }

    // Build 32–34 ordinary reads complete 0x31, 0x00, 0x26, 0x0C, 0x0B, 0x21, 0x08 and never 0x27
    // (the BLE plan is pinned by WalnutBLETraceTests). A temp basal confirmed by 0x0B reaches the
    // Walnut journal and Trio, so the history screen must list it from that journal.
    @MainActor
    func testHistoryScreenListsTempBasalConfirmedByOrdinaryReadWithoutTBRHistoryRegister() async throws {
        let readAt = Date()
        let base = try makeWalnutUIResult(readAt: readAt)
        let start = readAt.addingTimeInterval(-3600)
        let finished = try XCTUnwrap(makeWalnutUIFinishedTempBasal(at: start, resultCode: 1, rate: 60, delivered: 30))
        let ordinary = base.readRequestsCompleted.filter { $0 != WalnutReadRequest.tempBasals.rawValue }
        var result = WalnutReadResult(version: base.version, status: base.status, statusV2: base.statusV2,
            profiles: base.profiles, boluses: base.boluses, tempBasals: [], readAt: readAt,
            bolusRecordCount: base.bolusRecordCount, tempBasalRecordCount: 0,
            fullBoluses: base.fullBoluses, fullBolusRecordCount: base.fullBolusRecordCount,
            fullBolusHistoryComplete: true, finishedTempBasal: finished,
            readRequestsCompleted: ordinary, readRequestsPlanned: ordinary)
        result.dailyCounterAnchor = base.dailyCounterAnchor
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt, result: result)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)

        let stored = store.snapshot.tempBasals.filter { !$0.active && $0.finality == .completed }
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored.first?.deliveredSteps, 30)
        XCTAssertEqual(store.snapshot.events.filter { $0.kind == .tempBasal }.count, 1)
        XCTAssertTrue(store.snapshot.outbox.isEmpty, "Trio stored the event")

        rig.manager.refresh()
        try await drainMain()
        XCTAssertEqual(store.snapshot.events.filter { $0.kind == .tempBasal }.count, 1, "a repeated read adds no duplicate")
        XCTAssertTrue(rig.transport.executions.isEmpty)

        let model = WalnutPumpViewModel(manager: rig.manager, now: { readAt.addingTimeInterval(30) })
        let history = WalnutHistoryViewController(viewModel: model)
        history.render()
        let section = try XCTUnwrap(history.sections.first { $0.title == WalnutLocalized("История временного базала") })
        XCTAssertEqual(section.rows.count, 1)
        XCTAssertEqual(section.rows.first?.title, stored.first.map { WalnutFormat.date($0.startDate) })
    }

    // Antigravity on 32a62cf: a heartbeat whose BolusGate skipped 0x01/0x21 after a full read
    // reconciled the picture, yet the overview fell back to "Не сверена".
    @MainActor
    func testHeartbeatThatSkipsBolusJournalKeepsOverviewHistorySyncFresh() async throws {
        let first = Date().addingTimeInterval(-60)
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: first)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        XCTAssertEqual(store.snapshot.lastFullBolusHistoryAt, first)

        let heartbeat = Date()
        let base = try makeWalnutUIResult(readAt: heartbeat)
        let skipped = base.readRequestsCompleted.filter {
            ![WalnutReadRequest.boluses.rawValue, WalnutReadRequest.fullBoluses.rawValue].contains($0)
        }
        var result = WalnutReadResult(version: base.version, status: base.status, statusV2: base.statusV2,
            profiles: base.profiles, boluses: [], tempBasals: base.tempBasals, readAt: heartbeat,
            bolusRecordCount: 0, tempBasalRecordCount: base.tempBasalRecordCount,
            fullBoluses: nil, fullBolusRecordCount: nil, fullBolusHistoryComplete: false,
            readRequestsCompleted: skipped, readRequestsPlanned: skipped)
        result.dailyCounterAnchor = base.dailyCounterAnchor
        rig.transport.result = result
        rig.manager.refresh()
        try await drainMain()

        XCTAssertEqual(store.snapshot.lastFullBolusHistoryAt, first)
        XCTAssertEqual(store.snapshot.lastReconciledAt, heartbeat)
        // lastSync is the dosing gate. It also needs the full control state, and this read did not
        // complete 0x21 without the quiet-status flag the BLE session sets when it skips it.
        XCTAssertEqual(result.missingDeliveryStateRequests, [.boluses])
        XCTAssertFalse(rig.manager.readContainsControlState(result))
        XCTAssertNil(rig.manager.lastSync)
        XCTAssertEqual(rig.manager.lastHistorySync, heartbeat)
        let model = WalnutPumpViewModel(manager: rig.manager, now: { heartbeat.addingTimeInterval(10) })
        let overview = WalnutOverviewViewController(viewModel: model)
        overview.render()
        XCTAssertEqual(overview.row(withID: "walnut.overview.history-sync")?.detail, WalnutFormat.date(heartbeat))
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    // The build 34 ordinary read: completed = planned = 0x31, 0x00, 0x26, 0x0C, 0x0B, 0x21, 0x08
    // (no 0x01, 0x0A or 0x27) after an earlier full read. The overview reports that read.
    @MainActor
    func testBuild34OrdinaryReadRequestSetKeepsOverviewHistorySyncFresh() async throws {
        let first = Date().addingTimeInterval(-60)
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: first)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)

        let readAt = Date()
        let base = try makeWalnutUIResult(readAt: readAt)
        XCTAssertFalse(base.status.tempBasalActive)
        let ordinary: [UInt8] = [WalnutReadRequest.version, .status, .dailyStatistics, .statusV2,
                                 .finishedTempBasal, .boluses, .profiles].map(\.rawValue)
        var result = WalnutReadResult(version: base.version, status: base.status, statusV2: base.statusV2,
            profiles: base.profiles, boluses: base.boluses, tempBasals: [], readAt: readAt,
            bolusRecordCount: base.bolusRecordCount, tempBasalRecordCount: 0,
            fullBoluses: nil, fullBolusRecordCount: nil, fullBolusHistoryComplete: false,
            readRequestsCompleted: ordinary, readRequestsPlanned: ordinary)
        result.dailyCounterAnchor = base.dailyCounterAnchor
        rig.transport.result = result
        rig.manager.refresh()
        try await drainMain()

        XCTAssertEqual(store.snapshot.lastHistoryReadAt, readAt)
        XCTAssertEqual(rig.manager.lastHistorySync, readAt)
        let model = WalnutPumpViewModel(manager: rig.manager, now: { readAt.addingTimeInterval(10) })
        let overview = WalnutOverviewViewController(viewModel: model)
        overview.render()
        XCTAssertEqual(overview.row(withID: "walnut.overview.history-sync")?.detail, WalnutFormat.date(readAt))
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }

    // Ordinary viewing and refresh, no dose attempted: the overview shows the synchronised full
    // history next to the unknown bolus outcome, while every dosing gate stays closed.
    @MainActor
    func testRefreshShowsSyncedHistoryOnOverviewWhileBolusOutcomeStaysUnknown() async throws {
        let readAt = Date()
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let commandAt = readAt.addingTimeInterval(-60)
        let operation = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 20),
                                          at: commandAt, pumpTime: commandAt, automatic: true)
        try store.markTransmissionStarted(operation.id, at: commandAt)
        try store.markUncertain(operation.id, reason: "The response to the sent command was lost. Checking pump history.")

        let model = WalnutPumpViewModel(manager: rig.manager, now: { readAt.addingTimeInterval(30) })
        let overview = WalnutOverviewViewController(viewModel: model)
        overview.render()
        try XCTUnwrap(overview.row(withID: "walnut.overview.refresh")?.action)()
        try await drainMain()
        model.reload()
        overview.render()

        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)
        XCTAssertEqual(store.snapshot.lastFullBolusHistoryAt, store.snapshot.lastHistoryReadAt)
        XCTAssertTrue(store.snapshot.outbox.isEmpty)
        XCTAssertNil(store.snapshot.lastReconciledAt)
        XCTAssertNil(rig.manager.lastSync)
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
        XCTAssertFalse(model.state.canStartNewCommand)
        XCTAssertTrue(rig.transport.executions.isEmpty)
        XCTAssertEqual(rig.manager.pumpStatusHighlight?.localizedMessage, WalnutLocalized("Результат команды неизвестен: болюс."))

        let synced = try XCTUnwrap(overview.row(withID: "walnut.overview.history-sync"))
        XCTAssertEqual(synced.title, WalnutLocalized("История сверена с Trio"))
        XCTAssertEqual(synced.detail, WalnutFormat.date(readAt))
        let notice = try XCTUnwrap(overview.sections.first { $0.title == WalnutLocalized("Требует проверки") })
        let texts = notice.rows.flatMap { [$0.title, $0.detail ?? ""] }.joined(separator: "\n")
        XCTAssertTrue(texts.contains(WalnutLocalized("Болюс")), texts)
        XCTAssertEqual(notice.footer, WalnutLocalized("Walnut сам не отправит эту команду повторно."))
    }

    // Build 34 bench: an automatic bolus whose reply was lost, then full reads that reached Trio.
    // The outcome stays unknown and no dose may follow, but the synchronised history must be shown
    // as such instead of "connect and read the pump" / "history not reconciled".
    @MainActor
    func testUnknownBolusOutcomeKeepsDosingHeldWhileSyncedHistoryIsReported() async throws {
        let readAt = Date()
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let commandAt = readAt.addingTimeInterval(-60)
        let operation = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 20),
                                          at: commandAt, pumpTime: commandAt, automatic: true)
        try store.markTransmissionStarted(operation.id, at: commandAt)
        try store.markUncertain(operation.id, reason: "The response to the sent command was lost. Checking pump history.")

        rig.manager.refresh()
        try await drainMain()

        // Safety gate: unchanged and held.
        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)
        XCTAssertNil(store.snapshot.lastReconciledAt)
        XCTAssertNil(rig.manager.lastSync)
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
        XCTAssertTrue(store.snapshot.outbox.isEmpty)

        // The consumer-visible fresh mark of the synchronised history.
        let model = WalnutPumpViewModel(manager: rig.manager, now: { readAt.addingTimeInterval(30) })
        XCTAssertEqual(model.state.lastSync, readAt)
        XCTAssertTrue(model.state.deliveryIsUncertain)
        XCTAssertFalse(model.state.canStartNewCommand)

        func reason(_ error: PumpManagerError?) -> String? {
            guard let error else { return nil }
            if case .configuration(let inner?) = error { return inner.localizedDescription }
            if case .communication(let inner?) = error { return inner.localizedDescription }
            return error.localizedDescription
        }
        let expected = WalnutLocalized("История помпы сверена в \(WalnutFormat.time(readAt)). Исход команды неизвестен: \(WalnutFormat.operationKind(.bolus).lowercased()). Walnut не отправит новую дозу, пока история помпы не подтвердит исход.")
        var automaticBolus: String?, automaticTempBasal: String?, manualBolus: PumpManagerError?
        let done = expectation(description: "dosing refused")
        done.expectedFulfillmentCount = 3
        rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .automatic) { automaticBolus = reason($0); done.fulfill() }
        rig.manager.enactTempBasal(decisionId: nil, unitsPerHour: 0.5, for: 1800) { automaticTempBasal = reason($0); done.fulfill() }
        rig.manager.enactBolus(decisionId: nil, units: 1, activationType: .manualRecommendationAccepted) { manualBolus = $0; done.fulfill() }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(automaticBolus, expected)
        XCTAssertEqual(automaticTempBasal, expected)
        XCTAssertNotNil(manualBolus)
        XCTAssertTrue(rig.transport.executions.isEmpty, "An unknown outcome never permits another dose")
        XCTAssertEqual(store.operation(operation.id)?.phase, .uncertain)
        XCTAssertEqual(store.snapshot.operations.filter { $0.kind == .bolus }.map(\.id), [operation.id])
    }

    @MainActor
    private func drainMain() async throws {
        let done = XCTestExpectation(description: "Main queue drained")
        DispatchQueue.main.async { done.fulfill() }
        await fulfillment(of: [done], timeout: 2)
    }
}

private extension UIView {
    func findTextField(_ identifier: String) -> UITextField? {
        if let field = self as? UITextField, field.accessibilityIdentifier == identifier { return field }
        return subviews.compactMap { $0.findTextField(identifier) }.first
    }
}

/// The temp basal section of the history screen: the reconciled journal first, then 0x27 rows it
/// does not hold, without a final amount the pump did not report.
final class WalnutHistoryTempBasalTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_795_000_210) // second 10 of its minute

    private func stamp(_ record: WalnutTempBasalRecord) -> String {
        record.pumpClock.rawStamp.map { String(format: "%02x", $0) }.joined()
    }

    private func evidence(key: String, at date: Date, rateSteps: Int? = 60, percent: Int? = nil,
                          delivered: Int = 0, end: Date? = nil, active: Bool = false,
                          finality: PumpHistoryFinality = .unknown, measured: Bool? = nil,
                          estimatedEnd: Date? = nil) throws -> PumpTempBasalEvidence {
        var record = PumpTempBasalEvidence(rawClockKey: key, startDate: date, plannedDuration: 1800,
            rateSteps: rateSteps, percent: percent, deliveredSteps: delivered, actualEndDate: end,
            active: active, finality: finality)
        record.progressMeasured = measured
        guard let estimatedEnd else { return record }
        // estimatedEndDate is set only by PumpStore; build the stored form.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        object["estimatedEndDate"] = estimatedEnd.timeIntervalSinceReferenceDate
        return try JSONDecoder().decode(PumpTempBasalEvidence.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func outcome(_ row: WalnutRow) -> String { String((row.detail ?? "").split(separator: "\n").last ?? "") }

    @MainActor private func drainMain() async throws {
        let done = XCTestExpectation(description: "Main queue drained")
        DispatchQueue.main.async { done.fulfill() }
        await fulfillment(of: [done], timeout: 2)
    }

    func testWithoutJournalTheTableKeepsItsOriginalRowsAndPumpClockFooter() throws {
        let a = try makeWalnutUITempBasal(at: start, rate: 60, delivered: 10)
        let b = try makeWalnutUITempBasal(at: start.addingTimeInterval(-7200), rate: 40, delivered: 20)
        let rows = WalnutHistoryViewController.tempBasalRows(journal: nil, table: [a, b])
        XCTAssertEqual(rows.map(\.title), [a.pumpClock.minuteDescription, b.pumpClock.minuteDescription])
        XCTAssertEqual(rows.first?.detail, WalnutLocalized(
            "\(WalnutFormat.units(1.5, WalnutLocalized("ЕД/ч"))) · \(30) мин\nПомпа записала \(WalnutFormat.units(0.25, WalnutLocalized("ЕД")))"))
        let read = try makeWalnutUIResult()
        XCTAssertEqual(WalnutHistoryViewController.tempBasalFooter(journal: nil, table: read),
                       WalnutHistoryViewController.historyFooter(read: read.tempBasals.count, total: read.tempBasalRecordCount))
    }

    // The 0x27 decoder keeps the seconds byte, and the importer keys a row by the full stamp.
    func testTwoTableStartsInOneMinuteStaySeparateRows() throws {
        let first = try makeWalnutUITempBasal(at: start, rate: 60)
        let second = try makeWalnutUITempBasal(at: start.addingTimeInterval(20), rate: 60)
        XCTAssertEqual(first.pumpClock.rawStamp.prefix(5), second.pumpClock.rawStamp.prefix(5))
        XCTAssertNotEqual(stamp(first), stamp(second))
        let journal = [try evidence(key: stamp(first), at: start, delivered: 10, end: start.addingTimeInterval(1800), finality: .completed)]
        let rows = WalnutHistoryViewController.tempBasalRows(journal: journal, table: [first, second])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.last?.title, second.pumpClock.minuteDescription)
    }

    func testOldTableRowAndNewReconciledRowAppearOnceEach() throws {
        let archived = try makeWalnutUITempBasal(at: start, rate: 60, delivered: 10)
        let older = try makeWalnutUITempBasal(at: start.addingTimeInterval(-86_400), rate: 40, delivered: 20)
        let newer = start.addingTimeInterval(3600)
        let journal = [
            try evidence(key: stamp(archived), at: start, delivered: 10, end: start.addingTimeInterval(1800), finality: .completed),
            try evidence(key: "newer", at: newer, delivered: 30, end: newer.addingTimeInterval(1800), finality: .completed),
        ]
        let rows = WalnutHistoryViewController.tempBasalRows(journal: journal, table: [archived, older])
        XCTAssertEqual(rows.map(\.title), [WalnutFormat.date(newer), WalnutFormat.date(start), older.pumpClock.minuteDescription])
        let footer = WalnutHistoryViewController.tempBasalFooter(journal: journal,
            table: try makeWalnutUIResult(tempBasals: [archived, older]))
        XCTAssertTrue(footer.contains(WalnutLocalized(" Только из архива помпы 0x27: \(1), время — по часам помпы.")), footer)
    }

    func testTerminalPhysicalStampIsTheOnlyAliasThatHidesATableRow() throws {
        let table = try makeWalnutUITempBasal(at: start, rate: 60, delivered: 10)
        var moved = try evidence(key: "0000000000aa", at: start, delivered: 10, end: start.addingTimeInterval(1800), finality: .completed)
        XCTAssertEqual(WalnutHistoryViewController.tempBasalRows(journal: [moved], table: [table]).count, 2)
        moved.terminalStartClock = table.pumpClock
        XCTAssertEqual(WalnutHistoryViewController.tempBasalRows(journal: [moved], table: [table]).count, 1)
    }

    func testOnlyAReportedEndShowsTheDeliveredAmountAsRecordedByThePump() throws {
        let end = start.addingTimeInterval(600)
        let units = { (steps: Int) in WalnutFormat.units(Double(steps) * 0.025, WalnutLocalized("ЕД")) }
        let journal = [
            try evidence(key: "a", at: start, delivered: 5, active: true),
            try evidence(key: "b", at: start.addingTimeInterval(-1), delivered: 0, active: true, measured: false),
            try evidence(key: "c", at: start.addingTimeInterval(-2), delivered: 7, estimatedEnd: end),
            try evidence(key: "d", at: start.addingTimeInterval(-3), delivered: 7),
            try evidence(key: "e", at: start.addingTimeInterval(-4), delivered: 10, end: end, finality: .cancelled),
            try evidence(key: "f", at: start.addingTimeInterval(-5), delivered: 30, end: start.addingTimeInterval(1795), finality: .completed),
            try evidence(key: "g", at: start.addingTimeInterval(-6), rateSteps: nil, percent: nil),
        ]
        let rows = WalnutHistoryViewController.tempBasalRows(journal: journal, table: [])
        let outcomes = rows.map(outcome)
        XCTAssertEqual(outcomes[0], WalnutLocalized("Идёт. Подано к моменту чтения: \(units(5))"))
        XCTAssertEqual(outcomes[1], WalnutLocalized("Идёт. Подача не измерена"))
        XCTAssertEqual(outcomes[2], WalnutLocalized("Окончание оценено: \(WalnutFormat.time(end)). Итоговый объём помпа не подтвердила"))
        XCTAssertEqual(outcomes[3], WalnutLocalized("Итог помпа не подтвердила"))
        XCTAssertEqual(outcomes[4], WalnutLocalized("Отменён в \(WalnutFormat.time(end)). Помпа записала \(units(10))"))
        XCTAssertEqual(outcomes[5], WalnutLocalized("Завершён в \(WalnutFormat.time(start.addingTimeInterval(1795))). Помпа записала \(units(30))"))
        for text in outcomes[0...3] + [outcomes[6]] { XCTAssertFalse(text.contains(WalnutLocalized("Помпа записала \(units(0))")), text) }
        XCTAssertTrue(rows[6].detail?.hasPrefix(WalnutLocalized("Ставка неизвестна")) == true, rows[6].detail ?? "")
        XCTAssertFalse(rows.contains { $0.detail?.contains("0 %") == true })
        XCTAssertEqual(WalnutHistoryViewController.tempBasalFooter(journal: journal, table: nil), WalnutLocalized(
            "Подтверждено помпой: \(2), без подтверждённого итога: \(5). Время — по часовому поясу iPhone."))
    }

    private func ordinaryRead(at readAt: Date, finished: WalnutFinishedTempBasal?) throws -> WalnutReadResult {
        let base = try makeWalnutUIResult(readAt: readAt)
        let ordinary = base.readRequestsCompleted.filter { $0 != WalnutReadRequest.tempBasals.rawValue }
        var result = WalnutReadResult(version: base.version, status: base.status, statusV2: base.statusV2,
            profiles: base.profiles, boluses: base.boluses, tempBasals: [], readAt: readAt,
            bolusRecordCount: base.bolusRecordCount, tempBasalRecordCount: 0,
            fullBoluses: base.fullBoluses, fullBolusRecordCount: base.fullBolusRecordCount,
            fullBolusHistoryComplete: true, finishedTempBasal: finished,
            readRequestsCompleted: ordinary, readRequestsPlanned: ordinary)
        result.dailyCounterAnchor = base.dailyCounterAnchor
        return result
    }

    // Ordinary path: a cancelled 0x0B, a later read without it, and a restart without a stored read.
    @MainActor
    func testCancelledTempBasalStaysOneRowAcrossAReadWithoutItAndARestartWithoutStoredRead() async throws {
        let readAt = Date()
        let begun = readAt.addingTimeInterval(-3600)
        let ended = begun.addingTimeInterval(600)
        let finished = try XCTUnwrap(makeWalnutUIFinishedTempBasal(at: begun, resultCode: 2, rate: 60, delivered: 10, endingAt: ended))
        let rig = try await makeWalnutUIRig(onboarding: true, readAt: readAt, result: try ordinaryRead(at: readAt, finished: finished))
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        XCTAssertEqual(store.snapshot.tempBasals.filter { $0.finality == .cancelled }.count, 1)

        let later = readAt.addingTimeInterval(60)
        rig.transport.result = try ordinaryRead(at: later, finished: nil)
        rig.manager.refresh()
        try await drainMain()
        XCTAssertEqual(store.snapshot.events.filter { $0.kind == .tempBasal }.count, 1)
        XCTAssertTrue(rig.transport.executions.isEmpty)

        rig.manager.storedSnapshot = nil
        let model = WalnutPumpViewModel(manager: rig.manager, now: { later.addingTimeInterval(30) })
        XCTAssertNil(model.state.snapshot)
        let history = WalnutHistoryViewController(viewModel: model)
        history.render()
        XCTAssertNil(history.contentUnavailableConfiguration)
        let section = try XCTUnwrap(history.sections.first { $0.title == WalnutLocalized("История временного базала") })
        XCTAssertEqual(section.rows.count, 1)
        XCTAssertEqual(section.rows.first.map(outcome), WalnutLocalized(
            "Отменён в \(WalnutFormat.time(ended)). Помпа записала \(WalnutFormat.units(0.25, WalnutLocalized("ЕД")))"))
    }
}

/// Trio+ stamps the Home "last pump communication" time on every status update (OpenAPS_Battery.date
/// in DeviceDataManager.storeBatteryStatus). A read the pump never answered must not produce one.
final class WalnutPumpContactStatusTests: XCTestCase {
    @MainActor private func drainMain() async throws {
        let done = XCTestExpectation(description: "Main queue drained")
        DispatchQueue.main.async { done.fulfill() }
        await fulfillment(of: [done], timeout: 2)
    }

    @MainActor
    func testConnectionFailureSendsNoStatusUpdateButKeepsStateAndErrorVisible() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        try await drainMain()
        let before = rig.manager.status
        let updates = rig.delegate.statusUpdates.count
        let states = rig.delegate.rawStates.count
        let readsBefore = rig.transport.reads

        for error in [WalnutConnectionError.notFound, .disconnected, .timeout("connection")] {
            rig.transport.readError = error
            rig.manager.refresh()
            try await drainMain()
        }

        XCTAssertEqual(rig.transport.reads, readsBefore + 3)
        XCTAssertEqual(rig.delegate.statusUpdates.count, updates, "no pump answer, no status update")
        XCTAssertEqual(rig.manager.status, before)
        XCTAssertGreaterThan(rig.delegate.rawStates.count, states, "the failure is still persisted")
        XCTAssertNotNil(rig.manager.lastError, "the read error stays visible in Walnut")
        XCTAssertTrue(rig.transport.executions.isEmpty)

        rig.transport.readError = nil
        rig.transport.result = try makeWalnutUIResult()
        rig.manager.refresh()
        try await drainMain()
        XCTAssertEqual(rig.delegate.statusUpdates.count, updates + 1, "an answered read still reports status")
    }

    // A manager restored from rawState after an app restart has reported nothing yet; its first
    // failed read must not send a status update either.
    @MainActor
    func testFirstFailedReadAfterRestoreSendsNoStatusUpdate() async throws {
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        try await drainMain()
        let transport = WalnutUITransport(result: try makeWalnutUIResult())
        transport.readError = WalnutConnectionError.notFound
        // The restarted app opens a copy of the same journal; the original manager keeps its file.
        let copy = rig.folder.appendingPathComponent("restored-pump.json")
        try FileManager.default.copyItem(at: rig.folder.appendingPathComponent("pump.json"), to: copy)
        let restored = try XCTUnwrap(WalnutPumpManager(rawState: rig.manager.rawState, transport: transport,
            credentials: WalnutUICredentials(), storeURL: copy))
        XCTAssertNotNil(restored.snapshot, "the last read survives the restart")
        // Trio's order: delegate first, then its queue, which sends the one initial status.
        let delegate = RecoveryDelegateSpy()
        restored.pumpManagerDelegate = delegate
        restored.delegateQueue = .main
        try await drainMain()
        try await drainMain()
        XCTAssertEqual(delegate.statusUpdates.count, 1, "attaching sends only the initial status; history publication is not pump contact")
        let updates = delegate.statusUpdates.count
        let states = delegate.rawStates.count

        restored.refresh()
        try await drainMain()

        XCTAssertEqual(transport.reads, 1)
        XCTAssertEqual(delegate.statusUpdates.count, updates, "no pump answer after restart, no status update")
        XCTAssertGreaterThan(delegate.rawStates.count, states)
        XCTAssertNotNil(restored.lastError)
        XCTAssertTrue(transport.executions.isEmpty)
    }
}
