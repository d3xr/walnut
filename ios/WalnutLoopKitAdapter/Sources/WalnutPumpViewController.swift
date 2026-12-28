// SPDX-License-Identifier: MIT
import LoopKit
import LoopKitUI
import UIKit
import WalnutProtocol

public final class WalnutPumpViewController: UINavigationController, PumpManagerOnboarding, CompletionNotifying {
    public weak var pumpManagerOnboardingDelegate: PumpManagerOnboardingDelegate?
    public weak var completionDelegate: CompletionDelegate?
    private let manager: WalnutPumpManager
    private let onboarding: Bool
    private let viewModel: WalnutPumpViewModel

    public init(manager: WalnutPumpManager, onboarding: Bool) {
        self.manager = manager
        self.onboarding = onboarding
        viewModel = WalnutPumpViewModel(manager: manager)
        let root: UIViewController
        if onboarding {
            root = WalnutConnectionViewController(viewModel: viewModel, onboarding: true)
        } else {
            root = WalnutOverviewViewController(viewModel: viewModel)
        }
        super.init(rootViewController: root)
        (root as? WalnutConnectionViewController)?.onFinish = { [weak self] in self?.finish() }
        (root as? WalnutOverviewViewController)?.onFinish = { [weak self] in self?.finish() }
        (root as? WalnutOverviewViewController)?.onRemove = { [weak self] in self?.removePump() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("Use init(manager:onboarding:)") }

    private func finish() {
        if onboarding {
            do { try manager.confirmOnboarding() } catch { showError(error); return }
            pumpManagerOnboardingDelegate?.pumpManagerOnboarding(didCreatePumpManager: manager)
            pumpManagerOnboardingDelegate?.pumpManagerOnboarding(didOnboardPumpManager: manager)
        }
        completionDelegate?.completionNotifyingDidComplete(self)
    }

    private func removePump() {
        viewModel.deactivate { [weak self] error in
            guard let self else { return }
            if let error { self.showError(error) } else { self.completionDelegate?.completionNotifyingDidComplete(self) }
        }
    }

    private func showError(_ error: Error) {
        (visibleViewController as? WalnutTableViewController)?.presentError(error)
    }
}

final class WalnutOverviewViewController: WalnutTableViewController {
    var onFinish: (() -> Void)?
    var onRemove: (() -> Void)?

    init(viewModel: WalnutPumpViewModel) {
        super.init(viewModel: viewModel, title: "Walnut")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: WalnutLocalized("Готово"), style: .done, target: self, action: #selector(finish))
    }

    @objc private func finish() { onFinish?() }

