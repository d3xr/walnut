// SPDX-License-Identifier: MIT
import HealthKit
import LoopKit
import UIKit
import WalnutProtocol

final class WalnutSettingsViewController: WalnutTableViewController {
    init(viewModel: WalnutPumpViewModel) {
        super.init(viewModel: viewModel, title: WalnutLocalized("Настройки помпы"))
    }

    override func makeSections() -> [WalnutSection] {
        let state = viewModel.state
        let snapshot = state.snapshot
        let canUsePump = state.isFresh && state.hasVerifiedConnection && !state.isReading && !state.isExecuting
        let canRestoreProfile = state.isOnboarded && state.hasSavedPassword && state.journal != nil &&
            !state.isReading && !state.isExecuting
        let match = state.profileMatchesTrio
        let profileState = match.map {
            $0 ? WalnutLocalized("Совпадает с Trio") : WalnutLocalized("Отличается от Trio")
        } ?? WalnutLocalized("Ещё не проверен")
        let active = state.activeProfile
        var profileRows = [
            WalnutRow(title: WalnutLocalized("Базальный график"), detail: profileState,
                      symbol: match.map { $0 ? "checkmark.shield" : "exclamationmark.triangle" } ?? "questionmark.circle",
                      color: match == false ? .systemOrange : .label),
            WalnutRow(title: WalnutLocalized("Активный профиль"),
                      detail: active.map { WalnutFormat.units($0.dailyUnits, WalnutLocalized("ЕД/сут")) } ?? WalnutLocalized("Нет данных"),
                      symbol: "chart.xyaxis.line"),
            WalnutRow(id: "walnut.settings.profiles", title: WalnutLocalized("Профили помпы"), symbol: "list.bullet",
                      disclosure: true, action: snapshot == nil ? nil : { [weak self] in self?.showProfiles() }),
            WalnutRow(id: "walnut.settings.upload-profile", title: WalnutLocalized("Записать профиль Trio в помпу"),
                      symbol: "arrow.right.circle", action: canUsePump || canRestoreProfile
                        ? { [weak self] in self?.requestTrioProfileUpload() } : nil)
        ]
        if let active, active.rates.count == 48, active.rates.allSatisfy({ $0.isFinite && $0 > 0 }) {
            profileRows.append(WalnutRow(id: "walnut.settings.import-profile",
                title: WalnutLocalized("Принять профиль помпы в Trio"), symbol: "arrow.left.circle",
                action: state.canImportPumpProfile ? { [weak self] in self?.requestPumpProfileImport(active.rates, total: active.dailyUnits) } : nil))
        }

        let exactBasal = state.journal?.exactBasalEnabled == true
        profileRows.append(WalnutRow(id: "walnut.settings.exact-basal", title: WalnutLocalized("Базал по счётчику помпы"),
            detail: exactBasal ? WalnutLocalized("Включено") : WalnutLocalized("Выключено"), symbol: "waveform.path.ecg",
            action: { [weak self] in
                guard let self else { return }
                do {
                    try self.viewModel.manager.requireStore().setExactBasal(!exactBasal)
                    self.viewModel.reload()
                } catch { self.presentError(error) }
            }))
        let localBolus = state.journal?.localMaximumBolusSteps.map { Double($0) / 40 }
        let localBasal = state.journal?.localMaximumBasalSteps.map { Double($0) / 40 }
        let limitsFooter: String
        if let readAt = snapshot?.readAt {
            limitsFooter = WalnutLocalized("Действует минимум лимитов Trio и помпы (статус помпы от \(WalnutFormat.date(readAt))). Лимит самой помпы меняется в меню помпы, затем обнови данные.")
        } else {
            limitsFooter = WalnutLocalized("Пределы подачи задаются в настройках Trio и ограничиваются параметрами помпы.")
        }
        return [
            WalnutSection(title: WalnutLocalized("Настройки"), rows: [
                WalnutRow(id: "walnut.settings.insulin", title: WalnutLocalized("Тип инсулина"),
                          detail: state.insulinType?.title ?? WalnutLocalized("Не выбран"), symbol: "drop",
                          disclosure: true, action: !state.isReading && !state.isExecuting ? { [weak self] in self?.chooseInsulin() } : nil),
                deliveryLimitRow(id: "walnut.settings.max-bolus", title: WalnutLocalized("Максимальный болюс"),
                                 effective: state.maximumBolus, local: localBolus, pump: snapshot?.status.maximumBolus,
                                 unit: WalnutLocalized("ЕД")),
                deliveryLimitRow(id: "walnut.settings.max-basal", title: WalnutLocalized("Максимальный базал"),
                                 effective: state.maximumBasal, local: localBasal, pump: snapshot?.status.maximumBasalRate,
                                 unit: WalnutLocalized("ЕД/ч"))
            ], footer: limitsFooter),
            WalnutSection(title: WalnutLocalized("Базальный профиль"), rows: profileRows,
                          footer: WalnutLocalized("В Trio и помпе должен быть одинаковый базальный график. Сверь скорости перед изменением.")),
            WalnutSection(title: WalnutLocalized("Часы помпы"), rows: [
                WalnutRow(title: WalnutLocalized("Часы помпы"),
                          detail: snapshot?.status.pumpClock.description ?? WalnutLocalized("Нет данных"), symbol: "clock"),
                WalnutRow(id: "walnut.settings.sync-clock", title: WalnutLocalized("Синхронизация времени"),
                          symbol: "clock.arrow.2.circlepath", action: viewModel.manager.canSynchronizeClock(at: viewModel.now())
                              ? { [weak self] in self?.requestClockSync() } : nil)
            ]),
            WalnutSection(title: nil, rows: [
                WalnutRow(title: WalnutLocalized("Лицензии"), symbol: "doc.text", disclosure: true,
                          action: { [weak self] in self?.navigationController?.pushViewController(WalnutLegalViewController(), animated: true) })
            ])
        ]
    }

