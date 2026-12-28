// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import Foundation
import WalnutProtocol

public enum PumpOperationKind: String, Codable, Sendable {
    case bolus, cancelBolus, tempBasal, cancelTempBasal, suspend, resume, profile, clock, limits
    public var permitsRecovery: Bool {
        [.cancelBolus, .cancelTempBasal, .suspend, .profile, .clock, .limits].contains(self)
    }
}

public enum PumpOperationPhase: String, Codable, Sendable {
    case prepared, transmissionStarted, accepted, delivering, awaitingHistory, uncertain
    case confirmed, rejected, notSent
    /// A sent TBR start could not be confirmed. A later pump record can still identify it.
    case unconfirmed
    /// Terminal: pump reads proved the command never executed. The sentAt
    /// marker is preserved; the operation is never retried automatically.
    case notExecuted
    public var isTerminal: Bool { [.confirmed, .rejected, .notSent, .notExecuted, .unconfirmed].contains(self) }
}

/// Quantities are pump increments (0.025 U or 0.025 U/h), never rounded display values.
public struct PumpClockRunningBasal: Codable, Equatable, Sendable {
    public let key: String
    public let start: WalnutPumpClock
    public let rate: Double?
    public let percent: Int?
    public let duration: Int
    public let delivered: Double
    public internal(set) var orderedClockAdjustment: TimeInterval?

    public init(key: String, register: WalnutActiveTempBasal) {
        self.key = key; start = register.actualStartClock ?? register.pumpClock
        rate = register.rate; percent = register.percent
        duration = register.durationMinutes; delivered = register.deliveredUnits
    }

    public func matches(_ terminal: WalnutFinishedTempBasal) -> Bool {
        (terminal.actualStartClock ?? terminal.pumpClock) == start && terminal.rate == rate &&
            terminal.percent == percent && terminal.durationMinutes == duration && terminal.deliveredUnits >= delivered &&
            [1, 2, 3].contains(terminal.resultCode)
    }

    public func matches(_ register: WalnutActiveTempBasal?, status: WalnutStatus) -> Bool {
        guard status.tempBasalActive, let register, (register.actualStartClock ?? register.pumpClock) == start,
              register.rate == rate, register.percent == percent, register.durationMinutes == duration,
              register.deliveredUnits >= delivered, status.tempBasalDurationMinutes == duration else { return false }
        return status.tempBasalMode == 1 ? rate == status.tempBasalRate :
            status.tempBasalMode == 0 && percent.map(Double.init) == status.tempBasalRate
    }
}

public struct PumpOperationParameters: Codable, Equatable, Sendable {
    public var requestedSteps: Int
    public var rateSteps: Int?
    public var durationSeconds: TimeInterval?
    public var profileSteps: [Int]?
    public var profileIndex: Int?
    public var clockDate: Date?
    public var clockTimeZone: String?
    public var clockRunningBasal: PumpClockRunningBasal?
    public var targetTempBasalKey: String?
    public init(requestedSteps: Int = 0, rateSteps: Int? = nil, durationSeconds: TimeInterval? = nil,
                profileSteps: [Int]? = nil, profileIndex: Int? = nil, clockDate: Date? = nil, clockTimeZone: String? = nil,
                targetTempBasalKey: String? = nil) {
        self.requestedSteps = requestedSteps; self.rateSteps = rateSteps
        self.durationSeconds = durationSeconds; self.profileSteps = profileSteps; self.profileIndex = profileIndex
        self.clockDate = clockDate; self.clockTimeZone = clockTimeZone
        self.targetTempBasalKey = targetTempBasalKey
    }
}

public struct PumpOperation: Codable, Equatable, Sendable {
    public let id: String
    public let kind: PumpOperationKind
    public internal(set) var parameters: PumpOperationParameters
    public let createdAt: Date
    public var pumpTime: Date?
    @PumpBaselineKeys public var baselineBolusKeys: [String]
    @PumpBaselineKeys public internal(set) var baselineTempBasalKeys: [String]

    var bolusVersion: PumpKeyVersion {
        get { _baselineBolusKeys.version }
        set { _baselineBolusKeys.version = newValue }
    }
    var tempBasalVersion: PumpKeyVersion {
        get { _baselineTempBasalKeys.version }
        set { _baselineTempBasalKeys.version = newValue }
    }

    mutating func shareBaselines(after previous: PumpOperation?) {
        bolusVersion = bolusVersion.sharing(after: previous?.bolusVersion)
        tempBasalVersion = tempBasalVersion.sharing(after: previous?.tempBasalVersion)
    }

