// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import WalnutProtocol
import WalnutState
import Foundation
import HealthKit
import LoopKit

extension WalnutPumpManager {
    func settleClockReadback(_ observation: WalnutReadResult) throws {
        let store = try requireStore()
        if let clockWrite = store.snapshot.pendingOperations.first(where: { $0.kind == .clock && $0.sentAt != nil }) {
            guard isClockHistoryRead(observation), let zoneID = clockWrite.parameters.clockTimeZone else {
                throw WalnutConnectionError.readbackMismatch
            }
            let measuredAt = observation.inactiveTempBasalStatusConfirmedAt ?? observation.readAt
            switch assessClockWriteReadback(observation, operation: clockWrite) {
            case .changed:
                try store.confirmClockWrite(clockWrite.id, timeZoneIdentifier: zoneID, at: measuredAt,
                    postStatus: observation.status, activeRegister: observation.activeTempBasal, terminal: observation.finishedTempBasal)
            case .unchanged:
                try store.confirmClockWriteDidNotApply(clockWrite.id, at: measuredAt)
            case .indeterminate:
                // Decoding the archive in an unknown epoch can move doses.
                throw WalnutConnectionError.readbackMismatch
            }
        }
    }

    @discardableResult
    func ingest(_ observation: WalnutReadResult, operationID: String? = nil, heartbeat: Bool = false) throws -> Bool {
        let store = try requireStore()
        try settleClockReadback(observation)
        let zone = pumpTimeZone
        let completed = Set(observation.readRequestsCompleted)
        var bolusesSettled = true
        if heartbeat {
            try store.reconcilePicture {
                if completed.contains(WalnutReadRequest.profiles.rawValue),
                   let active = observation.profiles.first(where: { $0.index == observation.status.activeProfileIndex }) {
                    try store.recordProfileReadback(steps: active.rates.map(steps), at: observation.readAt)
                }
                try ingestBolusHistory(observation, updateHistoryReadAt: false)
            }
            do {
                guard let anchor = observation.dailyCounterAnchor else { throw PumpStoreError.invalidEvidence }
                try store.settleDailyBoluses(anchor, completeAt: observation.readAt, deferExactBasal: true,
                                             quietBolusStatus: observation.quietBolusStatus)
            } catch let mismatch as PumpCounterMismatch {
                try store.recordCounterMismatch(mismatch)
                bolusesSettled = false
            } catch PumpStoreError.invalidEvidence {
                bolusesSettled = false
            }
            if store.snapshot.counterMismatch != nil ||
               store.snapshot.historyIssues.contains(where: { $0.kind == .counterMismatch }) {
                bolusesSettled = false
            }
        } else {
            try store.reconcilePicture {
                if completed.contains(WalnutReadRequest.profiles.rawValue),
                   let active = observation.profiles.first(where: { $0.index == observation.status.activeProfileIndex }) {
                    try store.recordProfileReadback(steps: active.rates.map(steps), at: observation.readAt)
                }
                try ingestBolusHistory(observation, updateHistoryReadAt: false)
            }
        }
        // A conflicting TBR readback must block commands, but independently decoded
        // boluses still have to reach Trio and its IOB calculation.
        if !observation.status.tempBasalActive, let active = observation.activeTempBasal,
           completed.contains(WalnutReadRequest.activeTempBasal.rawValue) {
            let completionProven = observation.finishedTempBasal.map {
                active.matchesFinishedProgram($0) && $0.endClock.date(in: zone) != nil
            } ?? false
            if !completionProven {
                try reconcileReadbackOfKnownTempBasal(observation)
                throw PumpStoreError.invalidEvidence
            }
        }
        let journal = store.snapshot
        let bound = journal.clockRunningBasal
        let rawArchive = try observation.tempBasals.filter { $0.durationMinutes > 0 }.map { record in
            guard let date = store.snapshot.date(of: record.pumpClock, readAt: observation.readAt) else { throw WalnutProtocolError.invalidDate }
            return PumpTempBasalEvidence(rawClockKey: stamp(record.pumpClock), startDate: date,
                plannedDuration: Double(record.durationMinutes) * 60, rateSteps: record.rate.map(steps),
                percent: record.percent, deliveredSteps: steps(record.deliveredUnits))
        }
        let groupedArchive = Dictionary(grouping: rawArchive, by: \.key)
        var archive: [PumpTempBasalEvidence] = []
        var seenDuplicatedKeys = Set<String>()
        for row in rawArchive {
            let hasMatchingPendingTempBasal = journal.pendingOperations.contains { (op: PumpOperation) -> Bool in
                guard op.kind == .tempBasal, op.sentAt != nil else { return false }
                if op.baselineTempBasalKeys.contains(row.key) { return false }
                guard op.parameters.rateSteps == row.rateSteps,
                      op.parameters.durationSeconds == row.plannedDuration else { return false }
                let ref = op.pumpTime ?? op.sentAt ?? op.createdAt
                return abs(row.startDate.timeIntervalSince(ref)) <= 180
            }
            if let group = groupedArchive[row.key], group.count > 1,
               !hasMatchingPendingTempBasal,
               group.contains(where: { $0.deliveredSteps == 0 }),
               group.filter({ $0.deliveredSteps > 0 }).count <= 1,
               group.allSatisfy({
                   !$0.active &&
                       $0.rawClockKey == row.rawClockKey &&
                       $0.startDate == row.startDate &&
                       $0.plannedDuration == row.plannedDuration &&
                       $0.rateSteps == row.rateSteps &&
                       $0.percent == row.percent
               }),
               journal.operations.filter({ $0.kind == .tempBasal && $0.sentAt != nil && $0.historyKey == row.key }).count <= 1 {
                if seenDuplicatedKeys.insert(row.key).inserted,
                   let winner = group.max(by: { $0.deliveredSteps < $1.deliveredSteps }) {
                    archive.append(winner)
                }
            } else {
                archive.append(row)
            }
        }
        if Set(archive.map(\.key)).count != archive.count {
            try store.ingestTempBasals(archive, receivedAt: observation.readAt)
            throw PumpStoreError.invalidEvidence
        }
        var tbrs = Dictionary(uniqueKeysWithValues: archive.map { ($0.key, $0) })
        if observation.status.tempBasalActive, !observation.status.suspended,
           let active = observation.activeTempBasal, active.durationMinutes > 0,
           let date = store.snapshot.date(of: active.actualStartClock ?? active.pumpClock, readAt: observation.readAt) {
            let kept = bound.flatMap { binding in
                binding.matches(active, status: observation.status) ? journal.tempBasals.first { $0.active && $0.key == binding.key } : nil
            }
            let value = PumpTempBasalEvidence(rawClockKey: kept?.rawClockKey ?? stamp(active.actualStartClock ?? active.pumpClock), startDate: kept?.startDate ?? date,
                plannedDuration: Double(active.durationMinutes) * 60, rateSteps: active.rate.map(steps),
                percent: active.percent, deliveredSteps: steps(active.deliveredUnits), active: true)
            tbrs[value.key] = value
        }
        if observation.quietBolusStatus, !observation.status.suspended, observation.activeTempBasal == nil,
           !journal.tempBasals.contains(where: { $0.active && $0.key == bound?.key }),
           let startClock = observation.status.runningTempBasalStart,
           let start = store.snapshot.date(of: startClock, readAt: observation.readAt) {
            let duration = Double(observation.status.tempBasalDurationMinutes * 60)
            let status = observation.status
            guard status.tempBasalMode == 1 || (status.tempBasalMode == 0 &&
                  status.tempBasalRate.rounded() == status.tempBasalRate) else { throw PumpStoreError.invalidEvidence }
            let rate: Int? = status.tempBasalMode == 1 ? steps(status.tempBasalRate) : nil
            let percent: Int? = status.tempBasalMode == 0 ? Int(status.tempBasalRate) : nil
            // 0x00 truncates the inferred start to :00. A neighbouring
            // minute can be a new program with identical parameters.
            func inStatusMinute(_ date: Date) -> Bool { (0..<60).contains(date.timeIntervalSince(start)) }
            let alreadyEndedByFinished: Bool = {
                guard let finished = observation.finishedTempBasal,
                      [1, 2, 3].contains(finished.resultCode),
                      Double(finished.durationMinutes * 60) == duration,
                      finished.rate.map(steps) == rate, finished.percent == percent,
                      let fStart = store.snapshot.date(of: finished.actualStartClock ?? finished.pumpClock, readAt: observation.readAt) else { return false }
                return inStatusMinute(fStart)
            }()
            let alreadyEndedInJournal = store.snapshot.tempBasals.contains {
                !$0.active && $0.actualEndDate != nil && $0.rateSteps == rate && $0.percent == percent &&
                    $0.plannedDuration == duration && inStatusMinute($0.startDate)
            }
            if !alreadyEndedByFinished && !alreadyEndedInJournal {
                let matching = store.snapshot.tempBasals.filter { $0.active && $0.rateSteps == rate && $0.percent == percent &&
                    $0.plannedDuration == duration && inStatusMinute($0.startDate) }
                guard matching.count <= 1 else { throw PumpStoreError.invalidEvidence }
                var order = matching.first ?? PumpTempBasalEvidence(rawClockKey: stamp(startClock), startDate: start,
                    plannedDuration: duration, rateSteps: rate, percent: percent, active: true)
                if matching.isEmpty { order.progressMeasured = false }
                tbrs[order.key] = order
            }
        }
        let terminal = terminalTempBasalEvidence(observation, journal: store.snapshot)
        if let terminal, terminal.deliveredSteps >= (tbrs[terminal.key]?.deliveredSteps ?? 0) {
            tbrs[terminal.key] = terminal
        }
        let supersededBySameMinuteLiveProgram: Bool = {
            guard !observation.status.suspended, observation.status.tempBasalActive,
                  let live = observation.activeTempBasal, let finished = observation.finishedTempBasal,
                  [1, 2, 3].contains(finished.resultCode), finished.durationMinutes > 0,
                  finished.endClock.date(in: zone) != nil else { return false }
            return (live.actualStartClock ?? live.pumpClock) == (finished.actualStartClock ?? finished.pumpClock) &&
                live.durationMinutes == finished.durationMinutes &&
                live.rate == finished.rate && live.percent == finished.percent
        }()
        let terminalMismatch = observation.finishedTempBasal != nil && !supersededBySameMinuteLiveProgram &&
            (terminal == nil || terminal.map { tbrs[$0.key] != $0 } == true)
        if terminalMismatch {
            try store.ingestTempBasals(Array(tbrs.values), receivedAt: observation.readAt)
            throw PumpStoreError.invalidEvidence
        }
        try store.reconcilePicture {
            try store.ingestTempBasals(Array(tbrs.values), receivedAt: observation.readAt)
            let operation = operationID.flatMap { store.operation($0) }
                ?? store.snapshot.pendingOperations.last(where: {
                    $0.kind == (observation.status.suspended ? .suspend : .resume) &&
                    $0.acceptedAt != nil && !$0.phase.isTerminal
                })
            let knownTransition = operation.flatMap { op -> PumpOperation? in
                guard op.kind == (observation.status.suspended ? .suspend : .resume),
                      op.acceptedAt != nil, !op.phase.isTerminal else { return nil }
                return op
            }
            try store.observeBasalState(suspended: observation.status.suspended,
                rateSteps: observation.status.suspended ? nil : steps(observation.status.scheduledBasalRate), at: observation.readAt,
                transitionDate: knownTransition?.acceptedAt, confirming: knownTransition?.id)
            for record in observation.refills where record.isPrime || record.isRefill {
                guard let date = store.snapshot.date(of: record.pumpClock, readAt: observation.readAt) else { continue }
                let identity = "service:\(stamp(record.pumpClock)):\(record.kind):\(steps(record.units))"
                let legacy = store.snapshot.events.filter {
                    $0.kind == (record.isPrime ? .prime : .rewind) && $0.id.hasSuffix(":\(identity)")
                }
                let id = store.snapshot.historyEventIDs[identity]
                    ?? (legacy.count == 1 ? legacy[0].id : nil)
                    ?? "apex:\(instanceID.uuidString):\(identity)"
                try store.publish(PumpEvent(id: id,
                    kind: record.isPrime ? .prime : .rewind, startDate: date, endDate: date,
                    valueSteps: steps(record.units), deliveredSteps: 0), expected: false, historyIdentity: identity)
            }
            // A new observation can settle a previously sent configuration command without retransmission.
            for op in store.snapshot.pendingOperations where op.phase == .uncertain {
                switch op.kind {
                case .profile:
                    if let expected = op.parameters.profileSteps,
                       op.parameters.profileIndex.map({ $0 == observation.status.activeProfileIndex }) ?? true,
                       observation.profiles.first(where: { $0.index == observation.status.activeProfileIndex })?.rates.map(steps) == expected { try store.confirm(op.id) }
                case .cancelBolus:
                    if let target = op.targetOperationID, store.operation(target)?.phase.isTerminal == true { try store.confirm(op.id) }
                case .cancelTempBasal:
                    if readConfirmsTempBasalCancellation(observation, journal: store.snapshot, sentAt: op.sentAt,
                                                         requireTerminalEvidenceForHistory: op.acceptedAt == nil) {
                        try store.resolveUncertainCancelTempBasal(op.id, inactiveConfirmed: true,
                            quietBolusStatus: observation.quietBolusStatus, at: observation.readAt)
                    }
                case .suspend: if observation.status.suspended { try store.confirm(op.id) }
                case .resume: if !observation.status.suspended { try store.confirm(op.id) }
                default: break
                }
            }
            if observation.interruptedRead == nil, completed.contains(WalnutReadRequest.status.rawValue),
               (completed.contains(WalnutReadRequest.finishedTempBasal.rawValue) || observation.quietBolusStatus),
               let clock = observation.status.pumpClock.date(in: zone),
               !observation.status.tempBasalActive || observation.status.suspended || tbrs.values.contains(where: { $0.active }) {
                let active = tbrs.values.first(where: { $0.active })
                try store.reconcileTempBasalStatus(activeKey: active?.key, at: observation.readAt, pumpDate: clock)
            }
            if bolusesSettled,
               store.snapshot.pendingOperations.contains(where: \.awaitsTempBasalStart),
               observation.interruptedRead == nil,
               observation.quietBolusStatus,
               observation.status.tempBasalActive,
               !observation.status.suspended,
               !observation.status.locked,
               observation.status.alarmCodes.isEmpty,
               readIsComplete(observation),
               [WalnutReadRequest.status, .activeTempBasal, .finishedTempBasal, .tempBasals, .dailyStatistics]
                   .allSatisfy({ completed.contains($0.rawValue) }),
               let active = observation.activeTempBasal,
               active.durationMinutes > 0,
               observation.status.tempBasalDurationMinutes == active.durationMinutes,
               observation.finishedTempBasal.map({ active.matchesFinishedProgram($0) }) != true,
               let pumpClock = observation.status.pumpClock.date(in: zone) {
                let statusAgrees: Bool
                if observation.status.tempBasalMode == 1 {
                    statusAgrees = active.percent == nil && active.rate.map(steps) == steps(observation.status.tempBasalRate)
                } else if observation.status.tempBasalMode == 0, let pct = active.percent {
                    statusAgrees = active.rate == nil &&
                        (Double(pct) == observation.status.tempBasalRate || Double(pct) / 40 == observation.status.tempBasalRate)
                } else {
                    statusAgrees = false
                }
                let rawKey = stamp(active.actualStartClock ?? active.pumpClock)
                let boundKey = bound.flatMap { $0.matches(active, status: observation.status) ? $0.key : nil }
                if statusAgrees,
                   let activeEvidence = tbrs.values.first(where: {
                       $0.active &&
                           ($0.rawClockKey == rawKey || $0.key == boundKey) &&
                           $0.plannedDuration == Double(active.durationMinutes * 60) &&
                           $0.rateSteps == active.rate.map(steps) &&
                           $0.percent == active.percent
                   }) {
                    try store.settlePreexistingActiveTempBasal(active: activeEvidence, at: observation.readAt, pumpDate: pumpClock)
                }
            }
            if heartbeat, bolusesSettled, store.snapshot.pendingOperations.contains(where: { $0.awaitsTempBasalStart }),
               let terminal, let finished = observation.finishedTempBasal,
               stamp(finished.actualStartClock ?? finished.pumpClock) == (terminal.terminalStartClock.map(stamp) ?? terminal.rawClockKey),
               journal.tempBasals.contains(where: { $0.key == terminal.key && ($0.actualEndDate == nil || $0 == terminal) }),
               let clock = quietInactivePumpDate(observation) {
                var previousOff: (at: Date, pumpDate: Date)?
                if let previous = lastHeartbeatPicture, previous.finishedTempBasal == observation.finishedTempBasal,
                   let previousClock = quietInactivePumpDate(previous) {
                    previousOff = (previous.readAt, previousClock)
                }
                try store.settleInactiveTempBasal(terminal: terminal, retained: observation.activeTempBasal != nil,
                    previousOff: previousOff,
                    archiveChecked: completed.contains(WalnutReadRequest.tempBasals.rawValue),
                    at: observation.readAt, pumpDate: clock)
            }
            if heartbeat, bolusesSettled {
                if let anchor = observation.dailyCounterAnchor { try store.closeExactBasalPeriod(anchor) }
                try store.finishPicture(at: observation.readAt)
            }
        }
        if !heartbeat { locked { storedSnapshot = merge(observation, previous: storedSnapshot) } }
        return bolusesSettled
    }