    private func chooseInsulin() {
        let alert = UIAlertController(title: WalnutLocalized("Инсулин в резервуаре"), message: nil, preferredStyle: .actionSheet)
        for type in InsulinType.allCases where type != .afrezza {
            alert.addAction(UIAlertAction(title: type.title, style: .default) { [weak self] _ in
                self?.viewModel.chooseInsulin(type)
            })
        }
        alert.addAction(UIAlertAction(title: WalnutLocalized("Отмена"), style: .cancel))
        alert.popoverPresentationController?.sourceView = view
        alert.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        present(alert, animated: true)
    }

    private func requestClockSync() {
        confirm(title: WalnutLocalized("Установить время iPhone?"), message: WalnutFormat.date(viewModel.now()),
                confirmTitle: WalnutLocalized("Синхронизировать")) { [weak self] in
            self?.viewModel.synchronizeClock { self?.commandFinished($0) }
        }
    }

    private func requestTrioProfileUpload() {
        let rates: [Double]
        if let provider = viewModel.manager.trioBasalScheduleProvider {
            guard let schedule = provider() else {
                presentError(WalnutManagerError.message(WalnutLocalized("В Trio нет базального профиля.")))
                return
            }
            rates = (0..<48).compactMap { slot in
                schedule.items.last { $0.startTime <= Double(slot) * 1800 }?.value
            }
        } else if let expected = viewModel.state.journal?.expectedProfileSteps {
            rates = expected.map { Double($0) / 40 }
        } else {
            presentError(WalnutManagerError.message(WalnutLocalized("Профиль Trio ещё не передан в Walnut.")))
            return
        }
        guard rates.count == 48, rates.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            presentError(WalnutManagerError.message(WalnutLocalized("Сначала настрой базальный профиль в Trio.")))
            return
        }
        confirm(title: WalnutLocalized("Загрузить базал Trio в помпу?"),
                message: WalnutLocalized("Заменится активный базальный профиль помпы.") + " " +
                    WalnutFormat.units(rates.reduce(0, +) * 0.5, WalnutLocalized("ЕД/сут")),
                confirmTitle: WalnutLocalized("Загрузить")) { [weak self] in
            self?.viewModel.synchronizeTrioProfile { self?.commandFinished($0) }
        }
    }

    private func requestPumpProfileImport(_ rates: [Double], total: Double) {
        confirm(title: WalnutLocalized("Принять базальный профиль помпы в Trio?"),
                message: WalnutLocalized("Это заменит расписание базала в Trio.") + " " +
                    WalnutFormat.units(total, WalnutLocalized("ЕД/сут")),
                confirmTitle: WalnutLocalized("Принять")) { [weak self] in
            self?.viewModel.importPumpProfile(rates) { self?.commandFinished($0) }
        }
    }

    private func showProfiles() {
        navigationController?.pushViewController(WalnutProfileListViewController(viewModel: viewModel), animated: true)
    }

    private func deliveryLimitRow(id: String, title: String, effective: Double,
                                  local: Double?, pump: Double?, unit: String) -> WalnutRow {
        let effectiveText = WalnutFormat.units(effective, unit)
        let detail: String
        var color: UIColor = .label
        if let local, let pump {
            let localText = WalnutFormat.units(local, unit)
            let pumpText = WalnutFormat.units(pump, unit)
            if pump + 0.0001 < local {
                detail = "\(effectiveText)\n" + WalnutLocalized("Ограничено помпой (в Trio: \(localText))")
                color = .systemOrange
            } else if local + 0.0001 < pump {
                detail = "\(effectiveText)\n" + WalnutLocalized("Ограничено Trio (в помпе: \(pumpText))")
            } else {
                detail = "\(effectiveText)\n" + WalnutLocalized("Trio и помпа совпадают")
            }
        } else if pump != nil {
            detail = "\(effectiveText)\n" + WalnutLocalized("По данным помпы (в Trio не задан)")
        } else if local != nil {
            detail = "\(effectiveText)\n" + WalnutLocalized("Задано в Trio (помпа не прочитана)")
        } else {
            detail = effectiveText
        }
        return WalnutRow(id: id, title: title, detail: detail, symbol: "slider.horizontal.3", color: color)
    }
}

