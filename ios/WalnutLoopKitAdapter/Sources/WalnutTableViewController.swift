// SPDX-License-Identifier: MIT
import UIKit
import WalnutProtocol

struct WalnutRow {
    let id: String?
    let title: String
    var detail: String? = nil
    var symbol: String? = nil
    var color: UIColor = .label
    var hint: String? = nil
    var disclosure = false
    var action: (() -> Void)? = nil

    init(id: String? = nil, title: String, detail: String? = nil, symbol: String? = nil,
         color: UIColor = .label, hint: String? = nil, disclosure: Bool = false,
         action: (() -> Void)? = nil) {
        self.id = id
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.color = color
        self.hint = hint
        self.disclosure = disclosure
        self.action = action
    }
}

struct WalnutSection {
    let title: String?
    let rows: [WalnutRow]
    var footer: String? = nil
}

class WalnutTableViewController: UITableViewController {
    let viewModel: WalnutPumpViewModel
    private(set) var sections: [WalnutSection] = []
    private var observerID: UUID?

    init(viewModel: WalnutPumpViewModel, title: String) {
        self.viewModel = viewModel
        super.init(style: .insetGrouped)
        self.title = title
        navigationItem.largeTitleDisplayMode = .never
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("Use init(viewModel:title:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 60
        tableView.keyboardDismissMode = .interactive
        render()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if observerID == nil {
            viewModel.setVisible(true)
            observerID = viewModel.addObserver { [weak self] in self?.render() }
        }
        render()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        viewModel.setVisible(false)
        if let observerID { viewModel.removeObserver(observerID) }
        observerID = nil
    }

    func render() {
        sections = makeSections()
        tableView.reloadData()
    }

    func makeSections() -> [WalnutSection] { [] }

    func row(withID id: String) -> WalnutRow? {
        sections.flatMap(\.rows).first(where: { $0.id == id })
    }

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        sections[section].rows.count
    }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        sections[section].title
    }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        sections[section].footer
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = sections[indexPath.section].rows[indexPath.row]
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        var content = cell.defaultContentConfiguration()
        content.text = row.title
        content.secondaryText = row.detail
        content.textProperties.color = row.action == nil && row.color == .label && row.id != nil ? .secondaryLabel : row.color
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        if let symbol = row.symbol {
            content.image = UIImage(systemName: symbol)
            content.imageProperties.tintColor = row.color
        }
        cell.contentConfiguration = content
        cell.selectionStyle = row.action == nil ? .none : .default
        cell.accessoryType = row.disclosure && row.action != nil ? .disclosureIndicator : .none
        cell.accessibilityIdentifier = row.id
        cell.accessibilityHint = row.hint
        cell.accessibilityTraits = row.action == nil ? .staticText : .button
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        sections[indexPath.section].rows[indexPath.row].action?()
    }

    func presentError(_ error: Error) {
        let alert = UIAlertController(title: "Walnut", message: error.localizedDescription, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: WalnutLocalized("Понятно"), style: .default))
        present(alert, animated: true)
    }

    func commandFinished(_ error: Error?) {
        if let error { presentError(error) }
        viewModel.reload()
        render()
    }

    func confirm(title: String, message: String? = nil, confirmTitle: String,
                 destructive: Bool = false, action: @escaping () -> Void) {
        let alert = WalnutConfirmationController(title: title, message: message, preferredStyle: .alert)
        alert.addHandler(title: WalnutLocalized("Отмена"), style: .cancel) {}
        alert.addHandler(title: confirmTitle, style: destructive ? .destructive : .default, handler: action)
        present(alert, animated: true)
    }
}

final class WalnutConfirmationController: UIAlertController {
    private var handlers: [() -> Void] = []

    func addHandler(title: String, style: UIAlertAction.Style, handler: @escaping () -> Void) {
        handlers.append(handler)
        let index = handlers.count - 1
        addAction(UIAlertAction(title: title, style: style) { [weak self] _ in
            self?.performAction(at: index)
        })
    }

    func performAction(at index: Int) {
        guard handlers.indices.contains(index) else { return }
        handlers[index]()
    }
}
