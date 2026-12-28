// SPDX-License-Identifier: MIT
import UIKit
import WalnutProtocol

final class WalnutConnectionViewController: WalnutTableViewController, UITextFieldDelegate {
    var onFinish: (() -> Void)?
    private let onboarding: Bool
    private let serial = UITextField()
    private let password = UITextField()
    private var passwordEditing = false

    init(viewModel: WalnutPumpViewModel, onboarding: Bool) {
        self.onboarding = onboarding
        super.init(viewModel: viewModel,
                   title: onboarding ? "Walnut" : WalnutLocalized("Подключение"))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.accessibilityIdentifier = "walnut.connection.screen"
        serial.text = viewModel.manager.serialNumber
        serial.placeholder = WalnutLocalized("8 цифр")
        serial.accessibilityIdentifier = "walnut.serial"
        password.placeholder = viewModel.state.hasSavedPassword
            ? WalnutLocalized("Сохранён") : WalnutLocalized("6 цифр · если задан")
        password.isSecureTextEntry = true
        password.textContentType = .password
        password.accessibilityIdentifier = "walnut.password"
        for field in [serial, password] {
            field.keyboardType = .numberPad
            field.font = .preferredFont(forTextStyle: .body)
            field.adjustsFontForContentSizeCategory = true
            field.textAlignment = .natural
            field.autocorrectionType = .no
            field.spellCheckingType = .no
            field.delegate = self
            field.addTarget(self, action: #selector(updateReadiness), for: .editingChanged)
        }
        let keyboardBar = UIToolbar()
        keyboardBar.sizeToFit()
        keyboardBar.items = [
            UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil),
            UIBarButtonItem(title: WalnutLocalized("Готово"), style: .done, target: self, action: #selector(endEditing))
        ]
        serial.inputAccessoryView = keyboardBar
        password.inputAccessoryView = keyboardBar
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: onboarding ? WalnutLocalized("Добавить") : WalnutLocalized("Готово"),
            style: .done, target: self, action: #selector(finish))
        updateReadiness()
    }

    override func render() {
        super.render()
        let editing = onboarding || !viewModel.state.isOnboarded
        serial.isEnabled = editing && !viewModel.state.isReading && !viewModel.state.isExecuting && !viewModel.state.isOnboarded
        password.isEnabled = !viewModel.state.isReading && !viewModel.state.isExecuting
        password.placeholder = passwordEditing || viewModel.state.passwordIsRequested
            ? WalnutLocalized("Новый B/P · 6 цифр")
            : viewModel.state.hasSavedPassword
                ? WalnutLocalized("Сохранён") : WalnutLocalized("6 цифр · если задан")
        updateReadiness()
    }

    override func makeSections() -> [WalnutSection] {
        let state = viewModel.state
        var connectionRows: [WalnutRow] = []
        let showsPasswordField = onboarding || !state.isOnboarded || !state.hasSavedPassword ||
            passwordEditing || state.passwordIsRequested
        if onboarding || !state.isOnboarded {
            connectionRows.append(WalnutRow(id: "walnut.connection.serial-row", title: WalnutLocalized("Серийный номер")))
        } else {
            connectionRows.append(WalnutRow(title: WalnutLocalized("Серийный номер"),
                                            detail: viewModel.manager.serialNumber, symbol: "number"))
        }
        if state.passwordIsRequested {
            connectionRows.append(WalnutRow(title: WalnutLocalized("Требуется пароль"),
                                            detail: state.error, symbol: "key", color: .systemOrange))
        }
        if showsPasswordField {
            connectionRows.append(WalnutRow(id: "walnut.connection.password-row", title: WalnutLocalized("Пароль B/P")))
        } else {
            connectionRows.append(WalnutRow(title: WalnutLocalized("Пароль B/P"),
                                            detail: WalnutLocalized("Пароль сохранён на iPhone"), symbol: "key"))
        }
        let refreshTitle = state.isReading ? WalnutLocalized("Прервать чтение") :
            state.snapshot == nil ? WalnutLocalized("Подключить и прочитать") : WalnutLocalized("Обновить состояние помпы")
        connectionRows.append(WalnutRow(id: "walnut.connect", title: refreshTitle, symbol: "arrow.clockwise",
            color: .systemTeal, action: !state.isExecuting || state.isReading ? { [weak self] in self?.connect() } : nil))
        connectionRows.append(WalnutRow(title: WalnutLocalized("Соединение"), detail: state.connection.title,
                                        symbol: "antenna.radiowaves.left.and.right"))
        var result = [WalnutSection(title: WalnutLocalized("Связь"), rows: connectionRows,
            footer: onboarding || !state.isOnboarded
                ? WalnutLocalized("Введи серийный номер и B/P, затем проверь подключение.")
                : WalnutLocalized("Обновление читает данные помпы. Запись команд здесь не выполняется."))]
        if onboarding || !state.isOnboarded {
            result.append(WalnutSection(title: WalnutLocalized("Настройки"), rows: [
                WalnutRow(id: "walnut.connection.insulin", title: WalnutLocalized("Тип инсулина"),
                          detail: state.insulinType?.title ?? WalnutLocalized("Не выбран"), symbol: "drop",
                          disclosure: true, action: { [weak self] in
                    guard let self else { return }
                    self.navigationController?.pushViewController(WalnutSettingsViewController(viewModel: self.viewModel), animated: true)
                })
            ]))
        }
        if state.hasSavedPassword && state.isOnboarded {
            var passwordRows: [WalnutRow] = []
            if !showsPasswordField {
                passwordRows.append(WalnutRow(id: "walnut.connection.change-password",
                    title: WalnutLocalized("Изменить пароль"), symbol: "pencil",
                    action: { [weak self] in
                        guard let self else { return }
                        self.passwordEditing = true
                        self.render()
                    }))
            }
            passwordRows.append(WalnutRow(id: "walnut.connection.forget-password", title: WalnutLocalized("Удалить сохранённый B/P"),
                          symbol: "key", color: .systemRed, action: { [weak self] in self?.requestForgetPassword() }))
            result.append(WalnutSection(title: WalnutLocalized("Пароль B/P"), rows: passwordRows,
                footer: WalnutLocalized("Обычное обновление использует сохранённый пароль. Его цифры здесь не показываются.")))
        }
        return result
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = sections[indexPath.section].rows[indexPath.row]
        switch row.id {
        case "walnut.connection.serial-row":
            return credentialCell(title: row.title, field: serial, identifier: row.id)
        case "walnut.connection.password-row":
            return credentialCell(title: row.title, field: password, identifier: row.id)
        default:
            return super.tableView(tableView, cellForRowAt: indexPath)
        }
    }

    private func credentialCell(title: String, field: UITextField, identifier: String?) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        let label = UILabel()
        label.text = title
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        field.borderStyle = .roundedRect
        let stack = UIStackView(arrangedSubviews: [label, field])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(stack)
        let margins = cell.contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            stack.topAnchor.constraint(equalTo: margins.topAnchor),
            stack.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
            field.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
        cell.accessibilityIdentifier = identifier
        cell.selectionStyle = .none
        return cell
    }

