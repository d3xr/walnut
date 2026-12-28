// SPDX-License-Identifier: MIT
import Foundation
import WalnutProtocol

struct PumpClockWrite: Codable, Equatable, Sendable {
    let writtenAt: Date
    let previousOffset: Int
    let offset: Int
    let bolusSequence: Int
}

struct PumpBolusCell: Codable, Equatable, Sendable {
    let sequence: Int
    let identity: Data
    let record: PumpBolusEvidence
    let wire: WalnutBolusRecord
}

extension PumpStoreSnapshot {
    /// A pump stamp is a local calendar value. Resolve the offset in force at its place in the archive.
    public func date(of stamp: WalnutPumpClock, readAt: Date, notAfter: Date = .distantFuture,
                     sequence: Int? = nil) -> Date? {
        guard let wall = stamp.date(in: TimeZone(secondsFromGMT: 0)!),
              let zone = TimeZone(identifier: timeZoneIdentifier) else { return nil }
        let writes = clockWrites ?? []
        let offset = writes.last?.offset ?? zone.secondsFromGMT(for: stamp.date(in: zone) ?? readAt)
        if let sequence {
            let atRecord = writes.first { sequence <= $0.bolusSequence }?.previousOffset ?? offset
            return wall.addingTimeInterval(-Double(atRecord))
        }
        var end = readAt.addingTimeInterval(120)
        for write in writes.reversed() {
            let date = wall.addingTimeInterval(-Double(write.offset))
            let start = Date(timeIntervalSince1970: floor(write.writtenAt.timeIntervalSince1970 / 60) * 60)
            if date >= start && date < end && date <= notAfter { return date }
            end = write.writtenAt
        }
        if let first = writes.first {
            let date = wall.addingTimeInterval(-Double(first.previousOffset))
            if date < first.writtenAt && date <= notAfter { return date }
        }
        return wall.addingTimeInterval(-Double(offset))
    }

    /// Place physically repeatable defective cells between the sound cells at their
    /// answer positions. The field for that pump day supplies the unassigned steps.
    func placeBrokenBoluses(_ rows: [WalnutBolusRecord], anchor: PumpDailyCounterAnchor?,
                            reservoirSteps: Int?) throws -> [WalnutBolusRecord] {
        let damaged = rows.indices.filter { rows[$0].repeatedBroken }
        guard !damaged.isEmpty else { return rows }
        guard let anchor else { throw PumpStoreError.invalidEvidence }
        let utc = TimeZone(secondsFromGMT: 0)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let times = rows.map { $0.repeatedBroken ? nil : $0.pumpClock.date(in: utc) }
        let soundRows = rows.filter { !$0.repeatedBroken }
        let accounted = PumpStore.accountedBolusRows(in: self)
        func initialRemaining(on day: Date) -> Int? {
            guard let field = anchor.bolusField(on: day) else { return nil }
            let spillIn = PumpDailyBolusPicture.midnightSpillover(into: day, anchor: anchor,
                                                                  archive: soundRows, accounted: accounted)
            let spillOut = anchor.today.day.map { day < $0 } == true
                ? PumpDailyBolusPicture.midnightSpillover(into: day.addingTimeInterval(86400), anchor: anchor,
                                                          archive: soundRows, accounted: accounted)
                : 0
            return field - spillIn + spillOut
        }
        var remaining = [Date: Int]()
        for (i, row) in rows.enumerated() {
            guard let stamp = times[i] else { continue }
            let day = calendar.startOfDay(for: stamp)
            guard let base = initialRemaining(on: day) else { continue }
            remaining[day, default: base] -= Int(((row.deliveredUnits + row.extendedDeliveredUnits) * 40).rounded())
        }
        for op in operations where op.kind == .bolus && op.historyKey == nil && op.acceptedAt != nil {
            if !op.phase.isTerminal { throw PumpStoreError.invalidEvidence }
            if let day = op.counterConfirmedDay, let actual = op.confirmedSteps,
               let base = initialRemaining(on: day) { remaining[day, default: base] -= actual }
        }
        var assigned = [Int: (day: Date, point: Date)]()
        for i in damaged {
            let upper = times[..<i].compactMap { $0 }.last ?? anchor.pumpClock
            guard let lower = times[(i + 1)...].compactMap({ $0 }).first, lower <= upper else { throw PumpStoreError.invalidEvidence }
            let first = calendar.startOfDay(for: lower), last = calendar.startOfDay(for: upper)
            var day = first
            var candidates = [(Date, Date)]()
            while day <= last {
                if let base = initialRemaining(on: day), first == last || (remaining[day] ?? base) > 0 {
                    let from = max(lower, day), to = min(upper, day.addingTimeInterval(86400 - 1))
                    candidates.append((day, from.addingTimeInterval(to.timeIntervalSince(from) / 2)))
                }
                day = day.addingTimeInterval(86400)
            }
            guard candidates.count == 1, let point = candidates.first else { throw PumpStoreError.invalidEvidence }
            assigned[i] = point
        }
        var result = rows
        for (day, indices) in Dictionary(grouping: damaged, by: { assigned[$0]!.day }) {
            guard let base = initialRemaining(on: day) else { throw PumpStoreError.invalidEvidence }
            let total = remaining[day] ?? base
            guard total >= 0 else { throw PumpStoreError.invalidEvidence }
            let raw = indices.map { Int((rows[$0].deliveredUnits * 40).rounded()) }
            for (position, index) in indices.enumerated() {
                let steps = raw.reduce(0, +) == total ? raw[position] : (position == 0 ? total : 0)
                if let reservoirSteps, steps > reservoirSteps { throw PumpStoreError.invalidEvidence }
                result[index] = try rows[index].placed(at: assigned[index]!.point, deliveredSteps: steps)
            }
        }
        return result
    }