    public let targetOperationID: String?
    public let automatic: Bool?
    public var phase: PumpOperationPhase
    public var sentAt: Date?
    public var sessionGeneration: Int?
    public var acceptedAt: Date?
    public var observedSteps: Int?
    public var completedAt: Date?
    var counterConfirmedDay: Date?
    public var confirmedSteps: Int?
    public var historyKey: String?
    public var failureReason: String?
    /// Audit note written when an uncertain command is resolved without a
    /// matching history record (e.g. proven not executed). Survives a later
    /// confirmation so the auto-resolution stays traceable.
    public var resolutionNote: String? = nil
    /// Pump clock epoch at preparation. A clock change after the command makes
    /// pump-record timestamps incomparable with the command time. Optional:
    /// journals written before this field carry nil.
    public var clockEpoch: Int? = nil
    /// A release applies only to the current dosing block. The command outcome
    /// remains unknown until factual pump history confirms it.
    public var dosingBlockReleasedAt: Date? = nil
    /// The finished TBR observed with V1 OFF in this START's preflight.
    public internal(set) var preflightInactiveTempBasalKey: String?
    /// The active TBR observed with V1 ON and 0x0A in this START's preflight.
    public internal(set) var preflightActiveTempBasalKey: String? = nil
    /// Exclusive pump-minute bound for a late record to belong to this unconfirmed START.
    public internal(set) var unconfirmedStartBefore: Date?
    /// Verified daily counter day captured before this bolus was sent so an early empty read cannot erase it.
    public internal(set) var preSendVerifiedBolusDay: Date? = nil
    public var awaitsTempBasalStart: Bool {
        kind == .tempBasal && phase == .uncertain && sentAt != nil && acceptedAt == nil &&
            historyKey == nil && observedSteps == nil && confirmedSteps == nil && completedAt == nil
    }
    public var latestPossibleStartAt: Date? = nil
    public var latestPossibleEndAt: Date? = nil
    public var latestPossibleSendAt: Date? = nil
}

public enum PumpEventKind: String, Codable, Sendable {
    case bolus, tempBasal, basal, suspend, resume, rewind, prime
}

/// The ID remains unchanged when a mutable observation becomes final.
public struct PumpEvent: Codable, Equatable, Sendable {
    public let id: String
    public var revision: Int
    public var kind: PumpEventKind
    public var startDate: Date
    public var endDate: Date
    public var valueSteps: Int
    public var deliveredSteps: Int?
    public var isMutable: Bool
    public var automatic: Bool
    public var counterAssigned: Bool?
    public var measuredBasalRate: Double?
    public var isExternalUploadSuppressed: Bool?
    public init(id: String, revision: Int = 0, kind: PumpEventKind, startDate: Date, endDate: Date,
                valueSteps: Int, deliveredSteps: Int? = nil, isMutable: Bool = false, automatic: Bool = false,
                isExternalUploadSuppressed: Bool = false) {
        self.id = id; self.revision = revision; self.kind = kind
        self.startDate = startDate; self.endDate = endDate; self.valueSteps = valueSteps
        self.deliveredSteps = deliveredSteps; self.isMutable = isMutable; self.automatic = automatic
        self.isExternalUploadSuppressed = isExternalUploadSuppressed
    }
}

public struct PumpEventReceipt: Codable, Equatable, Sendable, Hashable {
    public let id: String
    public let revision: Int
    public init(id: String, revision: Int) { self.id = id; self.revision = revision }
}

public struct PumpPendingEvent: Codable, Equatable, Sendable {
    public let event: PumpEvent
    public var receipt: PumpEventReceipt { .init(id: event.id, revision: event.revision) }
    public init(event: PumpEvent) { self.event = event }
}

public enum PumpHistoryFinality: String, Codable, Sendable {
    case unknown, completed, cancelled
}

/// The history importer replaces the moving minute-position byte with a stable clock key.
public struct PumpBolusEvidence: Codable, Equatable, Sendable {
    public let rawClockKey: String
    public let date: Date
    public let requestedSteps: Int
    public let deliveredSteps: Int
    public let extendedRequestedSteps: Int
    public let extendedDeliveredSteps: Int
    public var counterAssigned: Bool?
    public let finality: PumpHistoryFinality
    public init(rawClockKey: String, date: Date, requestedSteps: Int, deliveredSteps: Int,
                extendedRequestedSteps: Int = 0, extendedDeliveredSteps: Int = 0,
                finality: PumpHistoryFinality = .unknown) {
        self.rawClockKey = rawClockKey; self.date = date; self.requestedSteps = requestedSteps
        self.deliveredSteps = deliveredSteps; self.extendedRequestedSteps = extendedRequestedSteps
        self.extendedDeliveredSteps = extendedDeliveredSteps; self.finality = finality
    }
    public var key: String { "\(rawClockKey):\(requestedSteps):\(extendedRequestedSteps)" }
}

