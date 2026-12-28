// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import WalnutProtocol
import WalnutState
import Foundation
import HealthKit
import LoopKit

enum WalnutClockReadback {
    case changed, unchanged, indeterminate
}

extension WalnutPumpManager {
    private static let clockReadbackTolerance: TimeInterval = 90
    static let actionableClockDrift: TimeInterval = 2 * clockReadbackTolerance

    var clockDriftSeconds: Int? {
        locked {
            guard let read = storedSnapshot, let pumpDate = read.status.pumpClock.date(in: pumpTimeZone) else { return nil }
            return Int(pumpDate.timeIntervalSince(read.readAt).rounded())
        }
    }

    func requireStore() throws -> PumpStore {
        if let storageError { throw storageError }
        guard let store = pumpStore, !store.isPoisoned else { throw PumpStoreError.poisoned }
        return store
    }
    @discardableResult
    func validateDelivery(reportHistoricalHold: Bool = true, localManualBolus: Bool = false,
                          localManualReadReceipt: WalnutPublishedReadReceipt? = nil,
                          preparedOperationID: String? = nil) throws -> WalnutPublishedReadReceipt? {
        try locked {
            guard let snapshot, (0..<120).contains(Date().timeIntervalSince(snapshot.readAt)) else {
                throw WalnutConnectionError.notRead
            }
            let receipt: WalnutPublishedReadReceipt?
            if let localManualReadReceipt {
                guard isCurrentPublishedRead(localManualReadReceipt),
                      preparedOperationID != nil || localManualReadReceipt.readAt == snapshot.readAt else {
                    throw WalnutConnectionError.notRead
                }
                receipt = localManualReadReceipt
            } else if localManualBolus {
                guard let publishedReadReceipt, isCurrentPublishedRead(publishedReadReceipt),
                      publishedReadReceipt.readAt == snapshot.readAt else { throw WalnutConnectionError.notRead }
                receipt = publishedReadReceipt
            } else {
                receipt = nil
            }
            // The same hold as the guard below; for a dose Trio decided on its own the reason is
            // reported: the history did reach Trio, the outcome of the last command is still unknown.
            if reportHistoricalHold, !configurationVerified, let journal = pumpStore?.snapshot,
               let synced = journal.lastHistorySyncAt, synced == snapshot.readAt,
               let open = journal.operations.last(where: { [.bolus, .tempBasal, .cancelTempBasal, .resume].contains($0.kind) &&
                   [.transmissionStarted, .uncertain, .awaitingHistory].contains($0.phase) }) {
                throw WalnutManagerError.message(WalnutLocalized(
                    "История помпы сверена в \(WalnutFormat.time(synced)). Исход команды неизвестен: \(WalnutFormat.operationKind(open.kind).lowercased()). Walnut не отправит новую дозу, пока история помпы не подтвердит исход."))
            }
            guard configurationVerified else { throw WalnutConnectionError.notRead }
            guard insulinType != nil else { throw WalnutManagerError.message(WalnutLocalized("Выбери инсулин в настройках помпы.")) }
            guard !snapshot.status.suspended else { throw WalnutManagerError.message(WalnutLocalized("Подача остановлена. Сначала возобнови её.")) }
            guard !snapshot.status.locked else { throw WalnutManagerError.message(WalnutLocalized("Сними блокировку управления в меню помпы.")) }
            guard snapshot.status.alarmCodes.isEmpty else {
                throw WalnutManagerError.message(alarmBlockMessage(snapshot.status.alarmCodes))
            }
            guard snapshot.status.settings?.extendedBolusAllowed != true else {
                throw WalnutManagerError.message(WalnutLocalized("На помпе включён продлённый болюс. Отключи его в настройках помпы."))
            }
            guard !status.deliveryIsUncertain else { throw WalnutManagerError.message(WalnutLocalized("Сверь последнюю подачу: обнови историю помпы.")) }
            let store = try requireStore()
            guard store.pendingEvents().isEmpty else { throw WalnutManagerError.message(WalnutLocalized("Trio ещё сохраняет историю подачи. Обнови данные.")) }
            return receipt
        }
    }

    private func alarmBlockMessage(_ codes: [UInt8]) -> String {
        let list = codes.map(String.init).joined(separator: ", ")
        return WalnutLocalized("На помпе активна тревога (коды: \(list)). Устрани её на помпе.")
    }

    private func isCurrentPublishedRead(_ receipt: WalnutPublishedReadReceipt) -> Bool {
        receipt.generation == generation && receipt == publishedReadReceipt
    }

    func canSynchronizeClock(at now: Date) -> Bool {
        locked {
            clockSynchronization == nil && !reading && activeCommands.isEmpty &&
                (try? validateClockSynchronization(at: now, requireClockPicture: false)) != nil
        }
    }

    private func validateClockSynchronization(at now: Date, preparedOperationID: String? = nil, requireClockPicture: Bool = true) throws {
        let journal = try requireStore().snapshot
        guard !deactivated, !historyPublishing, let read = storedSnapshot,
              (0..<120).contains(now.timeIntervalSince(read.readAt)),
              let receipt = publishedReadReceipt, isCurrentPublishedRead(receipt), receipt.readAt == read.readAt,
              !read.status.locked, read.status.alarmCodes.isEmpty, read.interruptedRead == nil,
              pictureReconciled, journal.lastHistoryReadAt == read.readAt, let expected = journal.expectedProfileSteps,
              journal.lastProfileReadback == expected, journal.outbox.isEmpty,
              journal.pendingOperations.allSatisfy({ $0.id == preparedOperationID }) else {
            throw WalnutConnectionError.notRead
        }
        if requireClockPicture {
            guard isClockHistoryRead(read), journal.lastFullBolusHistoryAt == read.readAt,
                  journal.lastProfileReadAt == read.readAt else { throw WalnutConnectionError.notRead }
        }
        // A missing end in the archive does not prevent setting the clock. Conflicting
        // or unsettled observations about current delivery still require a fresh read.
        guard journal.activeHistoryIssues(at: read.readAt).allSatisfy({ issue in
            [.tempBasalEndUnknown, .basalTransitionUnknown].contains(issue.kind) ||
                issue.kind == .percentageBasalUnknown && journal.tempBasals.contains { $0.key == issue.key && $0.active && $0.percent != nil }
        }) else {
            throw WalnutConnectionError.notRead
        }
    }

    private func containsCompleteBolusHistory(_ read: WalnutReadResult, shortReadCanCoverArchive: Bool) -> Bool {
        let completed = read.readRequestsCompleted
        if completed.contains(WalnutReadRequest.fullBoluses.rawValue), read.fullBoluses != nil, read.fullBolusHistoryComplete {
            return true
        }
        // The short read is the whole archive when it includes every declared row.
        return shortReadCanCoverArchive && completed.contains(WalnutReadRequest.boluses.rawValue) &&
            read.bolusRecordCount == read.boluses.count
    }

    private func withCurrentDeliveryState(refreshIfNeeded: Bool, localManualBolus: Bool = false,
                                          ready: @escaping (WalnutPublishedReadReceipt?) throws -> Void,
                                          failed: @escaping (Error) -> Void) {
        let receipt: WalnutPublishedReadReceipt?
        do {
            receipt = try validateDelivery(reportHistoricalHold: !refreshIfNeeded, localManualBolus: localManualBolus)
        } catch WalnutConnectionError.notRead where refreshIfNeeded && (!isBenchActive || snapshot != nil) {
            refresh { [weak self] result in
                do {
                    guard let self else { throw WalnutConnectionError.cancelled }
                    _ = try result.get()
                    let receipt = try self.validateDelivery(localManualBolus: localManualBolus)
                    try ready(receipt)
                } catch { failed(error) }
            }
            return
        } catch {
            failed(error)
            return
        }
        do { try ready(receipt) } catch { failed(error) }
    }

    // Trio may omit the LoopKit decision ID. Keep the durable Walnut operation ID as the journal identity.
    public func enactBolus(decisionId _: UUID?, units: Double, activationType: BolusActivationType,
                           completion: @escaping (PumpManagerError?) -> Void) {
        enactBolus(units: units, activationType: activationType, completion: completion)
    }

    public func enactTempBasal(decisionId _: UUID?, unitsPerHour: Double, for duration: TimeInterval,
                               completion: @escaping (PumpManagerError?) -> Void) {
        enactTempBasal(unitsPerHour: unitsPerHour, for: duration, completion: completion)
    }