    private func quietInactivePumpDate(_ read: WalnutReadResult) -> Date? {
        let completed = Set(read.readRequestsCompleted)
        guard read.quietBolusStatus, !read.status.tempBasalActive, !read.status.suspended, !read.status.locked,
              read.status.alarmCodes.isEmpty, readIsComplete(read),
              [.status, .finishedTempBasal, .dailyStatistics].allSatisfy({ (request: WalnutReadRequest) in completed.contains(request.rawValue) }) else { return nil }
        if read.readRequestsPlanned?.contains(WalnutReadRequest.activeTempBasal.rawValue) == true {
            guard completed.contains(WalnutReadRequest.activeTempBasal.rawValue) else { return nil }
        }
        if let active = read.activeTempBasal {
            guard completed.contains(WalnutReadRequest.activeTempBasal.rawValue),
                  let terminal = read.finishedTempBasal,
                  active.matchesFinishedProgram(terminal) else { return nil }
        }
        return read.status.pumpClock.date(in: pumpTimeZone)
    }

    func terminalTempBasalEvidence(_ observation: WalnutReadResult,
                                           journal: PumpStoreSnapshot) -> PumpTempBasalEvidence? {
        guard let record = observation.finishedTempBasal, [1, 2, 3].contains(record.resultCode),
              record.durationMinutes > 0,
              let end = journal.date(of: record.endClock, readAt: observation.readAt) else { return nil }
        let actual = record.actualStartClock ?? record.pumpClock
        let clockKeys = Set([stamp(record.pumpClock), stamp(actual)])
        let bound = journal.clockRunningBasal
        let carried = bound.flatMap { $0.matches(record) ? $0 : nil }
        let duration = Double(record.durationMinutes) * 60
        let rate = record.rate.map(steps)
        let physicalKey = stamp(actual)
        guard let physicalStart = journal.date(of: actual, readAt: observation.readAt, notAfter: end) else { return nil }
        if let live = observation.activeTempBasal, (live.actualStartClock ?? live.pumpClock) == actual,
           live.durationMinutes == record.durationMinutes, live.rate == record.rate, live.percent == record.percent,
           (!observation.status.suspended && observation.status.tempBasalActive) || live.deliveredUnits > record.deliveredUnits { return nil }
        let exactPrior = journal.tempBasals.filter { row in
            guard row.plannedDuration == duration, row.rateSteps == rate, row.percent == record.percent else { return false }
            if row.key == bound?.key { return row.key == carried?.key }
            if let verifiedStart = row.terminalStartClock { return verifiedStart == actual }
            return clockKeys.contains(row.rawClockKey) ||
                row.progressMeasured == false && (0..<60).contains(physicalStart.timeIntervalSince(row.startDate))
        }
        // Keep an existing identity and never merge two already-stored rows,
        // except when an exact-clock row coexists with an inactive unmeasured :00 status shadow.
        let resolvedPrior: PumpTempBasalEvidence?
        if exactPrior.count == 1 {
            resolvedPrior = exactPrior[0]
        } else if exactPrior.isEmpty {
            resolvedPrior = nil
        } else {
            let exactClockRows = exactPrior.filter { clockKeys.contains($0.rawClockKey) }
            let shadowsOnly = exactPrior.filter { !clockKeys.contains($0.rawClockKey) }
                .allSatisfy { !$0.active && $0.progressMeasured == false && $0.actualEndDate == nil }
            guard exactClockRows.count == 1, shadowsOnly else { return nil }
            resolvedPrior = exactClockRows[0]
        }
        let prior = resolvedPrior
        let archive = observation.tempBasals.filter {
            clockKeys.contains(stamp($0.pumpClock)) && $0.durationMinutes == record.durationMinutes &&
                $0.rate == record.rate && $0.percent == record.percent
        }
        let reported = steps(record.deliveredUnits)
        var amount = reported
        // Apex 4.12 can omit the last step from the cancellation register.
        // Resolve it before comparing with prior evidence, including replays
        // of the same cancellation on heartbeats that omit the archive.
        if record.resultCode == 2, carried == nil,
           prior == nil || prior?.rawClockKey == physicalKey {
            let positives = archive.filter { $0.deliveredUnits > 0 }
            if positives.count == 1, let row = positives.first, row.pumpClock == actual,
               steps(row.deliveredUnits) == reported + 1 {
                amount = reported + 1
            }
            if let prior, prior.actualEndDate == end, prior.finality == .cancelled,
               prior.deliveredSteps == reported + 1 {
                amount = prior.deliveredSteps
            }
        }
        guard !archive.contains(where: { steps($0.deliveredUnits) > amount }) else { return nil }
        if prior == nil, actual != record.pumpClock, !archive.contains(where: {
            $0.pumpClock == actual && steps($0.deliveredUnits) == amount
        }) { return nil }
        let start = prior?.startDate ?? physicalStart
        let finality: PumpHistoryFinality = record.resultCode == 1 ? .completed : .cancelled
        if let prior, prior.terminalStartClock != nil {
            return prior.actualEndDate == end && prior.deliveredSteps == amount && prior.finality == finality ? prior : nil
        }
        let orderedEnd = carried?.orderedClockAdjustment.map { end.addingTimeInterval($0) }
        guard (orderedEnd ?? end) >= start, amount >= (prior?.deliveredSteps ?? 0),
              carried != nil || end >= physicalStart else { return nil }
        if let prior, let epoch = journal.historyEpochs["tbr:\(prior.key)"], epoch != journal.clockEpoch {
            // The old record may still be the last completed program after a clock write.
            // Only reuse an already verified exact observation from the previous epoch.
            return prior.actualEndDate == end && prior.deliveredSteps == steps(record.deliveredUnits) &&
                prior.finality == finality ? prior : nil
        }
        var evidence = PumpTempBasalEvidence(rawClockKey: prior?.rawClockKey ?? physicalKey, startDate: start, plannedDuration: duration,
            rateSteps: rate, percent: record.percent, deliveredSteps: amount,
            actualEndDate: end, finality: finality)
        if carried != nil {
            evidence.terminalStartClock = actual
            evidence.orderedTerminalEnd = orderedEnd
        }
        return evidence
    }