public struct PumpTempBasalEvidence: Codable, Equatable, Sendable {
    public let rawClockKey: String
    public let startDate: Date
    public let plannedDuration: TimeInterval
    public let rateSteps: Int?
    public let percent: Int?
    public var progressMeasured: Bool?
    public let deliveredSteps: Int
    public let actualEndDate: Date?
    /// A terminal observed across a clock write retains both its physical stamp and its endpoint on the published event timeline.
    public var terminalStartClock: WalnutPumpClock?
    public var orderedTerminalEnd: Date?
    /// End of the ordered interval inferred from a later status. The pump did not report a final amount.
    public internal(set) var estimatedEndDate: Date?
    public internal(set) var active: Bool
    public let finality: PumpHistoryFinality
    public init(rawClockKey: String, startDate: Date, plannedDuration: TimeInterval,
                rateSteps: Int? = nil, percent: Int? = nil, deliveredSteps: Int = 0,
                actualEndDate: Date? = nil, active: Bool = false, finality: PumpHistoryFinality = .unknown) {
        self.rawClockKey = rawClockKey; self.startDate = startDate; self.plannedDuration = plannedDuration
        self.rateSteps = rateSteps; self.percent = percent; self.deliveredSteps = deliveredSteps
        self.actualEndDate = actualEndDate; self.active = active; self.finality = finality
    }
    public var key: String { "\(rawClockKey):\(rateSteps.map(String.init) ?? "p\(percent ?? 0)"):\(Int(plannedDuration))" }
}

public struct PumpHistoryIssue: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case ambiguousIdentity, ambiguousOperation, deliveryExceededRequest, regressedDelivery
        case extendedTimingUnknown, tempBasalEndUnknown, percentageBasalUnknown, missingHistoryOverlap, clockChanged
        case incompleteHistory, basalTransitionUnknown, bolusEndUnknown, progressAheadOfHistory, counterMismatch
        case profileMismatch, profileUnknown
    }
    public let kind: Kind
    public let key: String
    public let date: Date
    public let detail: String
    public init(kind: Kind, key: String, date: Date, detail: String) {
        self.kind = kind; self.key = key; self.date = date; self.detail = detail
    }
}

public struct PumpBasalObservation: Codable, Equatable, Sendable {
    public let date: Date
    public let suspended: Bool
    public let rateSteps: Int?
}

/// Coverage is supplied only for an interval with positive delivery evidence, never inferred from silence.
public struct PumpBasalCoverage: Codable, Equatable, Sendable {
    public let startDate: Date
    public let endDate: Date
    public let suspended: Bool
    public let rateSteps: Int?
    public let evidence: String
    public init(startDate: Date, endDate: Date, suspended: Bool, rateSteps: Int?, evidence: String) {
        self.startDate = startDate; self.endDate = endDate; self.suspended = suspended
        self.rateSteps = rateSteps; self.evidence = evidence
    }
}

/// A dated daily counter checked against a nearby status read from the same session.
public struct PumpDailyCounterAnchor: Codable, Equatable, Sendable {
    public let capturedAt: Date
    let pumpClock: Date
    public let statusGapSteps: Int?
    public let today: WalnutDailyStatistics
    let previous: WalnutDailyStatistics?
    public let days: [WalnutDailyStatistics]?
    // Older journals stored only these first two rows.
    public var retainedDays: [WalnutDailyStatistics] { days ?? [today] + [previous].compactMap { $0 } }
    public var repeatedBroken: Bool?

    public init?(days: [WalnutDailyStatistics], status: WalnutStatus, capturedAt: Date) {
        let utc = TimeZone(secondsFromGMT: 0)!
        guard days.enumerated().allSatisfy({ $0.offset == $0.element.index }),
              let today = days.first, let day = today.day,
              let pumpClock = status.pumpClock.date(in: utc),
              (0..<86400).contains(pumpClock.timeIntervalSince(day)),
              capturedAt.timeIntervalSince1970.isFinite else { return nil }
        self.capturedAt = capturedAt
        statusGapSteps = abs(today.totalSteps - Int((status.deliveredTodayUnits * 40).rounded()))
        self.pumpClock = pumpClock
        self.today = today
        self.days = days
        previous = days.dropFirst().first
    }

