// SPDX-License-Identifier: MIT
import UIKit
import WalnutProtocol
import WalnutState

final class WalnutHistoryViewController: WalnutTableViewController {
    init(viewModel: WalnutPumpViewModel) {
        super.init(viewModel: viewModel, title: WalnutLocalized("История"))
    }

    override func render() {
        super.render()
        let state = viewModel.state
        if state.isReading && state.snapshot == nil {
            contentUnavailableConfiguration = unavailable(
                WalnutLocalized("Обновить данные"), detail: state.connection.title, symbol: "arrow.clockwise")
        } else if state.snapshot == nil && state.journal?.pendingOperations.isEmpty != false &&
                    state.journal?.tempBasals.isEmpty != false {
            contentUnavailableConfiguration = unavailable(
                WalnutLocalized("Нет данных"), detail: WalnutLocalized("Сначала подключись и прочитай состояние помпы."),
                symbol: "antenna.radiowaves.left.and.right.slash")
        } else if sections.allSatisfy({ $0.rows.isEmpty }) {
            contentUnavailableConfiguration = unavailable(
                WalnutLocalized("Нет прочитанных записей"), detail: WalnutLocalized("Вернись к помпе и обнови данные."),
                symbol: "list.bullet.rectangle")
        } else {
            contentUnavailableConfiguration = nil
        }
    }

    private func unavailable(_ title: String, detail: String, symbol: String) -> UIContentUnavailableConfiguration {
        var config = UIContentUnavailableConfiguration.empty()
        config.image = UIImage(systemName: symbol)
        config.text = title
        config.secondaryText = detail
        return config
    }

    override func makeSections() -> [WalnutSection] {
        let state = viewModel.state
        var result: [WalnutSection] = []
        let pending = state.journal?.pendingOperations ?? []
        let running = pending.filter { [.prepared, .transmissionStarted, .accepted, .delivering].contains($0.phase) }
        if !running.isEmpty {
            result.append(WalnutSection(title: WalnutLocalized("Выполняются"), rows: running.map { operation in
                WalnutRow(title: WalnutFormat.operationKind(operation.kind),
                          detail: WalnutFormat.operationPhase(operation.phase) + "\n" + WalnutFormat.date(operation.createdAt),
                          symbol: "clock", color: .secondaryLabel)
            }))
        }
        let unconfirmed = pending.filter { [.awaitingHistory, .uncertain].contains($0.phase) }
        if !unconfirmed.isEmpty {
            var rows = unconfirmed.map { operation -> WalnutRow in
                let known = operation.sentAt != nil
                    ? WalnutLocalized("Подтверждение от помпы не получено.")
                    : WalnutLocalized("Команда не была отправлена.")
                let released = operation.dosingBlockReleasedAt == nil ? "" :
                    "\n" + WalnutLocalized("Текущий запрет снят: возможное влияние на расчёт Trio закончилось. Исход команды по-прежнему неизвестен.")
                return WalnutRow(title: WalnutFormat.operationKind(operation.kind),
                          detail: WalnutFormat.operationPhase(operation.phase) + "\n" + WalnutFormat.date(operation.createdAt) + "\n" + known + released,
                          symbol: "exclamationmark.triangle", color: .systemOrange)
            }
            rows.append(WalnutRow(id: "walnut.history.refresh", title: WalnutLocalized("Обновить данные помпы"),
                                  symbol: "arrow.clockwise", color: .systemTeal,
                                  action: state.isReading || state.isExecuting ? nil : { [weak self] in self?.viewModel.refreshPumpData() }))
            result.append(WalnutSection(title: WalnutLocalized("Не подтверждены"), rows: rows,
                footer: WalnutLocalized("Walnut сам не отправит эту команду повторно.")))
        }
        // The reconciled journal survives a restart without a stored read.
        guard let snapshot = state.snapshot else {
            if let journal = state.journal?.tempBasals, !journal.isEmpty {
                result.append(WalnutSection(title: WalnutLocalized("История временного базала"),
                    rows: Self.tempBasalRows(journal: journal, table: []), footer: Self.tempBasalFooter(journal: journal, table: nil)))
            }
            return result
        }
        let useFullHistory = state.completedReadRequests.contains(WalnutReadRequest.fullBoluses.rawValue)
            || snapshot.boluses.isEmpty
        let boluses = useFullHistory ? snapshot.fullBoluses ?? snapshot.boluses : snapshot.boluses
        result.append(WalnutSection(title: WalnutLocalized("История болюсов"), rows: boluses.map { record in
            let extended = record.extendedRequestedUnits != 0 || record.extendedDeliveredUnits != 0
                ? WalnutLocalized("\nПродлённо: задано \(WalnutFormat.units(record.extendedRequestedUnits, WalnutLocalized("ЕД"))), помпа записала \(WalnutFormat.units(record.extendedDeliveredUnits, WalnutLocalized("ЕД")))")
                : ""
            return WalnutRow(title: record.pumpClock.minuteDescription,
                detail: WalnutLocalized("Задано \(WalnutFormat.units(record.requestedUnits, WalnutLocalized("ЕД")))\nПомпа записала \(WalnutFormat.units(record.deliveredUnits, WalnutLocalized("ЕД")))\(extended)"),
                symbol: "syringe")
        }, footer: Self.historyFooter(read: boluses.count,
            total: useFullHistory ? snapshot.fullBolusRecordCount ?? snapshot.bolusRecordCount : snapshot.bolusRecordCount)))
        result.append(WalnutSection(title: WalnutLocalized("История временного базала"),
            rows: Self.tempBasalRows(journal: state.journal?.tempBasals, table: snapshot.tempBasals),
            footer: Self.tempBasalFooter(journal: state.journal?.tempBasals, table: snapshot)))
        return result
    }