    override func makeSections() -> [WalnutSection] {
        let state = viewModel.state
        var result: [WalnutSection] = []
        var status: [WalnutRow] = []
        if let snapshot = state.snapshot {
            let pump = snapshot.status
            status = [
                WalnutRow(title: WalnutLocalized("Подача инсулина"),
                          detail: pump.suspended ? WalnutLocalized("Остановлена") : WalnutLocalized("Работает"),
                          symbol: pump.suspended ? "pause.circle.fill" : "circle.fill",
                          color: pump.suspended ? .systemOrange : .label),
                WalnutRow(title: WalnutLocalized("Резервуар"),
                          detail: WalnutFormat.units(pump.reservoirUnits, WalnutLocalized("ЕД")), symbol: "drop"),
                WalnutRow(title: WalnutLocalized("Батарея"),
                          detail: snapshot.statusV2.map { WalnutFormat.units($0.batteryVolts, WalnutLocalized("В")) } ?? WalnutLocalized("Нет данных"),
                          symbol: "battery.75percent"),
                WalnutRow(title: WalnutLocalized("Базал по профилю"),
                          detail: WalnutFormat.units(pump.scheduledBasalRate, WalnutLocalized("ЕД/ч")), symbol: "waveform.path"),
                WalnutRow(title: WalnutLocalized("Последнее чтение"), detail: WalnutFormat.date(snapshot.readAt), symbol: "clock"),
                WalnutRow(id: "walnut.overview.history-sync",
                          title: state.lastSync == nil ? WalnutLocalized("Сверка истории с Trio") : WalnutLocalized("История сверена с Trio"),
                          detail: state.lastSync.map(WalnutFormat.date) ?? WalnutLocalized("Не сверена"),
                          symbol: "arrow.triangle.2.circlepath")
            ]
        } else {
            status = [WalnutRow(title: WalnutLocalized("Состояние помпы"), detail: WalnutLocalized("Нет данных"), symbol: "exclamationmark.circle")]
        }
        result.append(WalnutSection(title: WalnutLocalized("Состояние помпы"), rows: status))

        var notices: [WalnutRow] = []
        if let alarms = state.snapshot?.status.alarmCodes, !alarms.isEmpty {
            let codes = alarms.map(String.init).joined(separator: ", ")
            notices.append(WalnutRow(id: "walnut.overview.alarms",
                                     title: WalnutLocalized("Тревога помпы (коды: \(codes))."),
                                     detail: WalnutLocalized("Подробности — на экране помпы."),
                                     symbol: "exclamationmark.triangle.fill", color: .systemRed))
        }
        if state.snapshot?.status.settings?.extendedBolusAllowed == true {
            notices.append(WalnutRow(id: "walnut.overview.extended-bolus",
                                     title: WalnutLocalized("На помпе включён продлённый болюс. Отключи его в настройках помпы."),
                                     symbol: "exclamationmark.triangle.fill", color: .systemOrange))
        }
        if state.isReading {
            notices.append(WalnutRow(title: WalnutLocalized("Обновить данные помпы"), detail: state.connection.title, symbol: "arrow.clockwise"))
        }
        if state.isStale {
            notices.append(WalnutRow(title: WalnutLocalized("Нет свежего подтверждения состояния помпы."),
                                     detail: WalnutLocalized("Показаны только последние прочитанные значения."),
                                     symbol: "clock.badge.exclamationmark", color: .systemOrange))
        }
        if let minutes = state.actionableClockDriftMinutes {
            notices.append(WalnutRow(id: "walnut.overview.clock-drift",
                                     title: WalnutLocalized("Часы помпы расходятся с iPhone"),
                                     detail: WalnutLocalized("Разница около \(minutes) мин. Проверь синхронизацию времени в настройках помпы."),
                                     symbol: "clock.badge.exclamationmark", color: .systemOrange, disclosure: true,
                                     action: { [weak self] in self?.showSettings() }))
        }
        for operation in state.unconfirmedOperations {
            let commandTime = WalnutFormat.time(operation.sentAt ?? operation.createdAt)
            let detail: String
            if state.isReading {
                detail = state.connection.title
            } else if let readAt = state.snapshot?.readAt, let sentAt = operation.sentAt,
                      readAt >= sentAt, state.readCoversEvidence(for: operation.kind) {
                detail = WalnutLocalized("Данные прочитаны в \(WalnutFormat.time(readAt)). В прочитанных записях подтверждения этой команды нет.")
            } else {
                detail = WalnutLocalized("Результат команды неизвестен.")
            }
            notices.append(WalnutRow(title: WalnutLocalized("\(WalnutFormat.operationKind(operation.kind)) в \(commandTime)"),
                                     detail: detail, symbol: "exclamationmark.triangle.fill", color: .systemOrange))
        }
        if state.deliveryIsUncertain && state.unconfirmedOperations.isEmpty {
            let issue = state.journal?.activeHistoryIssues(at: viewModel.now()).first?.detail
            notices.append(WalnutRow(title: WalnutLocalized("История подачи ещё не сверена."),
                                     detail: issue,
                                     symbol: "exclamationmark.triangle.fill", color: .systemOrange))
        }
        if !state.isReading && (state.deliveryIsUncertain ||
            (state.isOnboarded && (state.snapshot == nil || state.isStale))) {
            notices.append(WalnutRow(id: "walnut.overview.refresh", title: WalnutLocalized("Обновить данные помпы"),
                                     symbol: "arrow.clockwise", color: .systemTeal,
                                     action: state.isExecuting ? nil : { [weak self] in self?.viewModel.refreshPumpData() }))
        }
        if state.isOnboarded && state.insulinType == nil {
            notices.append(WalnutRow(id: "walnut.overview.insulin-type", title: WalnutLocalized("Тип инсулина"),
                                     detail: WalnutLocalized("Выбери инсулин в настройках помпы."),
                                     symbol: "drop", color: .systemOrange, disclosure: true,
                                     action: { [weak self] in self?.showSettings() }))
        }
        if let error = state.error {
            notices.append(WalnutRow(title: WalnutLocalized("Последняя ошибка"), detail: error,
                                     symbol: "exclamationmark.triangle.fill", color: .systemOrange, disclosure: true,
                                     action: { [weak self] in self?.showDiagnostics() }))
        }
        if !notices.isEmpty {
            result.append(WalnutSection(title: WalnutLocalized("Требует проверки"), rows: notices,
                footer: state.unconfirmedOperations.isEmpty ? nil : WalnutLocalized("Walnut сам не отправит эту команду повторно.")))
        }

        if let pump = state.snapshot?.status {
            var controls: [WalnutRow] = []
            let canChangeDelivery = !state.isExecuting || state.onlyBolusIsExecuting
            controls.append(WalnutRow(id: "walnut.overview.delivery",
                title: pump.suspended ? WalnutLocalized("Возобновить подачу") : WalnutLocalized("Остановить подачу"),
                symbol: pump.suspended ? "play.circle" : "pause.circle",
                color: pump.suspended ? .systemTeal : .systemOrange,
                action: canChangeDelivery && (!pump.suspended || state.canRequestNewDelivery) ? { [weak self] in self?.requestDeliveryChange() } : nil))
            if pump.tempBasalActive && !pump.suspended {
                controls.append(WalnutRow(id: "walnut.overview.cancel-tbr", title: WalnutLocalized("Отменить временный базал"),
                    symbol: "timer", color: .systemOrange,
                    action: !state.isReading && !state.isExecuting ? { [weak self] in self?.requestCancelTempBasal() } : nil))
            } else if !pump.suspended {
                controls.append(WalnutRow(id: "walnut.overview.temp-basal", title: WalnutLocalized("Временный базал"),
                    symbol: "timer", color: .systemTeal,
                    action: state.canRequestNewDelivery
                        ? { [weak self] in self?.requestTempBasal() } : nil))
            }
            if state.hasActiveBolus {
                controls.append(WalnutRow(id: "walnut.overview.cancel-bolus", title: WalnutLocalized("Отменить болюс"),
                    symbol: "stop.circle", color: .systemRed,
                    action: state.canCancelBolus ? { [weak self] in self?.requestCancelBolus() } : nil))
            }
            result.append(WalnutSection(title: WalnutLocalized("Управление"), rows: controls,
                footer: WalnutLocalized("Болюс вводится через обычный экран Trio. Помпа проверяется перед отправкой команды.")))
        }

        result.append(WalnutSection(title: WalnutLocalized("Настройки"), rows: [
            WalnutRow(id: "walnut.overview.connection", title: WalnutLocalized("Связь"), detail: state.connection.title,
                      symbol: "antenna.radiowaves.left.and.right", disclosure: true,
                      action: { [weak self] in self?.showConnection() }),
            WalnutRow(id: "walnut.overview.settings", title: WalnutLocalized("Настройки помпы"), symbol: "slider.horizontal.3",
                      disclosure: true, action: { [weak self] in self?.showSettings() }),
            WalnutRow(id: "walnut.overview.history", title: WalnutLocalized("История"), symbol: "list.bullet.rectangle",
                      disclosure: true, action: { [weak self] in self?.showHistory() }),
            WalnutRow(id: "walnut.overview.diagnostics", title: WalnutLocalized("Диагностика"), symbol: "stethoscope",
                      disclosure: true, action: { [weak self] in self?.showDiagnostics() })
        ]))
        result.append(WalnutSection(title: WalnutLocalized("Обслуживание"), rows: [
            WalnutRow(id: "walnut.overview.remove", title: WalnutLocalized("Удалить помпу из Trio"), symbol: "trash",
                      color: .systemRed, action: { [weak self] in self?.requestRemove() })
        ]))
        return result
    }

