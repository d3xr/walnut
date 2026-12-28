// SPDX-License-Identifier: MIT
import Foundation
import HealthKit
import LoopKit
import WalnutProtocol
import WalnutState

struct WalnutPumpPresentation {
    let snapshot: WalnutReadResult?
    let journal: PumpStoreSnapshot?
    let connection: WalnutConnectionState
    let error: String?
    let isReading: Bool
    let isExecuting: Bool
    let isOnboarded: Bool
    let hasSavedPassword: Bool
    let insulinType: InsulinType?
    let maximumBolus: Double
    let maximumBasal: Double
    let deliveryIsUncertain: Bool
    let unconfirmedOperations: [PumpOperation]
    let completedReadRequests: Set<UInt8>
    let lastHistoryReadAt: Date?
    /// The latest read included the data that could confirm this command kind,
    /// so "no confirmation in the records read" is a checked fact for that kind,
    /// not an unread gap.
    func readCoversEvidence(for kind: PumpOperationKind) -> Bool {
        switch kind {
        case .bolus, .cancelBolus:
            let hasFullArchive = completedReadRequests.contains(WalnutReadRequest.fullBoluses.rawValue) &&
                snapshot?.fullBoluses != nil && snapshot?.fullBolusHistoryComplete == true
            let hasShortArchive = completedReadRequests.contains(WalnutReadRequest.boluses.rawValue) &&
                snapshot.map { $0.boluses.count == $0.bolusRecordCount } == true
            return (hasFullArchive || hasShortArchive) &&
                completedReadRequests.contains(WalnutReadRequest.dailyStatistics.rawValue)
        case .tempBasal, .cancelTempBasal:
            // One active-register read alone never proves a TBR command's absence.
            let relevant: Set<UInt8> = [WalnutReadRequest.tempBasals.rawValue, WalnutReadRequest.activeTempBasal.rawValue,
                                        WalnutReadRequest.finishedTempBasal.rawValue]
            return relevant.isSubset(of: completedReadRequests)
        case .suspend, .resume:
            return completedReadRequests.contains(WalnutReadRequest.status.rawValue)
        default:
            return false
        }
    }
    let passwordIsRequested: Bool
    let lastSync: Date?
    let isFresh: Bool
    let hasVerifiedConnection: Bool
    let onlyBolusIsExecuting: Bool
    let activeBolusOperationID: String?
    let canCancelBolus: Bool
    let clockDriftSeconds: Int?

    init(manager: WalnutPumpManager, now: Date) {
        snapshot = manager.snapshot
        journal = manager.pumpStore?.snapshot
        connection = manager.connectionState
        error = manager.lastError
        isReading = manager.isReading
        isExecuting = manager.isExecuting
        isOnboarded = manager.isOnboarded
        hasSavedPassword = manager.hasSavedPassword
        insulinType = manager.insulinType
        maximumBolus = manager.effectiveMaximumBolus
        maximumBasal = manager.effectiveMaximumBasal
        deliveryIsUncertain = manager.status.deliveryIsUncertain
        unconfirmedOperations = manager.unconfirmedDosingOperations
        // Read time and the completed-request mask come from the same merged
        // snapshot, i.e. from one read.
        completedReadRequests = Set(manager.snapshot?.readRequestsCompleted ?? [])
        lastHistoryReadAt = manager.pumpStore?.snapshot.lastHistoryReadAt
        passwordIsRequested = manager.isPasswordRequestedByPump
        lastSync = manager.lastHistorySync
        if let readAt = snapshot?.readAt {
            let age = now.timeIntervalSince(readAt)
            isFresh = age >= 0 && age < 120
        } else {
            isFresh = false
        }
        let control = manager.controlSnapshot
        hasVerifiedConnection = control.configurationVerified
        let activeBolusID = manager.activeBolusOperationID
        activeBolusOperationID = activeBolusID
        onlyBolusIsExecuting = control.commands.values.allSatisfy(\.isBolus)
        canCancelBolus = activeBolusID != nil && onlyBolusIsExecuting &&
            !control.commands.values.contains(where: \.isCancelBolus)
        clockDriftSeconds = manager.clockDriftSeconds
    }