    public func enactBolus(units: Double, activationType: BolusActivationType, completion: @escaping (PumpManagerError?) -> Void) {
        let localManualBolus = activationType == .manualNoRecommendation
        withCurrentDeliveryState(refreshIfNeeded: !activationType.isAutomatic, localManualBolus: localManualBolus) { receipt in
            guard units <= self.effectiveMaximumBolus else { throw WalnutManagerError.message(WalnutLocalized("Объём превышает установленный максимум болюса.")) }
            if activationType.isAutomatic, self.lastSync == nil { throw WalnutManagerError.message(WalnutLocalized("История помпы ещё не сверена с Trio.")) }
            // A Trio closed-loop decision is complete only after its SMB reaches confirmed history.
            let completesOnAccept = !activationType.isAutomatic
            self.run(.bolus(units: units), kind: .bolus, parameters: .init(requestedSteps: Int(try WalnutCommand.rawAmount(units))),
                automatic: activationType.isAutomatic, completionOnAccept: completesOnAccept,
                localManualReadReceipt: receipt) { result in
                completion(result.failure.map { error in
                    if case PumpManagerError.uncertainDelivery = error { return .uncertainDelivery }
                    return .communication(WalnutManagerError.message(error.localizedDescription))
                })
            }
        } failed: { error in
            self.delegateQueue.async { completion(.configuration(WalnutManagerError.message(error.localizedDescription))) }
        }
    }
    public func cancelBolus(completion: @escaping (PumpManagerResult<DoseEntry?>) -> Void) {
        cancelBolus(operationID: activeBolusOperationID, completion: completion)
    }

    func cancelBolus(operationID target: String?, completion: @escaping (PumpManagerResult<DoseEntry?>) -> Void) {
        if isReading { disconnect() }
        guard let target, activeBolusOperationID == target else {
            delegateQueue.async {
                completion(.failure(.configuration(WalnutConnectionError.noActiveBolus)))
            }
            return
        }
        run(.cancelBolus, kind: .cancelBolus, parameters: .init(), targetID: target) { [weak self] result in
            switch result {
            case .failure(let error): completion(.failure(.communication(WalnutManagerError.message(error.localizedDescription))))
            case .success:
                let event = self?.pumpStore?.snapshot.events.first { $0.id == self?.eventID(target) }
                completion(.success(event.flatMap { self?.dose(for: $0) }))
            }
        }
    }
    // A measured interval can trim the start of the displayed DoseEntry.
    // The active pump program retains its key across those projections.
    public struct AutomaticTempBasalTarget: Equatable {
        fileprivate let store: ObjectIdentifier
        fileprivate let epoch: Int
        fileprivate let key: String
        fileprivate let end: Date
        fileprivate let rate: Double
    }

    public func automaticTempBasalTarget(matching dose: DoseEntry? = nil) -> AutomaticTempBasalTarget? {
        locked {
            guard let store = pumpStore, case .tempBasal(let live) = status.basalDeliveryState,
                  live.automatic == true, dose == nil || live == dose else { return nil }
            let snapshot = store.snapshot
            let active = snapshot.tempBasals.filter(\.active)
            let key: String
            if active.count == 1, let program = active.first, snapshot.historyEpochs["tbr:\(program.key)"] == snapshot.clockEpoch {
                key = program.key
            } else if active.isEmpty, let bound = snapshot.clockRunningBasal,
                      !snapshot.tempBasals.contains(where: { $0.key == bound.key }) {
                key = bound.key
            } else {
                return nil
            }
            return AutomaticTempBasalTarget(store: ObjectIdentifier(store), epoch: snapshot.clockEpoch,
                                            key: key, end: live.endDate, rate: live.unitsPerHour)
        }
    }