    private func showConnection() {
        navigationController?.pushViewController(WalnutConnectionViewController(viewModel: viewModel, onboarding: false), animated: true)
    }
    private func showSettings() {
        navigationController?.pushViewController(WalnutSettingsViewController(viewModel: viewModel), animated: true)
    }
    private func showHistory() {
        navigationController?.pushViewController(WalnutHistoryViewController(viewModel: viewModel), animated: true)
    }
    private func showDiagnostics() {
        navigationController?.pushViewController(WalnutDiagnosticsViewController(viewModel: viewModel), animated: true)
    }

    private func requestDeliveryChange() {
        let suspended = viewModel.state.snapshot?.status.suspended == true
        confirm(title: suspended ? WalnutLocalized("Возобновить подачу?") : WalnutLocalized("Остановить подачу?"),
                confirmTitle: suspended ? WalnutLocalized("Возобновить") : WalnutLocalized("Остановить"),
                destructive: !suspended) { [weak self] in
            guard let self else { return }
            if suspended { self.viewModel.resumeDelivery(completion: self.commandFinished) }
            else { self.viewModel.suspendDelivery(completion: self.commandFinished) }
        }
    }

    func requestCancelBolus() {
        guard viewModel.state.canCancelBolus, let targetID = viewModel.state.activeBolusOperationID else { return }
        confirm(title: WalnutLocalized("Отменить болюс?"),
                message: WalnutLocalized("Помпа сообщит фактически доставленную часть после остановки."),
                confirmTitle: WalnutLocalized("Отменить болюс"), destructive: true) { [weak self] in
            self?.viewModel.cancelBolus(targetOperationID: targetID) { self?.commandFinished($0) }
        }
    }