    var actionableClockDriftMinutes: Int? {
        guard let drift = clockDriftSeconds, Double(abs(drift)) >= WalnutPumpManager.actionableClockDrift else { return nil }
        return max(3, Int((Double(abs(drift)) / 60.0).rounded()))
    }

    var isStale: Bool { snapshot != nil && !isFresh }
    var canRequestNewDelivery: Bool { snapshot != nil && !isReading && !isExecuting && !deliveryIsUncertain }
    var canStartNewCommand: Bool { isFresh && hasVerifiedConnection && canRequestNewDelivery }
    var hasActiveBolus: Bool { activeBolusOperationID != nil }
    var hasReadPumpProfiles: Bool {
        guard let snapshot else { return false }
        if completedReadRequests.contains(WalnutReadRequest.profiles.rawValue) {
            return true
        }
        return snapshot.interruptedRead == nil &&
            !snapshot.missingDeliveryStateRequests.contains(.profiles) &&
            snapshot.profiles.filter({ $0.index == snapshot.status.activeProfileIndex }).count == 1 &&
            journal?.lastProfileReadAt != nil
    }
    var canImportPumpProfile: Bool {
        isFresh && !isReading && !isExecuting && hasReadPumpProfiles
    }
    var canEditOrSelectProfile: Bool {
        guard canImportPumpProfile, let snapshot,
              !snapshot.status.locked, snapshot.status.alarmCodes.isEmpty,
              let journal, !journal.hasUncertainDelivery, !journal.hasBlockingPendingOperation,
              journal.outbox.isEmpty else { return false }
        return journal.activeHistoryIssues(at: snapshot.readAt).allSatisfy {
            [.profileMismatch, .profileUnknown].contains($0.kind)
        }
    }
    var activeProfile: WalnutBasalProfile? {
        snapshot?.profiles.first(where: { $0.index == snapshot?.status.activeProfileIndex })
    }
    var profileMatchesTrio: Bool? {
        guard let expected = journal?.expectedProfileSteps, let actual = journal?.lastProfileReadback else { return nil }
        return expected == actual
    }
}

struct WalnutControlRecoveryPresentation {
    let succeeded: Bool
    let title: String
    let detail: String
}

struct WalnutBenchPreparationPresentation {
    let succeeded: Bool
    let title: String
    let detail: String
}

final class WalnutPumpViewModel: NSObject {
    let manager: WalnutPumpManager
    var now: () -> Date
    private(set) var state: WalnutPumpPresentation
    private var observers: [UUID: () -> Void] = [:]
    private var changeObserverID: UUID?
    private var timer: Timer?
    private var visibleScreens = 0
    private(set) var controlRecovery: WalnutControlRecoveryPresentation?
    private(set) var controlRecoveryRunning = false
    private var controlRecoveryGeneration: Int?
    private(set) var benchPreparation: WalnutBenchPreparationPresentation?
    private(set) var benchPreparationRunning = false
    var observerCount: Int { observers.count }
    var visibleScreenCount: Int { visibleScreens }

    init(manager: WalnutPumpManager, now: @escaping () -> Date = Date.init) {
        self.manager = manager
        self.now = now
        state = WalnutPumpPresentation(manager: manager, now: now())
        super.init()
        changeObserverID = manager.addChangeObserver { [weak self] in self?.reload() }
    }

    deinit {
        timer?.invalidate()
        if let id = changeObserverID { manager.removeChangeObserver(id) }
    }

    func reload(now explicitNow: Date? = nil) {
        if manager.isReading, controlRecoveryGeneration != manager.generation {
            controlRecovery = nil
        }
        if manager.isReading || !manager.isBenchActive {
            benchPreparation = nil
        }
        state = WalnutPumpPresentation(manager: manager, now: explicitNow ?? now())
        Array(observers.values).forEach { $0() }
    }

    func addObserver(_ observer: @escaping () -> Void) -> UUID {
        let id = UUID()
        observers[id] = observer
        return id
    }

    func removeObserver(_ id: UUID) { observers[id] = nil }

    func setVisible(_ visible: Bool) {
        visibleScreens = max(0, visibleScreens + (visible ? 1 : -1))
        if visibleScreens > 0 {
            guard timer == nil else { return }
            timer = Timer.scheduledTimer(timeInterval: 30, target: self, selector: #selector(refreshClock),
                                         userInfo: nil, repeats: true)
        } else {
            timer?.invalidate()
            timer = nil
        }
    }