    func reconcileReadbackOfKnownTempBasal(_ observation: WalnutReadResult) throws {
        guard observation.readRequestsCompleted.contains(WalnutReadRequest.finishedTempBasal.rawValue) else { return }
        let store = try requireStore()
        let journal = store.snapshot
        guard let terminal = terminalTempBasalEvidence(observation, journal: journal),
              journal.tempBasals.contains(where: {
                  $0.key == terminal.key && $0.actualEndDate == nil
              }) else { return }
        try store.ingestTempBasals([terminal], receivedAt: observation.readAt)
    }

    func ingestBolusHistory(_ observation: WalnutReadResult, updateHistoryReadAt: Bool = true) throws {
        let store = try requireStore()
        let completed = Set(observation.readRequestsCompleted)
        if let full = observation.fullBoluses, observation.fullBolusHistoryComplete,
           completed.contains(WalnutReadRequest.fullBoluses.rawValue) {
            try store.ingestBolusJournal(full, full: true, declaredCount: observation.fullBolusRecordCount,
                anchor: observation.dailyCounterAnchor, reservoirSteps: steps(observation.status.reservoirUnits),
                at: observation.readAt, updateHistoryReadAt: updateHistoryReadAt)
        } else if completed.contains(WalnutReadRequest.boluses.rawValue),
                  observation.boluses.count == min(WalnutReadRequest.boluses.maximumRecords, observation.bolusRecordCount) {
            try store.ingestBolusJournal(observation.boluses, full: observation.boluses.count == observation.bolusRecordCount,
                declaredCount: observation.bolusRecordCount, anchor: observation.dailyCounterAnchor,
                reservoirSteps: steps(observation.status.reservoirUnits),
                at: observation.readAt, updateHistoryReadAt: updateHistoryReadAt)
        }
    }