    @objc private func updateReadiness() {
        navigationItem.rightBarButtonItem?.isEnabled = !onboarding || viewModel.canCompleteOnboarding(
            serial: serial.text ?? "", password: password.text)
    }

    @objc private func finish() {
        view.endEditing(true)
        if let onFinish {
            guard !onboarding || viewModel.canCompleteOnboarding(serial: serial.text ?? "", password: password.text) else {
                presentError(WalnutConnectionError.notRead)
                return
            }
            onFinish()
        } else {
            navigationController?.popViewController(animated: true)
        }
    }

    @objc private func endEditing() { view.endEditing(true) }

    private func connect() {
        view.endEditing(true)
        do {
            try viewModel.connect(serial: serial.text ?? "", password: password.text)
            if !viewModel.state.isReading { password.text = nil }
            if passwordEditing, viewModel.state.hasSavedPassword { passwordEditing = false }
        } catch {
            presentError(error)
        }
    }

    private func requestForgetPassword() {
        confirm(title: WalnutLocalized("Удалить B/P с iPhone?"),
                message: WalnutLocalized("Пароль самой помпы останется прежним."),
                confirmTitle: WalnutLocalized("Удалить"), destructive: true) { [weak self] in
            do {
                try self?.viewModel.forgetPassword()
                self?.viewModel.reload()
            } catch {
                self?.presentError(error)
            }
        }
    }

    func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange,
                   replacementString string: String) -> Bool {
        guard let range = Range(range, in: textField.text ?? "") else { return false }
        let next = (textField.text ?? "").replacingCharacters(in: range, with: string)
        return next.utf8.count <= (textField === serial ? 8 : 6) && next.utf8.allSatisfy { (48...57).contains($0) }
    }
}