final class WalnutProfileListViewController: WalnutTableViewController {
    init(viewModel: WalnutPumpViewModel) {
        super.init(viewModel: viewModel, title: WalnutLocalized("Базальные профили"))
    }

    override func makeSections() -> [WalnutSection] {
        guard let snapshot = viewModel.state.snapshot else { return [] }
        let state = viewModel.state
        let canSelect = state.canEditOrSelectProfile
        let rows = snapshot.profiles.map { profile in
            let active = profile.index == snapshot.status.activeProfileIndex
            let validRates = profile.rates.count == 48 && profile.rates.allSatisfy { $0.isFinite && $0 > 0 }
            return WalnutRow(id: "walnut.profile.\(profile.index)",
                      title: WalnutLocalized("Профиль \(profile.index + 1)") + (active ? WalnutLocalized(" · активный") : ""),
                      detail: WalnutFormat.units(profile.dailyUnits, WalnutLocalized("ЕД/сут")), disclosure: true,
                      action: active || (canSelect && validRates) ? { [weak self] in self?.select(profile.index) } : nil)
        }
        return [WalnutSection(title: nil, rows: rows,
                              footer: WalnutLocalized("Выбери профиль. Активный можно редактировать с шагом 30 минут."))]
    }

    private func select(_ index: Int) {
        guard let profile = viewModel.state.snapshot?.profiles.first(where: { $0.index == index }) else { return }
        if index == viewModel.state.snapshot?.status.activeProfileIndex {
            navigationController?.pushViewController(WalnutProfileEditorViewController(viewModel: viewModel, rates: profile.rates), animated: true)
            return
        }
        confirm(title: WalnutLocalized("Включить профиль \(index + 1)?"),
                message: WalnutFormat.units(profile.dailyUnits, WalnutLocalized("ЕД/сут")),
                confirmTitle: WalnutLocalized("Включить")) { [weak self] in
            self?.viewModel.selectProfile(index: index) { self?.commandFinished($0) }
        }
    }
}