    func readIsComplete(_ observation: WalnutReadResult, acceptsConfirmedInactiveStatus: Bool = false) -> Bool {
        guard observation.interruptedRead == nil, observation.dailyCounterAnchor != nil else { return false }
        let completed = Set(observation.readRequestsCompleted)
        var planned = Set(observation.readRequestsPlanned ?? WalnutReadRequest.requests(for: observation.version).map(\.rawValue))
        if observation.confirmsInactiveTempBasal { planned.remove(WalnutReadRequest.activeTempBasal.rawValue) }
        planned.subtract([WalnutReadRequest.alarms.rawValue, WalnutReadRequest.refills.rawValue])
        return [WalnutReadRequest.status, .version, .dailyStatistics].allSatisfy { planned.contains($0.rawValue) } &&
            planned.isSubset(of: completed) &&
            (!planned.contains(WalnutReadRequest.fullBoluses.rawValue) ||
                observation.fullBoluses != nil && observation.fullBolusHistoryComplete)

    }

    func readContainsControlState(_ observation: WalnutReadResult) -> Bool {
        observation.missingDeliveryStateRequests.isEmpty &&
            observation.profiles.filter { $0.index == observation.status.activeProfileIndex }.count == 1 &&
            (!observation.status.tempBasalActive || observation.status.suspended || (observation.activeTempBasal?.durationMinutes ?? 0) > 0 ||
                observation.quietBolusStatus && observation.status.runningTempBasalStart != nil)
    }

