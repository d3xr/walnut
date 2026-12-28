// SPDX-License-Identifier: MIT
import UIKit
import WalnutProtocol
import WalnutState

final class WalnutDiagnosticsViewController: WalnutTableViewController {
    private var expanded: Set<String> = []

    init(viewModel: WalnutPumpViewModel) {
        super.init(viewModel: viewModel, title: WalnutLocalized("Диагностика"))
    }

    override func makeSections() -> [WalnutSection] {
        let state = viewModel.state
        var versionRows = [
            WalnutRow(title: WalnutLocalized("Прошивка"),
                      detail: state.snapshot?.version.firmwareText ?? WalnutLocalized("Нет данных")),
            WalnutRow(title: WalnutLocalized("Протокол"),
                      detail: state.snapshot?.version.protocolText ?? WalnutLocalized("Нет данных")),
            WalnutRow(title: WalnutLocalized("Часы помпы"),
                      detail: state.snapshot?.status.pumpClock.description ?? WalnutLocalized("Нет данных")),
            WalnutRow(title: WalnutLocalized("Последнее чтение помпы"),
                      detail: state.snapshot.map { WalnutFormat.date($0.readAt) } ?? WalnutLocalized("Нет данных"))
        ]
        if let minutes = state.actionableClockDriftMinutes {
            versionRows.append(WalnutRow(id: "walnut.diagnostics.clock-drift",
                                         title: WalnutLocalized("Расхождение часов с iPhone"),
                                         detail: WalnutLocalized("\(minutes) мин"),
                                         symbol: "clock.badge.exclamationmark", color: .systemOrange))
        }
        if let error = state.error {
            versionRows.append(WalnutRow(title: WalnutLocalized("Последняя ошибка"), detail: error,
                                         symbol: "exclamationmark.triangle", color: .systemOrange))
        }
        versionRows += (state.snapshot?.issues ?? []).map {
            WalnutRow(title: WalnutLocalized("Ошибка чтения"), detail: $0, symbol: "exclamationmark.triangle")
        }

        let journal = state.journal
        var historyRows = [
            WalnutRow(title: WalnutLocalized("Последнее чтение истории"),
                      detail: journal?.lastHistoryReadAt.map(WalnutFormat.date) ?? WalnutLocalized("Нет данных")),
            WalnutRow(title: WalnutLocalized("Чтение полной истории болюсов"),
                      detail: journal?.lastFullBolusHistoryAt.map(WalnutFormat.date) ?? WalnutLocalized("Нет данных")),
            WalnutRow(title: WalnutLocalized("Синхронизация"), detail: reconciliationDetail(state: state))
        ]
        historyRows += (journal?.activeHistoryIssues(at: viewModel.now()) ?? []).map {
            WalnutRow(title: WalnutLocalized("Требует проверки"), detail: $0.detail,
                      symbol: "exclamationmark.triangle", color: .systemOrange)
        }
        historyRows += (journal?.pendingOperations ?? []).map {
            WalnutRow(title: WalnutFormat.operationKind($0.kind), detail: WalnutFormat.operationPhase($0.phase), symbol: "clock")
        }

        if let count = journal?.unknownTempBasalEndCount, count > 0 {
            historyRows.append(WalnutRow(id: "walnut.diagnostics.unknown-temp-basal-ends",
                title: WalnutLocalized("Записи временного базала без точного времени окончания"),
                detail: String(count), symbol: "info.circle"))
        }

        let profileRows = [
            WalnutRow(title: WalnutLocalized("Время чтения профиля"),
                      detail: journal?.lastProfileReadAt.map(WalnutFormat.date) ?? WalnutLocalized("Нет данных")),
            WalnutRow(title: WalnutLocalized("Сравнение с Trio"),
                      detail: state.profileMatchesTrio.map {
                          $0 ? WalnutLocalized("Совпадает с Trio") : WalnutLocalized("Отличается от Trio")
                      } ?? WalnutLocalized("Ещё не проверен"))
        ]

        let completed = Set(state.snapshot?.readRequestsCompleted ?? [])
        // Count what the session planned: the full set for the pump's protocol
        // version on a refresh, or the targeted set of a command readback.
        let planned: [WalnutReadRequest] = state.snapshot.flatMap { snapshot in
            if let raw = snapshot.readRequestsPlanned, !raw.isEmpty {
                return raw.compactMap(WalnutReadRequest.init(rawValue:))
            }
            return WalnutReadRequest.requests(for: snapshot.version)
        } ?? []
        let missing = planned.filter { !completed.contains($0.rawValue) }
        let fullCount = state.snapshot.map {
            WalnutReadRequest.requests(for: $0.version).count - ($0.confirmsInactiveTempBasal ? 1 : 0)
        } ?? planned.count
        let targeted = planned.count < fullCount
        let readSummary: String
        if state.snapshot == nil {
            readSummary = WalnutLocalized("Нет данных")
        } else if missing.isEmpty, targeted {
            readSummary = WalnutLocalized("Целевое чтение: прочитаны все \(planned.count) запросов.")
        } else if missing.isEmpty {
            readSummary = WalnutLocalized("Прочитаны все \(planned.count) запросов.")
        } else {
            let names = missing.map { WalnutConnectionState.reading($0).title }.joined(separator: ", ")
            readSummary = WalnutLocalized("Прочитано \(planned.count - missing.count) из \(planned.count) запросов. Нет данных: \(names)")
        }
        let readRows = [WalnutRow(title: WalnutLocalized("Последнее чтение помпы"), detail: readSummary)]

        let requestRows = planned.map { request in
            WalnutRow(title: WalnutConnectionState.reading(request).title,
                      detail: completed.contains(request.rawValue) ? WalnutLocalized("Подтверждено") : WalnutLocalized("Нет данных"))
        }
        let sessionRows = (viewModel.manager.transport as? WalnutSessionTraceProvider)?.sessionTrace().suffix(40).map {
            WalnutRow(title: $0.stage, detail: [$0.outcome, traceCounts($0.frameCount, $0.declaredCount)]
                .compactMap { $0 }.joined(separator: " · ") + "\n" + WalnutFormat.date($0.receivedAt))
        } ?? []
        let readTraceRows = (viewModel.manager.transport as? WalnutReadTraceProvider)?.readTrace().suffix(40).map {
            WalnutRow(title: $0.request,
                      detail: WalnutLocalized("Прочитано последних записей: \($0.recordCount).") + "\n" + WalnutFormat.date($0.receivedAt))
        } ?? []

        var sections = [
            WalnutSection(title: WalnutLocalized("Диагностика"), rows: versionRows),
            WalnutSection(title: WalnutLocalized("История подачи"), rows: historyRows),
            WalnutSection(title: WalnutLocalized("Базальный профиль"), rows: profileRows),
            WalnutSection(title: WalnutLocalized("Чтение состояния"), rows: readRows)
        ]
        for (id, title, rows) in [
            ("requests", WalnutLocalized("Запросы чтения"), requestRows),
            ("trace", WalnutLocalized("Технические события"), sessionRows),
            ("ble", WalnutLocalized("История Bluetooth"), readTraceRows)
        ] {
            if let section = collapsibleSection(id: id, title: title, rows: rows) {
                sections.append(section)
            }
        }
        var recoveryRows = [WalnutRow(id: "walnut.diagnostics.recover-control",
            title: WalnutLocalized("Проверить и восстановить управление"),
            detail: viewModel.controlRecoveryRunning ? state.connection.title : nil,
            symbol: "arrow.clockwise", color: .systemTeal,
            action: state.isReading || state.isExecuting ? nil : { [weak self] in self?.viewModel.recoverControl() })]
        if let recovery = viewModel.controlRecovery {
            recoveryRows.append(WalnutRow(title: recovery.title, detail: recovery.detail,
                symbol: recovery.succeeded ? "checkmark.circle" : "exclamationmark.triangle",
                color: recovery.succeeded ? .systemGreen : .systemOrange))
        }
        sections.append(WalnutSection(title: WalnutLocalized("Управление Trio+"), rows: recoveryRows,
            footer: WalnutLocalized("Запускается только чтение помпы. Старая команда не повторяется автоматически.")))
        if state.isOnboarded {
            let active = viewModel.manager.isBenchActive
            let row = WalnutRow(id: active ? "walnut.diagnostics.bench.finish" : "walnut.diagnostics.bench.start",
                title: active ? WalnutLocalized("Завершить изолированный прогон") : WalnutLocalized("Сбросить старые команды стенда"),
                detail: viewModel.benchPreparationRunning ? state.connection.title : active ?
                    WalnutLocalized("Вернуться к исходному журналу после сохранения истории стенда") :
                    WalnutLocalized("Сохранить исходный журнал, удалить старые команды из активного списка и сразу прочитать помпу"),
                symbol: active ? "arrow.uturn.left.circle" : "play.circle", color: .systemTeal,
                action: state.isExecuting || viewModel.benchPreparationRunning ? nil : { [weak self] in self?.changeBench(start: !active) })
            var benchRows = [row]
            if let preparation = viewModel.benchPreparation {
                benchRows.append(WalnutRow(title: preparation.title, detail: preparation.detail,
                    symbol: preparation.succeeded ? "checkmark.circle" : "exclamationmark.triangle",
                    color: preparation.succeeded ? .systemGreen : .systemOrange))
            }
            sections.append(WalnutSection(title: WalnutLocalized("Изолированный стенд"), rows: benchRows,
                footer: WalnutLocalized("История доз и её ID сохраняются как базовая линия. Команды используют обычный Bluetooth и проверки Trio+.")))
        }
        sections.append(WalnutSection(title: nil, rows: [
            WalnutRow(id: "walnut.diagnostics.share", title: WalnutLocalized("Экспорт диагностики (.json)"),
                      symbol: "square.and.arrow.up", color: .systemTeal,
                      action: state.journal == nil ? nil : { [weak self] in self?.shareReport() })
        ], footer: WalnutLocalized("Файл JSON с показаниями и записями помпы предназначен для разбора специалистом. B/P и серийный номер не включаются.")))
        return sections
    }