    private func legacyRows(for rows: [WalnutBolusRecord]) throws -> [Int: PumpBolusEvidence] {
        guard bolusCells == nil, !boluses.isEmpty else { return [:] }
        let minutes = rows.map { $0.pumpClock.rawStamp.prefix(5).map { String(format: "%02x", $0) }.joined() }
        var result = [Int: PumpBolusEvidence]()
        for (minute, places) in Dictionary(grouping: rows.indices, by: { minutes[$0] }) {
            let previous = boluses.filter { $0.rawClockKey.hasPrefix(minute) }
            guard !previous.isEmpty else { continue }
            let prefix = minute + ":ordinal:"
            let ordered = previous.compactMap { record -> (Int, PumpBolusEvidence)? in
                guard record.rawClockKey.hasPrefix(prefix), let order = Int(record.rawClockKey.dropFirst(prefix.count)) else { return nil }
                return (order, record)
            }.sorted { $0.0 < $1.0 }
            if previous.count == 1, places.count == 1 {
                result[places[0]] = previous[0]
                continue
            }
            guard ordered.count == previous.count, Set(ordered.map(\.0)).count == ordered.count,
                  places.count >= ordered.count else { throw PumpStoreError.invalidEvidence }
            // Older ordinals already existed. Later physical writes at this stamp
            // prepend rows, even when the new amount equals the old progress.
            for (legacy, place) in zip(ordered, places.reversed()) { result[place] = legacy.1 }
        }
        return result
    }

    /// The shortest prefix that precedes the retained top of the pump's journal.
    private func newBolusCount(_ answer: [WalnutBolusRecord], minimum: Int, allowHealingBroken: Bool) -> Int? {
        guard let cells = bolusCells else { return nil }
        guard !cells.isEmpty else { return answer.count }
        return answer.indices.first { first in
            first >= minimum && answer.count - first <= cells.count && zip(answer[first...], cells).allSatisfy { wire, cell in
                if wire.journalIdentity == cell.identity { return true }
                guard allowHealingBroken, cell.wire.repeatedBroken, !wire.repeatedBroken else { return false }
                return Int((wire.requestedUnits * 40).rounded()) == cell.record.requestedSteps &&
                    Int((wire.extendedRequestedUnits * 40).rounded()) == cell.record.extendedRequestedSteps &&
                    Int((wire.deliveredUnits * 40).rounded()) >= cell.record.deliveredSteps &&
                    Int((wire.extendedDeliveredUnits * 40).rounded()) >= cell.record.extendedDeliveredSteps
            }
        }
    }