    func bolusField(on day: Date) -> Int? {
        let records = retainedDays
        var result: Int?
        for (i, row) in records.enumerated() {
            let dated = row.day ?? records.dropFirst(i + 1).compactMap(\.day).first?.addingTimeInterval(86400) ??
                records.prefix(i).compactMap(\.day).last
            guard dated == day else { continue }
            if i > 0, row.day != nil, records[i - 1].day == row.day, records[i - 1].holds(row) { continue }
            result = (result ?? 0) + row.bolusSteps
        }
        return result
    }

    public func interval(since start: Self, fromMidnight: Bool = false) -> PumpMeasuredDeliveryInterval? {
        let rows = retainedDays
        guard capturedAt > start.capturedAt,
              let index = WalnutDailyStatistics.indexOfKept(start.today, in: rows) else { return nil }
        let midnight = today.day != start.today.day
        let first = midnight ? 1 : 0
        let counted = rows[first...index].indices.filter { position in
            position == first || rows[position].day == nil || rows[position - 1].day != rows[position].day ||
                !rows[position - 1].holds(rows[position])
        }
        func moved(_ field: KeyPath<WalnutDailyStatistics, Int>) -> Int {
            counted.reduce(0) { $0 + rows[$1][keyPath: field] } - (fromMidnight ? 0 : start.today[keyPath: field])
        }
        return PumpMeasuredDeliveryInterval(start: start.capturedAt, end: capturedAt,
            bolusSteps: moved(\.bolusSteps), basalSteps: moved(\.basalSteps), tempBasalSteps: moved(\.tempBasalSteps))
    }

}

struct PostponedCounterMeasurement: Codable, Equatable, Sendable {
    let start: PumpDailyCounterAnchor
    let archiveStart: PumpDailyCounterAnchor?
}

public struct PumpMeasuredDeliveryInterval: Codable, Equatable, Sendable {
    public let start: Date
    public let end: Date
    public let bolusSteps: Int
    public let basalSteps: Int
    public let tempBasalSteps: Int
}

/// A fully read ordinary bolus archive that agrees with a dated daily counter.
/// Rolling record positions and seconds within a minute are not identities.
public struct PumpCounterMismatch: Codable, Equatable, LocalizedError, Sendable {
    public let observedAt: Date
    public let pumpTime: Date
    public let day: Date
    public let fieldSteps: Int
    public let residualSteps: Int
    public var clockEpoch: Int?
    public init(observedAt: Date, pumpTime: Date, day: Date, fieldSteps: Int, residualSteps: Int,
                clockEpoch: Int? = nil) {
        self.observedAt = observedAt
        self.pumpTime = pumpTime
        self.day = day
        self.fieldSteps = fieldSteps
        self.residualSteps = residualSteps
        self.clockEpoch = clockEpoch
    }
    public var errorDescription: String? {
        WalnutLocalized("Суточный счётчик болюсов расходится с полной историей на \(abs(residualSteps)) шагов. Обнови данные помпы.")
    }
}

struct PumpDailyBolusPicture: Codable, Equatable, Sendable {
    struct Row: Codable, Hashable, Sendable {
        let pumpMinute: Date
        let deliveredSteps: Int
        let operationID: String?

        init(pumpMinute: Date, deliveredSteps: Int, operationID: String? = nil) {
            self.pumpMinute = pumpMinute
            self.deliveredSteps = deliveredSteps
            self.operationID = operationID
        }
    }

    let anchor: PumpDailyCounterAnchor
    let rows: [Row]
    let spilloverSteps: Int?
    let usedMismatchMark: Bool?

    var effectiveSpilloverSteps: Int { spilloverSteps ?? 0 }