    /// A successful read and a finished reconciliation are different facts.
    /// When the read happened but a command outcome is still unknown, say so
    /// instead of showing a bare "no data".
    private func reconciliationDetail(state: WalnutPumpPresentation) -> String {
        if let reconciledAt = state.journal?.lastReconciledAt {
            return WalnutFormat.date(reconciledAt)
        }
        if !state.unconfirmedOperations.isEmpty {
            return WalnutLocalized("Есть команда с неизвестным итогом — сверка не завершена.")
        }
        if let outbox = state.journal?.outbox.count, outbox > 0 {
            return WalnutLocalized("Прочитанные записи передаются в Trio.")
        }
        guard let journal = state.journal, journal.lastHistoryReadAt != nil else {
            return WalnutLocalized("Нет данных")
        }
        if journal.historyIssues.contains(where: { $0.kind == .profileMismatch }),
           let expected = journal.expectedProfileSteps, expected.count == 48,
           let actual = journal.lastProfileReadback, actual.count == 48 {
            let count = zip(expected, actual).filter { $0 != $1 }.count
            if count > 0 {
                return WalnutLocalized("История прочитана. Сверка не завершена. Базальные профили различаются в \(count) из 48 интервалов.")
            }
        }
        return WalnutLocalized("История прочитана. Сверка не завершена.")
    }