    @objc private func refreshClock() { reload() }

    func canCompleteOnboarding(serial: String, password: String?) -> Bool {
        manager.canCompleteOnboarding(serialNumber: serial, pendingPassword: password)
    }

    func connect(serial: String, password: String?) throws {
        if manager.isReading {
            manager.disconnect()
            return
        }
        try manager.configure(serialNumber: serial.trimmingCharacters(in: .whitespacesAndNewlines),
                              password: password?.isEmpty == false ? password : nil)
        manager.refresh()
    }

    /// One tap starts one pump read. Refresh never sends dosing commands.
    func refreshPumpData() {
        controlRecovery = nil
        controlRecoveryGeneration = nil
        benchPreparation = nil
        manager.refresh()
    }

    func recoverControl() {
        guard !controlRecoveryRunning, !manager.isExecuting else { return }
        controlRecovery = nil
        controlRecoveryRunning = true
        reload()
        var requestedGeneration: Int?
        manager.refresh { [weak self] result in
            guard let self else { return }
            let generation = requestedGeneration ?? self.manager.generation
            self.controlRecoveryRunning = false
            self.controlRecovery = self.recoveryPresentation(result, generation: generation)
            self.reload()
        }
        controlRecoveryGeneration = manager.generation
        requestedGeneration = manager.generation
    }

    private func recoveryPresentation(_ result: Result<WalnutReadResult, Error>, generation: Int) -> WalnutControlRecoveryPresentation {
        func blocked(_ detail: String) -> WalnutControlRecoveryPresentation {
            .init(succeeded: false, title: WalnutLocalized("Управление ещё заблокировано"), detail: detail)
        }
        switch result {
        case .failure(let error): return blocked(error.localizedDescription)
        case .success: break
        }
        if let publicationError = manager.publicationError(for: generation) {
            return blocked(publicationError.localizedDescription)
        }
        guard let commit = manager.readCommit(for: generation) else {
            return blocked(WalnutLocalized("Нет неизменяемого результата этого чтения и журнала помпы."))
        }
        let snapshot = commit.result
        let journal = commit.journal
        let missing = snapshot.missingDeliveryStateRequests
        if !missing.isEmpty {
            let names = missing.map { WalnutConnectionState.reading($0).title }.joined(separator: ", ")
            return blocked(WalnutLocalized("Не прочитаны необходимые данные: \(names)."))
        }
        if let operation = journal.operations.first(where: {
            [.bolus, .tempBasal, .resume].contains($0.kind) &&
            [.transmissionStarted, .uncertain, .awaitingHistory].contains($0.phase)
        }) {
            return blocked(WalnutLocalized("Сначала нужно подтвердить исход: \(WalnutFormat.operationKind(operation.kind))."))
        }
        if let issue = journal.activeHistoryIssues(at: snapshot.readAt).first {
            return blocked(issue.detail)
        }
        if snapshot.status.locked {
            return blocked(WalnutLocalized("Управление заблокировано в меню помпы."))
        }
        if manager.isExecuting {
            return blocked(WalnutLocalized("Дождись завершения текущей команды помпы."))
        }
        if manager.pumpStore?.snapshot.outbox.isEmpty == false {
            return blocked(WalnutLocalized("Trio ещё не подтвердило сохранение новой истории подачи."))
        }
        if manager.lastSync == nil || manager.status.deliveryIsUncertain {
            return blocked(WalnutLocalized("Свежие данные ещё не сверены с Trio."))
        }
        let age = now().timeIntervalSince(snapshot.readAt)
        if age < 0 || age >= 120 {
            return blocked(WalnutLocalized("Данные этого чтения уже устарели. Повтори проверку."))
        }
        if generation != manager.generation {
            return blocked(WalnutLocalized("После этой попытки завершилось другое чтение. Повтори проверку для актуального результата."))
        }
        return .init(succeeded: true, title: WalnutLocalized("Управление восстановлено"),
            detail: WalnutLocalized("Исход старой команды остаётся неизвестным. Trio выполнит новый расчёт перед следующей командой."))
    }