    /// Computes delivered bolus steps recorded under `day - 86400` in the `0x21` bolus archive
    /// (by start timestamp) that physically spilled into `day`'s `0x26` daily counter.
    static func midnightSpillover(into day: Date,
                                  anchor: PumpDailyCounterAnchor,
                                  archive: [WalnutBolusRecord],
                                  accounted: [Row] = [],
                                  oldest: Date? = nil,
                                  depth: Int = 0) -> Int {
        guard depth < anchor.retainedDays.count else { return 0 }
        let utc = TimeZone(secondsFromGMT: 0)!
        let prevDay = day.addingTimeInterval(-86400)
        let earliest = oldest ?? archive.compactMap { $0.pumpClock.date(in: utc) }.min()
        guard let earliest, earliest < prevDay else { return 0 }
        guard let prevField = anchor.bolusField(on: prevDay) else { return 0 }

        var prevArchiveSteps = 0
        var capacity = 0
        for entry in archive {
            guard let date = entry.pumpClock.date(in: utc),
                  (0..<86400).contains(date.timeIntervalSince(prevDay)) else { continue }
            guard entry.requestedUnits >= entry.deliveredUnits,
                  entry.extendedRequestedUnits >= entry.extendedDeliveredUnits else { return 0 }
            let reqSteps = Int((entry.requestedUnits * 40).rounded())
            let delSteps = Int((entry.deliveredUnits * 40).rounded())
            let extDelSteps = Int((entry.extendedDeliveredUnits * 40).rounded())
            prevArchiveSteps += delSteps + extDelSteps
            // Only minute precision is stable across rolling 0x21/0x01 reads; the second field can shift.
            let minute = date.addingTimeInterval(-Double(entry.pumpClock.second))
            let normalEnd = minute.addingTimeInterval(PumpStore.conservativeBolusWindow(requestedSteps: max(reqSteps, delSteps)) + 60)
            if normalEnd >= day {
                capacity += delSteps + extDelSteps
            } else if extDelSteps > 0, minute.addingTimeInterval(12 * 3600 + 60) >= day {
                capacity += extDelSteps
            }
        }
        // Accounted (unarchived provisional) rows contribute to prevArchiveSteps,
        // but must never expand midnight spillover capacity on their own hypothesis.
        for row in accounted where (0..<86400).contains(row.pumpMinute.timeIntervalSince(prevDay)) {
            prevArchiveSteps += row.deliveredSteps
        }
        guard capacity > 0 else { return 0 }
        let prevSpillIn = midnightSpillover(into: prevDay, anchor: anchor, archive: archive,
                                            accounted: accounted, oldest: earliest, depth: depth + 1)
        let deficit = (prevArchiveSteps + prevSpillIn) - prevField
        guard deficit > 0, deficit <= capacity else { return 0 }
        return deficit
    }