    private func collapsibleSection(id: String, title: String, rows: [WalnutRow]) -> WalnutSection? {
        guard !rows.isEmpty else { return nil }
        let isOpen = expanded.contains(id)
        let toggle = WalnutRow(id: "walnut.diagnostics.toggle." + id,
            title: isOpen ? title : WalnutLocalized("\(title) (\(rows.count))"),
            symbol: isOpen ? "chevron.down" : "chevron.right", color: .secondaryLabel,
            action: { [weak self] in
                guard let self else { return }
                if self.expanded.contains(id) { self.expanded.remove(id) } else { self.expanded.insert(id) }
                self.render()
            })
        return WalnutSection(title: nil, rows: isOpen ? [toggle] + rows : [toggle])
    }

    private func traceCounts(_ received: Int?, _ declared: Int?) -> String? {
        guard let received else { return nil }
        if let declared { return WalnutLocalized("получено \(received) из \(declared) записей.") }
        return WalnutLocalized("Прочитано последних записей: \(received).")
    }

    private func changeBench(start: Bool) {
        confirm(title: start ? WalnutLocalized("Начать чистый прогон?") : WalnutLocalized("Вернуться к исходному журналу?"),
            message: start ? WalnutLocalized("Исходный файл сохраняется отдельно. Новые фактические дозы остаются в истории Trio после возврата.") :
                WalnutLocalized("Сначала дождись завершения сохранения истории. Открытая команда помпы не отменяется этим действием."),
            confirmTitle: start ? WalnutLocalized("Начать") : WalnutLocalized("Вернуться")) { [weak self] in
            guard let self else { return }
            do {
                if start { self.viewModel.startBenchPreparation() }
                else { try self.viewModel.finishBenchPreparation() }
            } catch {
                self.viewModel.manager.recordDiagnosticActionError(error)
                self.presentError(error)
            }
        }
    }

    private func shareReport() {
        do {
            let data = try viewModel.diagnosticData()
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("Walnut-\(UUID().uuidString.prefix(8)).json")
            try data.write(to: path, options: .atomic)
            let share = UIActivityViewController(activityItems: [path], applicationActivities: nil)
            share.popoverPresentationController?.sourceView = view
            share.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            share.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: path) }
            present(share, animated: true)
        } catch {
            presentError(error)
        }
    }
}