    // An ordinary read does not request the 0x27 table: a temp basal confirmed by 0x0B exists only in
    // the journal Walnut reconciled and published to Trio. List that journal first, then the 0x27 rows
    // it does not already hold. Without a journal the screen shows the 0x27 table as before.
    static func tempBasalRows(journal: [PumpTempBasalEvidence]?, table: [WalnutTempBasalRecord]) -> [WalnutRow] {
        let reconciled = (journal ?? []).sorted { $0.startDate > $1.startDate }
        return reconciled.map(journalRow) + tableOnly(table, journal: reconciled).map(tableRow)
    }

    static func tempBasalFooter(journal: [PumpTempBasalEvidence]?, table snapshot: WalnutReadResult?) -> String {
        guard let journal else {
            return historyFooter(read: snapshot?.tempBasals.count ?? 0, total: snapshot?.tempBasalRecordCount ?? 0)
        }
        let confirmed = journal.filter(isConfirmed).count
        var text = WalnutLocalized("Подтверждено помпой: \(confirmed), без подтверждённого итога: \(journal.count - confirmed). Время — по часовому поясу iPhone.")
        let tableOnly = Self.tableOnly(snapshot?.tempBasals ?? [], journal: journal).count
        if tableOnly > 0 { text += WalnutLocalized(" Только из архива помпы 0x27: \(tableOnly), время — по часам помпы.") }
        return text
    }

    /// The pump reported how the program ended and how much it delivered.
    static func isConfirmed(_ record: PumpTempBasalEvidence) -> Bool {
        !record.active && record.finality != .unknown && record.actualEndDate != nil
    }

    /// 0x27 rows the journal does not hold, by the canonical key the importer gives a 0x27 row
    /// (full pump stamp with seconds, rate or percent, duration). A terminal observed across a
    /// clock write keeps its physical stamp in terminalStartClock, the one proven alias.
    static func tableOnly(_ table: [WalnutTempBasalRecord], journal: [PumpTempBasalEvidence]) -> [WalnutTempBasalRecord] {
        func stamp(_ clock: WalnutPumpClock) -> String { clock.rawStamp.map { String(format: "%02x", $0) }.joined() }
        var keys = Set(journal.map(\.key))
        for record in journal {
            guard let physical = record.terminalStartClock else { continue }
            keys.insert(stamp(physical) + record.key.dropFirst(record.rawClockKey.count))
        }
        return table.filter { record in
            let amount = record.rate.map { String(Int(($0 * 40).rounded())) } ?? "p\(record.percent ?? 0)"
            return !keys.contains("\(stamp(record.pumpClock)):\(amount):\(record.durationMinutes * 60)")
        }
    }

    static func amount(rateSteps: Int?, percent: Int?) -> String {
        if let rateSteps { return WalnutFormat.units(Double(rateSteps) * 0.025, WalnutLocalized("ЕД/ч")) }
        if let percent { return "\(percent) %" }
        return WalnutLocalized("Ставка неизвестна")
    }

    static func journalRow(_ record: PumpTempBasalEvidence) -> WalnutRow {
        let units = WalnutFormat.units(Double(record.deliveredSteps) * 0.025, WalnutLocalized("ЕД"))
        let outcome: String
        if record.active {
            // 0x0A reports progress so far; a status-only order has none.
            outcome = record.progressMeasured != false ? WalnutLocalized("Идёт. Подано к моменту чтения: \(units)")
                : WalnutLocalized("Идёт. Подача не измерена")
        } else if isConfirmed(record), let end = record.orderedTerminalEnd ?? record.actualEndDate {
            outcome = record.finality == .cancelled
                ? WalnutLocalized("Отменён в \(WalnutFormat.time(end)). Помпа записала \(units)")
                : WalnutLocalized("Завершён в \(WalnutFormat.time(end)). Помпа записала \(units)")
        } else if let estimated = record.estimatedEndDate {
            outcome = WalnutLocalized("Окончание оценено: \(WalnutFormat.time(estimated)). Итоговый объём помпа не подтвердила")
        } else {
            outcome = WalnutLocalized("Итог помпа не подтвердила")
        }
        let amount = amount(rateSteps: record.rateSteps, percent: record.percent)
        return WalnutRow(title: WalnutFormat.date(record.startDate),
            detail: WalnutLocalized("\(amount) · план \(Int(record.plannedDuration / 60)) мин") + "\n" + outcome,
            symbol: isConfirmed(record) ? "timer" : "questionmark.circle")
    }

    static func tableRow(_ record: WalnutTempBasalRecord) -> WalnutRow {
        let amount = amount(rateSteps: record.rate.map { Int(($0 * 40).rounded()) }, percent: record.percent)
        return WalnutRow(title: record.pumpClock.minuteDescription,
            detail: WalnutLocalized("\(amount) · \(record.durationMinutes) мин\nПомпа записала \(WalnutFormat.units(record.deliveredUnits, WalnutLocalized("ЕД")))"),
            symbol: "timer")
    }

    static func historyFooter(read: Int, total: Int) -> String {
        let counts = total > read ? WalnutLocalized("Последние \(read) из \(total) записей.")
            : WalnutLocalized("Прочитано последних записей: \(read).")
        return counts + WalnutLocalized(" Время — по часам помпы.")
    }
}