    init?(anchor: PumpDailyCounterAnchor, archive: [WalnutBolusRecord], accounted: [Row] = [], from: Date? = nil,
          marks: [PumpCounterMismatch] = []) {
        let utc = TimeZone(secondsFromGMT: 0)!
        guard let today = anchor.today.day else { return nil }
        var all = accounted
        var soundAll = accounted
        var oldest: Date?
        for entry in archive {
            guard let date = entry.pumpClock.date(in: utc) else { return nil }
            oldest = min(oldest ?? date, date)
            guard entry.requestedUnits >= entry.deliveredUnits,
                  entry.extendedRequestedUnits >= entry.extendedDeliveredUnits else { return nil }
            let actual = entry.deliveredUnits + entry.extendedDeliveredUnits
            if actual > 0 {
                let row = Row(pumpMinute: date.addingTimeInterval(-Double(entry.pumpClock.second)),
                              deliveredSteps: Int((actual * 40).rounded()))
                all.append(row)
                if !entry.repeatedBroken {
                    soundAll.append(row)
                }
            }
        }
        let soundArchive = archive.filter { !$0.repeatedBroken }
        let rows = all.filter { (0..<86400).contains($0.pumpMinute.timeIntervalSince(today)) }
        let soundToday = soundAll.filter { (0..<86400).contains($0.pumpMinute.timeIntervalSince(today)) }
        guard let field = anchor.bolusField(on: today) else { return nil }
        let spilloverIn = Self.midnightSpillover(into: today, anchor: anchor, archive: archive,
                                                 accounted: accounted, oldest: oldest)
        let soundSpillIn = Self.midnightSpillover(into: today, anchor: anchor, archive: soundArchive,
                                                  accounted: accounted, oldest: oldest)
        var matchedViaMark = false
        let todayMarks = marks.filter { $0.day == today }
        let todayBalanced = rows.reduce(0, { $0 + $1.deliveredSteps }) + spilloverIn == field
        let todayMarksCausallyExplained = todayMarks.allSatisfy { mark in
            field >= mark.fieldSteps &&
                soundToday.filter({ $0.pumpMinute <= mark.pumpTime }).reduce(0, { $0 + $1.deliveredSteps }) + soundSpillIn >= mark.fieldSteps
        }
        if !todayBalanced || !todayMarksCausallyExplained {
            guard let mark = todayMarks.max(by: { ($0.pumpTime, $0.fieldSteps) < ($1.pumpTime, $1.fieldSteps) }),
                  field >= mark.fieldSteps,
                  rows.filter({ $0.pumpMinute > mark.pumpTime }).reduce(0, { $0 + $1.deliveredSteps }) == field - mark.fieldSteps,
                  (field == mark.fieldSteps ? rows.filter({ $0.pumpMinute > mark.pumpTime }).isEmpty : (rows.map(\.pumpMinute).max().map { $0 > mark.pumpTime } ?? false))
            else { return nil }
            // Verify any earlier marks on the same day are also consistent with intermediate post-mark rows.
            for earlier in todayMarks where earlier != mark {
                guard mark.fieldSteps >= earlier.fieldSteps else { return nil }
            }
            matchedViaMark = true
        }
        let yesterday = today.addingTimeInterval(-86400)
        let yesterdayMarks = marks.filter { $0.day == yesterday }
        if let oldest, oldest < yesterday, let yField = anchor.bolusField(on: yesterday) {
            let closed = all.filter { (0..<86400).contains($0.pumpMinute.timeIntervalSince(yesterday)) }
            let soundYesterday = soundAll.filter { (0..<86400).contains($0.pumpMinute.timeIntervalSince(yesterday)) }
            let spilloverInYesterday = Self.midnightSpillover(into: yesterday, anchor: anchor, archive: archive,
                                                              accounted: accounted, oldest: oldest)
            let soundSpillInYesterday = Self.midnightSpillover(into: yesterday, anchor: anchor, archive: soundArchive,
                                                               accounted: accounted, oldest: oldest)
            let checkYesterday = closed.contains(where: { $0.pumpMinute >= from ?? .distantPast }) ||
                (from.map { $0 < today } ?? false) || !yesterdayMarks.isEmpty
            let yesterdayBalanced = closed.reduce(0, { $0 + $1.deliveredSteps }) + spilloverInYesterday - spilloverIn == yField
            let yesterdayMarksCausallyExplained = yesterdayMarks.allSatisfy { mark in
                yField >= mark.fieldSteps &&
                    soundYesterday.filter({ $0.pumpMinute <= mark.pumpTime }).reduce(0, { $0 + $1.deliveredSteps }) + soundSpillInYesterday - soundSpillIn >= mark.fieldSteps
            }
            if checkYesterday, (!yesterdayBalanced || !yesterdayMarksCausallyExplained) {
                guard let mark = yesterdayMarks.max(by: { ($0.pumpTime, $0.fieldSteps) < ($1.pumpTime, $1.fieldSteps) }),
                      yField >= mark.fieldSteps,
                      closed.filter({ $0.pumpMinute > mark.pumpTime }).reduce(0, { $0 + $1.deliveredSteps }) == yField - mark.fieldSteps
                else { return nil }
                matchedViaMark = true
            }
        } else if !yesterdayMarks.isEmpty {
            matchedViaMark = true
        }
        self.anchor = anchor
        self.rows = rows
        self.spilloverSteps = spilloverIn > 0 ? spilloverIn : nil
        self.usedMismatchMark = matchedViaMark ? true : nil
    }

    func agreesWith(_ interval: PumpMeasuredDeliveryInterval,
                    since previous: Self,
                    replacedProvisional: [String: Row] = [:]) -> Bool {
        var remainingArchive = Dictionary(grouping: previous.rows.filter { $0.operationID == nil }, by: { $0 }).mapValues(\.count)
        var remainingProvisional = Dictionary(grouping: previous.rows.filter { $0.operationID != nil }, by: { $0 }).mapValues(\.count)
        var unmatchedNew: [Row: Int] = [:]
        for row in rows {
            if row.operationID == nil, let count = remainingArchive[row] {
                remainingArchive[row] = count == 1 ? nil : count - 1
            } else if row.operationID != nil, let count = remainingProvisional[row] {
                remainingProvisional[row] = count == 1 ? nil : count - 1
            } else {
                unmatchedNew[row, default: 0] += 1
            }
        }
        guard remainingArchive.isEmpty else { return false }
        var deltaSteps = 0
        for (prevRow, neededCount) in remainingProvisional {
            guard let opID = prevRow.operationID,
                  let actual = replacedProvisional[opID],
                  actual.operationID == nil,
                  actual.deliveredSteps >= prevRow.deliveredSteps else { return false }
            for _ in 0..<neededCount {
                guard let count = unmatchedNew[actual] else { return false }
                unmatchedNew[actual] = count == 1 ? nil : count - 1
                deltaSteps += actual.deliveredSteps - prevRow.deliveredSteps
            }
        }
        for (row, count) in unmatchedNew {
            deltaSteps += row.deliveredSteps * count
        }
        let spilloverDelta = effectiveSpilloverSteps - previous.effectiveSpilloverSteps
        guard spilloverDelta >= 0 else { return false }
        return deltaSteps + spilloverDelta == interval.bolusSteps
    }
}

