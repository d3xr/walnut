// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import Foundation
import WalnutProtocol
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum PumpStoreWriteStage { case beforeWrite, afterFileSync, afterRename, afterDirectorySync }

/// One durable snapshot owns intentions, observed history and pending host publications.
/// Every mutator returns only after the file and its directory have been synchronized.
public final class PumpStore {
    private let file: URL
    private let lock = NSRecursiveLock()
    private var value: PumpStoreSnapshot
    // A delegate may persist a batch before its receipt reaches us. After a restart
    // every restored pending event must be treated as potentially published.
    private var issuedReceipts = Set<PumpEventReceipt>()
    private var reconcilingPicture = false
    private var poisoned = false
    private let faultInjector: ((PumpStoreWriteStage) throws -> Void)?

    public init(file: URL, deviceID: String, requireExisting: Bool = false,
                timeZoneIdentifier: String = TimeZone.current.identifier,
                recoverOnLoad: Bool = true,
                faultInjector: ((PumpStoreWriteStage) throws -> Void)? = nil) throws {
        guard !deviceID.isEmpty, deviceID.count <= 128, TimeZone(identifier: timeZoneIdentifier) != nil else {
            throw PumpStoreError.invalidOperation
        }
        self.file = file; self.faultInjector = faultInjector
        if FileManager.default.fileExists(atPath: file.path) {
            let data: Data
            do { data = try Data(contentsOf: file) } catch { throw PumpStoreError.corruptStore }
            guard data.count <= 32 * 1024 * 1024 else { throw PumpStoreError.corruptStore }
            let decoded = try PumpStoreCodec.decode(data)
            guard decoded.schemaVersion == 1 else { throw PumpStoreError.unsupportedSchema }
            guard decoded.deviceID == deviceID else { throw PumpStoreError.wrongDevice }
            var normalized = decoded
            Self.healLegacyCounterConfirmedOperations(&normalized)
            guard Self.valid(normalized) else { throw PumpStoreError.corruptStore }
            value = normalized
            issuedReceipts = Set(normalized.outbox.map(\.receipt))
            if recoverOnLoad { try recoverAfterRestart() }
        } else {
            guard !requireExisting else { throw PumpStoreError.missingStore }
            value = PumpStoreSnapshot(schemaVersion: 1, deviceID: deviceID, revision: 0, decisionRevision: 0,
                clockEpoch: 0, operations: [], events: [], outbox: [], boluses: [], tempBasals: [],
                ambiguousBoluses: [], historyIssues: [], timeZoneIdentifier: timeZoneIdentifier)
            try write(value)
        }
    }

    public init(file: URL, snapshot: PumpStoreSnapshot) throws {
        self.file = file; faultInjector = nil; value = snapshot
        guard Self.valid(snapshot) else { throw PumpStoreError.corruptStore }
        issuedReceipts = Set(snapshot.outbox.map(\.receipt))
        try write(snapshot)
    }