final class WalnutProfileEditorViewController: UITableViewController {
    private let viewModel: WalnutPumpViewModel
    private var values: [String]
    private var observerID: UUID?

    init(viewModel: WalnutPumpViewModel, rates: [Double]) {
        self.viewModel = viewModel
        values = rates.map { WalnutFormat.number($0) }
        super.init(style: .insetGrouped)
        title = WalnutLocalized("Активный профиль")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("Use init(viewModel:rates:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.keyboardDismissMode = .interactive
        tableView.rowHeight = UITableView.automaticDimension
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: WalnutLocalized("Записать"), style: .done,
                                                            target: self, action: #selector(requestSave))
        updateReadiness()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if observerID == nil {
            viewModel.setVisible(true)
            observerID = viewModel.addObserver { [weak self] in self?.updateReadiness() }
        }
        updateReadiness()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        viewModel.setVisible(false)
        if let observerID { viewModel.removeObserver(observerID) }
        observerID = nil
    }

    private func updateReadiness() {
        navigationItem.rightBarButtonItem?.isEnabled = viewModel.state.canEditOrSelectProfile
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { values.count }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        WalnutLocalized("ЕД/ч · шаг 0,025. После записи профиль читается повторно.")
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        let time = String(format: "%02d:%02d", indexPath.row / 2, indexPath.row % 2 * 30)
        cell.textLabel?.text = time
        let field = UITextField(frame: CGRect(x: 0, y: 0, width: 120, height: 44))
        field.text = values[indexPath.row]
        field.tag = indexPath.row
        field.keyboardType = .decimalPad
        field.textAlignment = .right
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.accessibilityIdentifier = "walnut.profile.slot.\(indexPath.row)"
        field.accessibilityLabel = time
        field.accessibilityHint = WalnutLocalized("Скорость, ЕД/ч")
        field.addTarget(self, action: #selector(changed(_:)), for: .editingChanged)
        cell.accessoryView = field
        cell.selectionStyle = .none
        return cell
    }

    @objc private func changed(_ field: UITextField) { values[field.tag] = field.text ?? "" }

    @objc private func requestSave() {
        view.endEditing(true)
        guard viewModel.state.canEditOrSelectProfile else {
            updateReadiness()
            return
        }
        let rates = values.compactMap { Double($0.replacingOccurrences(of: ",", with: ".")) }
        guard rates.count == 48, rates.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            presentError(WalnutManagerError.message(WalnutLocalized("Заполни все 48 значений.")))
            return
        }
        let alert = WalnutConfirmationController(title: WalnutLocalized("Записать активный профиль?"),
            message: WalnutLocalized("Заменится активный базальный профиль помпы."), preferredStyle: .alert)
        alert.addHandler(title: WalnutLocalized("Отмена"), style: .cancel) {}
        alert.addHandler(title: WalnutLocalized("Записать"), style: .default) { [weak self] in
            guard let self else { return }
            self.navigationItem.rightBarButtonItem?.isEnabled = false
            self.viewModel.writeActiveProfile(rates: rates) { error in
                self.navigationItem.rightBarButtonItem?.isEnabled = true
                if let error { self.presentError(error) } else { self.navigationController?.popViewController(animated: true) }
            }
        }
        present(alert, animated: true)
    }

    private func presentError(_ error: Error) {
        let alert = UIAlertController(title: WalnutLocalized("Профиль"), message: error.localizedDescription, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: WalnutLocalized("Понятно"), style: .default))
        present(alert, animated: true)
    }
}