public struct PumpStoreSnapshot: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public var deviceID: String
    public var revision: Int
    public var decisionRevision: Int
    public var clockEpoch: Int
    public var operations: [PumpOperation]
    public var events: [PumpEvent]
    public var outbox: [PumpPendingEvent]
    public var boluses: [PumpBolusEvidence]
    public var tempBasals: [PumpTempBasalEvidence]
    public var ambiguousBoluses: [PumpBolusEvidence]
    public var ambiguousTempBasals: [PumpTempBasalEvidence] = []
    public var historyIssues: [PumpHistoryIssue]
    public var historyEventIDs: [String: String] = [:]
    public var historyEpochs: [String: Int] = [:]
    public var basalCoverage: [PumpBasalCoverage] = []
    public var lastBasalObservation: PumpBasalObservation?
    public var insulinActionDuration: TimeInterval = 8 * 60 * 60
    public var lastHistoryReadAt: Date?
    public var lastFullBolusHistoryAt: Date?
    public var lastReconciledAt: Date?
    public var timeZoneIdentifier: String
    public var localMaximumBolusSteps: Int?
    public var localMaximumBasalSteps: Int?
    public var expectedProfileSteps: [Int]?
    public var lastProfileReadback: [Int]?
    public var lastProfileReadAt: Date?
    public var isBenchSession: Bool?
    var exactBasal: Bool?
    public var exactBasalEnabled: Bool { exactBasal == true }
    public internal(set) var exactBasalAnchor: PumpDailyCounterAnchor?
    var exactBasalFromMidnight: Bool?
    var basalPeriodFromMidnight: Bool?
    public internal(set) var dailyCounterAnchor: PumpDailyCounterAnchor?
    var postponedCounterMeasurement: PostponedCounterMeasurement?
    public internal(set) var lastMeasuredDeliveryInterval: PumpMeasuredDeliveryInterval?
    public internal(set) var lastArchiveVerifiedDeliveryInterval: PumpMeasuredDeliveryInterval?
    public internal(set) var counterMismatch: PumpCounterMismatch?
    public internal(set) var unresolvedCounterMismatches: [PumpCounterMismatch]?
    var activeCounterMismatches: [PumpCounterMismatch] {
        var list = unresolvedCounterMismatches ?? []
        if let primary = counterMismatch,
           !list.contains(where: {
               $0.day == primary.day && $0.clockEpoch == primary.clockEpoch && $0.fieldSteps == primary.fieldSteps
           }) {
            list.insert(primary, at: 0)
        }
        return list
    }
    var dailyBolusPicture: PumpDailyBolusPicture?
    var lastTempBasalPumpDate: Date?
    var clockWrites: [PumpClockWrite]?
    public internal(set) var clockRunningBasal: PumpClockRunningBasal?
    public func clockOffset(at date: Date) -> Int {
        clockWrites?.last?.offset ?? (TimeZone(identifier: timeZoneIdentifier) ?? .current).secondsFromGMT(for: date)
    }

    var bolusJournalReadAt: Date?
    var bolusJournalCount: Int?
    var bolusTopSequence: Int?
    var bolusCells: [PumpBolusCell]?
    public var pendingOperations: [PumpOperation] { operations.filter { !$0.phase.isTerminal } }
    public var hasBlockingPendingOperation: Bool { operations.contains { !$0.phase.isTerminal } }
    public var hasUncertainDelivery: Bool {
        operations.contains { [.bolus, .tempBasal, .cancelTempBasal, .resume].contains($0.kind) &&
            [.transmissionStarted, .uncertain, .awaitingHistory].contains($0.phase) }
    }
    /// The last history read whose events Trio has stored, over a stored full journal, with no open
    /// history issue (an interrupted or non-overlapping read raises one). A reconciled picture counts,
    /// including a heartbeat whose BolusGate skipped the journal or a short 0x21 overlapping the
    /// archive. While a command outcome is open only a read with the full journal counts. It does not
    /// settle that outcome: dosing stays gated by lastReconciledAt.
    public var lastHistorySyncAt: Date? {
        guard let readAt = lastHistoryReadAt, let full = lastFullBolusHistoryAt, outbox.isEmpty,
              activeHistoryIssues(at: readAt).isEmpty else { return nil }
        return lastReconciledAt == readAt || full == readAt ? readAt : nil
    }
    public var knownBolusKeys: [String] { Array(Set((boluses + ambiguousBoluses).map(\.key))).sorted() }
    public var knownTempBasalKeys: [String] { Array(Set((tempBasals + ambiguousTempBasals).map(\.key))).sorted() }

    public func benchSnapshot(deviceID: String) -> PumpStoreSnapshot {
        var bench = self
        bench.deviceID = deviceID
        bench.dailyBolusPicture = nil
        bench.lastArchiveVerifiedDeliveryInterval = nil
        bench.operations = operations.filter { $0.phase.isTerminal }
        bench.outbox = []
        bench.decisionRevision += 1
        bench.lastReconciledAt = nil
        bench.isBenchSession = true
        return bench
    }

    public func activeHistoryIssues(at date: Date, insulinActionDuration: TimeInterval? = nil) -> [PumpHistoryIssue] {
        let horizon = insulinActionDuration ?? self.insulinActionDuration
        return historyIssues.filter { issue in
            switch issue.kind {
            case .missingHistoryOverlap, .incompleteHistory, .clockChanged, .profileMismatch, .profileUnknown, .counterMismatch: return true
            case .tempBasalEndUnknown, .basalTransitionUnknown:
                return false
            case .percentageBasalUnknown:
                return tempBasals.contains { $0.key == issue.key && $0.active }
            case .extendedTimingUnknown:
                if let bolus = boluses.first(where: { $0.key == issue.key }), bolus.finality == .unknown,
                   bolus.extendedRequestedSteps > bolus.extendedDeliveredSteps { return true }
                // After completion/cancellation, the last observed delivery or terminal evidence
                // anchors the action window. An unfinished extension has no established duration bound.
                return issue.date.addingTimeInterval(horizon) > date
            default: return issue.date.addingTimeInterval(horizon) > date
            }
        }
    }

    public var hasHealablyDuplicatedAmbiguousTempBasal: Bool {
        guard !ambiguousTempBasals.isEmpty else { return false }
        let groups = Dictionary(grouping: ambiguousTempBasals, by: \.key)
        return groups.values.allSatisfy { group in
            group.count >= 2 &&
            group.allSatisfy { !$0.active } &&
            group.contains { $0.deliveredSteps == 0 } &&
            group.filter { $0.deliveredSteps > 0 }.count <= 1 &&
            group.allSatisfy {
                $0.rawClockKey == group[0].rawClockKey &&
                $0.startDate == group[0].startDate &&
                $0.plannedDuration == group[0].plannedDuration &&
                $0.rateSteps == group[0].rateSteps &&
                $0.percent == group[0].percent
            }
        }
    }
}