    func startBenchPreparation() {
        guard !benchPreparationRunning else { return }
        do {
            if !manager.isBenchActive { try manager.startIsolatedBench() }
            try manager.persistBenchRawState()
        } catch {
            benchPreparation = .init(succeeded: false, title: WalnutLocalized("Стенд ещё не готов"), detail: error.localizedDescription)
            reload()
            return
        }
        benchPreparation = nil
        benchPreparationRunning = true
        reload()
        var requestedGeneration: Int?
        manager.refresh { [weak self] result in
            guard let self else { return }
            let generation = requestedGeneration ?? self.manager.generation
            self.benchPreparationRunning = false
            self.benchPreparation = self.benchPresentation(result, generation: generation)
            self.reload()
        }
        requestedGeneration = manager.generation
    }

    private func benchPresentation(_ result: Result<WalnutReadResult, Error>, generation: Int) -> WalnutBenchPreparationPresentation {
        func blocked(_ detail: String) -> WalnutBenchPreparationPresentation {
            .init(succeeded: false, title: WalnutLocalized("Стенд ещё не готов"), detail: detail)
        }
        switch result {
        case .failure(let error): return blocked(error.localizedDescription)
        case .success: break
        }
        if let publicationError = manager.publicationError(for: generation) {
            return blocked(publicationError.localizedDescription)
        }
        guard manager.isBenchActive, let commit = manager.readCommit(for: generation) else {
            return blocked(WalnutLocalized("Нет сохранённого результата чтения стенда."))
        }
        let snapshot = commit.result
        let completed = Set(snapshot.readRequestsCompleted)
        let planned = snapshot.readRequestsPlanned?.compactMap(WalnutReadRequest.init(rawValue:))
            ?? WalnutReadRequest.requests(for: snapshot.version)
        let missing = planned.filter { !completed.contains($0.rawValue) }
        if !missing.isEmpty {
            let names = missing.map { WalnutConnectionState.reading($0).title }.joined(separator: ", ")
            return blocked(WalnutLocalized("Не прочитаны необходимые данные: \(names)."))
        }
        if manager.insulinType == nil {
            return blocked(WalnutLocalized("Выбери инсулин в настройках помпы."))
        }
        if snapshot.status.locked {
            return blocked(WalnutLocalized("Управление заблокировано в меню помпы."))
        }
        if snapshot.status.suspended {
            return blocked(WalnutLocalized("Подача остановлена. Возобнови её через обычную проверку Trio+ перед тестами."))
        }
        if let issue = commit.journal.activeHistoryIssues(at: snapshot.readAt).first {
            return blocked(issue.detail)
        }
        if manager.isExecuting {
            return blocked(WalnutLocalized("Дождись завершения текущей команды помпы."))
        }
        if manager.pumpStore?.snapshot.outbox.isEmpty == false {
            return blocked(WalnutLocalized("Trio ещё не подтвердило сохранение новой истории подачи."))
        }
        if manager.lastSync == nil || manager.status.deliveryIsUncertain {
            return blocked(WalnutLocalized("Свежие данные ещё не сверены с Trio."))
        }
        let age = now().timeIntervalSince(snapshot.readAt)
        if age < 0 || age >= 120 || generation != manager.generation {
            return blocked(WalnutLocalized("Данные этого чтения уже устарели. Повтори проверку."))
        }
        return .init(succeeded: true, title: WalnutLocalized("Стенд готов к тестам"),
            detail: WalnutLocalized("Старые команды удалены из активного списка. Данные для управления прочитаны, история сохранена в Trio."))
    }

    func finishBenchPreparation() throws {
        try manager.finishIsolatedBench()
        benchPreparation = nil
        reload()
    }

    func chooseInsulin(_ type: InsulinType) { manager.setInsulinType(type) }
    func forgetPassword() throws { try manager.forgetPassword() }

    func cancelBolus(targetOperationID: String, completion: @escaping (Error?) -> Void) {
        manager.cancelBolus(operationID: targetOperationID) { result in
            DispatchQueue.main.async {
                switch result {
                case .success: completion(nil)
                case .failure(let error): completion(error)
                }
            }
        }
    }

    func enactTempBasal(rate: Double, duration: TimeInterval, completion: @escaping (Error?) -> Void) {
        manager.enactTempBasal(unitsPerHour: rate, for: duration, automatic: false) { error in
            DispatchQueue.main.async { completion(error) }
        }
    }