    public var snapshot: PumpStoreSnapshot { locked { value } }
    public var isPoisoned: Bool { locked { poisoned } }
    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }; return try body()
    }

    @discardableResult
    public func prepare(kind: PumpOperationKind, parameters: PumpOperationParameters = .init(),
                        at: Date = Date(), pumpTime: Date? = nil, baselineBolusKeys: [String]? = nil,
                        baselineTempBasalKeys: [String]? = nil,
                        targetOperationID: String? = nil, automatic: Bool? = nil,
                        id: String = UUID().uuidString) throws -> PumpOperation {
        try locked {
            guard Self.validParameters(parameters, kind: kind), !id.isEmpty,
                  !value.operations.contains(where: { $0.id == id }) else { throw PumpStoreError.invalidOperation }
            if !kind.permitsRecovery && value.hasBlockingPendingOperation {
                throw PumpStoreError.pendingOperation
            }
            if let targetOperationID, !value.operations.contains(where: { $0.id == targetOperationID }) {
                throw PumpStoreError.missingOperation
            }
            var operation = PumpOperation(id: id, kind: kind, parameters: parameters, createdAt: at,
                pumpTime: pumpTime, baselineBolusKeys: baselineBolusKeys ?? value.knownBolusKeys,
                baselineTempBasalKeys: baselineTempBasalKeys ?? value.knownTempBasalKeys,
                targetOperationID: targetOperationID, automatic: automatic, phase: .prepared,
                clockEpoch: value.clockEpoch)
            operation.shareBaselines(after: value.operations.last)
            try mutate { picture in
                picture.operations.append(operation)
                Self.compactSettledBaselines(&picture)
                picture.lastReconciledAt = nil
            }
            return operation
        }
    }

    public func operation(_ id: String) -> PumpOperation? { locked { value.operations.first { $0.id == id } } }
    /// Compares the dosing revision and persists the transmission marker in one store transaction.
    /// A stale revision leaves the operation prepared with no sentAt; the caller must not write to GATT.
    public func markTransmissionStarted(_ id: String, sessionGeneration: Int = 0,
                                        expectedDecisionRevision: Int? = nil, freshPumpTime: Date? = nil, clockDateAtWrite: Date? = nil,
                                        preflightInactiveTempBasalKey: String? = nil,
                                        preflightActiveTempBasalKey: String? = nil,
                                        at: Date = Date()) throws {
        try mutate { candidate in
            guard let index = candidate.operations.firstIndex(where: { $0.id == id }) else { throw PumpStoreError.missingOperation }
            guard candidate.operations[index].phase == .prepared else { throw PumpStoreError.invalidTransition }
            if let expectedDecisionRevision, candidate.decisionRevision != expectedDecisionRevision {
                throw PumpStoreError.staleDecision
            }
            candidate.operations[index].phase = .transmissionStarted
            candidate.operations[index].sentAt = at
            candidate.operations[index].sessionGeneration = sessionGeneration
            if candidate.operations[index].kind == .bolus,
               let prior = candidate.dailyBolusPicture,
               prior.anchor.capturedAt <= at,
               let day = prior.anchor.today.day,
               let before = prior.anchor.bolusField(on: day),
               before == prior.rows.reduce(0, { $0 + $1.deliveredSteps }) + prior.effectiveSpilloverSteps {
                candidate.operations[index].preSendVerifiedBolusDay = day
            }
            if let key = preflightInactiveTempBasalKey, candidate.operations[index].kind == .tempBasal,
               candidate.operations[index].tempBasalVersion.contains(key) {
                candidate.operations[index].preflightInactiveTempBasalKey = key
            }
            if let key = preflightActiveTempBasalKey, candidate.operations[index].kind == .tempBasal,
               candidate.operations[index].tempBasalVersion.contains(key) {
                candidate.operations[index].preflightActiveTempBasalKey = key
            }
            if let freshPumpTime { candidate.operations[index].pumpTime = freshPumpTime }
            if let clockDateAtWrite {
                guard candidate.operations[index].kind == .clock else { throw PumpStoreError.invalidOperation }
                candidate.operations[index].parameters.clockDate = clockDateAtWrite
            }
        }
    }
    public func recordLatestPossibleStart(_ id: String, at: Date) throws {
        guard at.timeIntervalSince1970.isFinite else { throw PumpStoreError.invalidEvidence }
        try change(id) {
            guard $0.kind == .tempBasal, let sentAt = $0.sentAt, at >= sentAt,
                  let duration = $0.parameters.durationSeconds, duration > 0 else {
                throw PumpStoreError.invalidTransition
            }
            $0.latestPossibleStartAt = $0.latestPossibleStartAt ?? at
            $0.latestPossibleEndAt = $0.latestPossibleStartAt!.addingTimeInterval(duration)
        }
    }

    public func recordLatestPossibleSend(_ id: String, at: Date) throws {
        guard at.timeIntervalSince1970.isFinite else { throw PumpStoreError.invalidEvidence }
        try change(id) {
            guard let sentAt = $0.sentAt, at >= sentAt else {
                throw PumpStoreError.invalidTransition
            }
            $0.latestPossibleSendAt = max($0.latestPossibleSendAt ?? at, at)
        }
    }

    public func markAccepted(_ id: String, at: Date = Date()) throws {
        try mutate { candidate in
            guard let i = candidate.operations.firstIndex(where: { $0.id == id }) else { throw PumpStoreError.missingOperation }
            let operation = candidate.operations[i]
            guard !operation.phase.isTerminal, operation.sentAt != nil else { throw PumpStoreError.invalidTransition }
            if operation.kind == .bolus, operation.automatic == false, operation.acceptedAt == nil {
                candidate.decisionRevision += 1
            }
            candidate.operations[i].acceptedAt = operation.acceptedAt ?? at
            if operation.phase == .transmissionStarted { candidate.operations[i].phase = .accepted }
        }
    }
    public func observeProgress(_ id: String, deliveredSteps: Int, at: Date = Date()) throws {
        try locked {
            guard let operation = value.operations.first(where: { $0.id == id }), operation.kind == .bolus,
                  !operation.phase.isTerminal, operation.sentAt != nil, (0...65535).contains(deliveredSteps) else {
                throw PumpStoreError.invalidEvidence
            }
            try mutate { candidate in
                let index = candidate.operations.firstIndex { $0.id == id }!
                if deliveredSteps < (operation.observedSteps ?? 0) {
                    Self.issue(&candidate, .init(kind: .regressedDelivery, key: id, date: at,
                        detail: WalnutLocalized("Помпа уменьшила показание прогресса болюса.")))
                    candidate.operations[index].phase = .uncertain
                    return
                }
                candidate.operations[index].observedSteps = deliveredSteps
                if operation.phase != .uncertain { candidate.operations[index].phase = .delivering }
                if deliveredSteps > operation.parameters.requestedSteps {
                    candidate.operations[index].phase = .uncertain
                    Self.issue(&candidate, .init(kind: .deliveryExceededRequest, key: id, date: at,
                        detail: WalnutLocalized("Помпа сообщила объём больше запрошенного.")))
                }
            }
        }
    }
    public func markCompletionObserved(_ id: String, deliveredSteps: Int? = nil, at: Date = Date()) throws {
        if let deliveredSteps { try observeProgress(id, deliveredSteps: deliveredSteps, at: at) }
        try change(id) {
            guard !$0.phase.isTerminal, $0.sentAt != nil else { throw PumpStoreError.invalidTransition }
            $0.completedAt = $0.completedAt ?? at
            if $0.phase != .uncertain { $0.phase = .awaitingHistory }
        }
    }
    public func markUncertain(_ id: String, reason: String) throws {
        try change(id) {
            guard !$0.phase.isTerminal, $0.sentAt != nil else { throw PumpStoreError.invalidTransition }
            $0.phase = .uncertain; $0.failureReason = String(reason.prefix(500))
        }
    }
    public func markNotSent(_ id: String, reason: String? = nil) throws {
        try change(id) {
            guard $0.phase == .prepared, $0.sentAt == nil else { throw PumpStoreError.invalidTransition }
            $0.phase = .notSent; $0.failureReason = reason.map { String($0.prefix(500)) }
        }
    }
    public func markRejected(_ id: String, reason: String) throws {
        try change(id) {
            guard [.prepared, .transmissionStarted, .accepted, .uncertain].contains($0.phase),
                  $0.observedSteps == nil, $0.completedAt == nil else { throw PumpStoreError.invalidTransition }
            $0.phase = .rejected; $0.failureReason = String(reason.prefix(500))
        }
    }
    /// Readback confirms a non-bolus operation; boluses must be reconciled with history.
    public func confirm(_ id: String, at: Date = Date()) throws {
        try change(id) {
            guard $0.kind != .bolus, !$0.phase.isTerminal, $0.sentAt != nil else { throw PumpStoreError.invalidTransition }
            $0.phase = .confirmed; $0.completedAt = at; $0.failureReason = nil
        }
    }

    /// Resolves an uncertain temp basal cancellation when a fresh read after `sentAt` confirms
    /// inactive temp basal status with `0x0B` readback. Never retries or fabricates delivery;
    /// raises `decisionRevision` when settling an unacknowledged cancellation.
    public func resolveUncertainCancelTempBasal(_ id: String, inactiveConfirmed: Bool,
                                                quietBolusStatus: Bool = false, at readAt: Date) throws {
        guard inactiveConfirmed, readAt.timeIntervalSince1970.isFinite else { return }
        try locked {
            guard let op = value.operations.first(where: { $0.id == id }) else {
                throw PumpStoreError.missingOperation
            }
            guard op.kind == .cancelTempBasal, op.phase == .uncertain,
                  let sentAt = op.sentAt, readAt >= sentAt,
                  Self.clockCompatible(op, in: value) else { return }

            let resolution: (phase: PumpOperationPhase, note: String?, bumpDecision: Bool)?
            let targetKey = op.parameters.targetTempBasalKey ?? op.parameters.clockRunningBasal?.key
            if let targetKey {
                guard let target = value.tempBasals.first(where: { $0.key == targetKey }),
                      value.historyEpochs["tbr:\(targetKey)"] == op.clockEpoch,
                      target.actualEndDate != nil, target.finality != .unknown else { return }
                if op.acceptedAt != nil {
                    resolution = (.confirmed, nil, false)
                } else if target.finality == .cancelled {
                    resolution = (.confirmed,
                                  WalnutLocalized("Отмена временного базала подтверждена записью завершённого временного базала (0x0B)."),
                                  true)
                } else {
                    resolution = (.notExecuted,
                                  WalnutLocalized("Целевой временный базал завершился по плану; отмена не применена."),
                                  true)
                }
            } else {
                let reference = op.pumpTime ?? sentAt
                let sameEpoch = value.tempBasals.filter { value.historyEpochs["tbr:\($0.key)"] == op.clockEpoch }
                let hasUnresolved = sameEpoch.contains { row in
                    row.active || (row.actualEndDate == nil && (
                        row.estimatedEndDate != nil ||
                        !op.tempBasalVersion.contains(row.key) ||
                        row.startDate.addingTimeInterval(row.plannedDuration) >= reference.addingTimeInterval(-60)
                    ))
                }
                guard !hasUnresolved else { return }
                if op.acceptedAt != nil {
                    resolution = (.confirmed, nil, false)
                } else {
                    guard quietBolusStatus else { return }
                    let referenceMinute = floor(reference.timeIntervalSince1970 / 60)
                    let overlappingTerminals = sameEpoch.filter { row in
                        guard let end = row.actualEndDate, row.finality != .unknown else { return false }
                        return row.startDate <= reference.addingTimeInterval(60) &&
                            floor(end.timeIntervalSince1970 / 60) >= referenceMinute
                    }
                    guard overlappingTerminals.count <= 1 else { return }
                    if let terminal = overlappingTerminals.first {
                        if terminal.finality == .cancelled {
                            resolution = (.confirmed,
                                          WalnutLocalized("Отмена временного базала подтверждена записью завершённого временного базала (0x0B)."),
                                          true)
                        } else {
                            resolution = (.notExecuted,
                                          WalnutLocalized("Целевой временный базал завершился по плану; отмена не применена."),
                                          true)
                        }
                    } else {
                        resolution = (.notExecuted,
                                      WalnutLocalized("Активного временного базала не было; отмена не применена."),
                                      true)
                    }
                }
            }
            guard let resolution else { return }
            try mutate { candidate in
                guard let index = candidate.operations.firstIndex(where: { $0.id == id }) else {
                    throw PumpStoreError.missingOperation
                }
                candidate.operations[index].phase = resolution.phase
                candidate.operations[index].completedAt = readAt
                candidate.operations[index].failureReason = nil
                if let note = resolution.note { candidate.operations[index].resolutionNote = note }
                if resolution.bumpDecision { candidate.decisionRevision += 1 }
                Self.updateReconciliation(&candidate)
            }
        }
    }

    /// Only called for a fully settled, quiet V1 OFF and its physically read 0x0B.
    /// A retained 0x0A survives completion. Without it, both independent OFF reads
    /// must fall inside the requested run and repeat the terminal seen before START.
    public func settleInactiveTempBasal(terminal: PumpTempBasalEvidence, retained: Bool,
                                        previousOff: (at: Date, pumpDate: Date)?,
                                        archiveChecked: Bool = false,
                                        at date: Date, pumpDate: Date) throws {
        try mutate { picture in
            guard let index = picture.operations.lastIndex(where: { $0.awaitsTempBasalStart }) else { return }
            let op = picture.operations[index]
            guard let sent = op.sentAt, let lowerBoundAtWrite = op.pumpTime, let duration = op.parameters.durationSeconds else { return }
            let start = Date(timeIntervalSince1970: floor(lowerBoundAtWrite.timeIntervalSince1970 / 60) * 60)
            guard Self.clockCompatible(op, in: picture), date > (op.latestPossibleStartAt ?? sent), pumpDate >= start,
                  let end = terminal.actualEndDate, end <= pumpDate, terminal.finality != .unknown,
                  terminal.startDate < start,
                  op.tempBasalVersion.contains(terminal.key),
                  picture.historyEpochs["tbr:\(terminal.key)"] == op.clockEpoch,
                  !picture.ambiguousTempBasals.contains(where: { $0.key == terminal.key || $0.startDate >= start }),
                  !picture.tempBasals.contains(where: { $0.startDate >= start && !op.tempBasalVersion.contains($0.key) }),
                  !picture.operations.suffix(from: index + 1).contains(where: {
                      $0.sentAt != nil && [.tempBasal, .cancelTempBasal, .clock, .resume, .suspend].contains($0.kind)
                  }),
                  picture.pendingOperations.count == 1 else { return }
            // The pump timestamp is minute-resolution. A completed write can cross
            // a minute boundary, but a later independent START cannot be ours.
            let writing = (op.latestPossibleStartAt ?? sent).timeIntervalSince(sent)
            let transmissionEnd = lowerBoundAtWrite.timeIntervalSince1970 + writing + 60
            let offMinute = floor(pumpDate.timeIntervalSince1970 / 60) * 60
            var startBefore = offMinute
            if !retained {
                let preexistingActiveRanPastWrite = archiveChecked &&
                    end.timeIntervalSince1970 >= transmissionEnd &&
                    op.preflightInactiveTempBasalKey == nil &&
                    (op.preflightActiveTempBasalKey.map { $0 == terminal.key } ?? true)
                if !preexistingActiveRanPastWrite {
                    guard end < start, op.preflightInactiveTempBasalKey == terminal.key, let previousOff,
                          previousOff.at > (op.latestPossibleStartAt ?? sent), previousOff.at < date,
                          date < sent.addingTimeInterval(duration), previousOff.pumpDate >= start,
                          previousOff.pumpDate.timeIntervalSince1970 < offMinute,
                          pumpDate < start.addingTimeInterval(duration) else { return }
                    // V1 has minute resolution. A program beginning in a later minute than
                    // the first OFF cannot belong to this earlier transmission.
                    startBefore = floor(previousOff.pumpDate.timeIntervalSince1970 / 60) * 60 + 60
                }
            }
            picture.operations[index].unconfirmedStartBefore = Date(timeIntervalSince1970: min(startBefore, transmissionEnd))
            picture.operations[index].phase = .unconfirmed
            picture.decisionRevision += 1
            Self.updateReconciliation(&picture)
        }
    }

    /// Resolves an unacknowledged temp basal start as `.notExecuted` when a fresh read
    /// past `latestPossibleStartAt` proves via physical `0x0A`, `0x0B` and `0x27` that a
    /// pre-existing active temporary basal from an earlier pump minute is still occupying
    /// the single active slot without interruption.
    public func settlePreexistingActiveTempBasal(active: PumpTempBasalEvidence, at date: Date, pumpDate: Date) throws {
        try mutate { picture in
            guard let index = picture.operations.lastIndex(where: { $0.awaitsTempBasalStart }) else { return }
            let op = picture.operations[index]
            guard let sent = op.sentAt, let lowerBoundAtWrite = op.pumpTime else { return }
            let start = Date(timeIntervalSince1970: floor(lowerBoundAtWrite.timeIntervalSince1970 / 60) * 60)
            guard Self.clockCompatible(op, in: picture),
                  date > (op.latestPossibleStartAt ?? sent),
                  pumpDate >= start,
                  active.active,
                  active.actualEndDate == nil,
                  active.startDate < start,
                  op.tempBasalVersion.contains(active.key),
                  op.preflightInactiveTempBasalKey == nil,
                  op.preflightActiveTempBasalKey.map({ $0 == active.key }) ?? true,
                  let stored = picture.tempBasals.first(where: { $0.key == active.key }),
                  stored.active,
                  stored.actualEndDate == nil,
                  stored.startDate == active.startDate,
                  stored.rateSteps == active.rateSteps,
                  stored.percent == active.percent,
                  stored.plannedDuration == active.plannedDuration,
                  picture.historyEpochs["tbr:\(active.key)"] == op.clockEpoch,
                  !picture.ambiguousTempBasals.contains(where: { $0.key == active.key || $0.startDate >= start }),
                  !picture.tempBasals.contains(where: { $0.startDate >= start && !op.tempBasalVersion.contains($0.key) }),
                  !picture.operations.suffix(from: index + 1).contains(where: {
                      $0.sentAt != nil && [.tempBasal, .cancelTempBasal, .clock, .resume, .suspend].contains($0.kind)
                  }),
                  picture.pendingOperations.count == 1 else { return }
            let writing = (op.latestPossibleStartAt ?? sent).timeIntervalSince(sent)
            let transmissionEnd = lowerBoundAtWrite.timeIntervalSince1970 + writing + 60
            let activeMinute = floor(pumpDate.timeIntervalSince1970 / 60) * 60
            picture.operations[index].unconfirmedStartBefore = Date(timeIntervalSince1970: min(activeMinute, transmissionEnd))
            picture.operations[index].phase = .notExecuted
            picture.operations[index].completedAt = date
            picture.operations[index].failureReason = nil
            picture.operations[index].resolutionNote = WalnutLocalized("Активный регистр (0x0A) подтвердил, что прежний временный базал не прерывался; команда не исполнялась.")
            picture.decisionRevision += 1
            Self.updateReconciliation(&picture)
        }
    }

    public func recoverAfterRestart(at recoveryTime: Date = Date()) throws {
        try locked {
            let hasOpenOps = value.operations.contains(where: { !$0.phase.isTerminal })
            var probe = value
            let hasStaleContinued = Self.settleUnmeasuredContinuedBasalProjections(&probe)
            guard hasOpenOps || hasStaleContinued else { return }
            try mutate { candidate in
                for index in candidate.operations.indices where !candidate.operations[index].phase.isTerminal {
                    let op = candidate.operations[index]
                    // The process may have died between GATT and writeCompleted.
                    // Recovery bounds the last possible write even with a fragmented packet.
                    if op.kind == .bolus, op.phase == .transmissionStarted, let sent = op.sentAt,
                       op.latestPossibleSendAt == nil, op.acceptedAt == nil {
                        candidate.operations[index].latestPossibleSendAt = max(sent, recoveryTime)
                    }
                    candidate.operations[index].phase = op.sentAt == nil ? .notSent : .uncertain
                }
                _ = Self.settleUnmeasuredContinuedBasalProjections(&candidate)
                if hasOpenOps { candidate.lastReconciledAt = nil }
                else { Self.updateReconciliation(&candidate) }
            }
        }
    }

    public func setLocalLimits(maximumBolusSteps: Int?, maximumBasalSteps: Int?) throws {
        guard [maximumBolusSteps, maximumBasalSteps].allSatisfy({ $0 == nil || (0...65535).contains($0!) }) else {
            throw PumpStoreError.invalidOperation
        }
        try mutate {
            if $0.localMaximumBolusSteps != maximumBolusSteps || $0.localMaximumBasalSteps != maximumBasalSteps {
                $0.decisionRevision += 1
            }
            $0.localMaximumBolusSteps = maximumBolusSteps; $0.localMaximumBasalSteps = maximumBasalSteps
        }
    }
    public func setExpectedProfile(_ steps: [Int]) throws {
        guard steps.count == 48, steps.allSatisfy({ (0...65535).contains($0) }) else { throw PumpStoreError.invalidOperation }
        try mutate {
            let changed = $0.expectedProfileSteps != steps
            if changed {
                $0.decisionRevision += 1
                $0.expectedProfileSteps = steps
                let date = $0.lastProfileReadAt ?? Date()
                Self.reconcileProfile(&$0, at: date)
                Self.updateReconciliation(&$0)
            } else if $0.historyIssues.contains(where: { [.profileUnknown, .profileMismatch].contains($0.kind) }),
                      let readback = $0.lastProfileReadback, $0.lastProfileReadAt != nil {
                if steps == readback {
                    $0.historyIssues.removeAll { [.profileMismatch, .profileUnknown].contains($0.kind) }
                    Self.updateReconciliation(&$0)
                }
            }
        }
    }
    public func clearExpectedProfile() throws {
        try mutate {
            if $0.expectedProfileSteps != nil { $0.decisionRevision += 1 }
            $0.expectedProfileSteps = nil
            let date = $0.lastProfileReadAt ?? Date()
            Self.reconcileProfile(&$0, at: date)
            Self.updateReconciliation(&$0)
        }
    }

    public func recordProfileReadback(steps: [Int], at date: Date) throws {
        guard steps.count == 48, steps.allSatisfy({ (0...65535).contains($0) }), date.timeIntervalSince1970.isFinite else {
            throw PumpStoreError.invalidEvidence
        }
        try mutate {
            if let previous = $0.lastProfileReadAt, date < previous { throw PumpStoreError.invalidEvidence }
            if $0.lastProfileReadback != steps { $0.decisionRevision += 1 }
            $0.lastProfileReadback = steps; $0.lastProfileReadAt = date
            Self.reconcileProfile(&$0, at: date)
            Self.updateReconciliation(&$0)
        }
    }

    private static func reconcileProfile(_ candidate: inout PumpStoreSnapshot, at date: Date) {
        guard let expected = candidate.expectedProfileSteps, let actual = candidate.lastProfileReadback else {
            issue(&candidate, .init(kind: .profileUnknown, key: "basal-profile", date: date,
                detail: WalnutLocalized("Базальный график ещё не проверен. Открой настройки Walnut.")))
            return
        }
        if expected == actual {
            candidate.historyIssues.removeAll { [.profileMismatch, .profileUnknown].contains($0.kind) }
        } else {
            candidate.historyIssues.removeAll { $0.kind == .profileUnknown }
            issue(&candidate, .init(kind: .profileMismatch, key: "basal-profile", date: date,
                detail: WalnutLocalized("Базальные графики помпы и Trio различаются.")))
        }
    }
    public func setInsulinActionDuration(_ duration: TimeInterval) throws {
        guard duration.isFinite, duration > 0 else { throw PumpStoreError.invalidOperation }
        try mutate {
            if $0.insulinActionDuration != duration { $0.decisionRevision += 1 }
            $0.insulinActionDuration = duration; Self.updateReconciliation(&$0)
        }
    }

    public func activeHistoryIssues(at date: Date = Date(), insulinActionDuration: TimeInterval? = nil) -> [PumpHistoryIssue] {
        locked { value.activeHistoryIssues(at: date, insulinActionDuration: insulinActionDuration) }
    }

    /// A point observation does not prove delivery throughout the interval since the preceding read.
    /// Supply transitionDate only when the pump or command readback identifies the transition time.
    public func observeBasalState(suspended: Bool, rateSteps: Int?, at date: Date,
                                 transitionDate: Date? = nil, confirming operationID: String? = nil) throws {
        guard rateSteps.map({ (0...65535).contains($0) }) ?? true,
              transitionDate.map({ $0 <= date }) ?? true else { throw PumpStoreError.invalidEvidence }
        try mutate { candidate in
            if let previous = candidate.lastBasalObservation, date < previous.date { throw PumpStoreError.invalidEvidence }
            let changed = candidate.lastBasalObservation.map { $0.suspended != suspended } ?? false
            var commandID: String?
            if let operationID {
                guard let i = candidate.operations.firstIndex(where: { $0.id == operationID }),
                      candidate.operations[i].kind == (suspended ? .suspend : .resume),
                      candidate.operations[i].sentAt != nil, !candidate.operations[i].phase.isTerminal else {
                    throw PumpStoreError.invalidTransition
                }
                candidate.operations[i].phase = .confirmed; candidate.operations[i].completedAt = date
                candidate.operations[i].failureReason = nil; commandID = operationID
            }
            if let transitionDate {
                let id = commandID.map { "apex:\(candidate.deviceID):op:\($0)" }
                    ?? "apex:\(candidate.deviceID):basal:\(candidate.clockEpoch):\(transitionDate.timeIntervalSince1970):\(suspended)"
                Self.upsert(.init(id: id, kind: suspended ? .suspend : .resume, startDate: transitionDate,
                    endDate: transitionDate, valueSteps: 0), in: &candidate, expected: commandID != nil)
            } else if changed {
                Self.issue(&candidate, .init(kind: .basalTransitionUnknown, key: "basal:\(date.timeIntervalSince1970)",
                    date: date, detail: WalnutLocalized("Состояние базала изменилось между чтениями; точное время перехода неизвестно.")))
            }
            candidate.lastBasalObservation = .init(date: date, suspended: suspended, rateSteps: rateSteps)
            Self.updateReconciliation(&candidate)
        }
    }

    public func activateBenchSession() throws {
        try mutate { candidate in
            candidate.isBenchSession = true
        }
    }

    public func markExternalUploadSuppressed(eventIDs: Set<String>) throws {
        try locked {
            let changed = value.events.contains { eventIDs.contains($0.id) && $0.isExternalUploadSuppressed != true } ||
                value.outbox.contains { eventIDs.contains($0.event.id) && $0.event.isExternalUploadSuppressed != true }
            guard changed else { return }
            try mutate { candidate in
                for index in candidate.events.indices where eventIDs.contains(candidate.events[index].id) {
                    candidate.events[index].isExternalUploadSuppressed = true
                }
                for index in candidate.outbox.indices where eventIDs.contains(candidate.outbox[index].event.id) {
                    var event = candidate.outbox[index].event
                    event.isExternalUploadSuppressed = true
                    candidate.outbox[index] = PumpPendingEvent(event: event)
                }
            }
        }
    }

    public func mergeBenchHistory(_ bench: PumpStoreSnapshot) throws {
        guard value.outbox.isEmpty, bench.outbox.isEmpty else { throw PumpStoreError.pendingOperation }
        try mutate { candidate in
            candidate.isBenchSession = false
            for operation in bench.operations {
                if let index = candidate.operations.firstIndex(where: { $0.id == operation.id }) {
                    candidate.operations[index] = operation
                } else { candidate.operations.append(operation) }
            }
            for event in bench.events {
                if let index = candidate.events.firstIndex(where: { $0.id == event.id }) {
                    let suppressed = candidate.events[index].isExternalUploadSuppressed == true ||
                        event.isExternalUploadSuppressed == true
                    candidate.events[index] = event
                    candidate.events[index].isExternalUploadSuppressed = suppressed
                } else {
                    candidate.events.append(event)
                }
            }
            for record in bench.boluses {
                if let index = candidate.boluses.firstIndex(where: { $0.key == record.key }) {
                    candidate.boluses[index] = record
                } else { candidate.boluses.append(record) }
            }
            for record in bench.tempBasals {
                if let index = candidate.tempBasals.firstIndex(where: { $0.key == record.key }) {
                    candidate.tempBasals[index] = record
                } else { candidate.tempBasals.append(record) }
            }
            for record in bench.ambiguousBoluses where !candidate.ambiguousBoluses.contains(record) {
                candidate.ambiguousBoluses.append(record)
            }
            for record in bench.ambiguousTempBasals where !candidate.ambiguousTempBasals.contains(record) {
                candidate.ambiguousTempBasals.append(record)
            }
            for coverage in bench.basalCoverage where !candidate.basalCoverage.contains(coverage) {
                candidate.basalCoverage.append(coverage)
            }
            for issue in bench.historyIssues {
                if let index = candidate.historyIssues.firstIndex(where: { $0.kind == issue.kind && $0.key == issue.key }) {
                    if issue.date > candidate.historyIssues[index].date { candidate.historyIssues[index] = issue }
                } else { candidate.historyIssues.append(issue) }
            }
            bench.historyEventIDs.forEach { candidate.historyEventIDs[$0.key] = $0.value }
            bench.historyEpochs.forEach { candidate.historyEpochs[$0.key] = $0.value }
            candidate.clockEpoch = max(candidate.clockEpoch, bench.clockEpoch)
            candidate.timeZoneIdentifier = bench.timeZoneIdentifier
            if let date = bench.lastBasalObservation?.date,
               date >= candidate.lastBasalObservation?.date ?? .distantPast {
                candidate.lastBasalObservation = bench.lastBasalObservation
            }
            if let date = bench.lastHistoryReadAt, date >= candidate.lastHistoryReadAt ?? .distantPast {
                candidate.lastHistoryReadAt = date
            }
            if let date = bench.lastFullBolusHistoryAt, date >= candidate.lastFullBolusHistoryAt ?? .distantPast {
                candidate.lastFullBolusHistoryAt = date
            }
            if let date = bench.lastProfileReadAt, date >= candidate.lastProfileReadAt ?? .distantPast {
                candidate.lastProfileReadAt = date
                candidate.lastProfileReadback = bench.lastProfileReadback
            }
            candidate.decisionRevision += 1
            candidate.lastReconciledAt = nil
            Self.updateReconciliation(&candidate)
        }
    }

    public func recordBasalCoverage(_ coverage: PumpBasalCoverage) throws {
        guard coverage.endDate >= coverage.startDate, !coverage.evidence.isEmpty,
              coverage.rateSteps.map({ (0...65535).contains($0) }) ?? true else { throw PumpStoreError.invalidEvidence }
        try mutate { candidate in
            if !candidate.basalCoverage.contains(coverage) { candidate.basalCoverage.append(coverage) }
        }
    }
    /// Stores an observation and its measured delta atomically. A reset, clock discontinuity
    /// or rollover leaves the last proven interval intact and starts a fresh one.
    static func accountedBolusRows(in snapshot: PumpStoreSnapshot) -> [PumpDailyBolusPicture.Row] {
        guard let zone = TimeZone(identifier: snapshot.timeZoneIdentifier) else { return [] }
        return snapshot.operations.compactMap { op -> PumpDailyBolusPicture.Row? in
            guard op.counterConfirmedDay != nil, op.historyKey == nil, let actual = op.confirmedSteps,
                  actual > 0, let stamp = op.pumpTime else { return nil }
            let wall = stamp.addingTimeInterval(Double(zone.secondsFromGMT(for: stamp)))
            let minute = Date(timeIntervalSince1970: floor(wall.timeIntervalSince1970 / 60) * 60)
            return .init(pumpMinute: minute, deliveredSteps: actual, operationID: op.id)
        }
    }

    private static func verifyDailyBolusMonotonicity(_ anchor: PumpDailyCounterAnchor, in snapshot: PumpStoreSnapshot) throws {
        for mark in snapshot.activeCounterMismatches where mark.clockEpoch == nil || mark.clockEpoch == snapshot.clockEpoch {
            if let markField = anchor.bolusField(on: mark.day), markField < mark.fieldSteps {
                throw PumpStoreError.invalidEvidence
            }
        }
        var daysToCheck = Set(anchor.retainedDays.compactMap(\.day))
        if let today = anchor.today.day {
            daysToCheck.insert(today)
            daysToCheck.insert(today.addingTimeInterval(-86400))
        }
        let references = [snapshot.dailyCounterAnchor, snapshot.dailyBolusPicture?.anchor, snapshot.postponedCounterMeasurement?.start].compactMap { $0 }
        for ref in references {
            for day in daysToCheck {
                if let known = ref.bolusField(on: day),
                   let current = anchor.bolusField(on: day),
                   current < known {
                    throw PumpStoreError.invalidEvidence
                }
            }
        }
    }

    public func observeDailyCounters(_ anchor: PumpDailyCounterAnchor,
                                     completeBolusArchive: [WalnutBolusRecord]? = nil) throws {
        try locked {
            let postponeMeasurement = anchor.repeatedBroken == true
            guard !postponeMeasurement || completeBolusArchive != nil else { throw PumpStoreError.invalidEvidence }
            let prior = value.dailyCounterAnchor
            guard prior.map({ $0.capturedAt < anchor.capturedAt }) ?? true else { return }
            try Self.verifyDailyBolusMonotonicity(anchor, in: value)
            let accounted = Self.accountedBolusRows(in: value)
            let activeMarks = value.activeCounterMismatches
            let picture = completeBolusArchive.flatMap { PumpDailyBolusPicture(anchor: anchor, archive: $0,
                accounted: accounted, from: value.dailyCounterAnchor?.pumpClock, marks: activeMarks) }
            if completeBolusArchive != nil, picture == nil { throw PumpStoreError.invalidEvidence }
            if activeMarks.isEmpty, let picture, let previous = value.dailyBolusPicture,
               let movement = anchor.interval(since: previous.anchor),
               anchor.today.day == previous.anchor.today.day {
                let utc = TimeZone(secondsFromGMT: 0)!
                var replacements: [String: PumpDailyBolusPicture.Row] = [:]
                if let cells = value.bolusCells {
                    for prevRow in previous.rows {
                        guard let opID = prevRow.operationID,
                              let op = value.operations.first(where: { $0.id == opID && $0.kind == .bolus }),
                              let key = op.historyKey,
                              let cell = cells.first(where: { $0.record.key == key }),
                              let wireDate = cell.wire.pumpClock.date(in: utc) else { continue }
                        let delivered = cell.record.deliveredSteps + cell.record.extendedDeliveredSteps
                        guard delivered > 0 else { continue }
                        replacements[opID] = .init(
                            pumpMinute: wireDate.addingTimeInterval(-Double(cell.wire.pumpClock.second)),
                            deliveredSteps: delivered,
                            operationID: nil
                        )
                    }
                }
                if !picture.agreesWith(movement, since: previous, replacedProvisional: replacements) {
                    throw PumpStoreError.invalidEvidence
                }
            }
            try mutate {
                let deferred = $0.postponedCounterMeasurement
                let start = deferred?.start ?? prior ?? anchor
                let archiveStart = deferred?.archiveStart ?? $0.dailyBolusPicture?.anchor
                if postponeMeasurement {
                    // Keep the basal interval open, even though the bolus account advances.
                    $0.postponedCounterMeasurement = .init(start: start, archiveStart: archiveStart ?? picture?.anchor)
                } else {
                    let interval = anchor.interval(since: start, fromMidnight: $0.basalPeriodFromMidnight == true)
                    if let interval { $0.lastMeasuredDeliveryInterval = interval }
                    if $0.activeCounterMismatches.isEmpty, picture != nil, let archiveStart, archiveStart.today.day == anchor.today.day,
                       let verified = anchor.interval(since: archiveStart) {
                        $0.lastArchiveVerifiedDeliveryInterval = verified
                    }
                    $0.postponedCounterMeasurement = nil
                    $0.basalPeriodFromMidnight = interval != nil && start.today.day != anchor.today.day
                }
                if let picture { $0.dailyBolusPicture = picture }
                $0.dailyCounterAnchor = anchor
            }
        }
    }

    public func setExactBasal(_ enabled: Bool) throws {
        guard snapshot.exactBasalEnabled != enabled else { return }
        try mutate { picture in
            picture.exactBasal = enabled
            picture.exactBasalAnchor = nil
            picture.exactBasalFromMidnight = nil
            picture.decisionRevision += 1
        }
    }

    /// Conservative duration from transmission to archive write for a normal bolus,
    /// using slow speed + AFTER_END_MS from Apex v4 `BolusTiming.kt`.
    public static func conservativeBolusWindow(requestedSteps: Int) -> TimeInterval {
        guard requestedSteps > 0 else { return 0 }
        let portions: Int
        if requestedSteps < 40 {
            portions = requestedSteps
        } else if requestedSteps <= 300 {
            portions = (requestedSteps + 1) / 2
        } else if requestedSteps <= 600 {
            portions = 150
        } else {
            portions = Int((Double(requestedSteps) / 4.0).rounded())
        }
        let rest = max(0, portions - 1)
        return Double(5_200 + rest * 5_000 + 5_000) / 1000.0
    }

    /// Floor applied before auto-closing an unacknowledged micro-bolus as `.notExecuted`,
    /// guarding against archive/counter lag on small SMBs (< 20 steps = 105.2 s).
    public static let minimumUnacknowledgedBolusSettlementWindow: TimeInterval =
        conservativeBolusWindow(requestedSteps: 20)

    public func settleDailyBoluses(_ anchor: PumpDailyCounterAnchor, completeAt: Date? = nil,
                                   deferExactBasal: Bool = false, quietBolusStatus: Bool = false) throws {
        let readAt = completeAt ?? anchor.capturedAt
        do {
            try locked { try Self.verifyDailyBolusMonotonicity(anchor, in: value) }
        } catch {
            try? mutate {
                Self.issue(&$0, .init(kind: .regressedDelivery, key: "bolus-counter:\(Int(readAt.timeIntervalSince1970))",
                    date: readAt, detail: WalnutLocalized("Суточный счётчик болюсов уменьшился относительно прежнего чтения.")))
                Self.updateReconciliation(&$0)
            }
            throw error
        }
        try reconcilePicture {
            guard let cells = value.bolusCells else { throw PumpStoreError.invalidEvidence }
            let utc = TimeZone(secondsFromGMT: 0)!
            let activeMarks = value.activeCounterMismatches
            let resolving = !activeMarks.isEmpty || value.historyIssues.contains { $0.kind == .counterMismatch }
            try Self.verifyDailyBolusMonotonicity(anchor, in: value)
            var settlementDays = Set<Date>()
            do {
                if value.lastFullBolusHistoryAt == readAt, let today = anchor.today.day {
                    let zone = TimeZone(identifier: value.timeZoneIdentifier)!
                    settlementDays = Set([today.addingTimeInterval(-86400), today])
                    for row in anchor.retainedDays {
                        guard let day = row.day, day < today, anchor.bolusField(on: day) != nil else { continue }
                        let hasOpenBolus = value.operations.contains { op in
                            guard op.kind == .bolus, !op.phase.isTerminal, op.sentAt != nil,
                                  op.historyKey == nil, op.counterConfirmedDay == nil, let time = op.pumpTime else { return false }
                            let wall = time.addingTimeInterval(Double(zone.secondsFromGMT(for: time)))
                            return (0..<86400).contains(wall.timeIntervalSince(day))
                        }
                        if hasOpenBolus { settlementDays.insert(day) }
                    }
                    for day in settlementDays.sorted() {
                        let covered = cells.contains { $0.wire.pumpClock.date(in: utc).map { $0 < day } ?? false }
                        try resolveAcceptedBolus(anchor, day: day, readAt: readAt, cells: cells, covered: covered)
                        if quietBolusStatus {
                            try resolveUnacknowledgedBolus(anchor, day: day, readAt: readAt, cells: cells, covered: covered)
                        }
                    }
                }
                try observeDailyCounters(anchor, completeBolusArchive: cells.map(\.wire))
            } catch PumpStoreError.invalidEvidence {
                guard value.lastFullBolusHistoryAt == readAt,
                      let today = anchor.today.day
                else { throw PumpStoreError.invalidEvidence }
                let zone = TimeZone(identifier: value.timeZoneIdentifier)!
                let yesterday = today.addingTimeInterval(-86400)
                let hasRecentPendingBolus = value.pendingOperations.contains { op in
                    guard op.kind == .bolus else { return false }
                    guard let time = op.pumpTime ?? op.sentAt else { return true }
                    let wall = time.addingTimeInterval(Double(zone.secondsFromGMT(for: time)))
                    return wall >= yesterday
                }
                guard !hasRecentPendingBolus else { throw PumpStoreError.invalidEvidence }
                var foundMismatch: PumpCounterMismatch?
                let checkDays = Set([today, yesterday] + anchor.retainedDays.compactMap(\.day).filter { $0 <= today })
                    .union(settlementDays)
                    .sorted(by: >)
                for day in checkDays {
                    guard let field = anchor.bolusField(on: day),
                          cells.contains(where: { $0.wire.pumpClock.date(in: utc).map { $0 < day } ?? false }) else { continue }
                    let done = cells.filter { $0.wire.pumpClock.date(in: utc).map { (0..<86400).contains($0.timeIntervalSince(day)) } ?? false }
                    let own = value.operations.filter { op in
                        op.counterConfirmedDay == day && op.historyKey == nil &&
                            !value.historyIssues.contains { $0.kind == .ambiguousOperation && $0.key == op.id }
                    }.compactMap(\.confirmedSteps).reduce(0, +)
                    let accounted = Self.accountedBolusRows(in: value)
                    let spilloverIn = PumpDailyBolusPicture.midnightSpillover(into: day, anchor: anchor,
                        archive: cells.map(\.wire), accounted: accounted)
                    let spilloverOut = day < today
                        ? PumpDailyBolusPicture.midnightSpillover(into: day.addingTimeInterval(86400), anchor: anchor,
                            archive: cells.map(\.wire), accounted: accounted)
                        : 0
                    let rest = field - own - done.reduce(0) { $0 + $1.record.deliveredSteps + $1.record.extendedDeliveredSteps } - spilloverIn + spilloverOut
                    let unconfirmedObserved = value.operations.filter { op in
                        op.kind == .bolus && !op.phase.isTerminal && op.acceptedAt != nil &&
                            op.historyKey == nil && op.counterConfirmedDay == nil &&
                            op.pumpTime.map { time in
                                let wall = time.addingTimeInterval(Double(zone.secondsFromGMT(for: time)))
                                return (0..<86400).contains(wall.timeIntervalSince(day))
                            } == true
                    }.compactMap(\.observedSteps).reduce(0, +)
                    let effectiveRest = rest != 0 ? rest : (unconfirmedObserved > 0 ? -unconfirmedObserved : 0)
                    if effectiveRest != 0 {
                        foundMismatch = PumpCounterMismatch(observedAt: anchor.capturedAt, pumpTime: anchor.pumpClock, day: day,
                            fieldSteps: field, residualSteps: effectiveRest, clockEpoch: value.clockEpoch)
                        break
                    }
                }
                guard let mismatch = foundMismatch else { throw PumpStoreError.invalidEvidence }
                throw mismatch
            }
            if resolving {
                var remainingMarks = activeMarks
                if let verified = value.dailyBolusPicture,
                   verified.anchor == anchor,
                   value.lastFullBolusHistoryAt == readAt,
                   quietBolusStatus,
                   anchor.repeatedBroken != true,
                   (anchor.statusGapSteps ?? Int.max) <= 1 {
                    let soundCells = cells.filter { !$0.wire.repeatedBroken && $0.record.counterAssigned != true }
                    let soundWire = soundCells.map(\.wire)
                    let accounted = Self.accountedBolusRows(in: value)
                    remainingMarks = activeMarks.filter { mark in
                        guard mark.clockEpoch.map({ $0 == value.clockEpoch }) ?? true,
                              !value.historyIssues.contains(where: { $0.kind == .clockChanged && $0.date > mark.observedAt }),
                              !(value.clockWrites ?? []).contains(where: { $0.writtenAt > mark.observedAt }),
                              anchor.capturedAt > mark.observedAt,
                              soundCells.contains(where: { $0.wire.pumpClock.date(in: utc).map { $0 < mark.day } ?? false }),
                              let markField = anchor.bolusField(on: mark.day),
                              markField >= mark.fieldSteps else {
                            return true
                        }
                        var fullSoundSteps = 0
                        var preMarkSoundSteps = 0
                        for cell in soundCells {
                            guard let date = cell.wire.pumpClock.date(in: utc),
                                  (0..<86400).contains(date.timeIntervalSince(mark.day)) else { continue }
                            let steps = cell.record.deliveredSteps + cell.record.extendedDeliveredSteps
                            fullSoundSteps += steps
                            let cellMinute = date.addingTimeInterval(-Double(cell.wire.pumpClock.second))
                            if cellMinute <= mark.pumpTime {
                                preMarkSoundSteps += steps
                            }
                        }
                        let fullOwnSteps = value.operations.filter { $0.counterConfirmedDay == mark.day && $0.historyKey == nil }
                            .compactMap(\.confirmedSteps).reduce(0, +)
                        let preMarkOwnSteps = value.operations.filter {
                            $0.counterConfirmedDay == mark.day && $0.historyKey == nil && ($0.sentAt ?? $0.createdAt) <= mark.observedAt
                        }.compactMap(\.confirmedSteps).reduce(0, +)
                        let spillIn = PumpDailyBolusPicture.midnightSpillover(into: mark.day, anchor: anchor,
                            archive: soundWire, accounted: accounted)
                        let spillOut = anchor.today.day.map { mark.day < $0 } == true
                            ? PumpDailyBolusPicture.midnightSpillover(into: mark.day.addingTimeInterval(86400),
                                anchor: anchor, archive: soundWire, accounted: accounted)
                            : 0
                        let causallyExplained = preMarkSoundSteps + preMarkOwnSteps + spillIn - spillOut >= mark.fieldSteps
                        let dayBalanced = fullSoundSteps + fullOwnSteps + spillIn - spillOut == markField
                        return !(causallyExplained && dayBalanced)
                    }
                    if remainingMarks.isEmpty {
                        // Confirm the clean picture also holds with zero mismatch marks.
                        if PumpDailyBolusPicture(anchor: anchor, archive: cells.map(\.wire),
                                                 accounted: accounted, marks: []) == nil {
                            remainingMarks = activeMarks
                        }
                    }
                }
                if remainingMarks.isEmpty,
                   value.dailyBolusPicture?.anchor == anchor,
                   value.lastFullBolusHistoryAt == readAt,
                   quietBolusStatus,
                   anchor.repeatedBroken != true,
                   (anchor.statusGapSteps ?? Int.max) <= 1 {
                    try mutate {
                        $0.historyIssues.removeAll { $0.kind == .counterMismatch }
                        $0.unresolvedCounterMismatches = nil
                        $0.counterMismatch = nil
                        if let clean = PumpDailyBolusPicture(anchor: anchor, archive: cells.map(\.wire),
                                                             accounted: Self.accountedBolusRows(in: $0), marks: []) {
                            $0.dailyBolusPicture = clean
                        }
                        Self.updateReconciliation(&$0)
                    }
                } else {
                    try mutate {
                        $0.unresolvedCounterMismatches = remainingMarks.isEmpty ? nil : remainingMarks
                        $0.counterMismatch = remainingMarks.first
                        if let head = remainingMarks.first,
                           !$0.historyIssues.contains(where: { $0.kind == .counterMismatch }) {
                            Self.issue(&$0, .init(kind: .counterMismatch, key: "bolus-counter", date: head.observedAt,
                                detail: head.localizedDescription))
                        }
                        Self.updateReconciliation(&$0)
                    }
                }
            }
            if quietBolusStatus, value.lastFullBolusHistoryAt == readAt,
               (anchor.statusGapSteps ?? Int.max) <= 1, anchor.repeatedBroken != true {
                try finalizeQuietPartialBoluses(cells: cells, at: readAt)
            }
            if !deferExactBasal { try closeExactBasalPeriod(anchor) }
        }
    }

    public func recordCounterMismatch(_ mismatch: PumpCounterMismatch) throws {
        let current = snapshot
        let epoch = mismatch.clockEpoch ?? current.clockEpoch
        if current.activeCounterMismatches.contains(where: {
            $0.day == mismatch.day && ($0.clockEpoch ?? current.clockEpoch) == epoch &&
                $0.fieldSteps == mismatch.fieldSteps && $0.residualSteps == mismatch.residualSteps
        }), current.historyIssues.contains(where: { $0.kind == .counterMismatch }) {
            return
        }
        try mutate { picture in
            var entry = mismatch
            if entry.clockEpoch == nil { entry.clockEpoch = picture.clockEpoch }
            var marks = picture.activeCounterMismatches
            if !marks.contains(where: {
                $0.day == entry.day && $0.clockEpoch == entry.clockEpoch &&
                    $0.fieldSteps == entry.fieldSteps && $0.residualSteps == entry.residualSteps
            }) {
                marks.append(entry)
                marks.sort { ($0.day, $0.observedAt) < ($1.day, $1.observedAt) }
            }
            picture.unresolvedCounterMismatches = marks
            picture.counterMismatch = marks.first
            Self.issue(&picture, .init(kind: .counterMismatch, key: "bolus-counter", date: entry.observedAt,
                detail: entry.localizedDescription))
        }
    }

    private static func hasPreSendBolusBaseline(for op: PumpOperation, day: Date, sentAt: Date,
                                                in snapshot: PumpStoreSnapshot) -> Bool {
        if op.preSendVerifiedBolusDay == day { return true }
        guard let prior = snapshot.dailyBolusPicture,
              prior.anchor.capturedAt <= sentAt,
              prior.anchor.today.day == day,
              let before = prior.anchor.bolusField(on: day) else { return false }
        return before == prior.rows.reduce(0) { $0 + $1.deliveredSteps } + prior.effectiveSpilloverSteps
    }

    private static func hasKnownSpilloverSource(for op: PumpOperation, day: Date, cells: [PumpBolusCell], utc: TimeZone) -> Bool {
        let prevDay = day.addingTimeInterval(-86400)
        return cells.allSatisfy { cell in
            guard let date = cell.wire.pumpClock.date(in: utc),
                  (0..<86400).contains(date.timeIntervalSince(prevDay)) else { return true }
            return op.bolusVersion.contains(cell.record.key)
        }
    }

    private func resolveAcceptedBolus(_ anchor: PumpDailyCounterAnchor, day: Date, readAt: Date,
                                      cells: [PumpBolusCell], covered: Bool) throws {
        guard value.activeCounterMismatches.isEmpty,
              !value.historyIssues.contains(where: { $0.kind == .counterMismatch }) else { return }
        let utc = TimeZone(secondsFromGMT: 0)!
        let zone = TimeZone(identifier: value.timeZoneIdentifier)!
        let open = value.operations.filter { op in
            guard op.kind == .bolus, !op.phase.isTerminal, op.sentAt != nil,
                  op.historyKey == nil, op.counterConfirmedDay == nil, let time = op.pumpTime else { return false }
            let wall = time.addingTimeInterval(Double(zone.secondsFromGMT(for: time)))
            return (0..<86400).contains(wall.timeIntervalSince(day))
        }
        guard open.count == 1, let op = open.first, let sent = op.sentAt, let accepted = op.acceptedAt,
              accepted <= anchor.capturedAt, Self.clockCompatible(op, in: value),
              let field = anchor.bolusField(on: day) else { return }
        if !covered {
            guard Self.hasPreSendBolusBaseline(for: op, day: day, sentAt: sent, in: value) else { return }
        }
        let archive = cells.reduce(0) { sum, cell in
            guard let date = cell.wire.pumpClock.date(in: utc), (0..<86400).contains(date.timeIntervalSince(day)) else { return sum }
            return sum + cell.record.deliveredSteps + cell.record.extendedDeliveredSteps
        }
        let previous = value.operations.filter { $0.id != op.id && $0.counterConfirmedDay == day && $0.historyKey == nil }
            .compactMap(\.confirmedSteps).reduce(0, +)
        let wireArchive = cells.map(\.wire)
        let accounted = Self.accountedBolusRows(in: value)
        let spilloverIn = PumpDailyBolusPicture.midnightSpillover(into: day, anchor: anchor, archive: wireArchive, accounted: accounted)
        if spilloverIn > 0 {
            guard Self.hasKnownSpilloverSource(for: op, day: day, cells: cells, utc: utc) ||
                Self.hasPreSendBolusBaseline(for: op, day: day, sentAt: sent, in: value) else { return }
        }
        let spilloverOut = anchor.today.day.map { day < $0 } == true
            ? PumpDailyBolusPicture.midnightSpillover(into: day.addingTimeInterval(86400), anchor: anchor, archive: wireArchive, accounted: accounted)
            : 0
        let actual = field - archive - previous - spilloverIn + spilloverOut
        guard actual >= op.observedSteps ?? 0, actual <= op.parameters.requestedSteps else { throw PumpStoreError.invalidEvidence }
        if actual < op.parameters.requestedSteps, op.completedAt == nil {
            guard value.lastFullBolusHistoryAt == readAt,
                  (anchor.statusGapSteps ?? Int.max) <= 1,
                  anchor.repeatedBroken != true else { return }
            let window = max(
                Self.conservativeBolusWindow(requestedSteps: op.parameters.requestedSteps),
                Self.minimumUnacknowledgedBolusSettlementWindow
            )
            let effectiveSendAt = max(sent, op.latestPossibleSendAt ?? sent, accepted)
            guard readAt >= effectiveSendAt.addingTimeInterval(window) else { return }
        }
        try mutate { picture in
            let i = picture.operations.firstIndex { $0.id == op.id }!
            picture.operations[i].confirmedSteps = actual
            picture.operations[i].counterConfirmedDay = day
            picture.operations[i].phase = .confirmed
            picture.operations[i].completedAt = anchor.capturedAt
            picture.operations[i].failureReason = nil
            picture.operations[i].resolutionNote = WalnutLocalized("Объём подтверждён суточным счётчиком при полном чтении истории.")
            var event = PumpEvent(id: "apex:\(picture.deviceID):op:\(op.id)", kind: .bolus,
                startDate: op.pumpTime ?? accepted, endDate: op.pumpTime ?? accepted, valueSteps: op.parameters.requestedSteps,
                deliveredSteps: actual, automatic: op.automatic ?? false)
            event.counterAssigned = true
            Self.upsert(event, in: &picture, expected: false)
        }
    }

    private func resolveUnacknowledgedBolus(_ anchor: PumpDailyCounterAnchor, day: Date, readAt: Date,
                                            cells: [PumpBolusCell], covered: Bool) throws {
        guard value.lastFullBolusHistoryAt == readAt,
              (anchor.statusGapSteps ?? Int.max) <= 1,
              anchor.repeatedBroken != true else { return }
        let utc = TimeZone(secondsFromGMT: 0)!
        let zone = TimeZone(identifier: value.timeZoneIdentifier)!
        let open = value.operations.filter { op in
            guard op.kind == .bolus, !op.phase.isTerminal, op.sentAt != nil,
                  op.historyKey == nil, op.counterConfirmedDay == nil, let time = op.pumpTime else { return false }
            let wall = time.addingTimeInterval(Double(zone.secondsFromGMT(for: time)))
            return (0..<86400).contains(wall.timeIntervalSince(day))
        }
        guard open.count == 1, let op = open.first,
              op.phase == .uncertain, let sentAt = op.sentAt,
              op.acceptedAt == nil, op.observedSteps == nil, op.completedAt == nil, op.historyKey == nil,
              Self.clockCompatible(op, in: value) else { return }
        let blockingIssues = value.activeHistoryIssues(at: readAt).contains {
            [.ambiguousOperation, .ambiguousIdentity, .counterMismatch, .incompleteHistory,
             .missingHistoryOverlap, .clockChanged].contains($0.kind)
        } || value.historyIssues.contains { $0.kind == .ambiguousOperation && $0.key == op.id }
        guard !blockingIssues else { return }
        guard let field = anchor.bolusField(on: day) else { return }
        if !covered {
            guard Self.hasPreSendBolusBaseline(for: op, day: day, sentAt: sentAt, in: value) else { return }
        }
        let archive = cells.reduce(0) { sum, cell in
            guard let date = cell.wire.pumpClock.date(in: utc), (0..<86400).contains(date.timeIntervalSince(day)) else { return sum }
            return sum + cell.record.deliveredSteps + cell.record.extendedDeliveredSteps
        }
        let previous = value.operations.filter { $0.id != op.id && $0.counterConfirmedDay == day && $0.historyKey == nil }
            .compactMap(\.confirmedSteps).reduce(0, +)
        let wireArchive = cells.map(\.wire)
        let accounted = Self.accountedBolusRows(in: value)
        let spilloverIn = PumpDailyBolusPicture.midnightSpillover(into: day, anchor: anchor, archive: wireArchive, accounted: accounted)
        if spilloverIn > 0 {
            guard Self.hasKnownSpilloverSource(for: op, day: day, cells: cells, utc: utc) ||
                Self.hasPreSendBolusBaseline(for: op, day: day, sentAt: sentAt, in: value) else { return }
        }
        let spilloverOut = anchor.today.day.map { day < $0 } == true
            ? PumpDailyBolusPicture.midnightSpillover(into: day.addingTimeInterval(86400), anchor: anchor, archive: wireArchive, accounted: accounted)
            : 0
        guard field - archive - previous - spilloverIn + spilloverOut == 0 else { return }
        let window = max(
            Self.conservativeBolusWindow(requestedSteps: op.parameters.requestedSteps),
            Self.minimumUnacknowledgedBolusSettlementWindow
        )
        let effectiveSendAt = max(sentAt, op.latestPossibleSendAt ?? sentAt)
        guard readAt >= effectiveSendAt.addingTimeInterval(window) else { return }
        try mutate { picture in
            guard let i = picture.operations.firstIndex(where: { $0.id == op.id }) else { return }
            picture.operations[i].phase = .notExecuted
            picture.operations[i].confirmedSteps = nil
            picture.operations[i].completedAt = readAt
            picture.operations[i].failureReason = nil
            picture.operations[i].resolutionNote = WalnutLocalized("Тихое полное чтение истории и суточный счётчик доказали, что болюс не исполнялся.")
            picture.decisionRevision += 1
            Self.updateReconciliation(&picture)
        }
    }

    private func finalizeQuietPartialBoluses(cells: [PumpBolusCell], at readAt: Date) throws {
        let cellKeys = Set(cells.map(\.record.key))
        let targets = value.boluses.filter { record in
            guard cellKeys.contains(record.key),
                  record.extendedRequestedSteps == 0, record.extendedDeliveredSteps == 0,
                  record.deliveredSteps < record.requestedSteps,
                  record.finality == .unknown else { return false }
            let blocked = value.historyIssues.contains {
                [.progressAheadOfHistory, .ambiguousIdentity, .ambiguousOperation].contains($0.kind) && $0.key == record.key
            }
            guard !blocked else { return false }
            if let op = value.operations.first(where: { $0.kind == .bolus && $0.historyKey == record.key }) {
                if (op.observedSteps ?? 0) > record.deliveredSteps { return false }
                if value.historyIssues.contains(where: { $0.kind == .ambiguousOperation && $0.key == op.id }) { return false }
            }
            return true
        }
        guard !targets.isEmpty else { return }
        try mutate { picture in
            for target in targets {
                guard let bIdx = picture.boluses.firstIndex(where: { $0.key == target.key }) else { continue }
                let old = picture.boluses[bIdx]
                let updated = PumpBolusEvidence(rawClockKey: old.rawClockKey, date: old.date,
                    requestedSteps: old.requestedSteps, deliveredSteps: old.deliveredSteps,
                    extendedRequestedSteps: old.extendedRequestedSteps, extendedDeliveredSteps: old.extendedDeliveredSteps,
                    finality: .cancelled)
                picture.boluses[bIdx] = updated
                if let existingCells = picture.bolusCells {
                    picture.bolusCells = existingCells.map { cell in
                        cell.record.key == target.key
                            ? PumpBolusCell(sequence: cell.sequence, identity: cell.identity, record: updated, wire: cell.wire)
                            : cell
                    }
                }
                picture.historyIssues.removeAll { $0.key == target.key && $0.kind == .bolusEndUnknown }
                if let opIdx = picture.operations.firstIndex(where: { $0.kind == .bolus && $0.historyKey == target.key && !$0.phase.isTerminal }) {
                    picture.operations[opIdx].phase = .confirmed
                    picture.operations[opIdx].confirmedSteps = old.deliveredSteps
                    picture.operations[opIdx].completedAt = picture.operations[opIdx].completedAt ?? readAt
                    picture.operations[opIdx].failureReason = nil
                }
                let identity = "bolus:\(target.key)"
                if let eventID = picture.historyEventIDs[identity],
                   var event = picture.events.first(where: { $0.id == eventID }) {
                    event.deliveredSteps = old.deliveredSteps
                    event.isMutable = false
                    Self.upsert(event, in: &picture, expected: false)
                }
            }
            Self.updateReconciliation(&picture)
        }
    }

    public func closeExactBasalPeriod(_ anchor: PumpDailyCounterAnchor) throws {
        let current = snapshot
        guard current.exactBasalEnabled, current.exactBasalAnchor == nil || anchor.repeatedBroken != true else { return }
        func minute(_ date: Date) -> Date { Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / 60) * 60) }
        if let previous = current.exactBasalAnchor, minute(anchor.capturedAt) <= minute(previous.capturedAt) {
            return
        }
        func emitPeriod(start: Date, end: Date, steps: Int, into picture: inout PumpStoreSnapshot) {
            let rate = Double(steps) * 90 / end.timeIntervalSince(start)
            let id = "apex:\(picture.deviceID):basal-period:\(Int(start.timeIntervalSince1970))"
            var fact = PumpEvent(id: id, kind: .tempBasal, startDate: start, endDate: end,
                valueSteps: Int((rate * 40).rounded()), deliveredSteps: steps)
            fact.measuredBasalRate = rate
            Self.upsert(fact, in: &picture, expected: false)
            for event in picture.events where event.kind == .tempBasal && event.measuredBasalRate == nil &&
                event.endDate > start && event.startDate < end {
                let initial = PumpEventReceipt(id: event.id, revision: 1)
                let unissued = event.revision == 1 && !issuedReceipts.contains(initial) &&
                    picture.outbox.contains { $0.receipt == initial }
                Self.upsert(event, in: &picture, expected: false, unissuedProjection: unissued)
            }
        }
        try mutate { picture in
            let previous = picture.exactBasalAnchor
            let end = minute(anchor.capturedAt)
            if let previous, end <= minute(previous.capturedAt) { return }
            defer {
                picture.exactBasalAnchor = anchor
                _ = Self.settleUnmeasuredContinuedBasalProjections(&picture)
            }
            if picture.exactBasalFromMidnight == true, let previous, let prevDay = previous.today.day {
                let prevElapsed = previous.pumpClock.timeIntervalSince(prevDay)
                let prevEnd = minute(previous.capturedAt)
                if prevElapsed >= 0 {
                    let prevMidnight = minute(previous.capturedAt.addingTimeInterval(-prevElapsed))
                    if prevEnd > prevMidnight {
                        if let oldCross = picture.events.first(where: {
                            $0.measuredBasalRate != nil && $0.endDate == prevEnd && $0.startDate < prevMidnight
                        }) {
                            emitPeriod(start: oldCross.startDate, end: prevMidnight,
                                       steps: oldCross.deliveredSteps ?? 0, into: &picture)
                        }
                        emitPeriod(start: prevMidnight, end: prevEnd,
                                   steps: previous.today.basalSteps + previous.today.tempBasalSteps, into: &picture)
                        picture.exactBasalFromMidnight = false
                    }
                } else {
                    picture.exactBasalFromMidnight = false
                }
            }
            guard let previous, let interval = anchor.interval(since: previous, fromMidnight: picture.exactBasalFromMidnight == true) else {
                picture.exactBasalFromMidnight = false
                return
            }
            let start = minute(previous.capturedAt)
            if anchor.today.day == previous.today.day {
                picture.exactBasalFromMidnight = false
                emitPeriod(start: start, end: end, steps: interval.basalSteps + interval.tempBasalSteps, into: &picture)
            } else {
                guard let prevDay = previous.today.day,
                      let todayDay = anchor.today.day,
                      todayDay.timeIntervalSince(prevDay) == 86400,
                      !picture.historyIssues.contains(where: { $0.kind == .clockChanged && $0.date > previous.capturedAt }),
                      !(picture.clockWrites ?? []).contains(where: { $0.writtenAt > previous.capturedAt }) else {
                    picture.exactBasalFromMidnight = false
                    return
                }
                let elapsedToday = anchor.pumpClock.timeIntervalSince(todayDay)
                guard elapsedToday >= 0 else {
                    picture.exactBasalFromMidnight = false
                    return
                }
                let todayMidnight = minute(anchor.capturedAt.addingTimeInterval(-elapsedToday))
                guard todayMidnight >= start.addingTimeInterval(-180), todayMidnight <= end else {
                    picture.exactBasalFromMidnight = false
                    return
                }
                let preSteps = interval.basalSteps + interval.tempBasalSteps
                let postSteps = anchor.today.basalSteps + anchor.today.tempBasalSteps
                if todayMidnight > start {
                    emitPeriod(start: start, end: todayMidnight, steps: preSteps, into: &picture)
                    if end > todayMidnight {
                        emitPeriod(start: todayMidnight, end: end, steps: postSteps, into: &picture)
                        picture.exactBasalFromMidnight = false
                    } else {
                        picture.exactBasalFromMidnight = true
                    }
                } else if end > start {
                    emitPeriod(start: start, end: end, steps: preSteps + postSteps, into: &picture)
                    picture.exactBasalFromMidnight = false
                } else {
                    picture.exactBasalFromMidnight = true
                }
            }
            guard let running = picture.tempBasals.filter(\.active).max(by: { $0.startDate < $1.startDate }),
                  let rateSteps = running.rateSteps else { return }
            let plannedEnd = running.startDate.addingTimeInterval(running.plannedDuration)
            guard running.startDate < end, plannedEnd > end else { return }
            let continued = PumpEvent(id: "apex:\(picture.deviceID):basal-continued:\(Int(end.timeIntervalSince1970))",
                kind: .tempBasal, startDate: end, endDate: plannedEnd, valueSteps: rateSteps, isMutable: true,
                automatic: picture.events.first { $0.id == picture.historyEventIDs["tbr:\(running.key)"] }?.automatic ?? false)
            Self.upsert(continued, in: &picture, expected: false)
        }
    }

    public func advanceClockEpoch(timeZoneIdentifier: String, at: Date = Date()) throws {
        guard TimeZone(identifier: timeZoneIdentifier) != nil else { throw PumpStoreError.invalidOperation }
        try mutate { Self.beginClockEpoch(&$0, timeZoneIdentifier: timeZoneIdentifier, at: at) }
    }

    /// Commits the verified clock write and its new epoch together. Proof from the
    /// old epoch stays attached to the original archive record, pending a new read.
    public func confirmClockWrite(_ id: String, timeZoneIdentifier: String, at date: Date,
                                  postStatus: WalnutStatus? = nil, activeRegister: WalnutActiveTempBasal? = nil,
                                  terminal: WalnutFinishedTempBasal? = nil) throws {
        guard TimeZone(identifier: timeZoneIdentifier) != nil else { throw PumpStoreError.invalidOperation }
        try mutate { candidate in
            guard let index = candidate.operations.firstIndex(where: { $0.id == id }),
                  candidate.operations[index].kind == .clock,
                  candidate.operations[index].parameters.clockTimeZone == timeZoneIdentifier,
                  let sentAt = candidate.operations[index].sentAt, sentAt <= date,
                  candidate.operations[index].clockEpoch == candidate.clockEpoch,
                  !candidate.operations[index].phase.isTerminal else { throw PumpStoreError.invalidTransition }
            let previous = candidate.clockWrites?.last?.offset ??
                TimeZone(identifier: candidate.timeZoneIdentifier)!.secondsFromGMT(for: sentAt)
            var writes = candidate.clockWrites ?? []
            writes.append(PumpClockWrite(writtenAt: sentAt, previousOffset: previous,
                offset: TimeZone(identifier: timeZoneIdentifier)!.secondsFromGMT(for: candidate.operations[index].parameters.clockDate ?? sentAt),
                bolusSequence: candidate.bolusTopSequence ?? 0))
            candidate.clockWrites = writes.filter { date.timeIntervalSince($0.writtenAt) <= 90 * 86400 }
            let priorBinding = candidate.clockRunningBasal
            Self.beginClockEpoch(&candidate, timeZoneIdentifier: timeZoneIdentifier, at: date)
            if var kept = candidate.operations[index].parameters.clockRunningBasal {
                let running = postStatus.map { kept.matches(activeRegister, status: $0) } ?? false
                let finished = terminal.map(kept.matches) == true
                let continuous = running && !finished || postStatus?.tempBasalActive == false && activeRegister == nil && finished
                if continuous, let oldClock = candidate.operations[index].pumpTime, let target = candidate.operations[index].parameters.clockDate,
                   candidate.tempBasals.contains(where: { $0.key == kept.key && $0.active }) {
                    let previousAdjustment = priorBinding.flatMap { $0.key == kept.key && $0.start == kept.start ? $0.orderedClockAdjustment : nil } ?? 0
                    kept.orderedClockAdjustment = previousAdjustment + oldClock.timeIntervalSince(target)
                    candidate.historyEpochs["tbr:\(kept.key)"] = candidate.clockEpoch
                    candidate.clockRunningBasal = kept
                } else {
                    Self.issue(&candidate, .init(kind: .ambiguousIdentity, key: kept.key, date: date,
                        detail: WalnutLocalized("После изменения часов запись временного базала изменилась. Требуется сверка.")))
                }
            }
            candidate.operations[index].phase = .confirmed
            candidate.operations[index].completedAt = date
            candidate.operations[index].failureReason = nil
        }
    }

    /// A complete read proved the previous clock was still in effect after the write.
    public func confirmClockWriteDidNotApply(_ id: String, at date: Date) throws {
        try mutate { candidate in
            guard let index = candidate.operations.firstIndex(where: { $0.id == id }),
                  candidate.operations[index].kind == .clock,
                  let sentAt = candidate.operations[index].sentAt, sentAt <= date,
                  candidate.operations[index].clockEpoch == candidate.clockEpoch,
                  !candidate.operations[index].phase.isTerminal else { throw PumpStoreError.invalidTransition }
            candidate.operations[index].phase = .notExecuted
            candidate.operations[index].completedAt = date
            candidate.operations[index].failureReason = nil
        }
    }

    private static func beginClockEpoch(_ snapshot: inout PumpStoreSnapshot, timeZoneIdentifier: String, at date: Date) {
        snapshot.lastTempBasalPumpDate = nil
        snapshot.clockRunningBasal = nil
        snapshot.clockEpoch += 1
        snapshot.timeZoneIdentifier = timeZoneIdentifier
        snapshot.lastReconciledAt = nil
        snapshot.dailyCounterAnchor = nil
        snapshot.exactBasalAnchor = nil
        snapshot.exactBasalFromMidnight = nil
        snapshot.postponedCounterMeasurement = nil
        snapshot.dailyBolusPicture = nil
        snapshot.lastFullBolusHistoryAt = nil
        snapshot.decisionRevision += 1
        issue(&snapshot, .init(kind: .clockChanged, key: "clock:\(snapshot.clockEpoch)", date: date,
                             detail: WalnutLocalized("Часы помпы изменены. Требуется полное чтение истории.")))
    }

    public func pendingEvents() -> [PumpPendingEvent] {
        locked {
            issuedReceipts = Set(value.outbox.map(\.receipt))
            return value.outbox
        }
    }
    public func acknowledgeEvents(_ receipts: [PumpEventReceipt]) throws {
        let accepted = Dictionary(receipts.map { ($0.id, $0.revision) }, uniquingKeysWith: max)
        try mutate { candidate in
            candidate.outbox.removeAll { accepted[$0.event.id] == $0.event.revision }
            if let referenceDate = candidate.lastHistoryReadAt ?? candidate.lastFullBolusHistoryAt {
                Self.compactRetainedHistory(&candidate, at: referenceDate)
            }
            Self.updateReconciliation(&candidate)
        }
    }
    /// Publishing a readback fact and confirming its operation happen in the same durable transaction.
    public func publish(_ event: PumpEvent, confirming operationID: String? = nil, expected: Bool = true,
                        historyIdentity: String? = nil) throws {
        guard Self.validEvent(event) else { throw PumpStoreError.invalidEvidence }
        try mutate { candidate in
            if let operationID {
                guard let index = candidate.operations.firstIndex(where: { $0.id == operationID }),
                      candidate.operations[index].kind != .bolus,
                      ![.rejected, .notSent].contains(candidate.operations[index].phase),
                      candidate.operations[index].sentAt != nil else { throw PumpStoreError.invalidTransition }
                candidate.operations[index].phase = .confirmed
                candidate.operations[index].completedAt = event.endDate
            }
            Self.upsert(event, in: &candidate, expected: expected)
            if let historyIdentity {
                if let existing = candidate.historyEventIDs[historyIdentity], existing != event.id {
                    throw PumpStoreError.invalidEvidence
                }
                candidate.historyEventIDs[historyIdentity] = event.id
            }
            Self.updateReconciliation(&candidate)
        }
    }

    public func ingestBolusJournal(_ rows: [WalnutBolusRecord], full: Bool, declaredCount: Int? = nil,
                                   anchor: PumpDailyCounterAnchor? = nil, reservoirSteps: Int? = nil, at readAt: Date,
                                   updateHistoryReadAt: Bool = true) throws {
        try reconcilePicture {
            var numbered = value
            let placed = try numbered.placeBrokenBoluses(rows, anchor: anchor, reservoirSteps: reservoirSteps)
            let records = try numbered.numberBoluses(placed, full: full, declaredCount: declaredCount, readAt: readAt)
            try ingestBoluses(records, receivedAt: readAt, fullHistory: full, complete: true,
                              updateHistoryReadAt: updateHistoryReadAt, anchor: anchor, wireArchive: placed)
            try mutate {
                $0.bolusCells = numbered.bolusCells
                $0.bolusJournalCount = numbered.bolusJournalCount
                $0.bolusJournalReadAt = numbered.bolusJournalReadAt
                $0.bolusTopSequence = numbered.bolusTopSequence
            }
        }
    }

    private static func bolusChronologicalKey(_ record: PumpBolusEvidence) -> (Date, Int, String) {
        let ordinal: Int
        if let range = record.rawClockKey.range(of: ":seq:") {
            ordinal = Int(record.rawClockKey[range.upperBound...]) ?? Int.max
        } else if let range = record.rawClockKey.range(of: ":ordinal:") {
            ordinal = Int(record.rawClockKey[range.upperBound...]) ?? Int.max
        } else {
            ordinal = Int.max
        }
        return (record.date, ordinal, record.key)
    }

    private static func healLegacyCounterConfirmedOperations(_ snapshot: inout PumpStoreSnapshot) {
        for index in snapshot.operations.indices {
            let op = snapshot.operations[index]
            guard op.counterConfirmedDay != nil else { continue }
            if op.historyKey != nil {
                snapshot.operations[index].counterConfirmedDay = nil
                continue
            }
            // Earlier builds could demote a settled bolus when its archive row
            // was ambiguous. Only restore that known state. A missing amount
            // or contradictory terminal outcome must fail snapshot validation.
            if op.kind == .bolus, op.phase == .uncertain, op.confirmedSteps != nil {
                snapshot.operations[index].phase = .confirmed
            }
        }
    }

    public func ingestBoluses(_ records: [PumpBolusEvidence], receivedAt: Date = Date(), fullHistory: Bool,
                              complete: Bool = true, updateHistoryReadAt: Bool = true,
                              anchor: PumpDailyCounterAnchor? = nil,
                              wireArchive: [WalnutBolusRecord]? = nil) throws {
        guard records.allSatisfy(Self.validBolus) else { throw PumpStoreError.invalidEvidence }
        try mutate { candidate in
            let previousKeys = Set(candidate.knownBolusKeys)
            let incomingKeys = Set(records.map(\.key))
            if !fullHistory, complete, candidate.lastFullBolusHistoryAt == nil {
                Self.issue(&candidate, .init(kind: .missingHistoryOverlap, key: "bolus-coverage", date: receivedAt,
                    detail: WalnutLocalized("Короткое чтение ещё не связано с полной сохранённой историей.")))
            }
            if !fullHistory, complete, !previousKeys.isEmpty, !records.isEmpty,
               previousKeys.isDisjoint(with: incomingKeys) {
                Self.issue(&candidate, .init(kind: .missingHistoryOverlap, key: "bolus-coverage", date: receivedAt,
                    detail: WalnutLocalized("Последние записи не пересекаются с сохранённой историей. Нужно полное чтение.")))
            }
            if !complete {
                Self.issue(&candidate, .init(kind: .incompleteHistory, key: "bolus-incomplete", date: receivedAt,
                    detail: WalnutLocalized("Чтение истории прервалось до получения всех запрошенных записей.")))
            } else { candidate.historyIssues.removeAll { $0.kind == .incompleteHistory } }
            let groups = Dictionary(grouping: records, by: \.key)
            let uniqueRecords = groups.values.filter { $0.count == 1 }.map { $0[0] }
                .sorted { Self.bolusChronologicalKey($0) < Self.bolusChronologicalKey($1) }
            let utc = TimeZone(secondsFromGMT: 0)!
            var ambiguousOperationIDs = Set<String>()
            var counterBindings = [String: String]()
            var disputedKeys = Set<String>()
            for index in candidate.operations.indices {
                let op = candidate.operations[index]
                guard op.kind == .bolus, op.historyKey == nil,
                      (!op.phase.isTerminal || op.phase == .notExecuted || op.counterConfirmedDay != nil),
                      op.sentAt != nil else { continue }
                let matches = Self.clockCompatible(op, in: candidate)
                    ? uniqueRecords.filter { record in
                        let recordMinute = floor(record.date.timeIntervalSince1970 / 60)
                        let alreadyBoundToOther = candidate.operations.contains { $0.id != op.id && $0.historyKey == record.key } ||
                            counterBindings.values.contains(record.key)
                        let claimedByEarlierMinuteOp = Self.operationPumpMinute(op) > recordMinute &&
                            candidate.operations[..<index].contains { older in
                                older.kind == .bolus &&
                                    Self.operationPumpMinute(older) <= recordMinute &&
                                    older.completedAt.map { (op.sentAt ?? op.createdAt) >= $0 } == true &&
                                    (older.historyKey == record.key || (older.historyKey == nil && Self.clockCompatible(older, in: candidate) && Self.matches(record, operation: older)))
                            }
                        return !alreadyBoundToOther &&
                            !claimedByEarlierMinuteOp &&
                            Self.matches(record, operation: op) &&
                            !Self.isSupersededNotExecutedBolus(at: index, for: record, in: candidate)
                    }
                    : []
                if matches.count > 1 {
                    if let confirmedDay = op.counterConfirmedDay, let amount = op.confirmedSteps, amount > 0 {
                        // This bolus is already in IOB. Only a row covering that
                        // amount can replace it. Later independent rows must still
                        // be published, even without a second command or ACK.
                        let eligible = matches.filter { $0.deliveredSteps >= amount }
                        if eligible.isEmpty {
                            // Keep partial independent rows out of quarantine and leave the
                            // counter-confirmed operation intact.
                            ambiguousOperationIDs.insert(op.id)
                            continue
                        }
                        let minute = Self.operationPumpMinute(op)
                        let sameMinute = eligible.filter { floor($0.date.timeIntervalSince1970 / 60) == minute }
                        if eligible.count == 1, let row = eligible.first {
                            counterBindings[op.id] = row.key
                            continue
                        }
                        if sameMinute.count == 1, let row = sameMinute.first,
                           row.deliveredSteps == amount, eligible.first?.key == row.key {
                            counterBindings[op.id] = row.key
                            continue
                        }
                        // The V1 minute may precede the physical write. Use
                        // the pump clock from the last verified counter picture
                        // to separate already delivered insulin from later rows.
                        var pictureObserved: [PumpBolusEvidence] = []
                        if let picture = candidate.dailyBolusPicture,
                           picture.rows.contains(where: { $0.operationID == op.id && $0.deliveredSteps == amount }) {
                            let upper = floor(picture.anchor.pumpClock.timeIntervalSince1970 / 60)
                            pictureObserved = eligible.filter { row in
                                let wall = row.date.addingTimeInterval(Double(candidate.clockOffset(at: row.date)))
                                return floor(wall.timeIntervalSince1970 / 60) <= upper
                            }
                            if pictureObserved.count == 1, let row = pictureObserved.first, row.deliveredSteps == amount,
                               floor(row.date.timeIntervalSince1970 / 60) >= minute {
                                counterBindings[op.id] = row.key
                                continue
                            }
                        }
                        // Rule 4: resolve ambiguity through the daily counter balance.
                        // When the complete archive plus any other still-unarchived own ops
                        // balances the pump's daily bolus counter, bind the earliest exact row
                        // so later independent manual/external boluses are published without freezing.
                        if fullHistory, complete,
                           let anchor, let wireArchive,
                           let sentAt = op.sentAt,
                           let field = anchor.bolusField(on: confirmedDay) {
                            let covered = wireArchive.contains { $0.pumpClock.date(in: utc).map { $0 < confirmedDay } ?? false }
                            if covered || Self.hasPreSendBolusBaseline(for: op, day: confirmedDay, sentAt: sentAt, in: candidate) {
                                let exactPool = pictureObserved.filter {
                                    $0.deliveredSteps == amount && floor($0.date.timeIntervalSince1970 / 60) >= minute
                                }
                                let fallbackPool = eligible.filter {
                                    $0.deliveredSteps == amount && floor($0.date.timeIntervalSince1970 / 60) >= minute
                                }
                                if let chosen = exactPool.first ?? fallbackPool.first {
                                    let archiveOnDay = wireArchive.reduce(0) { sum, row in
                                        guard let date = row.pumpClock.date(in: utc),
                                              (0..<86400).contains(date.timeIntervalSince(confirmedDay)) else { return sum }
                                        return sum + Int(((row.deliveredUnits + row.extendedDeliveredUnits) * 40).rounded())
                                    }
                                    var remainingUnarchivedOwn = 0
                                    let zone = TimeZone(identifier: candidate.timeZoneIdentifier)!
                                    var prospectiveAccounted: [PumpDailyBolusPicture.Row] = []
                                    for other in candidate.operations where other.id != op.id &&
                                        other.counterConfirmedDay == confirmedDay &&
                                        other.historyKey == nil {
                                        guard let otherAmount = other.confirmedSteps, otherAmount > 0 else { continue }
                                        let coveredByArchive = counterBindings[other.id] != nil ||
                                            uniqueRecords.contains { record in
                                                record.key != chosen.key &&
                                                    !counterBindings.values.contains(record.key) &&
                                                    !candidate.operations.contains(where: { $0.id != other.id && $0.historyKey == record.key }) &&
                                                    record.deliveredSteps >= otherAmount &&
                                                    Self.clockCompatible(other, in: candidate) &&
                                                    Self.matches(record, operation: other)
                                            }
                                        if !coveredByArchive {
                                            remainingUnarchivedOwn += otherAmount
                                            if let stamp = other.pumpTime {
                                                let wall = stamp.addingTimeInterval(Double(zone.secondsFromGMT(for: stamp)))
                                                let rowMinute = Date(timeIntervalSince1970: floor(wall.timeIntervalSince1970 / 60) * 60)
                                                prospectiveAccounted.append(.init(pumpMinute: rowMinute, deliveredSteps: otherAmount, operationID: other.id))
                                            }
                                        }
                                    }
                                    let spillIn = PumpDailyBolusPicture.midnightSpillover(into: confirmedDay, anchor: anchor,
                                        archive: wireArchive, accounted: prospectiveAccounted)
                                    let spillOut = anchor.today.day.map { confirmedDay < $0 } == true
                                        ? PumpDailyBolusPicture.midnightSpillover(into: confirmedDay.addingTimeInterval(86400),
                                            anchor: anchor, archive: wireArchive, accounted: prospectiveAccounted)
                                        : 0
                                    if archiveOnDay + remainingUnarchivedOwn + spillIn - spillOut == field {
                                        counterBindings[op.id] = chosen.key
                                        candidate.historyIssues.removeAll { $0.kind == .ambiguousOperation && $0.key == op.id }
                                        continue
                                    }
                                }
                            }
                        }
                        // A partial row below the known amount cannot be its
                        // replacement. Keep independent evidence out of quarantine.
                        disputedKeys.formUnion(eligible.map(\.key))
                    }
                    ambiguousOperationIDs.insert(op.id)
                    Self.issue(&candidate, .init(kind: .ambiguousOperation, key: op.id, date: receivedAt,
                        detail: WalnutLocalized("Несколько новых записей подходят к одной команде болюса.")))
                    if op.counterConfirmedDay == nil {
                        candidate.operations[index].phase = .uncertain
                    }
                }
            }
            for key in groups.keys.sorted() {
                let group = groups[key]!
                guard group.count == 1 else {
                    for index in group.indices {
                        let record = group[index]
                        let requiredCount = group[...index].filter { $0 == record }.count
                        if candidate.ambiguousBoluses.filter({ $0 == record }).count < requiredCount {
                            candidate.ambiguousBoluses.append(record)
                        }
                    }
                    Self.issue(&candidate, .init(kind: .ambiguousIdentity, key: key, date: group[0].date,
                        detail: WalnutLocalized("Несколько записей болюса имеют одинаковые признаки. Они сохранены для сверки.")))
                    continue
                }
                guard !disputedKeys.contains(key) else { continue }
                let excluded = counterBindings.reduce(into: ambiguousOperationIDs) { ids, binding in
                    if binding.value != key { ids.insert(binding.key) }
                }
                Self.ingest(group[0], receivedAt: receivedAt, excluding: excluded, into: &candidate)
            }
            if updateHistoryReadAt {
                candidate.lastHistoryReadAt = receivedAt
            }
            if fullHistory && complete {
                candidate.lastFullBolusHistoryAt = receivedAt
                candidate.historyIssues.removeAll { [.missingHistoryOverlap, .clockChanged].contains($0.kind) }
            }
            Self.updateReconciliation(&candidate)
        }
    }

    public func ingestTempBasals(_ records: [PumpTempBasalEvidence], receivedAt: Date = Date()) throws {
        guard records.allSatisfy(Self.validTempBasal) else { throw PumpStoreError.invalidEvidence }
        try mutate { candidate in
            let groups = Dictionary(grouping: records, by: \.key)
            let uniqueRecords = groups.values.filter { $0.count == 1 }.map { $0[0] }
                .sorted { ($0.startDate, $0.key) < ($1.startDate, $1.key) }
            var expectedStarts = Set<String>()
            var ambiguousOperationIDs = Set<String>()
            for index in candidate.operations.indices {
                let op = candidate.operations[index]
                guard op.kind == .tempBasal, op.historyKey == nil,
                      (!op.phase.isTerminal || [.notExecuted, .unconfirmed].contains(op.phase)),
                      op.sentAt != nil else { continue }
                let matches = Self.clockCompatible(op, in: candidate)
                    ? uniqueRecords.filter { record in
                        let alreadyBoundToOther = candidate.operations.contains { $0.id != op.id && $0.historyKey == record.key }
                        return !alreadyBoundToOther &&
                            Self.matches(record, operation: op) &&
                            !Self.isSupersededNotExecutedTempBasal(at: index, for: record, in: candidate)
                    }
                    : []
                if matches.count > 1 {
                    ambiguousOperationIDs.insert(op.id)
                    Self.issue(&candidate, .init(kind: .ambiguousOperation, key: op.id, date: receivedAt,
                        detail: WalnutLocalized("Несколько новых записей временного базала подходят к одной команде.")))
                    candidate.operations[index].phase = .uncertain
                }
            }
            for key in groups.keys.sorted() {
                let group = groups[key]!
                guard group.count == 1 else {

                    for index in group.indices {
                        let record = group[index]
                        if candidate.ambiguousTempBasals.filter({ $0 == record }).count < group[...index].filter({ $0 == record }).count {
                            candidate.ambiguousTempBasals.append(record)
                        }
                    }
                    Self.issue(&candidate, .init(kind: .ambiguousIdentity, key: key, date: receivedAt,
                        detail: WalnutLocalized("Неоднозначные записи временного базала."))); continue
                }
                var record = group[0]
                let priorAmbiguous = candidate.ambiguousTempBasals.filter { $0.key == key }
                let hasMatchingPendingTempBasal = candidate.pendingOperations.contains { op -> Bool in
                    guard op.kind == .tempBasal, op.sentAt != nil else { return false }
                    if op.baselineTempBasalKeys.contains(key) { return false }
                    guard op.parameters.rateSteps == record.rateSteps,
                          op.parameters.durationSeconds == record.plannedDuration else { return false }
                    let ref = op.pumpTime ?? op.sentAt ?? op.createdAt
                    return abs(record.startDate.timeIntervalSince(ref)) <= 180
                }
                if priorAmbiguous.count >= 2,
                   !record.active,
                   (candidate.historyEpochs["tbr:\(key)"] ?? candidate.clockEpoch) == candidate.clockEpoch,
                   !hasMatchingPendingTempBasal,
                   priorAmbiguous.contains(where: { $0.deliveredSteps == 0 }),
                   priorAmbiguous.filter({ $0.deliveredSteps > 0 }).count <= 1,
                   record.deliveredSteps >= (priorAmbiguous.map(\.deliveredSteps).max() ?? 0),
                   priorAmbiguous.allSatisfy({
                       !$0.active &&
                           $0.rawClockKey == record.rawClockKey &&
                           $0.startDate == record.startDate &&
                           $0.plannedDuration == record.plannedDuration &&
                           $0.rateSteps == record.rateSteps &&
                           $0.percent == record.percent
                   }) {
                    candidate.ambiguousTempBasals.removeAll { $0.key == key }
                    candidate.historyIssues.removeAll { $0.kind == .ambiguousIdentity && $0.key == key }
                }
                if let existing = candidate.tempBasals.firstIndex(where: { $0.key == key }) {
                    let old = candidate.tempBasals[existing]
                    if record.deliveredSteps < old.deliveredSteps && old.actualEndDate == nil {
                        if !candidate.ambiguousTempBasals.contains(record) { candidate.ambiguousTempBasals.append(record) }
                        Self.issue(&candidate, .init(kind: .regressedDelivery, key: key, date: receivedAt,
                            detail: WalnutLocalized("Объём временного базала уменьшился между чтениями. Обе записи сохранены.")))
                        continue
                    }
                    if let epoch = candidate.historyEpochs["tbr:\(key)"], epoch != candidate.clockEpoch,
                       record.active || record.deliveredSteps != old.deliveredSteps ||
                       (record.actualEndDate != nil && record.actualEndDate != old.actualEndDate) {
                        if !candidate.ambiguousTempBasals.contains(record) { candidate.ambiguousTempBasals.append(record) }
                        Self.issue(&candidate, .init(kind: .ambiguousIdentity, key: key, date: receivedAt,
                            detail: WalnutLocalized("После изменения часов запись временного базала изменилась. Требуется сверка.")))
                        continue
                    }
                    // A series row contains a plan, not a terminal fact. Keep the last
                    // known live record and its identity until the finished register agrees.
                    if record.actualEndDate == nil && (old.actualEndDate != nil || old.estimatedEndDate != nil) {
                        record = old
                    } else if record.actualEndDate == nil && old.active && !record.active {
                        record = PumpTempBasalEvidence(rawClockKey: old.rawClockKey, startDate: old.startDate,
                            plannedDuration: old.plannedDuration, rateSteps: old.rateSteps, percent: old.percent,
                            deliveredSteps: record.deliveredSteps, active: true)
                    }
                    if record.actualEndDate != nil && candidate.clockRunningBasal?.key == record.key {
                        candidate.clockRunningBasal = nil
                    }
                    candidate.tempBasals[existing] = record
                } else { candidate.tempBasals.append(record) }
                let identity = "tbr:\(key)"
                candidate.historyEpochs[identity] = candidate.historyEpochs[identity] ?? candidate.clockEpoch
                guard let rate = record.rateSteps else {
                    Self.issue(&candidate, .init(kind: .percentageBasalUnknown, key: key, date: record.startDate,
                        detail: WalnutLocalized("Процентный временный базал требует исходного расписания."))); continue
                }
                var candidates = candidate.operations.indices.filter { index in
                    let op = candidate.operations[index]
                    if let bound = op.historyKey { return op.kind == .tempBasal && bound == key }
                    // A late factual record also binds to an operation already proven
                    // not executed: the same command identity, never a duplicate event.
                    return (!op.phase.isTerminal || [.notExecuted, .unconfirmed].contains(op.phase)) && Self.clockCompatible(op, in: candidate) &&
                        !ambiguousOperationIDs.contains(op.id) && Self.matches(record, operation: op)
                }
                if candidates.count > 1 {
                    let allCandidates = candidates
                    candidates = allCandidates.filter { olderIndex in
                        let older = candidate.operations[olderIndex]
                        guard older.phase == .notExecuted, let settledAt = older.completedAt else { return true }
                        return !allCandidates.contains { newerIndex in
                            guard newerIndex > olderIndex else { return false }
                            let newer = candidate.operations[newerIndex]
                            return (!newer.phase.isTerminal || newer.historyKey == key) &&
                                (newer.sentAt ?? newer.createdAt) >= settledAt
                        }
                    }
                }
                if candidates.count > 1 {
                    Self.issue(&candidate, .init(kind: .ambiguousOperation, key: key, date: receivedAt,
                        detail: WalnutLocalized("Запись временного базала подходит к нескольким командам.")))
                    for i in candidates where !candidate.operations[i].phase.isTerminal { candidate.operations[i].phase = .uncertain }
                }
                let local = candidates.count == 1 ? candidates[0] : nil
                // A record that proves an auto-resolved command did run invalidates
                // every calculation made after that resolution.
                let wasAutoResolved = local.map {
                    [.notExecuted, .uncertain, .unconfirmed].contains(candidate.operations[$0].phase)
                } ?? false
                let deferArchiveOnlyBinding = !record.active && record.actualEndDate == nil &&
                    local.map({ [.notExecuted, .unconfirmed].contains(candidate.operations[$0].phase) }) == true
                let stableID = candidate.historyEventIDs[identity] ?? local.map { "apex:\(candidate.deviceID):op:\(candidate.operations[$0].id)" }
                    ?? "apex:\(candidate.deviceID):tbr:\(candidate.clockEpoch):\(key)"
                if !deferArchiveOnlyBinding {
                    candidate.historyEventIDs[identity] = stableID
                    if let local, candidate.operations[local].historyKey != key {
                        candidate.operations[local].historyKey = key
                    }
                }
                let final = record.actualEndDate != nil && record.finality != .unknown
                if record.estimatedEndDate != nil && !final { continue }
                if !record.active && !final {
                    Self.issue(&candidate, .init(kind: .tempBasalEndUnknown, key: key, date: record.startDate,
                        detail: WalnutLocalized("История содержит плановую длительность, но не фактическое окончание временного базала.")))
                    let displacedFromTerminalRegister = uniqueRecords.contains {
                        $0.key != key && $0.startDate > record.startDate && ($0.active || $0.actualEndDate != nil)
                    } || candidate.tempBasals.contains { row in
                        row.key != key && row.startDate > record.startDate && (row.active || row.actualEndDate != nil) &&
                            candidate.historyEpochs["tbr:\(row.key)"] == candidate.clockEpoch &&
                            !candidate.ambiguousTempBasals.contains(where: { amb in amb.key == row.key || amb.key == key })
                    }
                    if let local, displacedFromTerminalRegister, candidate.operations[local].phase == .uncertain {
                        if wasAutoResolved { candidate.decisionRevision += 1 }
                        candidate.operations[local].phase = .confirmed
                        candidate.operations[local].confirmedSteps = nil
                        candidate.operations[local].completedAt = candidate.operations[local].completedAt ?? receivedAt
                        candidate.operations[local].failureReason = nil
                        candidate.operations[local].resolutionNote = WalnutLocalized("Запуск временного базала подтверждён архивом (0x27); регистр окончания (0x0B) перезаписан следующей программой.")
                    }
                    continue
                }
                if final {
                    candidate.historyIssues.removeAll { $0.key == key && $0.kind == .tempBasalEndUnknown }
                }
                let plannedEnd = record.startDate.addingTimeInterval(record.plannedDuration)
                let event = PumpEvent(id: stableID, kind: .tempBasal, startDate: record.startDate,
                    endDate: record.finality == .completed ? plannedEnd : record.orderedTerminalEnd ?? record.actualEndDate ?? plannedEnd,
                    valueSteps: rate, deliveredSteps: final ? record.deliveredSteps : nil, isMutable: !final,
                    automatic: local.flatMap { candidate.operations[$0].automatic }
                        ?? candidate.events.first(where: { $0.id == stableID })?.automatic ?? false)
                let expected = local != nil && event.automatic && !wasAutoResolved
                if let local, expected, record.active, !candidate.operations[local].phase.isTerminal {
                    expectedStarts.insert(key)
                }
                Self.upsert(event, in: &candidate, expected: expected && !final)
                if let local {
                    if wasAutoResolved { candidate.decisionRevision += 1 }
                    candidate.operations[local].phase = .confirmed
                    if record.progressMeasured != false { candidate.operations[local].confirmedSteps = record.deliveredSteps }
                    candidate.operations[local].completedAt = candidate.operations[local].completedAt ?? receivedAt
                    candidate.operations[local].failureReason = nil
                }
            }
            // A second pump-confirmed program occupies the only running slot; pick the earliest successor.
            for i in candidate.tempBasals.indices {
                let before = candidate.tempBasals[i]
                guard before.actualEndDate == nil,
                      candidate.historyEpochs["tbr:\(before.key)"] == candidate.clockEpoch,
                      !candidate.ambiguousTempBasals.contains(where: { $0.key == before.key }) else { continue }
                let earliestSuccessor = candidate.tempBasals
                    .filter { next in
                        next.key != before.key &&
                            next.startDate > before.startDate &&
                            (next.active || next.actualEndDate != nil) &&
                            candidate.historyEpochs["tbr:\(next.key)"] == candidate.clockEpoch &&
                            !candidate.ambiguousTempBasals.contains(where: { $0.key == next.key })
                    }
                    .min { ($0.startDate, $0.key) < ($1.startDate, $1.key) }
                guard let next = earliestSuccessor else { continue }
                let proposedEnd = min(next.startDate, before.startDate.addingTimeInterval(before.plannedDuration))
                if before.active || (before.estimatedEndDate.map { proposedEnd < $0 } ?? false) {
                    Self.endOrderedTempBasal(i, at: next.startDate, in: &candidate, expected: expectedStarts.contains(next.key))
                }
            }
            Self.settleUnmeasuredContinuedBasalProjections(&candidate)
            Self.updateReconciliation(&candidate)
        }
    }

    private static func endOrderedTempBasal(_ index: Int, at end: Date, in snapshot: inout PumpStoreSnapshot, expected: Bool = false) {
        let record = snapshot.tempBasals[index]
        let orderedEnd = min(end, record.startDate.addingTimeInterval(record.plannedDuration))
        guard record.actualEndDate == nil, end >= record.startDate,
              record.active || (record.estimatedEndDate.map { orderedEnd < $0 } ?? false) else { return }
        snapshot.tempBasals[index].active = false
        snapshot.tempBasals[index].estimatedEndDate = orderedEnd
        guard let id = snapshot.historyEventIDs["tbr:\(record.key)"],
              var event = snapshot.events.first(where: { $0.id == id }) else { return }
        event.endDate = orderedEnd
        event.deliveredSteps = nil
        // A later finished-register observation can still supply the final quantity.
        event.isMutable = true
        upsert(event, in: &snapshot, expected: expected)
        snapshot.historyIssues.removeAll { $0.key == record.key && $0.kind == .tempBasalEndUnknown }
    }

    /// The status bounds the order. Only a terminal register supplies its actual end and volume.
    public func reconcileTempBasalStatus(activeKey: String?, at readAt: Date, pumpDate: Date) throws {
        try mutate { picture in
            let previous = picture.lastTempBasalPumpDate
            guard previous.map({ $0 <= pumpDate }) ?? true else { return }
            for i in picture.tempBasals.indices {
                let record = picture.tempBasals[i]
                guard record.active, record.key != activeKey, record.startDate <= pumpDate,
                      picture.historyEpochs["tbr:\(record.key)"] == picture.clockEpoch,
                      !picture.ambiguousTempBasals.contains(where: { $0.key == record.key }) else { continue }
                let planned = record.startDate.addingTimeInterval(record.plannedDuration)
                let end: Date
                if let activeKey, let next = picture.tempBasals.first(where: { $0.key == activeKey }),
                   next.startDate >= record.startDate {
                    end = next.startDate
                } else if planned.addingTimeInterval(-60) <= pumpDate {
                    end = planned
                } else {
                    let from = max(record.startDate, previous ?? record.startDate)
                    let minute = Date(timeIntervalSince1970: floor(pumpDate.timeIntervalSince1970 / 60) * 60)
                    end = from.addingTimeInterval(max(0, minute.timeIntervalSince(from)) / 2)
                }
                Self.endOrderedTempBasal(i, at: end, in: &picture)
            }
            picture.lastTempBasalPumpDate = pumpDate
            _ = Self.settleUnmeasuredContinuedBasalProjections(&picture)
            Self.updateReconciliation(&picture)
        }
    }

    public func invalidateDosingDecision() throws {
        try mutate { $0.decisionRevision += 1 }
    }

    private static func clockCompatible(_ operation: PumpOperation, in candidate: PumpStoreSnapshot) -> Bool {
        guard let epoch = operation.clockEpoch, epoch == candidate.clockEpoch else { return false }
        guard let sentAt = operation.sentAt else { return false }
        return !candidate.historyIssues.contains { $0.kind == .clockChanged && $0.date > sentAt }
    }

    private static func matches(_ record: PumpBolusEvidence, operation op: PumpOperation) -> Bool {
        // When the pump minute was known prior to sending an unacknowledged bolus,
        // an archive record stamped in an earlier minute cannot belong to this command.
        if let sent = op.pumpTime, op.acceptedAt == nil,
           floor(record.date.timeIntervalSince1970 / 60) < floor(sent.timeIntervalSince1970 / 60) {
            return false
        }
        return op.kind == .bolus && op.sentAt != nil && record.extendedRequestedSteps == 0 &&
            op.parameters.requestedSteps == record.requestedSteps && !op.bolusVersion.contains(record.key) &&
            abs(record.date.timeIntervalSince(op.pumpTime ?? op.createdAt)) <= 120
    }

    private static func matches(_ record: PumpTempBasalEvidence, operation op: PumpOperation) -> Bool {
        let sent = op.pumpTime ?? op.createdAt
        if op.acceptedAt == nil, [.uncertain, .unconfirmed, .notExecuted].contains(op.phase),
           floor(record.startDate.timeIntervalSince1970 / 60) < floor(sent.timeIntervalSince1970 / 60) { return false }
        if let bound = op.unconfirmedStartBefore, record.startDate >= bound || (!record.active && record.actualEndDate == nil) { return false }
        return op.kind == .tempBasal && op.sentAt != nil && record.rateSteps != nil &&
            op.parameters.rateSteps == record.rateSteps && op.parameters.durationSeconds == record.plannedDuration &&
            !op.tempBasalVersion.contains(record.key) && abs(record.startDate.timeIntervalSince(sent)) <= 120
    }

    private static func operationPumpMinute(_ op: PumpOperation) -> TimeInterval {
        floor((op.pumpTime ?? op.sentAt ?? op.createdAt).timeIntervalSince1970 / 60)
    }

    private static func isSupersededNotExecutedBolus(at olderIndex: Int, for record: PumpBolusEvidence,
                                                     in snapshot: PumpStoreSnapshot) -> Bool {
        let older = snapshot.operations[olderIndex]
        guard older.phase == .notExecuted, let settledAt = older.completedAt else { return false }
        let key = record.key
        let recordMinute = floor(record.date.timeIntervalSince1970 / 60)
        return snapshot.operations.indices.contains { newerIndex in
            guard newerIndex > olderIndex else { return false }
            let newer = snapshot.operations[newerIndex]
            guard newer.kind == .bolus, newer.sentAt != nil,
                  (newer.sentAt ?? newer.createdAt) >= settledAt else { return false }
            if newer.historyKey == key { return true }
            guard operationPumpMinute(newer) <= recordMinute else { return false }
            return newer.historyKey == nil &&
                (!newer.phase.isTerminal || (newer.counterConfirmedDay != nil && (newer.confirmedSteps ?? 0) <= record.deliveredSteps)) &&
                clockCompatible(newer, in: snapshot) &&
                matches(record, operation: newer)
        }
    }

    private static func isSupersededNotExecutedTempBasal(at olderIndex: Int, for record: PumpTempBasalEvidence,
                                                         in snapshot: PumpStoreSnapshot) -> Bool {
        let older = snapshot.operations[olderIndex]
        guard older.phase == .notExecuted, let settledAt = older.completedAt else { return false }
        let key = record.key
        return snapshot.operations.indices.contains { newerIndex in
            guard newerIndex > olderIndex else { return false }
            let newer = snapshot.operations[newerIndex]
            guard newer.kind == .tempBasal, newer.sentAt != nil,
                  (newer.sentAt ?? newer.createdAt) >= settledAt else { return false }
            if newer.historyKey == key { return true }
            return newer.historyKey == nil &&
                !newer.phase.isTerminal &&
                clockCompatible(newer, in: snapshot) &&
                matches(record, operation: newer)
        }
    }

    private static func ingest(_ incoming: PumpBolusEvidence, receivedAt: Date, excluding: Set<String>, into candidate: inout PumpStoreSnapshot) {
        var record = incoming
        let key = record.key
        let oldIndex = candidate.boluses.firstIndex { $0.key == key }
        let oldRecord = oldIndex.map { candidate.boluses[$0] }
        if let oldIndex {
            let old = candidate.boluses[oldIndex]
            if let oldEpoch = candidate.historyEpochs["bolus:\(key)"], oldEpoch != candidate.clockEpoch,
               old.deliveredSteps != record.deliveredSteps || old.extendedDeliveredSteps != record.extendedDeliveredSteps {
                if !candidate.ambiguousBoluses.contains(record) { candidate.ambiguousBoluses.append(record) }
                issue(&candidate, .init(kind: .ambiguousIdentity, key: key, date: receivedAt,
                    detail: WalnutLocalized("После изменения часов запись с тем же временем содержит другой объём. Требуется сверка.")))
                return
            }
            if record.deliveredSteps < old.deliveredSteps || record.extendedDeliveredSteps < old.extendedDeliveredSteps {
                if !candidate.ambiguousBoluses.contains(record) { candidate.ambiguousBoluses.append(record) }
                issue(&candidate, .init(kind: .regressedDelivery, key: key, date: record.date,
                    detail: WalnutLocalized("Новая запись содержит меньший доставленный объём. Обе версии сохранены.")))
                return
            }
            if old.finality != .unknown && record.finality == .unknown {
                record = .init(rawClockKey: record.rawClockKey, date: record.date, requestedSteps: record.requestedSteps,
                    deliveredSteps: record.deliveredSteps, extendedRequestedSteps: record.extendedRequestedSteps,
                    extendedDeliveredSteps: record.extendedDeliveredSteps, finality: old.finality)
            }
            candidate.boluses[oldIndex] = record
        } else { candidate.boluses.append(record) }
        var candidates = candidate.operations.indices.filter { index in
            let op = candidate.operations[index]
            if let bound = op.historyKey { return op.kind == .bolus && bound == key }
            // A late factual record also binds to an operation already proven
            // not executed: the same command identity, never a duplicate event.
            return (!op.phase.isTerminal || op.phase == .notExecuted ||
                    (op.counterConfirmedDay != nil && (op.confirmedSteps ?? 0) <= record.deliveredSteps)) &&
                !excluding.contains(op.id) && clockCompatible(op, in: candidate) && matches(record, operation: op)
        }
        if candidates.count > 1 {
            let recordMinute = floor(record.date.timeIntervalSince1970 / 60)
            let preFiltered = candidates
            // A retry sent in a strictly later pump minute after an earlier operation settled
            // cannot claim an archive record stamped in the earlier operation's minute.
            candidates = preFiltered.filter { idx in
                let current = candidate.operations[idx]
                guard current.historyKey != key, operationPumpMinute(current) > recordMinute else { return true }
                let sentAt = current.sentAt ?? current.createdAt
                return !preFiltered.contains { olderIdx in
                    guard olderIdx < idx else { return false }
                    let older = candidate.operations[olderIdx]
                    guard operationPumpMinute(older) <= recordMinute,
                          let settledAt = older.completedAt else { return false }
                    return sentAt >= settledAt
                }
            }
        }
        if candidates.count > 1 {
            let recordMinute = floor(record.date.timeIntervalSince1970 / 60)
            let allCandidates = candidates
            candidates = allCandidates.filter { olderIndex in
                let older = candidate.operations[olderIndex]
                guard older.phase == .notExecuted, let settledAt = older.completedAt else { return true }
                return !allCandidates.contains { newerIndex in
                    guard newerIndex > olderIndex else { return false }
                    let newer = candidate.operations[newerIndex]
                    guard operationPumpMinute(newer) <= recordMinute else { return false }
                    return (!newer.phase.isTerminal || newer.historyKey == key || newer.counterConfirmedDay != nil) &&
                        (newer.sentAt ?? newer.createdAt) >= settledAt
                }
            }
        }
        var ambiguousCounterEventID: String?
        if candidates.count > 1 {
            let counterConfirmed = candidates.filter {
                candidate.operations[$0].counterConfirmedDay != nil && (candidate.operations[$0].confirmedSteps ?? 0) > 0
            }
            if counterConfirmed.count == 1 {
                let idx = counterConfirmed[0]
                ambiguousCounterEventID = "apex:\(candidate.deviceID):op:\(candidate.operations[idx].id)"
                candidate.operations[idx].counterConfirmedDay = nil
            }
            issue(&candidate, .init(kind: .ambiguousOperation, key: key, date: record.date,
                detail: WalnutLocalized("Запись может относиться к нескольким командам. Требуется сверка.")))
            candidates = []
        }
        let local = candidates.first
        let priorPhase = local.map { candidate.operations[$0].phase }
        let counterAssignedBefore = local.map { candidate.operations[$0].counterConfirmedDay != nil } ?? false
        let hadSyntheticCompletion = priorPhase == .notExecuted || counterAssignedBefore
        let wasAutoResolved = local.map {
            let prior = candidate.operations[$0]
            return [.notExecuted, .uncertain].contains(prior.phase) ||
                (prior.counterConfirmedDay != nil && prior.confirmedSteps != record.deliveredSteps)
        } ?? false
        if let local {
            candidate.operations[local].historyKey = key
            candidate.operations[local].counterConfirmedDay = nil
            candidate.historyIssues.removeAll { $0.kind == .ambiguousOperation && $0.key == candidate.operations[local].id }
            if hadSyntheticCompletion {
                candidate.operations[local].completedAt = nil
                candidate.operations[local].confirmedSteps = nil
            }
        }
        let identity = "bolus:\(key)"
        let id = candidate.historyEventIDs[identity] ?? local.map { "apex:\(candidate.deviceID):op:\(candidate.operations[$0].id)" }
            ?? ambiguousCounterEventID
            ?? "apex:\(candidate.deviceID):bolus:\(candidate.clockEpoch):\(key)"
        candidate.historyEventIDs[identity] = id
        candidate.historyEpochs[identity] = candidate.historyEpochs[identity] ?? candidate.clockEpoch
        let hasExtended = record.extendedRequestedSteps != 0 || record.extendedDeliveredSteps != 0
        if hasExtended {
            let changedExtended = oldRecord.map { record.extendedDeliveredSteps != $0.extendedDeliveredSteps || record.finality != $0.finality } ?? true
            issue(&candidate, .init(kind: .extendedTimingUnknown, key: key, date: changedExtended ? receivedAt : record.date,
                detail: WalnutLocalized("Продлённый объём сохранён; в записи отсутствует длительность его подачи.")))
        }
        let exceeds = record.deliveredSteps > record.requestedSteps || record.extendedDeliveredSteps > record.extendedRequestedSteps
        if exceeds {
            issue(&candidate, .init(kind: .deliveryExceededRequest, key: key, date: record.date,
                detail: WalnutLocalized("Помпа зарегистрировала объём больше запрошенного.")))
        }
        // A filled immediate-only request has no remaining programmed amount. A partial record
        // needs terminal evidence (completion/cancel); equality does not resolve an extended bolus.
        let operation = local.map { candidate.operations[$0] }
        let observedCompletionAt = operation?.completedAt
        let previous = candidate.events.first { $0.id == id }
        let terminalEvidence = record.finality != .unknown || observedCompletionAt != nil
        let delivered = max(record.deliveredSteps, operation?.observedSteps ?? 0, previous?.deliveredSteps ?? 0)
        let progressAhead = delivered > record.deliveredSteps
        if progressAhead {
            issue(&candidate, .init(kind: .progressAheadOfHistory, key: key, date: receivedAt,
                detail: WalnutLocalized("Прогресс помпы больше объёма в истории. Ожидается обновлённая запись.")))
            if let local {
                if hadSyntheticCompletion {
                    candidate.operations[local].completedAt = nil
                    candidate.operations[local].confirmedSteps = nil
                }
                candidate.operations[local].phase = .uncertain
            }
        } else { candidate.historyIssues.removeAll { $0.key == key && $0.kind == .progressAheadOfHistory } }
        let final = !progressAhead && (terminalEvidence || record.deliveredSteps >= record.requestedSteps)
        if final {
            candidate.historyIssues.removeAll { $0.key == key && $0.kind == .bolusEndUnknown }
        } else {
            let increased = oldRecord.map { incoming.deliveredSteps > $0.deliveredSteps } ?? false
            issue(&candidate, .init(kind: .bolusEndUnknown, key: key, date: increased ? receivedAt : record.date,
                detail: WalnutLocalized("В истории записана часть болюса; окончания или отмены пока нет.")))
        }
        let start = operation?.sentAt ?? record.date
        let end = final ? (previous.flatMap { $0.isMutable ? nil : $0.endDate } ?? observedCompletionAt ?? record.date) : record.date
        if progressAhead, var previous {
            previous.deliveredSteps = delivered
            upsert(previous, in: &candidate, expected: local != nil && !exceeds && !wasAutoResolved)
        } else if record.requestedSteps != 0 || delivered != 0 {
            var event = PumpEvent(id: id, kind: .bolus, startDate: start, endDate: max(start, end),
                valueSteps: record.requestedSteps, deliveredSteps: delivered, isMutable: !final,
                automatic: operation?.automatic ?? previous?.automatic ?? false)
            event.counterAssigned = record.counterAssigned
            upsert(event, in: &candidate, expected: local != nil && !exceeds && !wasAutoResolved)
        }
        if let local {
            if final {
                if wasAutoResolved { candidate.decisionRevision += 1 }
                candidate.operations[local].phase = .confirmed
                candidate.operations[local].confirmedSteps = record.deliveredSteps
                candidate.operations[local].completedAt = observedCompletionAt ?? receivedAt
                candidate.operations[local].failureReason = nil
            } else if hadSyntheticCompletion {
                candidate.decisionRevision += 1
                candidate.operations[local].completedAt = nil
                candidate.operations[local].confirmedSteps = nil
                candidate.operations[local].phase = .uncertain
            } else if candidate.operations[local].phase != .uncertain {
                candidate.operations[local].phase = .awaitingHistory
            }
        }
    }

    private static func upsert(_ source: PumpEvent, in candidate: inout PumpStoreSnapshot, expected: Bool,
                               unissuedProjection: Bool = false) {
        var event = source
        let existingIndex = candidate.events.firstIndex { $0.id == event.id }
        // A known interval from the daily counter supersedes each overlapping
        // ordered projection, including later updates of the same stable ID.
        if event.kind == .tempBasal, event.measuredBasalRate == nil,
           let first = candidate.events.filter({ $0.measuredBasalRate != nil && $0.startDate < event.endDate &&
               $0.endDate > event.startDate }).min(by: { $0.startDate < $1.startDate }) {
            event.endDate = max(event.startDate, first.startDate)
            event.deliveredSteps = event.startDate == event.endDate ? 0 : nil
            event.isMutable = false
        }
        if let index = existingIndex {
            event.isExternalUploadSuppressed = candidate.events[index].isExternalUploadSuppressed == true ||
                event.isExternalUploadSuppressed == true
            event.revision = candidate.events[index].revision
            guard candidate.events[index] != event else { return }
            event.revision += 1; candidate.events[index] = event
        } else {
            event.revision = 1; candidate.events.append(event)
        }
        candidate.outbox.removeAll { $0.event.id == event.id }
        if !(event.kind == .tempBasal && event.measuredBasalRate == nil && event.startDate == event.endDate && (existingIndex == nil || unissuedProjection)) {
            candidate.outbox.append(.init(event: event))
        }
        if !expected { candidate.decisionRevision += 1 }
        candidate.lastReconciledAt = nil
    }
    private static func issue(_ candidate: inout PumpStoreSnapshot, _ issue: PumpHistoryIssue) {
        if let index = candidate.historyIssues.firstIndex(where: { $0.kind == issue.kind && $0.key == issue.key }) {
            if issue.date > candidate.historyIssues[index].date {
                candidate.historyIssues[index] = issue; candidate.decisionRevision += 1
                candidate.lastReconciledAt = nil
            }
        } else {
            candidate.historyIssues.append(issue); candidate.decisionRevision += 1
            candidate.lastReconciledAt = nil
        }
    }
    /// Finalizes `:basal-continued:` projections that can no longer be measured by the next
    /// daily counter read (multi-day gap, ended temp basal, or anchor already past `startDate`)
    /// without deleting the event or fabricating delivered volume across an unmeasured span.
    @discardableResult
    private static func settleUnmeasuredContinuedBasalProjections(_ picture: inout PumpStoreSnapshot) -> Bool {
        let anchorMinute: Date? = picture.exactBasalAnchor.map {
            Date(timeIntervalSince1970: floor($0.capturedAt.timeIntervalSince1970 / 60) * 60)
        }
        let maxMeasuredEnd = picture.events.lazy.filter { $0.measuredBasalRate != nil }.map(\.endDate).max()
        let pumpHorizon = [picture.lastTempBasalPumpDate, anchorMinute, maxMeasuredEnd].compactMap { $0 }.max()
        let ambiguousKeys = Set(picture.ambiguousTempBasals.map(\.key))
        var changed = false

        let candidates = picture.events.filter {
            $0.kind == .tempBasal && $0.measuredBasalRate == nil && $0.deliveredSteps == nil &&
                $0.isMutable && $0.id.contains(":basal-continued:")
        }
        for event in candidates {
            // While exactBasal is enabled and the anchor is missing or has not yet moved past
            // `event.startDate`, the next counter read can still measure the interval.
            let measurableLater = picture.exactBasalEnabled && (anchorMinute == nil || anchorMinute! <= event.startDate)
            if measurableLater { continue }
            guard let horizon = pumpHorizon, horizon > event.startDate else { continue }
            var resolvedEnd = event.endDate
            let matches = picture.tempBasals.filter { record in
                !record.active && record.startDate <= event.startDate &&
                    abs(record.startDate.addingTimeInterval(record.plannedDuration).timeIntervalSince(event.endDate)) < 1 &&
                    record.rateSteps == event.valueSteps
            }
            // The same rate and planned end can be reused. A proven cancellation
            // before a later program began cannot bound that program's continuation.
            // A replacement starting exactly at the split is not its owner.
            // Preserve a lone minute-rounded start in older snapshots.
            let prior = matches.filter { $0.startDate < event.startDate }
            let possibleOwners = (prior.isEmpty ? matches : prior).filter { earlier in
                guard matches.count > 1, earlier.finality != .completed,
                      let end = earlier.orderedTerminalEnd ?? earlier.actualEndDate else { return true }
                return !matches.contains { later in
                    later.startDate > earlier.startDate && later.startDate < event.startDate &&
                        end <= later.startDate && !ambiguousKeys.contains(later.key)
                }
            }
            let matching = possibleOwners.count == 1
                ? possibleOwners.first(where: { !ambiguousKeys.contains($0.key) }) : nil
            if let matching, matching.finality != .completed {
                if let knownEnd = matching.orderedTerminalEnd ?? matching.actualEndDate ?? matching.estimatedEndDate,
                   knownEnd < resolvedEnd {
                    resolvedEnd = max(event.startDate, knownEnd)
                }
            }
            if horizon < event.endDate {
                let covering = picture.tempBasals.filter {
                    $0.active && $0.startDate <= event.startDate &&
                        $0.startDate.addingTimeInterval($0.plannedDuration) > event.startDate
                }
                if let active = covering.first {
                    // A continuation comes from a program that started strictly before the split.
                    // Only a proven end and a distinct replacement at the split can override live coverage.
                    guard resolvedEnd == event.startDate, matches.count == 1, let matching,
                          matching.startDate < event.startDate, covering.count == 1,
                          active.startDate == event.startDate, active.key != matching.key,
                          !ambiguousKeys.contains(active.key),
                          !picture.historyIssues.contains(where: {
                              $0.kind == .ambiguousIdentity && ($0.key == active.key || $0.key == matching.key)
                          }),
                          let oldEpoch = picture.historyEpochs["tbr:\(matching.key)"],
                          let newEpoch = picture.historyEpochs["tbr:\(active.key)"],
                          oldEpoch == newEpoch || (oldEpoch < newEpoch && newEpoch == picture.clockEpoch &&
                              picture.clockRunningBasal?.key == active.key) else { continue }
                }
            }
            if let successor = picture.tempBasals.filter({ next in
                next.startDate > event.startDate && next.startDate < resolvedEnd &&
                    next.key != matching?.key &&
                    (next.active || next.actualEndDate != nil) &&
                    picture.historyEpochs["tbr:\(next.key)"] == picture.clockEpoch &&
                    !ambiguousKeys.contains(next.key)
            }).min(by: { $0.startDate < $1.startDate }) {
                resolvedEnd = max(event.startDate, successor.startDate)
            }

            var settled = event
            settled.endDate = resolvedEnd
            settled.deliveredSteps = (settled.startDate == settled.endDate) ? 0 : nil
            settled.isMutable = false
            Self.upsert(settled, in: &picture, expected: false)
            changed = true
        }
        return changed
    }

    private static func updateReconciliation(_ candidate: inout PumpStoreSnapshot) {
        if candidate.activeCounterMismatches.isEmpty, candidate.counterMismatch == nil, let readAt = candidate.lastHistoryReadAt,
           candidate.outbox.isEmpty && !candidate.hasBlockingPendingOperation &&
            !candidate.hasUncertainDelivery && candidate.activeHistoryIssues(at: readAt).isEmpty {
            candidate.lastReconciledAt = candidate.lastHistoryReadAt
        } else { candidate.lastReconciledAt = nil }
    }
    private func change(_ id: String, _ update: (inout PumpOperation) throws -> Void) throws {
        try mutate {
            guard let index = $0.operations.firstIndex(where: { $0.id == id }) else { throw PumpStoreError.missingOperation }
            try update(&$0.operations[index])
        }
    }
    /// Reconcile one pump picture under the journal lock and persist its facts together.
    public func reconcilePicture(_ reconcile: () throws -> Void) throws {
        try locked {
            guard !poisoned else { throw PumpStoreError.poisoned }
            let nested = reconcilingPicture
            let previous = value
            reconcilingPicture = true
            defer { reconcilingPicture = nested }
            do {
                try reconcile()
                if !nested, value != previous { try write(value) }
            } catch {
                value = previous
                throw error
            }
        }
    }

    public func finishPicture(at date: Date) throws {
        try mutate { picture in
            picture.lastHistoryReadAt = date
            Self.compactRetainedHistory(&picture, at: date)
            Self.updateReconciliation(&picture)
        }
    }

    private static let historyRetentionHorizon: TimeInterval = 95 * 86_400
    private static let maxRetainedEvents = 6_000
    private static let maxRetainedOperations = 4_000
    private static let minimumRetainedTempBasals = 64

    /// Even shared versions consume logical entries in the codec's 8 Mi-key budget.
    /// Once pump and host agree on a final delivery, its historyKey is the durable
    /// identity. Its pre-send key lists no longer participate in reconciliation.
    private static func compactSettledBaselines(_ picture: inout PumpStoreSnapshot) {
        guard picture.operations.count > minimumRetainedTempBasals else { return }
        // A rolling retention window can replace both ends of a list on every
        // read. Neither codec can share those checkpoints. Leave half of the
        // 24 MiB envelope payload for the rest of the journal and new commands.
        func checkpointBytes(_ list: PumpKeyVersion, after previous: PumpKeyVersion?) -> Int {
            if let previous, list === previous || list.parent === previous { return 0 }
            return list.utf8Bytes + 3 * list.count
        }
        var entries = 0, bytes = 0
        var previousBolus: PumpKeyVersion?, previousBasal: PumpKeyVersion?
        for op in picture.operations {
            entries += op.bolusVersion.count + op.tempBasalVersion.count
            bytes += checkpointBytes(op.bolusVersion, after: previousBolus)
            bytes += checkpointBytes(op.tempBasalVersion, after: previousBasal)
            previousBolus = op.bolusVersion
            previousBasal = op.tempBasalVersion
        }
        let checkpointPressure = bytes >= 12 * 1024 * 1024
        guard entries >= 6 * 1024 * 1024 || checkpointPressure else { return }
        let queued = Set(picture.outbox.map { $0.event.id })
        let published = Set(picture.events.compactMap { event in
            event.kind == .tempBasal && !event.isMutable && !queued.contains(event.id) ? event.id : nil
        })
        let ambiguous = Set(picture.ambiguousTempBasals.map(\.key))
        let settled = Set(picture.tempBasals.compactMap { row -> String? in
            guard !row.active, row.actualEndDate != nil, row.finality != .unknown,
                  !ambiguous.contains(row.key), row.key != picture.clockRunningBasal?.key,
                  let id = picture.historyEventIDs["tbr:\(row.key)"], published.contains(id) else { return nil }
            return row.key
        })
        let bolusEvents = Dictionary(grouping: picture.events.filter {
            $0.kind == .bolus && !$0.isMutable && !queued.contains($0.id)
        }, by: \.id)
        let ambiguousBoluses = Set(picture.ambiguousBoluses.map(\.key))
        let settledBoluses = Dictionary(grouping: picture.boluses, by: \.key).compactMapValues { rows -> Int? in
            guard rows.count == 1, let row = rows.first, row.finality != .unknown,
                  !ambiguousBoluses.contains(row.key), row.counterAssigned != true,
                  row.extendedRequestedSteps == 0, row.extendedDeliveredSteps == 0,
                  let id = picture.historyEventIDs["bolus:\(row.key)"],
                  let events = bolusEvents[id], events.count == 1, let event = events.first,
                  event.valueSteps == row.requestedSteps, event.deliveredSteps == row.deliveredSteps
            else { return nil }
            return row.deliveredSteps
        }
        // A literal with neither a common prefix nor a common suffix already
        // costs a full checkpoint in both codecs, even across a single operation.
        func independent(_ keys: PumpKeyVersion, after prior: PumpKeyVersion?) -> Bool {
            keys.parent == nil && prior?.parent == nil &&
                keys.stored.first != prior?.stored.first && keys.stored.last != prior?.stored.last
        }
        func addedBytes(_ keys: PumpKeyVersion, after prior: PumpKeyVersion) -> Int {
            // If either codec might share keys, charge a full replacement,
            // including the worst case for JSON escaping.
            independent(keys, after: prior) ? 0 : 6 * keys.utf8Bytes + 3 * keys.count
        }
        // A rolling basal window may be independent while the bolus keys
        // are shared (or vice versa). Both codecs track the lists separately.
        func savesCheckpointSpace(_ version: KeyPath<PumpOperation, PumpKeyVersion>,
                                  from first: Int, before end: Int) -> Bool {
            guard checkpointPressure else { return false }
            let last = picture.operations[end - 1][keyPath: version]
            let next = picture.operations[end][keyPath: version]
            var cost = addedBytes(next, after: last)
            for i in first..<end {
                let keys = picture.operations[i][keyPath: version]
                let prior = i > 0 ? picture.operations[i - 1][keyPath: version] : nil
                if independent(keys, after: prior) { cost -= keys.utf8Bytes }
                if cost < 0 { return true }
            }
            return false
        }
        var start: Int?
        let limit = picture.operations.count - minimumRetainedTempBasals
        for i in 0...limit {
            let op = picture.operations[i]
            let canCompact: Bool
            switch op.kind {
            case .tempBasal:
                canCompact = op.historyKey.map(settled.contains) == true
            case .cancelTempBasal:
                canCompact = op.parameters.targetTempBasalKey.map(settled.contains) == true
            case .bolus:
                canCompact = op.counterConfirmedDay == nil && op.confirmedSteps != nil &&
                    op.historyKey.flatMap { settledBoluses[$0] } == op.confirmedSteps
            case .suspend, .resume, .profile, .clock, .limits, .cancelBolus:
                // These controls never match a bolus or TBR archive row by baseline.
                // Keep an unacknowledged transition intact, even after confirmation.
                canCompact = !queued.contains("apex:\(picture.deviceID):op:\(op.id)")
            }
            if i < limit, op.phase == .confirmed, canCompact {
                if start == nil { start = i }
                continue
            }
            if let first = start {
                let fullRun = i - first >= PumpKeyVersion.checkpointInterval
                let dropBasal = fullRun || savesCheckpointSpace(\.tempBasalVersion, from: first, before: i)
                let dropBolus = fullRun || savesCheckpointSpace(\.bolusVersion, from: first, before: i)
                for index in first..<i {
                    if dropBasal { picture.operations[index].baselineTempBasalKeys = [] }
                    if dropBolus { picture.operations[index].baselineBolusKeys = [] }
                }
            }
            start = nil
        }
    }

    /// Prunes superseded zero-duration `:basal-continued:` projections and terminal history
    /// strictly older than the 95-day retention horizon (preserving every entry referenced by
    /// outbox, pending operations, `bolusCells`, `historyEventIDs`, and recent TBR history).
    private static func compactRetainedHistory(_ candidate: inout PumpStoreSnapshot, at referenceDate: Date) {
        let outboxIDs = Set(candidate.outbox.map { $0.event.id })
        let deadProjectionCutoff = referenceDate.addingTimeInterval(-max(candidate.insulinActionDuration * 2, 86_400))

        // 1. Always drop superseded zero-duration `:basal-continued:` projections older than max(2*DIA, 24h).
        candidate.events.removeAll { event in
            event.kind == .tempBasal &&
                event.measuredBasalRate == nil &&
                event.id.contains(":basal-continued:") &&
                !event.isMutable &&
                event.startDate == event.endDate &&
                (event.deliveredSteps ?? 0) == 0 &&
                event.endDate < deadProjectionCutoff &&
                !outboxIDs.contains(event.id)
        }

        // Keeping just the outbox event would orphan its operation ID. A repeated
        // read could then republish the same delivery under a new archive ID.
        func queued(_ identity: String) -> Bool {
            candidate.historyEventIDs[identity].map(outboxIDs.contains) == true
        }
        let retentionCutoff = referenceDate.addingTimeInterval(-historyRetentionHorizon)
        let pressureEventCutoff = referenceDate.addingTimeInterval(-max(14 * 86_400, candidate.insulinActionDuration * 4))
        let eventCutoff = candidate.events.count > maxRetainedEvents ? max(retentionCutoff, pressureEventCutoff) : retentionCutoff
        let opCutoff = candidate.operations.count > maxRetainedOperations ? max(retentionCutoff, pressureEventCutoff) : retentionCutoff

        // 2. Prune terminal temp basal archive rows older than retention cutoff beyond the last 64 terminal entries.
        let ambiguousTBRKeys = Set(candidate.ambiguousTempBasals.map(\.key))
        let runningTBRKey = candidate.clockRunningBasal?.key
        let terminalTBRIndices = candidate.tempBasals.indices.filter { idx in
            let row = candidate.tempBasals[idx]
            return !row.active && row.actualEndDate != nil && row.finality != .unknown &&
                !ambiguousTBRKeys.contains(row.key) && row.key != runningTBRKey
        }
        let protectedTerminalTBRKeys = Set(terminalTBRIndices.suffix(minimumRetainedTempBasals).map { candidate.tempBasals[$0].key })
        let removedTBRKeys = Set(candidate.tempBasals.compactMap { row -> String? in
            guard !row.active, let end = row.actualEndDate, row.finality != .unknown,
                  !ambiguousTBRKeys.contains(row.key), row.key != runningTBRKey,
                  !protectedTerminalTBRKeys.contains(row.key),
                  end < retentionCutoff, !queued("tbr:\(row.key)") else { return nil }
            return row.key
        })
        if !removedTBRKeys.isEmpty {
            candidate.tempBasals.removeAll { removedTBRKeys.contains($0.key) }
            for key in removedTBRKeys {
                let identity = "tbr:\(key)"
                candidate.historyEventIDs.removeValue(forKey: identity)
                candidate.historyEpochs.removeValue(forKey: identity)
            }
        }

        // 3. Prune finalized bolus archive rows older than 95 days that are no longer in `bolusCells`.
        // Never prune when `bolusCells == nil` (legacy snapshot prior to first full bolus read).
        if let bolusCells = candidate.bolusCells {
            let liveBolusCellKeys = Set(bolusCells.map(\.record.key))
            let ambiguousBolusKeys = Set(candidate.ambiguousBoluses.map(\.key))
            let removedBolusKeys = Set(candidate.boluses.compactMap { row -> String? in
                guard row.finality != .unknown, row.date < retentionCutoff,
                      !liveBolusCellKeys.contains(row.key),
                      !ambiguousBolusKeys.contains(row.key), !queued("bolus:\(row.key)") else { return nil }
                return row.key
            })
            if !removedBolusKeys.isEmpty {
                candidate.boluses.removeAll { removedBolusKeys.contains($0.key) }
                for key in removedBolusKeys {
                    let identity = "bolus:\(key)"
                    candidate.historyEventIDs.removeValue(forKey: identity)
                    candidate.historyEpochs.removeValue(forKey: identity)
                }
            }
        }

        // 4. Prune old basal coverage spans.
        candidate.basalCoverage.removeAll { $0.endDate < retentionCutoff }

        // 5. Build the protected event ID set from outbox + all remaining history mappings + service records.
        var protectedEventIDs = outboxIDs
        for (identity, eventID) in candidate.historyEventIDs {
            if identity.hasPrefix("service:") || identity.hasPrefix("bolus:") || identity.hasPrefix("tbr:") {
                protectedEventIDs.insert(eventID)
            }
        }
        // A counter-confirmed bolus has no archive mapping yet. A late record
        // must update its existing event revision under the same operation ID.
        for op in candidate.operations where op.counterConfirmedDay != nil {
            protectedEventIDs.insert("apex:\(candidate.deviceID):op:\(op.id)")
        }
        candidate.events.removeAll { event in
            !event.isMutable &&
                event.endDate < eventCutoff &&
                !protectedEventIDs.contains(event.id)
        }

        // 6. Prune old terminal operations not linked to retained archive records or other operations.
        let retainedHistoryKeys = Set(candidate.boluses.map(\.key)).union(candidate.tempBasals.map(\.key))
        var targetOpIDs = Set<String>()
        for op in candidate.operations {
            if let target = op.targetOperationID { targetOpIDs.insert(target) }
        }
        let oldCount = candidate.operations.count
        candidate.operations.removeAll { op in
            guard op.phase.isTerminal, op.counterConfirmedDay == nil else { return false }
            let stamp = op.completedAt ?? op.sentAt ?? op.createdAt
            guard stamp < opCutoff else { return false }
            if targetOpIDs.contains(op.id) { return false }
            if let key = op.historyKey, retainedHistoryKeys.contains(key) { return false }
            return true
        }
        if candidate.operations.count != oldCount, !candidate.operations.isEmpty {
            // Break versioned parent links only where pruning severed the chain so old nodes
            // are freed and `PumpVersionedJournal` encoding remains valid in O(N) time.
            if candidate.operations[0].bolusVersion.parent != nil {
                candidate.operations[0].baselineBolusKeys = candidate.operations[0].baselineBolusKeys
            }
            if candidate.operations[0].tempBasalVersion.parent != nil {
                candidate.operations[0].baselineTempBasalKeys = candidate.operations[0].baselineTempBasalKeys
            }
            for idx in 1..<candidate.operations.count {
                if let p = candidate.operations[idx].bolusVersion.parent, p !== candidate.operations[idx - 1].bolusVersion {
                    candidate.operations[idx].baselineBolusKeys = candidate.operations[idx].baselineBolusKeys
                    candidate.operations[idx].bolusVersion = candidate.operations[idx].bolusVersion.sharing(after: candidate.operations[idx - 1].bolusVersion)
                }
                if let p = candidate.operations[idx].tempBasalVersion.parent, p !== candidate.operations[idx - 1].tempBasalVersion {
                    candidate.operations[idx].baselineTempBasalKeys = candidate.operations[idx].baselineTempBasalKeys
                    candidate.operations[idx].tempBasalVersion = candidate.operations[idx].tempBasalVersion.sharing(after: candidate.operations[idx - 1].tempBasalVersion)
                }
            }
        }
    }

    private func mutate(_ update: (inout PumpStoreSnapshot) throws -> Void) throws {
        try locked {
            guard !poisoned else { throw PumpStoreError.poisoned }
            var candidate = value
            try update(&candidate)
            candidate.revision += 1
            guard Self.valid(candidate) else { throw PumpStoreError.invalidEvidence }
            if !reconcilingPicture { try write(candidate) }
            value = candidate
        }
    }

    private func write(_ candidate: PumpStoreSnapshot) throws {
        let parent = file.deletingLastPathComponent()
        let temp = parent.appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString).tmp")
        var renamed = false
        do {
            try faultInjector?(.beforeWrite)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            let data = try PumpStoreCodec.encode(candidate)
            guard data.count <= 32 * 1024 * 1024 else { throw PumpStoreError.unavailable(WalnutLocalized("журнал слишком велик")) }
            guard FileManager.default.createFile(atPath: temp.path, contents: nil,
                                                  attributes: [.posixPermissions: 0o600]) else {
                throw PumpStoreError.unavailable(WalnutLocalized("не удалось создать временный файл"))
            }
            let handle = try FileHandle(forWritingTo: temp)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
                #if canImport(Darwin)
                if fcntl(handle.fileDescriptor, F_FULLFSYNC) != 0 && errno != ENOTSUP && errno != EINVAL {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                #endif
                try handle.close()
            } catch { try? handle.close(); throw error }
            try faultInjector?(.afterFileSync)
            guard rename(temp.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            renamed = true
            try faultInjector?(.afterRename)
            let descriptor = open(parent.path, O_RDONLY)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { _ = close(descriptor) }
            guard fsync(descriptor) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try faultInjector?(.afterDirectorySync)
        } catch {
            if renamed { poisoned = true }
            try? FileManager.default.removeItem(at: temp)
            if let error = error as? PumpStoreError { throw error }
            throw PumpStoreError.unavailable(String(describing: error))
        }
    }

    private static func validParameters(_ p: PumpOperationParameters, kind: PumpOperationKind) -> Bool {
        guard (0...65535).contains(p.requestedSteps), p.rateSteps.map({ (0...65535).contains($0) }) ?? true,
              p.durationSeconds.map({ $0.isFinite && $0 >= 0 }) ?? true,
              p.profileSteps.map({ $0.count == 48 && $0.allSatisfy { (0...65535).contains($0) } }) ?? true,
              p.profileIndex.map({ (0...7).contains($0) }) ?? true else { return false }
        switch kind {
        case .bolus: return p.requestedSteps > 0
        case .tempBasal: return p.rateSteps != nil && (p.durationSeconds ?? 0) > 0
        case .profile: return p.profileSteps != nil
        case .clock: return p.clockDate != nil
        default: return true
        }
    }
    private static func validBolus(_ r: PumpBolusEvidence) -> Bool {
        !r.rawClockKey.isEmpty && r.rawClockKey.count <= 128 && r.date.timeIntervalSince1970.isFinite &&
        [r.requestedSteps,r.deliveredSteps,r.extendedRequestedSteps,r.extendedDeliveredSteps].allSatisfy { (0...65535).contains($0) }
    }
    private static func validTempBasal(_ r: PumpTempBasalEvidence) -> Bool {
        !r.rawClockKey.isEmpty && r.rawClockKey.count <= 128 && r.plannedDuration.isFinite && r.plannedDuration > 0 &&
        r.startDate.timeIntervalSince1970.isFinite && (r.rateSteps != nil || r.percent != nil) &&
        (r.rateSteps.map({ (0...65535).contains($0) }) ?? true) &&
        (r.percent.map({ (0...65535).contains($0) }) ?? true) &&
        (0...65535).contains(r.deliveredSteps) && ((r.orderedTerminalEnd ?? r.actualEndDate).map({ $0 >= r.startDate }) ?? true) &&
        (r.orderedTerminalEnd == nil || (r.terminalStartClock != nil && r.actualEndDate != nil))
    }
    private static func validEvent(_ e: PumpEvent) -> Bool {
        !e.id.isEmpty && e.startDate.timeIntervalSince1970.isFinite && e.endDate.timeIntervalSince1970.isFinite &&
        e.endDate >= e.startDate && e.valueSteps >= 0 && (e.deliveredSteps ?? 0) >= 0 && e.revision >= 0
    }
    private static func valid(_ s: PumpStoreSnapshot) -> Bool {
        guard s.schemaVersion == 1, !s.deviceID.isEmpty, s.revision >= 0, s.decisionRevision >= 0,
              s.insulinActionDuration.isFinite, s.insulinActionDuration > 0,
              Set(s.operations.map(\.id)).count == s.operations.count,
              s.boluses.allSatisfy(validBolus), s.ambiguousBoluses.allSatisfy(validBolus),
              s.tempBasals.allSatisfy(validTempBasal), s.ambiguousTempBasals.allSatisfy(validTempBasal),
              s.expectedProfileSteps.map({ $0.count == 48 && $0.allSatisfy { (0...65535).contains($0) } }) ?? true,
              s.lastProfileReadback.map({ $0.count == 48 && $0.allSatisfy { (0...65535).contains($0) } }) ?? true,
              TimeZone(identifier: s.timeZoneIdentifier) != nil else { return false }
        var eventByID = [String: PumpEvent](minimumCapacity: s.events.count)
        for event in s.events {
            guard validEvent(event), eventByID.updateValue(event, forKey: event.id) == nil else { return false }
        }
        var outboxIDs = Set<String>()
        outboxIDs.reserveCapacity(s.outbox.count)
        for pending in s.outbox {
            guard outboxIDs.insert(pending.event.id).inserted,
                  eventByID[pending.event.id] == pending.event else { return false }
        }
        for op in s.operations {
            guard !op.id.isEmpty, validParameters(op.parameters, kind: op.kind),
                  op.observedSteps.map({ (0...65535).contains($0) }) ?? true,
                  op.confirmedSteps.map({ (0...65535).contains($0) }) ?? true,
                  op.preSendVerifiedBolusDay.map({ $0.timeIntervalSince1970.isFinite }) ?? true,
                  op.preflightActiveTempBasalKey.map({ !$0.isEmpty && $0.count <= 256 }) ?? true else { return false }
            if op.counterConfirmedDay != nil,
               op.kind != .bolus || op.phase != .confirmed || op.historyKey != nil || op.confirmedSteps == nil {
                return false
            }
            if op.phase == .unconfirmed,
               op.kind != .tempBasal || op.acceptedAt != nil || op.confirmedSteps != nil ||
               op.historyKey != nil || op.unconfirmedStartBefore == nil { return false }
            if op.phase == .prepared || op.phase == .notSent {
                if op.sentAt != nil { return false }
            } else if op.phase != .rejected && op.sentAt == nil { return false }
        }
        return true
    }
}