    private func requestCancelTempBasal() {
        confirm(title: WalnutLocalized("Отменить временный базал?"), confirmTitle: WalnutLocalized("Отменить временный базал"),
                destructive: true) { [weak self] in
            self?.viewModel.cancelTempBasal { self?.commandFinished($0) }
        }
    }

    private func requestTempBasal() {
        let alert = WalnutConfirmationController(title: WalnutLocalized("Временный базал"), message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = WalnutLocalized("Скорость, ЕД/ч")
            field.keyboardType = .decimalPad
            field.accessibilityLabel = field.placeholder
        }
        alert.addTextField { field in
            field.placeholder = WalnutLocalized("Длительность, мин")
            field.text = "30"
            field.keyboardType = .numberPad
            field.accessibilityLabel = field.placeholder
        }
        alert.addHandler(title: WalnutLocalized("Отмена"), style: .cancel) {}
        alert.addHandler(title: WalnutLocalized("Установить"), style: .default) { [weak self, weak alert] in
            guard let self, let fields = alert?.textFields, fields.count == 2,
                  let rate = Double(fields[0].text?.replacingOccurrences(of: ",", with: ".") ?? ""),
                  let minutes = Double(fields[1].text?.replacingOccurrences(of: ",", with: ".") ?? ""),
                  rate.isFinite, minutes.isFinite, rate >= 0, minutes > 0 else {
                self?.presentError(WalnutManagerError.message(WalnutLocalized("Введи число в каждое поле.")))
                return
            }
            self.viewModel.enactTempBasal(rate: rate, duration: minutes * 60, completion: self.commandFinished)
        }
        present(alert, animated: true)
    }

    private func requestRemove() {
        confirm(title: WalnutLocalized("Удалить помпу из Trio?"),
                message: WalnutLocalized("Помпа продолжит работать с собственными настройками."),
                confirmTitle: WalnutLocalized("Удалить"), destructive: true) { [weak self] in self?.onRemove?() }
    }
}