    public func cancelAutomaticTempBasal(matching target: AutomaticTempBasalTarget) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            run(.cancelTempBasal, kind: .cancelTempBasal, parameters: .init(targetTempBasalKey: target.key),
                automatic: true, cancellationTarget: target) { result in
                continuation.resume(with: result.map { _ in () })
            }
        }
    }

    public func enactTempBasal(unitsPerHour: Double, for duration: TimeInterval, completion: @escaping (PumpManagerError?) -> Void) {
        enactTempBasal(unitsPerHour: unitsPerHour, for: duration, automatic: true, completion: completion)
    }
    func enactTempBasal(unitsPerHour: Double, for duration: TimeInterval, automatic: Bool,
                        completion: @escaping (PumpManagerError?) -> Void) {
        if duration == 0 {
            let targetKey = locked { () -> String? in
                guard let snap = pumpStore?.snapshot else { return nil }
                if let active = snap.tempBasals.last(where: \.active) { return active.key }
                if let bound = snap.clockRunningBasal,
                   !snap.tempBasals.contains(where: { $0.key == bound.key && !$0.active }) {
                    return bound.key
                }
                return nil
            }
            run(.cancelTempBasal, kind: .cancelTempBasal,
                parameters: .init(targetTempBasalKey: targetKey), automatic: automatic) {
                completion($0.failure.map { .communication(WalnutManagerError.message($0.localizedDescription)) })
            }
            return
        }
        withCurrentDeliveryState(refreshIfNeeded: !automatic) { _ in
            guard unitsPerHour <= self.effectiveMaximumBasal else { throw WalnutManagerError.message(WalnutLocalized("Скорость превышает установленный максимум базала.")) }
            guard !automatic || self.lastSync != nil else { throw WalnutManagerError.message(WalnutLocalized("История помпы ещё не сверена с Trio.")) }
            guard unitsPerHour.isFinite, unitsPerHour >= 0 else { throw WalnutCommandError.invalidAmount }
            let rateSteps: UInt16
            if automatic, (try? WalnutCommand.rawAmount(unitsPerHour)) == nil {
                rateSteps = try WalnutCommand.rawAmount(self.roundToSupportedBasalRate(unitsPerHour: unitsPerHour))
            } else {
                rateSteps = try WalnutCommand.rawAmount(unitsPerHour)
            }
            self.run(.tempBasal(unitsPerHour: Double(rateSteps) / 40, duration: duration), kind: .tempBasal,
                parameters: .init(rateSteps: Int(rateSteps), durationSeconds: duration),
                automatic: automatic) {
                completion($0.failure.map { .communication(WalnutManagerError.message($0.localizedDescription)) })
            }
        } failed: { error in
            self.delegateQueue.async { completion(.configuration(WalnutManagerError.message(error.localizedDescription))) }
        }
    }
    public func suspendDelivery(completion: @escaping (Error?) -> Void) {
        if isReading { disconnect() }
        if locked({ activeCommands.values.contains(where: \.isBolus) }) {
            cancelBolus { [weak self] result in
                switch result {
                case .failure(let error): completion(error)
                case .success: self?.run(.suspend, kind: .suspend, parameters: .init()) { completion($0.failure) }
                }
            }; return
        }
        run(.suspend, kind: .suspend, parameters: .init()) { completion($0.failure) }
    }
    public func resumeDelivery(completion: @escaping (Error?) -> Void) {
        // As with Suspend, a pending read is safe to cancel. A new preflight
        // must still fetch and validate the pump state before transmitting.
        if isReading { disconnect() }
        do {
            _ = try requireStore()
            guard insulinType != nil else { throw WalnutManagerError.message(WalnutLocalized("Выбери инсулин в настройках помпы.")) }
            run(.resume, kind: .resume, parameters: .init()) { completion($0.failure) }
        } catch { delegateQueue.async { completion(error) } }
    }
    public func syncBasalRateSchedule(items scheduleItems: [RepeatingScheduleValue<Double>],
                                      completion: @escaping (Result<BasalRateSchedule, Error>) -> Void) {
        do {
            guard !scheduleItems.isEmpty, scheduleItems.count <= 48, scheduleItems.first?.startTime == 0,
                  zip(scheduleItems, scheduleItems.dropFirst()).allSatisfy({ $0.startTime < $1.startTime }),
                  scheduleItems.allSatisfy({ $0.startTime.isFinite && $0.startTime >= 0 && $0.startTime < 86400 &&
                      $0.startTime.truncatingRemainder(dividingBy: 1800) == 0 }) else {
                throw WalnutManagerError.message(WalnutLocalized("Профиль должен начинаться в 00:00; время меняется с шагом 30 минут."))
            }
            let rates = (0..<48).map { slot in scheduleItems.last { $0.startTime <= Double(slot) * 1800 }!.value }
            let steps = try validateBasalProfileRates(rates, maximumBasalRate: effectiveMaximumBasal)
            guard let schedule = BasalRateSchedule(dailyItems: scheduleItems, timeZone: pumpTimeZone) else { throw WalnutCommandError.invalidProfile }
            run(.writeProfile(rates: rates), kind: .profile, parameters: .init(profileSteps: steps)) { [weak self] result in
                do { _ = try result.get(); try self?.requireStore().setExpectedProfile(steps); completion(.success(schedule)) }
                catch { completion(.failure(error)) }
            }
        } catch { delegateQueue.async { completion(.failure(error)) } }
    }
    public func selectProfile(index: Int, completion: @escaping (Error?) -> Void) {
        guard let profile = snapshot?.profiles.first(where: { $0.index == index }) else {
            completion(WalnutManagerError.message(WalnutLocalized("Сначала прочитай выбранный профиль из помпы."))); return
        }
        let steps: [Int]
        do { steps = try validateBasalProfileRates(profile.rates, maximumBasalRate: effectiveMaximumBasal) }
        catch { completion(error); return }
        run(.selectProfile(index: index), kind: .profile,
            parameters: .init(profileSteps: steps, profileIndex: index)) { result in
            do {
                let response = try result.get()
                guard let actual = response.snapshot?.profiles.first(where: { $0.index == index }) else { throw WalnutConnectionError.readbackMismatch }
                self.acceptPumpProfileInTrio(rates: actual.rates, completion: completion)
            } catch { completion(error) }
        }
    }
    public func writeActiveProfile(rates: [Double], completion: @escaping (Error?) -> Void) {
        do {
            let steps = try validateBasalProfileRates(rates, maximumBasalRate: effectiveMaximumBasal)
            run(.writeProfile(rates: rates), kind: .profile, parameters: .init(profileSteps: steps)) { result in
                if let error = result.failure { completion(error) }
                else { self.acceptPumpProfileInTrio(rates: rates, completion: completion) }
            }
        } catch { completion(error) }
    }
    public func synchronizeTrioProfile(completion: @escaping (Error?) -> Void) {
        // Use the live Trio schedule, not a stale copy last stored in the pump journal.
        // Fresh pumps legitimately have eight zero-filled slots; those are never pulled
        // into Trio as the source for this operation.
        let items: [RepeatingScheduleValue<Double>]
        if let provider = trioBasalScheduleProvider {
            guard let schedule = provider(), !schedule.items.isEmpty else {
                completion(WalnutManagerError.message(WalnutLocalized("В Trio пока нет базального профиля. Задай его в настройках базала.")))
                return
            }
            items = schedule.items
        } else if let steps = pumpStore?.snapshot.expectedProfileSteps {
            // Standalone adapter/test host fallback: initialSettings captures Trio's
            // schedule before a PumpManagerDelegate becomes available.
            items = steps.enumerated().map {
                RepeatingScheduleValue(startTime: Double($0.offset) * 1800, value: Double($0.element) / 40)
            }
        } else {
            completion(WalnutManagerError.message(WalnutLocalized("Профиль Trio не получен. Открой настройки базала Trio.")))
            return
        }
        guard items.allSatisfy({ $0.value.isFinite && $0.value > 0 }) else {
            completion(WalnutManagerError.message(WalnutLocalized("В Trio нет настроенного базала. Сначала задай профиль в Trio.")))
            return
        }
        syncBasalRateSchedule(items: items) { completion($0.failure) }
    }
    func acceptPumpProfileInTrio(rates: [Double], completion: @escaping (Error?) -> Void) {
        let steps: [Int]
        do { steps = try validateBasalProfileRates(rates, maximumBasalRate: effectiveMaximumBasal) }
        catch { completion(error); return }
        guard let schedule = BasalRateSchedule(dailyItems: rates.enumerated().map {
            RepeatingScheduleValue(startTime: Double($0.offset) * 1800, value: $0.element)
        }, timeZone: pumpTimeZone) else { completion(WalnutCommandError.invalidProfile); return }
        delegateQueue.async { [weak self] in
            guard let self, self.locked({ !self.deactivated }), let delegate = self.pumpManagerDelegate else {
                DispatchQueue.main.async {
                    completion(WalnutManagerError.message(WalnutLocalized("Trio ещё не подключён к этой помпе.")))
                }
                return
            }
            delegate.pumpManager(self, didRequestBasalRateScheduleChange: schedule) { error in
                do {
                    if let error { throw error }
                    try self.requireStore().setExpectedProfile(steps)
                    self.notify(oldStatus: self.status)
                    DispatchQueue.main.async { completion(nil) }
                } catch {
                    DispatchQueue.main.async { completion(error) }
                }
            }
        }
    }
    public func synchronizeClock(to date: Date = Date(), timeZone: TimeZone = .current, completion: @escaping (Error?) -> Void) {
        let token = UUID()
        let requestedOffsetFromPhone = date.timeIntervalSinceNow
        guard locked({ () -> Bool in
            guard clockSynchronization == nil, !deactivated, !reading, activeCommands.isEmpty else { return false }
            clockSynchronization = token
            return true
        }) else { delegateQueue.async { completion(WalnutConnectionError.busy) }; return }
        let finish: (Error?) -> Void = { error in
            self.locked { if self.clockSynchronization == token { self.clockSynchronization = nil } }
            self.delegateQueue.async { completion(error) }
        }
        let plan: (WalnutReadResult) throws -> Void = { read in
            try self.validateClockRead(read)
            let journal = try self.requireStore().snapshot
            if journal.clockOffset(at: date) != timeZone.secondsFromGMT(for: date), read.status.tempBasalActive {
                guard let subject = self.clockRunningBasal(read) else { throw WalnutConnectionError.notRead }
                var params = PumpOperationParameters()
                params.clockRunningBasal = subject
                let originalID = journal.historyEventIDs["tbr:\(subject.key)"]
                let automatic = journal.events.first { $0.id == originalID }?.automatic ?? false
                var restart: (rate: Double, duration: TimeInterval, automatic: Bool)?
                self.run(.cancelTempBasal, kind: .cancelTempBasal, parameters: params, clockToken: token,
                    clockCancelValidated: { status in
                        let remaining = status.tempBasalDurationMinutes - status.tempBasalElapsedMinutes
                        if status.tempBasalMode == 1, remaining > 0 {
                            restart = (status.tempBasalRate, Double((remaining + 14) / 15 * 15 * 60), automatic)
                        }
                    }) { result in
                    do {
                        guard try result.get().accepted else { throw WalnutConnectionError.readbackMismatch }
                        self.readClockPicture(always: true) { picture in
                            do {
                                let next = try picture.get()
                                try self.validateClockRead(next)
                                guard !next.status.tempBasalActive else { throw WalnutConnectionError.readbackMismatch }
                                self.writeSynchronizedClock(to: date, timeZone: timeZone, token: token, targetOffset: requestedOffsetFromPhone, restore: restart, completion: finish)
                            } catch { finish(error) }
                        }
                    } catch { finish(error) }
                }
            } else {
                self.writeSynchronizedClock(to: date, timeZone: timeZone, token: token, targetOffset: requestedOffsetFromPhone, restore: nil, completion: finish)
            }
        }
        readClockPicture(always: false) { result in
            do { try plan(result.get()) } catch { finish(error) }
        }
    }

    private func confirmsClockProgram(_ read: WalnutReadResult, _ program: PumpClockRunningBasal) -> Bool {
        read.readRequestsCompleted.contains(WalnutReadRequest.activeTempBasal.rawValue) &&
            read.readRequestsCompleted.contains(WalnutReadRequest.finishedTempBasal.rawValue) &&
            program.matches(read.activeTempBasal, status: read.status) && read.finishedTempBasal.map(program.matches) != true
    }

    private func preflightMatchesCancelTarget(_ read: WalnutReadResult, targetKey: String,
                                              operation: PumpOperation, snapshot: PumpStoreSnapshot) -> Bool {
        guard read.status.tempBasalActive,
              read.readRequestsCompleted.contains(WalnutReadRequest.activeTempBasal.rawValue),
              let active = read.activeTempBasal else { return false }
        if let target = snapshot.tempBasals.first(where: { $0.key == targetKey }) {
            guard snapshot.historyEpochs["tbr:\(targetKey)"] == operation.clockEpoch,
                  Double(read.status.tempBasalDurationMinutes * 60) == target.plannedDuration,
                  Double(active.durationMinutes * 60) == target.plannedDuration,
                  active.rate.map(steps) == target.rateSteps,
                  active.percent == target.percent else { return false }
            let rateMatches: Bool
            if let rateSteps = target.rateSteps {
                rateMatches = read.status.tempBasalMode == 1 && steps(read.status.tempBasalRate) == rateSteps
            } else if let percent = target.percent {
                rateMatches = read.status.tempBasalMode == 0 &&
                    (Double(percent) == read.status.tempBasalRate || Double(percent) / 40 == read.status.tempBasalRate)
            } else {
                rateMatches = false
            }
            guard rateMatches else { return false }
            return stamp(active.actualStartClock ?? active.pumpClock) == target.rawClockKey
        }
        if let running = snapshot.clockRunningBasal, running.key == targetKey {
            return running.matches(active, status: read.status)
        }
        return false
    }

    private func clockRunningBasal(_ read: WalnutReadResult) -> PumpClockRunningBasal? {
        guard read.readRequestsCompleted.contains(WalnutReadRequest.activeTempBasal.rawValue), let active = read.activeTempBasal else { return nil }
        let physical = stamp(active.actualStartClock ?? active.pumpClock)
        let journal = pumpStore?.snapshot
        let bound = journal?.clockRunningBasal.flatMap { $0.matches(active, status: read.status) ? $0.key : nil }
        let programs = journal?.tempBasals.filter { $0.active && ($0.rawClockKey == physical || $0.key == bound) &&
            $0.plannedDuration == Double(active.durationMinutes * 60) && $0.rateSteps == active.rate.map(steps) && $0.percent == active.percent
        } ?? []
        guard programs.count == 1 else { return nil }
        let kept = PumpClockRunningBasal(key: programs[0].key, register: active)
        return confirmsClockProgram(read, kept) ? kept : nil
    }

    private func readClockPicture(always: Bool, completion: @escaping (Result<WalnutReadResult, Error>) -> Void) {
        if let prior = locked({ () -> WalnutReadResult? in
            if !always, let lastHeartbeatPicture, isClockHistoryRead(lastHeartbeatPicture),
               (try? validateClockSynchronization(at: Date())) != nil { return lastHeartbeatPicture }
            lastHeartbeatPicture = nil
            return nil
        }) { completion(.success(prior)) }
        else { refresh(completion: completion) }
    }

    private func validateClockRead(_ read: WalnutReadResult) throws {
        try locked {
            guard isClockHistoryRead(read), storedSnapshot?.readAt == read.readAt else { throw WalnutConnectionError.notRead }
            try validateClockSynchronization(at: Date())
        }
    }

    private func statusAllowsBasalRestore(_ read: WalnutReadResult) -> Bool {
        !read.status.tempBasalActive && read.activeTempBasal == nil && !read.status.suspended &&
            !read.status.locked && read.status.alarmCodes.isEmpty
    }

    private func readAfterClockWrite(token: UUID, restoringBasal: Bool,
                                     completion: @escaping (Result<WalnutReadResult, Error>) -> Void) {
        var postReadGeneration: Int?
        refresh(includeServiceHistory: true, joinedGeneration: { postReadGeneration = $0 }) { result in
            guard restoringBasal, case .failure(let error as WalnutConnectionError) = result else { completion(result); return }
            switch error {
            case .disconnected, .timeout:
                let canReadForRestore = self.locked {
                    guard let generation = postReadGeneration, self.clockSynchronization == token, !self.deactivated,
                          self.pumpStore?.operation(token.uuidString)?.acceptedAt != nil,
                          self.readPublicationErrors[generation] == nil else { return false }
                    if let read = self.readCommits[generation]?.result, read.readRequestsCompleted.contains(WalnutReadRequest.status.rawValue) {
                        return self.statusAllowsBasalRestore(read)
                    }
                    return true
                }
                // Restoring the cancelled basal gets its own full read before the first START.
                if canReadForRestore { self.readClockPicture(always: true, completion: completion); return }
            default: break
            }
            completion(result)
        }
    }

    private func writeSynchronizedClock(to date: Date, timeZone: TimeZone, token: UUID, targetOffset: TimeInterval,
                                        restore: (rate: Double, duration: TimeInterval, automatic: Bool)?,
                                        completion: @escaping (Error?) -> Void) {
        guard locked({ clockSynchronization == token }) else { completion(WalnutConnectionError.cancelled); return }
        let alreadyAligned = locked {
            let now = Date()
            guard (try? validateClockSynchronization(at: now)) != nil, let read = storedSnapshot,
                  pumpStore?.snapshot.clockOffset(at: date) == timeZone.secondsFromGMT(for: date),
                  let pumpDate = read.status.pumpClock.date(in: timeZone) else { return false }
            let measuredAt = read.inactiveTempBasalStatusConfirmedAt ?? read.readAt
            let currentPumpDate = pumpDate.addingTimeInterval(now.timeIntervalSince(measuredAt))
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            return calendar.isDate(currentPumpDate, equalTo: now.addingTimeInterval(targetOffset), toGranularity: .minute)
        }
        if alreadyAligned {
            delegateQueue.async { completion(nil) }
            return
        }
        var parameters = PumpOperationParameters(clockDate: date, clockTimeZone: timeZone.identifier)
        if let snapshot, snapshot.status.tempBasalActive {
            guard pumpStore?.snapshot.clockOffset(at: date) == timeZone.secondsFromGMT(for: date),
                  let stable = clockRunningBasal(snapshot) else { completion(WalnutConnectionError.notRead); return }
            parameters.clockRunningBasal = stable
        }
        run(.clock(date: date, timeZone: timeZone), kind: .clock, parameters: parameters, clockToken: token, clockTargetOffset: targetOffset) { [weak self] result in
            do {
                _ = try result.get()
                guard let self else { throw WalnutConnectionError.cancelled }
                self.readAfterClockWrite(token: token, restoringBasal: restore != nil) { result in
                    do {
                        let read = try result.get()
                        guard self.isClockHistoryRead(read),
                              self.locked({
                                  guard self.clockSynchronization == token, let receipt = self.publishedReadReceipt, self.isCurrentPublishedRead(receipt),
                                        receipt.readAt == read.readAt, let journal = self.pumpStore?.snapshot else {
                                      return false
                                  }
                                  return journal.operations.contains {
                                      $0.id == token.uuidString && $0.phase == .confirmed && $0.clockEpoch == journal.clockEpoch - 1
                                  }
                              }) else {
                            throw WalnutConnectionError.notRead
                        }
                        if let restore {
                            guard self.statusAllowsBasalRestore(read) else {
                                throw WalnutConnectionError.readbackMismatch
                            }
                            self.run(.tempBasal(unitsPerHour: restore.rate, duration: restore.duration), kind: .tempBasal,
                                parameters: .init(rateSteps: Int(try WalnutCommand.rawAmount(restore.rate)), durationSeconds: restore.duration),
                                automatic: restore.automatic, clockToken: token) { completion($0.failure) }
                        } else { completion(nil) }
                    } catch { completion(error) }
                }
            } catch { completion(error) }
        }
    }
    public func syncDeliveryLimits(limits deliveryLimits: DeliveryLimits, completion: @escaping (Result<DeliveryLimits, Error>) -> Void) {
        do {
            let store = try requireStore()
            let bolus = deliveryLimits.maximumBolus.map { $0.doubleValue(for: .internationalUnit) }
            let basal = deliveryLimits.maximumBasalRate.map { $0.doubleValue(for: DoseEntry.unitsPerHour) }
            try locked {
                let maxBolus = try bolus.map { Int(try WalnutCommand.rawAmount($0)) } ?? store.snapshot.localMaximumBolusSteps
                let maxBasal = try basal.map { Int(try WalnutCommand.rawAmount($0)) } ?? store.snapshot.localMaximumBasalSteps
                try store.setLocalLimits(maximumBolusSteps: maxBolus, maximumBasalSteps: maxBasal)
            }
            let actual = DeliveryLimits(maximumBasalRate: LoopQuantity(unit: DoseEntry.unitsPerHour, doubleValue: effectiveMaximumBasal),
                                        maximumBolus: LoopQuantity(unit: .internationalUnit, doubleValue: effectiveMaximumBolus))
            notify(oldStatus: status); delegateQueue.async { completion(.success(actual)) }
        } catch { delegateQueue.async { completion(.failure(error)) } }
    }
    func run(_ command: WalnutCommand, kind: PumpOperationKind, parameters: PumpOperationParameters,
             automatic: Bool = false, targetID: String? = nil, completionOnAccept: Bool = false,
             localManualReadReceipt: WalnutPublishedReadReceipt? = nil, clockToken: UUID? = nil,
             clockCancelValidated: ((WalnutStatus) -> Void)? = nil, clockTargetOffset: TimeInterval? = nil,
             cancellationTarget: AutomaticTempBasalTarget? = nil,
             completion: @escaping (Result<WalnutCommandResult, Error>) -> Void) {
        // Public callers may be on Trio's device queue; reserve one operation before starting BLE.
        lock.lock()
        let oldStatus = status
        var operation: PumpOperation?
        do {
            if clockToken == nil, activeCommands.isEmpty, kind == .suspend || kind == .cancelBolus || kind == .cancelTempBasal && !automatic {
                clockSynchronization = nil
            }
            guard clockSynchronization == clockToken else { throw WalnutConnectionError.busy }
            guard !deactivated else { throw WalnutConnectionError.cancelled }
            guard let controller = transport as? WalnutPumpTransport else { throw WalnutManagerError.message(WalnutLocalized("Транспорт управления помпой не подключён.")) }
            guard !reading, activeCommands.isEmpty || (command.isCancelBolus && activeCommands.values.allSatisfy(\.isBolus)) else {
                throw WalnutConnectionError.busy
            }
            if clockToken != nil, !(controller is WalnutPreflightTransport) { throw WalnutConnectionError.notRead }
            if kind == .clock {
                guard controller is WalnutPreflightTransport else { throw WalnutConnectionError.notRead }
                try validateClockSynchronization(at: Date())
            }
            let needsFullBolusPreflight = localManualReadReceipt != nil
            if let localManualReadReceipt {
                guard controller is WalnutPreflightTransport else { throw WalnutConnectionError.notRead }
                try validateDelivery(localManualReadReceipt: localManualReadReceipt)
            }
            _ = try command.packet(serialNumber: storedSerial)
            let store = try requireStore()
            let password = try credentials.password(for: storedSerial)
            if command.isCancelBolus {
                let current = activeBolusOperationLocked()?.id
                guard let targetID, current == targetID else { throw WalnutConnectionError.noActiveBolus }
            }
            let requiredDecisionRevision = (automatic || [.bolus, .tempBasal, .cancelTempBasal].contains(kind)) ? store.snapshot.decisionRevision : nil
            let staleDecision = WalnutManagerError.message(WalnutLocalized("История помпы изменилась. Нужен новый расчёт."))
            // A cancellation can raise delivery when it removes a protective
            // low temp. Manual recovery and clock maintenance are separate paths.
            if let cancellationTarget, automaticTempBasalTarget() != cancellationTarget { throw staleDecision }
            if automatic, clockToken == nil, kind == .cancelTempBasal, status.deliveryIsUncertain {
                throw staleDecision
            }
            if automatic, clockToken == nil, !automaticRead.permits(revision: store.snapshot.decisionRevision) { throw staleDecision }
            let op = try store.prepare(kind: kind, parameters: parameters, pumpTime: snapshot?.status.pumpClock.date(in: pumpTimeZone),
                                       targetOperationID: targetID, automatic: automatic, id: (kind == .clock ? clockToken : nil)?.uuidString ?? UUID().uuidString)
            operation = op; activeCommands[op.id] = command; storedState = .sending(command); storedError = nil
            if kind == .clock { configurationVerified = false; lastHeartbeatPicture = nil }
            recordBenchEvent("command-prepared", operation: op)
            let finishOnce = WalnutCompletionOnce<WalnutCommandResult>(queue: delegateQueue, completion: completion)
            var clockPreflight: (date: Date, dateInTargetZone: Date, readAt: Date)?
            var wireClockDate = parameters.clockDate
            let clockPacket: (() throws -> Data)? = clockTargetOffset.map { offset in
                let serial = storedSerial
                return {
                    guard case .clock(_, let zone) = command else { throw WalnutCommandError.invalidClock }
                    let target = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 + offset))
                    let packet = try WalnutCommand.clock(date: target, timeZone: zone).packet(serialNumber: serial)
                    wireClockDate = target
                    return packet
                }
            }
            var preflightInactiveTempBasalKey: String?
            var preflightActiveTempBasalKey: String?
            var staleCancelPreflight = false
            var tempBasalStatusReadAt: Date?
            var preflightPumpClock: WalnutPumpClock?
            var clockControlPreflightVerified = false
            let beforeWrite: () throws -> Void = { [weak self] in
                guard let self else { throw WalnutConnectionError.cancelled }
                try self.locked {
                    guard self.activeCommands[op.id] == command, self.clockSynchronization == clockToken else { throw WalnutConnectionError.cancelled }
                    guard !self.deactivated else { throw WalnutConnectionError.cancelled }
                    if clockToken != nil && [.cancelTempBasal, .tempBasal].contains(kind) && !clockControlPreflightVerified {
                        throw WalnutConnectionError.notRead
                    }
                    let sentAt = Date()
                    if case .clock(_, let zone) = command, let requested = wireClockDate {
                        guard parameters.clockRunningBasal == nil || store.snapshot.clockOffset(at: sentAt) == zone.secondsFromGMT(for: requested) else {
                            throw WalnutConnectionError.readbackMismatch
                        }
                        try self.validateClockSynchronization(at: sentAt, preparedOperationID: op.id)
                        guard let clockPreflight else { throw WalnutConnectionError.notRead }
                        let oldClock = clockPreflight.dateInTargetZone.addingTimeInterval(sentAt.timeIntervalSince(clockPreflight.readAt))
                        guard abs(requested.timeIntervalSince(oldClock)) >= 2 * Self.clockReadbackTolerance else {
                            throw WalnutManagerError.message(WalnutLocalized("Разница часов слишком мала для подтверждения записи по минутным показаниям помпы."))
                        }
                    }
                    if [.bolus, .tempBasal, .resume].contains(kind) {
                        self.updateExpectedBasalFromTrio()
                        if kind != .resume {
                            try self.validateDelivery(localManualReadReceipt: localManualReadReceipt, preparedOperationID: op.id)
                        } else {
                            if self.status.deliveryIsUncertain {
                                throw WalnutManagerError.message(WalnutLocalized("Сверь историю помпы перед возобновлением."))
                            }
                            if let current = self.storedSnapshot {
                                guard !current.status.locked else {
                                    throw WalnutManagerError.message(WalnutLocalized("Сними блокировку управления в меню помпы."))
                                }
                                guard current.status.alarmCodes.isEmpty else {
                                    throw WalnutManagerError.message(self.alarmBlockMessage(current.status.alarmCodes))
                                }
                            }
                        }
                    }
                    if command.isCancelBolus {
                        let current = self.activeBolusOperationLocked()?.id
                        guard let targetID, current == targetID else { throw WalnutConnectionError.noActiveBolus }
                    }
                    if let requiredDecisionRevision, store.snapshot.decisionRevision != requiredDecisionRevision { throw staleDecision }
                    if let cancellationTarget, self.automaticTempBasalTarget() != cancellationTarget { throw staleDecision }
                    if automatic, clockToken == nil, kind == .cancelTempBasal, self.status.deliveryIsUncertain {
                        throw staleDecision
                    }
                    if automatic, clockToken == nil, !self.automaticRead.permits(revision: store.snapshot.decisionRevision) { throw staleDecision }
                    switch command {
                    case .bolus(let units) where units > self.effectiveMaximumBolus:
                        throw WalnutManagerError.message(WalnutLocalized("Объём превышает установленный максимум болюса."))
                    case .tempBasal(let rate, _) where rate > self.effectiveMaximumBasal:
                        throw WalnutManagerError.message(WalnutLocalized("Скорость превышает установленный максимум базала."))
                    default: break
                    }
                    var pumpTime = (preflightPumpClock ?? self.snapshot?.status.pumpClock)?.date(in: self.pumpTimeZone)
                    if let referenceReadAt = tempBasalStatusReadAt ?? (kind == .cancelTempBasal ? self.storedSnapshot?.readAt : nil) {
                        // V1's minute is the lower bound at acquisition, before the write occurs.
                        pumpTime = pumpTime?.addingTimeInterval(max(0, sentAt.timeIntervalSince(referenceReadAt)))
                    }
                    let clockBeforeWrite = clockPreflight.map { $0.date.addingTimeInterval(sentAt.timeIntervalSince($0.readAt)) }
                    try store.markTransmissionStarted(op.id, sessionGeneration: self.generation,
                                                      expectedDecisionRevision: requiredDecisionRevision,
                                                      freshPumpTime: kind == .clock ? clockBeforeWrite
                                                          : ([.bolus, .tempBasal, .cancelTempBasal].contains(kind) ? pumpTime : nil),
                                                      clockDateAtWrite: wireClockDate,
                                                      preflightInactiveTempBasalKey: preflightInactiveTempBasalKey,
                                                      preflightActiveTempBasalKey: preflightActiveTempBasalKey,
                                                      at: sentAt)
                    self.recordBenchEvent("transmission-started", operation: store.operation(op.id))
                }
            }
            let writeCompleted: () throws -> Void = { [weak self] in
                guard let self else { throw WalnutConnectionError.cancelled }
                try self.locked {
                    guard self.activeCommands[op.id] == command, !self.deactivated else {
                        throw WalnutConnectionError.cancelled
                    }
                    if kind == .tempBasal {
                        try store.recordLatestPossibleStart(op.id, at: Date())
                    } else if kind == .bolus {
                        try store.recordLatestPossibleSend(op.id, at: Date())
                    }
                    self.recordBenchEvent("write-completed", operation: store.operation(op.id))
                }
            }
            let observe: (WalnutCommandObservation) -> Void = { [weak self] event in
                guard let self else { return }
                guard store.operation(op.id)?.phase.isTerminal == false else { return }
                do {
                    switch event {
                    case .accepted:
                        try store.markAccepted(op.id)
                        if completionOnAccept { finishOnce.call(.success(.init(command: command, snapshot: nil, wasSent: true, accepted: true))) }
                    case .progress(let delivered, let extended):
                        guard !extended else { throw WalnutManagerError.message(WalnutLocalized("Помпа сообщила продлённую подачу вместо обычного болюса.")) }
                        let target = command.isCancelBolus ? op.targetOperationID : op.id
                        if let target, store.operation(target)?.phase.isTerminal == false {
                            try store.observeProgress(target, deliveredSteps: Int(try WalnutCommand.rawAmount(delivered)))
                            try self.publishBolusProgress(target, automatic: automatic, complete: false)
                        }
                        self.locked { self.storedState = .delivering(delivered) }
                    case .completed(let delivered):
                        let target = command.isCancelBolus ? op.targetOperationID : op.id
                        if let target, store.operation(target)?.phase.isTerminal == false {
                            try store.markCompletionObserved(target, deliveredSteps: Int(try WalnutCommand.rawAmount(delivered)))
                            try self.publishBolusProgress(target, automatic: automatic, complete: false)
                        }
                    }
                } catch { self.reportCommandError(error, operationID: op.id) }
                self.notify(oldStatus: oldStatus)
            }
            let finish: (Result<WalnutCommandResult, Error>) -> Void = { [weak self] result in
                guard let self else { return }
                if self.locked({ self.activeCommands[op.id] == nil }), store.operation(op.id)?.phase.isTerminal == true {
                    finishOnce.call(result); return
                }
                var resolved = result
                do {
                    switch result {
                    case .success(let response):
                        if command.isCancelBolus, !response.wasSent, let target = op.targetOperationID,
                           let phase = store.operation(target)?.phase, [.notSent, .confirmed].contains(phase) {
                            try store.markNotSent(op.id)
                            break
                        }
                        guard response.wasSent else { throw WalnutCommandFailure(kind: .notSent, underlyingError: WalnutConnectionError.cancelled, wasSent: false) }
                        if command.isCancelBolus, response.accepted, let target = op.targetOperationID,
                           let dose = store.operation(target), !dose.phase.isTerminal, dose.completedAt == nil,
                           let acceptedAt = store.operation(op.id)?.acceptedAt {
                            // The cancel ACK supplies a terminal marker. Delivered units still come from history.
                            try store.markCompletionObserved(target, at: acceptedAt)
                        }
                        if kind != .clock, let observation = response.snapshot {
                            try self.ingest(observation, operationID: op.id)
                        }
                        try self.verify(command, operation: op, response: response)
                        if command.isBolus { try self.publishBolusProgress(op.id, automatic: automatic, complete: true) }
                    case .failure(let error): throw error
                    }
                } catch {
                    self.reportCommandError(error, operationID: op.id)
                    resolved = .failure(Self.hostError(error, for: store.operation(op.id)))
                }
                self.beginCommandPublication(op.id, succeeded: resolved.failure == nil)
                self.recordBenchEvent(resolved.failure == nil ? "command-finished" : "command-failed",
                    operation: store.operation(op.id))
                self.notify(oldStatus: oldStatus)
                let finalResult = resolved
                let requiredReceipt: PumpEventReceipt?
                if (command.isBolus || command.isCancelBolus), let target = command.isCancelBolus ? op.targetOperationID : op.id,
                   let event = store.snapshot.events.first(where: { $0.id == self.eventID(target) }) {
                    requiredReceipt = .init(id: event.id, revision: event.revision)
                } else {
                    requiredReceipt = nil
                }
                self.publishPendingEvents(requiring: requiredReceipt) { publicationError in
                    defer { self.resumeDeferredDeletions(afterPublication: true, error: publicationError) }
                    if let publicationError, finalResult.failure == nil {
                        finishOnce.call(.failure(Self.hostError(publicationError, for: store.operation(op.id))))
                    } else {
                        finishOnce.call(finalResult)
                    }
                }
                if case .failure(let error) = resolved, !self.isExecuting {
                    let phase = store.operation(op.id)?.phase
                    let failedAutomaticPreflight = automatic && phase == .notSent &&
                        (error as? WalnutCommandFailure)?.underlyingError is WalnutDosingPreflightTimeout
                    if failedAutomaticPreflight || staleCancelPreflight || phase == .uncertain || (kind == .clock && phase == .notSent) ||
                        (command.isCancelBolus && store.snapshot.hasUncertainDelivery) {
                        // Re-read the pump. The next Trio loop computes a new decision from the saved facts.
                        self.refresh()
                    }
                }
            }
            if let validating = controller as? WalnutPreflightTransport {
                let validatePreflight: (WalnutReadResult) throws -> Void = { [weak self] read in
                    guard let self else { throw WalnutConnectionError.cancelled }
                    if clockToken != nil, [.cancelTempBasal, .tempBasal].contains(kind) {
                        clockControlPreflightVerified = false
                        guard read.interruptedRead == nil, !read.status.locked, !read.status.suspended,
                              read.status.alarmCodes.isEmpty, read.readRequestsCompleted.contains(WalnutReadRequest.status.rawValue) else {
                            throw WalnutConnectionError.notRead
                        }
                        if kind == .cancelTempBasal {
                            guard let previous = self.snapshot,
                                  read.readRequestsCompleted.contains(WalnutReadRequest.boluses.rawValue), read.bolusRecordCount == previous.bolusRecordCount,
                                  read.boluses == previous.boluses, read.readRequestsCompleted.contains(WalnutReadRequest.activeTempBasal.rawValue),
                                  parameters.clockRunningBasal.map({ self.confirmsClockProgram(read, $0) }) == true else {
                                throw WalnutConnectionError.readbackMismatch
                            }
                            clockCancelValidated?(read.status)
                        } else if read.status.tempBasalActive || read.activeTempBasal != nil { throw WalnutConnectionError.readbackMismatch }
                        clockControlPreflightVerified = true
                    }
                    if case .clock(_, let targetZone) = command {
                        clockPreflight = nil
                        try self.locked {
                            guard let previous = self.storedSnapshot,
                                  read.interruptedRead == nil,
                                  read.readRequestsCompleted.contains(WalnutReadRequest.status.rawValue),
                                  read.readRequestsCompleted.contains(WalnutReadRequest.boluses.rawValue),
                                  !read.status.locked, read.status.alarmCodes.isEmpty,
                                  (parameters.clockRunningBasal.map { self.confirmsClockProgram(read, $0) } ?? !read.status.tempBasalActive),
                                  read.status.suspended == previous.status.suspended,
                                  read.status.activeProfileIndex == previous.status.activeProfileIndex,
                                  read.bolusRecordCount == previous.bolusRecordCount,
                                  read.boluses == previous.boluses,
                                  let oldZone = TimeZone(secondsFromGMT: store.snapshot.clockOffset(at: read.readAt)),
                                  let pumpDate = read.status.pumpClock.date(in: oldZone),
                                  let dateInTargetZone = read.status.pumpClock.date(in: targetZone) else {
                                throw WalnutConnectionError.notRead
                            }
                            clockPreflight = (pumpDate, dateInTargetZone, read.readAt)
                        }
                        return
                    }
                    if kind == .cancelTempBasal {
                        if let targetKey = op.parameters.targetTempBasalKey {
                            guard read.interruptedRead == nil,
                                  read.readRequestsCompleted.contains(WalnutReadRequest.status.rawValue),
                                  (!read.status.tempBasalActive || read.readRequestsCompleted.contains(WalnutReadRequest.activeTempBasal.rawValue)) else {
                                throw WalnutConnectionError.notRead
                            }
                            try self.locked {
                                guard self.preflightMatchesCancelTarget(read, targetKey: targetKey, operation: op, snapshot: store.snapshot) else {
                                    staleCancelPreflight = true
                                    let beforeRevision = store.snapshot.decisionRevision
                                    _ = try? self.ingest(read)
                                    if store.snapshot.decisionRevision == beforeRevision {
                                        try? store.invalidateDosingDecision()
                                    }
                                    throw staleDecision
                                }
                                preflightPumpClock = read.status.pumpClock
                                tempBasalStatusReadAt = read.readAt
                            }
                        } else if read.interruptedRead == nil,
                                  read.readRequestsCompleted.contains(WalnutReadRequest.status.rawValue) {
                            self.locked {
                                preflightPumpClock = read.status.pumpClock
                                tempBasalStatusReadAt = read.readAt
                            }
                        }
                    }
                    guard [.bolus, .tempBasal, .resume].contains(kind) else { return }
                    try self.locked {
                        if let localManualReadReceipt, !self.isCurrentPublishedRead(localManualReadReceipt) {
                            throw WalnutConnectionError.notRead
                        }
                        guard read.missingDeliveryStateRequests.isEmpty else {
                            throw WalnutManagerError.message(WalnutLocalized("Не удалось сверить состояние помпы перед командой."))
                        }
                        guard read.profiles.filter({ $0.index == read.status.activeProfileIndex }).count == 1,
                              !read.status.tempBasalActive || read.status.suspended || (read.activeTempBasal?.durationMinutes ?? 0) > 0 else {
                            throw WalnutManagerError.message(WalnutLocalized("Помпа не вернула активный профиль или данные текущего временного базала."))
                        }
                        if needsFullBolusPreflight {
                            guard read.interruptedRead == nil, self.containsCompleteBolusHistory(read, shortReadCanCoverArchive: true) else {
                                throw WalnutConnectionError.notRead
                            }
                        }
                        self.updateExpectedBasalFromTrio()
                        try self.ingest(read)
                        if kind == .tempBasal, read.interruptedRead == nil,
                           read.readRequestsCompleted.contains(WalnutReadRequest.status.rawValue) {
                            tempBasalStatusReadAt = read.readAt
                            if !read.status.tempBasalActive, read.readRequestsCompleted.contains(WalnutReadRequest.finishedTempBasal.rawValue) {
                                preflightInactiveTempBasalKey = self.terminalTempBasalEvidence(read, journal: store.snapshot)?.key
                            } else if read.status.tempBasalActive,
                                      read.readRequestsCompleted.contains(WalnutReadRequest.activeTempBasal.rawValue),
                                      let active = read.activeTempBasal {
                                let rawKey = self.stamp(active.actualStartClock ?? active.pumpClock)
                                let boundKey = store.snapshot.clockRunningBasal.flatMap {
                                    $0.matches(active, status: read.status) ? $0.key : nil
                                }
                                let matches = store.snapshot.tempBasals.filter {
                                    $0.active && ($0.rawClockKey == rawKey || $0.key == boundKey) &&
                                        $0.plannedDuration == Double(active.durationMinutes * 60) &&
                                        $0.rateSteps == active.rate.map(self.steps) &&
                                        $0.percent == active.percent
                                }
                                if matches.count == 1 {
                                    preflightActiveTempBasalKey = matches[0].key
                                }
                            }
                        }
                        if kind != .resume {
                            try self.validateDelivery(localManualReadReceipt: localManualReadReceipt, preparedOperationID: op.id)
                        } else {
                            if self.status.deliveryIsUncertain {
                                throw WalnutManagerError.message(WalnutLocalized("Сверь историю помпы перед возобновлением."))
                            }
                            guard !read.status.locked else {
                                throw WalnutManagerError.message(WalnutLocalized("Сними блокировку управления в меню помпы."))
                            }
                            guard read.status.alarmCodes.isEmpty else {
                                throw WalnutManagerError.message(self.alarmBlockMessage(read.status.alarmCodes))
                            }
                        }
                        if let requiredDecisionRevision, store.snapshot.decisionRevision != requiredDecisionRevision { throw staleDecision }
                        guard store.pendingEvents().isEmpty else { throw WalnutManagerError.message(WalnutLocalized("Новые записи помпы передаются в Trio. Повтори команду после обновления.")) }
                    }
                }
                if let bluetooth = validating as? WalnutBluetoothSession, needsFullBolusPreflight || clockToken != nil {
                    bluetooth.execute(serialNumber: storedSerial, password: password, command: command,
                        reconnectPreflight: needsFullBolusPreflight, needsFullBolusPreflight: needsFullBolusPreflight,
                        synchronizingClock: clockToken != nil, clockPacket: clockPacket,
                        validatePreflight: validatePreflight, beforeWrite: beforeWrite,
                        writeCompleted: writeCompleted, event: observe, completion: finish)
                } else {
                    validating.execute(serialNumber: storedSerial, password: password, command: command,
                        validatePreflight: validatePreflight, beforeWrite: beforeWrite,
                        writeCompleted: writeCompleted, event: observe, completion: finish)
                }
            } else {
                controller.execute(serialNumber: storedSerial, password: password, command: command,
                    beforeWrite: beforeWrite, writeCompleted: writeCompleted, event: observe, completion: finish)
            }
            lock.unlock(); notify(oldStatus: oldStatus)
        } catch {
            if let operation { try? pumpStore?.markNotSent(operation.id, reason: error.localizedDescription); activeCommands.removeValue(forKey: operation.id) }
            storedError = error.localizedDescription; notePasswordRequest(from: error); lock.unlock(); changed()
            delegateQueue.async { completion(.failure(error)) }
            resumeDeferredDeletions()
        }
    }
    func eventID(_ operationID: String) -> String { "apex:\(instanceID.uuidString):op:\(operationID)" }
    func publishBolusProgress(_ operationID: String, automatic: Bool, complete: Bool) throws {
        let store = try requireStore()
        guard let op = store.operation(operationID) else { return }
        let actual = op.confirmedSteps ?? op.observedSteps
        // Final records come from history under the same stable identity.
        if op.phase != .confirmed, let actual {
            try store.publish(PumpEvent(id: eventID(op.id), kind: .bolus, startDate: op.sentAt ?? op.createdAt,
                endDate: op.completedAt ?? Date(), valueSteps: op.parameters.requestedSteps, deliveredSteps: actual,
                isMutable: true, automatic: op.automatic ?? store.snapshot.events.first { $0.id == eventID(op.id) }?.automatic ?? automatic))
        }
        locked {
            for reporter in progressReporters where reporter.operationID == op.id {
                reporter.update(delivered: Double(actual ?? 0) * 0.025, complete: complete && op.phase == .confirmed)
            }
            if complete && op.phase == .confirmed { progressReporters.removeAll { $0.operationID == op.id } }
        }
        publishPendingEvents()
    }
    // A remote caller must not discard its pending bolus after a lost response. Classify
    // this operation only: an older uncertain entry says nothing about a new refusal.
    static func hostError(_ error: Error, for operation: PumpOperation?) -> Error {
        guard let operation, operation.kind == .bolus else { return error }
        if [.notSent, .rejected, .notExecuted].contains(operation.phase) { return error }
        if let failure = error as? WalnutCommandFailure {
            guard failure.kind == .unknown, failure.wasSent else { return error }
            return PumpManagerError.uncertainDelivery
        }
        // This also covers a failed host publication after the radio write.
        guard operation.sentAt != nil else { return error }
        return PumpManagerError.uncertainDelivery
    }

    func reportCommandError(_ error: Error, operationID: String) {
        do {
            let store = try requireStore()
            if let op = store.operation(operationID), !op.phase.isTerminal {
                if let failure = error as? WalnutCommandFailure, failure.kind == .rejected { try store.markRejected(operationID, reason: error.localizedDescription) }
                else if op.sentAt == nil { try store.markNotSent(operationID, reason: error.localizedDescription) }
                else {
                    if op.kind == .bolus, (error as? WalnutCommandFailure)?.wasSent != false {
                        try? store.recordLatestPossibleSend(operationID, at: Date())
                    }
                    try store.markUncertain(operationID, reason: error.localizedDescription)
                }
            }
        } catch { locked { storageError = error } }
        locked { storedError = error.localizedDescription; notePasswordRequest(from: error) }
        let mapped = Self.hostError(error, for: pumpStore?.operation(operationID))
        let hostError = (mapped as? PumpManagerError) ?? .communication(WalnutManagerError.message(error.localizedDescription))
        let hostQueue = locked { !deactivated && delegateQueueConfigured ? callbackQueue : nil }
        hostQueue?.async { [weak self] in
            guard let self, self.locked({ !self.deactivated }) else { return }
            self.pumpManagerDelegate?.pumpManager(self, didError: hostError)
        }
    }
    func verify(_ command: WalnutCommand, operation: PumpOperation, response: WalnutCommandResult) throws {
        let store = try requireStore()
        if command.isBolus {
            guard store.operation(operation.id)?.phase == .confirmed else { throw WalnutConnectionError.readbackMismatch }; return
        }
        guard let read = response.snapshot else { throw WalnutConnectionError.readbackMismatch }
        switch command {
        case .cancelBolus:
            if let target = operation.targetOperationID {
                guard store.operation(target)?.phase == .confirmed else { throw WalnutConnectionError.readbackMismatch }
                _ = locked { activeCommands.removeValue(forKey: target) }
                try publishBolusProgress(target, automatic: false, complete: true)
            } else if store.snapshot.events.contains(where: { $0.kind == .bolus && $0.isMutable }) { throw WalnutConnectionError.readbackMismatch }
        case .tempBasal(let rate, let duration):
            guard read.status.tempBasalActive, read.status.tempBasalMode == 1,
                  abs(read.status.tempBasalRate - rate) < 0.00001,
                  read.status.tempBasalDurationMinutes == Int(duration / 60),
                  store.snapshot.events.contains(where: { $0.id == eventID(operation.id) && $0.kind == .tempBasal }) else { throw WalnutConnectionError.readbackMismatch }
        case .cancelTempBasal:
            let currentOp = store.operation(operation.id) ?? operation
            guard readConfirmsTempBasalCancellation(read, journal: store.snapshot,
                                                   sentAt: currentOp.sentAt) else {
                throw WalnutConnectionError.readbackMismatch
            }
            if currentOp.parameters.clockRunningBasal == nil,
               let targetKey = currentOp.parameters.targetTempBasalKey {
                if let target = store.snapshot.tempBasals.first(where: { $0.key == targetKey }) {
                    guard store.snapshot.historyEpochs["tbr:\(targetKey)"] == currentOp.clockEpoch,
                          target.actualEndDate != nil, target.finality != .unknown else {
                        throw WalnutConnectionError.readbackMismatch
                    }
                } else {
                    throw WalnutConnectionError.readbackMismatch
                }
            }
        case .suspend, .resume:
            guard read.status.suspended == (command == .suspend) else { throw WalnutConnectionError.readbackMismatch }
            guard store.operation(operation.id)?.phase == .confirmed else { throw WalnutConnectionError.readbackMismatch }
            return
        case .writeProfile:
            guard let expected = operation.parameters.profileSteps,
                  let profile = read.profiles.first(where: { $0.index == read.status.activeProfileIndex }),
                  profile.rates.map(steps) == expected else { throw WalnutConnectionError.readbackMismatch }
        case .selectProfile(let index):
            guard read.status.activeProfileIndex == index, read.profiles.contains(where: { $0.index == index }) else { throw WalnutConnectionError.readbackMismatch }
        case .clock:
            // The first status can still be cached. A separate complete read
            // must verify the clock before the new epoch can be committed.
            guard response.accepted, read.readRequestsCompleted.contains(WalnutReadRequest.status.rawValue) else {
                throw WalnutConnectionError.readbackMismatch
            }
            return
        case .settings(let payload): guard read.status.settings?.matchesWrittenPayload(payload) == true else { throw WalnutConnectionError.readbackMismatch }
        case .heartbeat: break
        case .bolus: break
        }
        if store.operation(operation.id)?.phase != .confirmed { try store.confirm(operation.id) }
    }

    func isClockHistoryRead(_ read: WalnutReadResult) -> Bool {
        readIsComplete(read) && !read.status.locked && read.status.alarmCodes.isEmpty &&
            (read.status.tempBasalActive ? (read.readRequestsCompleted.contains(WalnutReadRequest.activeTempBasal.rawValue) && read.activeTempBasal != nil) : read.activeTempBasal == nil) &&
            read.readRequestsCompleted.contains(WalnutReadRequest.finishedTempBasal.rawValue) &&
            read.readRequestsCompleted.contains(WalnutReadRequest.profiles.rawValue) &&
            readContainsControlState(read) && containsCompleteBolusHistory(read, shortReadCanCoverArchive: true)
    }

    func assessClockWriteReadback(_ read: WalnutReadResult, operation: PumpOperation) -> WalnutClockReadback {
        let measuredAt = read.inactiveTempBasalStatusConfirmedAt ?? read.readAt
        guard read.readRequestsCompleted.contains(WalnutReadRequest.status.rawValue),
              let sentAt = operation.sentAt, measuredAt >= sentAt, let previous = operation.pumpTime,
              let requested = operation.parameters.clockDate, let zoneID = operation.parameters.clockTimeZone,
              let zone = TimeZone(identifier: zoneID), let actual = read.status.pumpClock.date(in: zone),
              let journal = pumpStore?.snapshot, let oldZone = TimeZone(secondsFromGMT: journal.clockOffset(at: sentAt)),
              let actualInOldZone = read.status.pumpClock.date(in: oldZone) else { return .indeterminate }
        let elapsed = measuredAt.timeIntervalSince(sentAt)
        let expectedDistance = abs(actual.timeIntervalSince(requested.addingTimeInterval(elapsed)))
        let previousDistance = abs(actualInOldZone.timeIntervalSince(previous.addingTimeInterval(elapsed)))
        let tolerance = Self.clockReadbackTolerance
        if expectedDistance < tolerance, previousDistance >= tolerance { return .changed }
        // Wait until a minute-cached status cannot predate the write, and require
        // the paired inactive status to demonstrate that the old clock advanced.
        if elapsed >= tolerance, (read.confirmsInactiveTempBasal || read.status.tempBasalActive),
           previousDistance < tolerance, expectedDistance >= tolerance { return .unchanged }
        return .indeterminate
    }
}

private final class WalnutCompletionOnce<T> {
    private let lock = NSLock()
    private var callback: ((Result<T, Error>) -> Void)?
    private let queue: DispatchQueue
    init(queue: DispatchQueue, completion: @escaping (Result<T, Error>) -> Void) { self.queue = queue; callback = completion }
    func call(_ result: Result<T, Error>) { lock.lock(); let callback = self.callback; self.callback = nil; lock.unlock(); if let callback { queue.async { callback(result) } } }
}

extension Result {
    var failure: Failure? { if case .failure(let error) = self { return error }; return nil }
}