    func cancelTempBasal(completion: @escaping (Error?) -> Void) {
        manager.enactTempBasal(unitsPerHour: 0, for: 0, automatic: false) { error in
            DispatchQueue.main.async { completion(error) }
        }
    }

    func suspendDelivery(completion: @escaping (Error?) -> Void) {
        manager.suspendDelivery { error in DispatchQueue.main.async { completion(error) } }
    }

    func resumeDelivery(completion: @escaping (Error?) -> Void) {
        manager.resumeDelivery { error in DispatchQueue.main.async { completion(error) } }
    }

    func synchronizeClock(completion: @escaping (Error?) -> Void) {
        manager.synchronizeClock { error in DispatchQueue.main.async { completion(error) } }
    }

    func synchronizeTrioProfile(completion: @escaping (Error?) -> Void) {
        manager.synchronizeTrioProfile { error in DispatchQueue.main.async { completion(error) } }
    }

    func importPumpProfile(_ rates: [Double], completion: @escaping (Error?) -> Void) {
        manager.acceptPumpProfileInTrio(rates: rates) { error in
            DispatchQueue.main.async { completion(error) }
        }
    }

    func selectProfile(index: Int, completion: @escaping (Error?) -> Void) {
        manager.selectProfile(index: index) { error in DispatchQueue.main.async { completion(error) } }
    }

    func writeActiveProfile(rates: [Double], completion: @escaping (Error?) -> Void) {
        manager.writeActiveProfile(rates: rates) { error in DispatchQueue.main.async { completion(error) } }
    }

    func deactivate(completion: @escaping (Error?) -> Void) {
        manager.deactivate { error in DispatchQueue.main.async { completion(error) } }
    }

    func diagnosticData() throws -> Data { try manager.diagnosticData() }
}

enum WalnutFormat {
    static func number(_ value: Double, suffix: String? = nil) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: WalnutLocalization.language)
        formatter.maximumFractionDigits = 3
        let text = formatter.string(from: NSNumber(value: value)) ?? String(value)
        return suffix.map { text + " " + $0 } ?? text
    }

    static func units(_ value: Double, _ unit: String) -> String { number(value, suffix: unit) }

    /// Pump time and read time share one 24-hour format. The locale still
    /// supplies the month name and separators.
    static func date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: WalnutLocalization.language)
        formatter.dateFormat = "d MMM yyyy, HH:mm"
        return formatter.string(from: date)
    }

    static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: WalnutLocalization.language)
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    static func operationKind(_ kind: PumpOperationKind) -> String {
        switch kind {
        case .bolus: return WalnutLocalized("Болюс")
        case .cancelBolus: return WalnutLocalized("Отмена болюса")
        case .tempBasal: return WalnutLocalized("Временный базал")
        case .cancelTempBasal: return WalnutLocalized("Отмена временного базала")
        case .suspend: return WalnutLocalized("Остановка подачи")
        case .resume: return WalnutLocalized("Возобновление подачи")
        case .profile: return WalnutLocalized("Базальный профиль")
        case .clock: return WalnutLocalized("Синхронизация времени")
        case .limits: return WalnutLocalized("Действующие пределы")
        }
    }

    static func operationPhase(_ phase: PumpOperationPhase) -> String {
        switch phase {
        case .prepared: return WalnutLocalized("Подготовлено, ещё не отправлено")
        case .transmissionStarted: return WalnutLocalized("Результат команды неизвестен.")
        case .accepted: return WalnutLocalized("Команда принята помпой")
        case .delivering: return WalnutLocalized("Выполняется")
        case .awaitingHistory: return WalnutLocalized("Ожидаем запись в журнале помпы")
        case .uncertain: return WalnutLocalized("Итог неизвестен")
        case .unconfirmed: return WalnutLocalized("Старт временного базала не подтверждён")
        case .confirmed: return WalnutLocalized("Подтверждено")
        case .rejected: return WalnutLocalized("Отклонено")
        case .notSent: return WalnutLocalized("Не отправлено")
        case .notExecuted: return WalnutLocalized("Не исполнена — доказано чтением помпы")
        }
    }
}