    mutating func numberBoluses(_ records: [WalnutBolusRecord], full: Bool, declaredCount: Int?, readAt: Date) throws -> [PumpBolusEvidence] {
        let count = full ? max(declaredCount ?? 0, records.count) : declaredCount
        let records = records.filter { $0.requestedUnits > 0 || $0.deliveredUnits > 0 ||
            $0.extendedRequestedUnits > 0 || $0.extendedDeliveredUnits > 0 }
        let kept = bolusCells ?? []
        let increase = count.flatMap { count in bolusJournalCount.map { max(0, count - $0) } } ?? 0
        let overlay = newBolusCount(records, minimum: increase, allowHealingBroken: full)
        guard full || overlay != nil else { throw PumpStoreError.invalidEvidence }
        if records.isEmpty, !kept.isEmpty, let laid = bolusJournalReadAt, readAt.timeIntervalSince(laid) < 5 * 3600 {
            throw PumpStoreError.invalidEvidence
        }
        if overlay == nil, !kept.isEmpty, !records.isEmpty, records.count >= (bolusJournalCount ?? kept.count) {
            let newest = kept[0].record.date
            let allNew = records.allSatisfy { row in
                date(of: row.pumpClock, readAt: readAt).map { $0.addingTimeInterval(-Double(row.pumpClock.second)) > newest } ?? false
            }
            guard allNew else { throw PumpStoreError.invalidEvidence }
        }
        let newCount = overlay ?? records.count
        let first = (bolusTopSequence ?? 0) + newCount
        let legacy = try legacyRows(for: records)
        var upper = Date.distantFuture
        var cells = [PumpBolusCell]()
        for (i, row) in records.enumerated() {
            if i >= newCount, i - newCount < kept.count {
                let cell = kept[i - newCount]
                if full, cell.wire.repeatedBroken, !row.repeatedBroken {
                    let requested = Int((row.requestedUnits * 40).rounded())
                    let delivered = Int((row.deliveredUnits * 40).rounded())
                    let extended = Int((row.extendedRequestedUnits * 40).rounded())
                    let extendedDelivered = Int((row.extendedDeliveredUnits * 40).rounded())
                    guard let absolute = date(of: row.pumpClock, readAt: readAt, notAfter: upper, sequence: cell.sequence) else {
                        throw PumpStoreError.invalidEvidence
                    }
                    let healedDate = absolute.addingTimeInterval(-Double(row.pumpClock.second))
                    let lowerBound = (i - newCount + 1 < kept.count) ? kept[i - newCount + 1].record.date : .distantPast
                    guard healedDate >= lowerBound, healedDate <= upper else { throw PumpStoreError.invalidEvidence }
                    let healedRecord = PumpBolusEvidence(
                        rawClockKey: cell.record.rawClockKey,
                        date: healedDate,
                        requestedSteps: requested,
                        deliveredSteps: delivered,
                        extendedRequestedSteps: extended,
                        extendedDeliveredSteps: extendedDelivered,
                        finality: extended == 0 && delivered == requested ? .completed : .unknown
                    )
                    cells.append(PumpBolusCell(sequence: cell.sequence, identity: row.journalIdentity, record: healedRecord, wire: row))
                    upper = healedRecord.date
                    continue
                }
                cells.append(cell)
                upper = cell.record.date
                continue
            }
            let seq = first - i
            let minute = row.pumpClock.rawStamp.prefix(5).map { String(format: "%02x", $0) }.joined()
            let requested = Int((row.requestedUnits * 40).rounded())
            let delivered = Int((row.deliveredUnits * 40).rounded())
            let extended = Int((row.extendedRequestedUnits * 40).rounded())
            let extendedDelivered = Int((row.extendedDeliveredUnits * 40).rounded())
            guard let absolute = date(of: row.pumpClock, readAt: readAt, notAfter: upper,
                sequence: overlay == nil ? nil : seq) else { throw PumpStoreError.invalidEvidence }
            let date = absolute.addingTimeInterval(-Double(row.pumpClock.second))
            let old = legacy[i]
            if let old {
                guard abs(old.date.timeIntervalSince(date)) < 60, old.requestedSteps == requested,
                      old.extendedRequestedSteps == extended, old.deliveredSteps <= delivered,
                      old.extendedDeliveredSteps <= extendedDelivered,
                      old.finality == .unknown || old.deliveredSteps == delivered && old.extendedDeliveredSteps == extendedDelivered else {
                    throw PumpStoreError.invalidEvidence
                }
            }
            var record: PumpBolusEvidence
            if let old, old.deliveredSteps == delivered, old.extendedDeliveredSteps == extendedDelivered { record = old }
            else {
                record = PumpBolusEvidence(rawClockKey: old?.rawClockKey ?? "\(minute):seq:\(seq)", date: old?.date ?? date,
                    requestedSteps: requested, deliveredSteps: delivered, extendedRequestedSteps: extended,
                    extendedDeliveredSteps: extendedDelivered,
                    finality: extended == 0 && delivered == requested ? .completed : .unknown)
            }
            if row.repeatedBroken { record.counterAssigned = true }
            cells.append(PumpBolusCell(sequence: seq, identity: row.journalIdentity, record: record, wire: row))
            upper = record.date
        }
        let storedCount = count ?? (bolusJournalCount ?? kept.count) + newCount
        bolusJournalCount = full ? max(storedCount, records.count) : storedCount
        bolusJournalReadAt = readAt
        bolusTopSequence = first
        if let overlay, !full {
            bolusCells = Array(cells.prefix(overlay)) + kept
        } else {
            bolusCells = cells
        }
        return cells.map(\.record)
    }
}