    func readConfirmsTempBasalCancellation(_ observation: WalnutReadResult, journal: PumpStoreSnapshot,
                                          sentAt: Date?,
                                          requireTerminalEvidenceForHistory: Bool = false) -> Bool {
        guard let sentAt, observation.readAt >= sentAt else { return false }
        guard !observation.status.tempBasalActive,
              observation.readRequestsCompleted.contains(WalnutReadRequest.status.rawValue),
              observation.readRequestsCompleted.contains(WalnutReadRequest.finishedTempBasal.rawValue) else {
            return false
        }
        if let active = observation.activeTempBasal {
            return observation.finishedTempBasal.map {
                active.matchesFinishedProgram($0) && $0.endClock.date(in: pumpTimeZone) != nil
            } ?? false
        }
        if let finished = observation.finishedTempBasal {
            return finished.endClock.date(in: pumpTimeZone) != nil
        }
        if !requireTerminalEvidenceForHistory { return true }
        return observation.readRequestsCompleted.contains(WalnutReadRequest.tempBasals.rawValue) &&
            observation.tempBasalRecordCount == 0 && journal.tempBasals.isEmpty
    }

    func merge(_ read: WalnutReadResult, previous: WalnutReadResult?) -> WalnutReadResult {
        guard let previous else { return read }
        let completed = Set(read.readRequestsCompleted)
        func has(_ request: WalnutReadRequest) -> Bool { completed.contains(request.rawValue) }
        var result = WalnutReadResult(version: read.version, status: read.status, statusV2: read.statusV2 ?? previous.statusV2,
            profiles: has(.profiles) || !read.profiles.isEmpty ? read.profiles : previous.profiles,
            boluses: has(.boluses) || !read.boluses.isEmpty ? read.boluses : previous.boluses,
            tempBasals: has(.tempBasals) || !read.tempBasals.isEmpty ? read.tempBasals : previous.tempBasals,
            issues: read.issues, readAt: read.readAt,
            bolusRecordCount: has(.boluses) ? read.bolusRecordCount : previous.bolusRecordCount,
            tempBasalRecordCount: has(.tempBasals) ? read.tempBasalRecordCount : previous.tempBasalRecordCount,
            fullBoluses: read.fullBoluses ?? previous.fullBoluses,
            fullBolusRecordCount: read.fullBolusRecordCount ?? previous.fullBolusRecordCount,
            fullBolusHistoryComplete: read.fullBoluses != nil ? read.fullBolusHistoryComplete : previous.fullBolusHistoryComplete,
            activeTempBasal: read.status.tempBasalActive && !has(.activeTempBasal) ? previous.activeTempBasal : read.activeTempBasal,
            finishedTempBasal: has(.finishedTempBasal) ? read.finishedTempBasal : previous.finishedTempBasal,
            alarms: has(.alarms) ? read.alarms : previous.alarms, refills: has(.refills) ? read.refills : previous.refills,
            readRequestsCompleted: read.readRequestsCompleted,
            readRequestsPlanned: read.readRequestsPlanned ?? previous.readRequestsPlanned,
            inactiveTempBasalStatusConfirmedAt: read.inactiveTempBasalStatusConfirmedAt)
        result.quietBolusStatus = read.quietBolusStatus
        result.dailyCounterAnchor = read.dailyCounterAnchor
        result.interruptedRead = read.interruptedRead
        return result
    }
    func steps(_ units: Double) -> Int { Int((units / 0.025).rounded()) }
    func stamp(_ clock: WalnutPumpClock) -> String { clock.rawStamp.map { String(format: "%02x", $0) }.joined() }
    func dose(for event: PumpEvent) -> DoseEntry {
        let type: DoseType
        switch event.kind {
        case .bolus: type = .bolus
        case .tempBasal: type = .tempBasal
        case .basal: type = .basal
        case .suspend: type = .suspend
        case .resume: type = .resume
        case .prime, .rewind: type = .bolus // Service events are exported without a dose below.
        }
        // Older snapshots can contain an ACK-only bolus. LoopKit otherwise substitutes the programmed amount.
        let delivered = event.deliveredSteps ?? (event.kind == .bolus && event.isMutable ? 0 : nil)
        return DoseEntry(type: type, startDate: event.startDate, endDate: event.endDate,
            value: event.measuredBasalRate ?? Double(event.valueSteps) / 40, unit: [.basal, .tempBasal].contains(event.kind) ? .unitsPerHour : .units,
            decisionId: nil, deliveredUnits: delivered.map { Double($0) / 40 }, insulinType: insulinType,
            automatic: event.automatic, isMutable: event.isMutable, wasProgrammedByPumpUI: !event.id.contains(":op:"))
    }
    func newPumpEvent(_ event: PumpEvent) -> NewPumpEvent {
        if event.kind == .prime || event.kind == .rewind {
            return NewPumpEvent(date: event.startDate, dose: nil, raw: Data(event.id.utf8),
                title: event.kind == .prime ? WalnutLocalized("Заполнение канюли") : WalnutLocalized("Заполнение резервуара"), type: event.kind == .prime ? .prime : .rewind)
        }
        let title: String
        switch event.kind {
        case .bolus: title = WalnutLocalized("Болюс")
        case .tempBasal: title = WalnutLocalized("Временный базал")
        case .basal: title = WalnutLocalized("Базал по профилю")
        case .suspend: title = WalnutLocalized("Остановка подачи")
        case .resume: title = WalnutLocalized("Возобновление подачи")
        case .rewind: title = WalnutLocalized("Заполнение резервуара")
        case .prime: title = WalnutLocalized("Заполнение канюли")
        }
        return NewPumpEvent(date: event.startDate, dose: dose(for: event), raw: Data(event.id.utf8),
                            title: WalnutPumpManager.localizedTitle + " · " + title)
    }
    func publishPendingEvents(requiring receipt: PumpEventReceipt? = nil,
                              completion: ((Error?) -> Void)? = nil) {
        lock.lock()
        if let completion {
            publicationCallbacks.append(WalnutPublicationWaiter(generation: generation,
                requiredReceipt: receipt, completion: completion))
        }
        if deactivated {
            let callbacks = publicationCallbacks
            publicationCallbacks.removeAll()
            lock.unlock()
            callbacks.forEach { $0.completion(WalnutConnectionError.cancelled) }
            return
        }
        if let storageError {
            let callbacks = publicationCallbacks
            publicationCallbacks.removeAll()
            lock.unlock()
            callbacks.forEach { $0.completion(storageError) }
            return
        }
        if historyPublishing { lock.unlock(); return }
        guard let store = pumpStore, let delegate = pumpManagerDelegate else {
            let callbacks = publicationCallbacks; publicationCallbacks.removeAll(); lock.unlock()
            callbacks.forEach { $0.completion(WalnutManagerError.message(WalnutLocalized("Trio ещё не подключено к журналу помпы."))) }
            return
        }
        // BaseDeviceDataManager sets pumpManagerDelegate BEFORE delegateQueue.
        // Starting publication on the default main queue during that window
        // causes dispatchPrecondition(.onQueue(processQueue)) to crash Trio.
        // Retain pending receipts and caller completions until Trio supplies
        // the actual process queue; the delegateQueue setter retries then.
        guard delegateQueueConfigured else { lock.unlock(); return }
        historyPublishing = true
        publicationGeneration = generation
        let batch = store.pendingEvents(), events = batch.map { newPumpEvent($0.event) }
        let journal = store.snapshot
        let readReceipt = storedSnapshot.map { WalnutPublishedReadReceipt(generation: generation, readAt: $0.readAt) }
        let reconciliation = !pictureReconciled || journal.hasBlockingPendingOperation || journal.hasUncertainDelivery || !store.activeHistoryIssues().isEmpty
            ? nil : journal.lastHistoryReadAt
        let hostQueue = callbackQueue
        lock.unlock()
        hostQueue.async { [weak self, weak delegate] in
            guard let self, let delegate, self.locked({ !self.deactivated }) else {
                self?.finishPublication(error: WalnutConnectionError.cancelled)
                return
            }
            delegate.pumpManager(self, hasNewPumpEvents: events, lastReconciliation: reconciliation, replacePendingEvents: false) { [weak self, weak delegate] error in
                guard let self else { return }
                var publicationError = error
                let isActive = self.locked { !self.deactivated }
                if error == nil, isActive {
                    do { try store.acknowledgeEvents(batch.map(\.receipt)) }
                    catch { publicationError = error; self.locked { self.storageError = error } }
                } else if error == nil {
                    publicationError = WalnutConnectionError.cancelled
                }
                if publicationError == nil, let readReceipt { self.recordPublishedRead(readReceipt) }
                if isActive, let read = self.snapshot {
                    self.delegateQueue.async { [weak self, weak delegate] in
                        guard let self, let delegate, self.locked({ !self.deactivated }) else { return }
                        delegate.pumpManager(self, didReadReservoirValue: read.status.reservoirUnits, at: read.readAt) { _ in }
                    }
                }
                self.finishPublication(error: publicationError)
            }
        }
    }
    func finishPublication(error: Error?) {
        lock.lock()
        historyPublishing = false
        let finishedGeneration = publicationGeneration ?? generation
        publicationGeneration = nil
        if let error { storedError = error.localizedDescription }
        let pendingReceipts = Set(pumpStore?.pendingEvents().map(\.receipt) ?? [])
        let current = publicationCallbacks.filter { $0.generation <= finishedGeneration }
        let deferred = current.filter { $0.requiredReceipt.map(pendingReceipts.contains) == true }
        let ready = current.filter { $0.requiredReceipt.map(pendingReceipts.contains) != true }
        let newer = publicationCallbacks.filter { $0.generation > finishedGeneration }
        let needsNext = error == nil && (!newer.isEmpty || !pendingReceipts.isEmpty)
        publicationCallbacks = needsNext ? newer + deferred : []
        let isActive = !deactivated
        if error != nil || !needsNext { publicationCallbacks = [] }
        lock.unlock()
        ready.forEach { $0.completion(error) }
        guard isActive else {
            (deferred + newer).forEach { $0.completion(WalnutConnectionError.cancelled) }
            return
        }
        if let error {
            deferred.forEach { $0.completion(error) }
            newer.forEach { $0.completion(WalnutManagerError.message(WalnutLocalized(
                "Trio ещё не подтвердило сохранение новой истории подачи."))) }
            notify(oldStatus: status, reportUnchangedStatus: false)
            return
        }
        if needsNext {
            publishPendingEvents()
        } else {
            deferred.forEach { $0.completion(nil) }
            newer.forEach { $0.completion(nil) }
        }
        // Publishing history to Trio is not pump contact.
        notify(oldStatus: status, reportUnchangedStatus: false)
    }
}

private extension WalnutActiveTempBasal {
    func matchesFinishedProgram(_ terminal: WalnutFinishedTempBasal) -> Bool {
        (actualStartClock ?? pumpClock) == (terminal.actualStartClock ?? terminal.pumpClock) &&
            durationMinutes == terminal.durationMinutes && rate == terminal.rate && percent == terminal.percent &&
            terminal.deliveredUnits >= deliveredUnits && [1, 2, 3].contains(terminal.resultCode)
    }
}