public enum PumpStoreError: Error, Equatable, LocalizedError {
    case missingStore, corruptStore, wrongDevice, unsupportedSchema, invalidOperation, pendingOperation
    case missingOperation, invalidTransition, invalidEvidence, staleDecision, unavailable(String), poisoned
    public var errorDescription: String? {
        switch self {
        case .missingStore: return WalnutLocalized("Журнал помпы отсутствует. Восстанови его перед новой подачей.")
        case .corruptStore: return WalnutLocalized("Не удалось прочитать журнал помпы.")
        case .wrongDevice: return WalnutLocalized("Этот журнал относится к другой помпе.")
        case .unsupportedSchema: return WalnutLocalized("Формат журнала создан другой версией приложения.")
        case .invalidOperation: return WalnutLocalized("Параметры команды не соответствуют шагу помпы.")
        case .pendingOperation: return WalnutLocalized("Предыдущая команда ещё выполняется или требует сверки.")
        case .missingOperation: return WalnutLocalized("Команда отсутствует в журнале.")
        case .invalidTransition: return WalnutLocalized("Состояние команды изменилось. Обнови данные помпы.")
        case .invalidEvidence: return WalnutLocalized("Помпа передала противоречивые сведения о подаче.")
        case .staleDecision: return WalnutLocalized("История помпы изменилась. Нужен новый расчёт.")
        case .unavailable(let detail): return WalnutLocalized("Не удалось сохранить журнал помпы: \(detail)")
        case .poisoned: return WalnutLocalized("Запись журнала прервалась. Перезапусти приложение для восстановления.")
        }
    }
}
