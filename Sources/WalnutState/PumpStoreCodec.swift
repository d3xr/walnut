// SPDX-License-Identifier: MIT
import Foundation
import WalnutProtocol

/// A storage-only envelope. A legacy reader cannot decode the root as a snapshot.
/// Inside the payload each baseline holds just the changed middle of the list.
/// Its unchanged prefix and suffix refer only to the preceding operation.
enum PumpStoreCodec {
    private static let format = "walnut-baseline-delta-v1"
    private static let compactAt = 4_096
    private static let fileLimit = 32 * 1024 * 1024

    // Bound the *expanded* snapshot independently of the 32 MiB on-disk limit.
    // Charge every materialized String slot, logical UTF-8 bytes, and heap slack
    // for newly allocated strings (>= 16 UTF-8 bytes) across all operations.
    private struct Budget {
        var entries = 8 * 1024 * 1024
        var bytes = 128 * 1024 * 1024

        mutating func charge(_ keys: ArraySlice<String>, newlyAllocated: Bool) throws {
            guard keys.count <= entries else { throw PumpStoreError.corruptStore }
            entries -= keys.count
            let slot = MemoryLayout<String>.stride
            for key in keys {
                let utf8 = key.utf8.count
                let heap = newlyAllocated && utf8 >= 16 ? 32 : 0
                bytes -= slot + utf8 + heap
                guard bytes >= 0 else { throw PumpStoreError.corruptStore }
            }
        }
    }

    private struct Span: Codable {
        var prefix = 0
        var suffix = 0

        init(_ keys: inout [String], after previous: [String]) {
            let shared = min(keys.count, previous.count)
            // String.== would silently substitute canonically equivalent UTF-8.
            while prefix < shared && keys[prefix].utf8.elementsEqual(previous[prefix].utf8) {
                prefix += 1
            }
            while suffix < shared - prefix &&
                keys[keys.count - 1 - suffix].utf8.elementsEqual(previous[previous.count - 1 - suffix].utf8) {
                suffix += 1
            }
            keys = Array(keys[prefix..<(keys.count - suffix)])
        }

        func expand(_ middle: [String], after previous: [String], budget: inout Budget) throws -> [String] {
            guard prefix >= 0, prefix <= previous.count, suffix >= 0,
                  suffix <= previous.count - prefix else { throw PumpStoreError.corruptStore }
            let start = previous.prefix(prefix)
            let end = previous.suffix(suffix)
            try budget.charge(start, newlyAllocated: false)
            try budget.charge(middle[...], newlyAllocated: true)
            try budget.charge(end, newlyAllocated: false)
            if prefix == previous.count && middle.isEmpty { return previous }
            var result: [String] = []
            result.reserveCapacity(prefix + middle.count + suffix)
            result.append(contentsOf: start)
            result.append(contentsOf: middle)
            result.append(contentsOf: end)
            return result
        }
    }

    private struct Spans: Codable {
        let bolus: Span
        let tempBasal: Span
    }

    private struct Payload: Codable {
        var snapshot: PumpStoreSnapshot
        var spans: [Spans]
    }

    private struct Envelope: Codable {
        let journalFormat: String
        let payload: Data
        let crc32: UInt32
    }

    // A JSON list costs at least three bytes per key (quotes and separator,
    // with the brackets covering the final separator). Never materialize
    // an expanded fallback known to exceed the file limit.
    private static func mayFit(_ snapshot: PumpStoreSnapshot, in limit: Int) -> Bool {
        var remaining = limit
        for operation in snapshot.operations {
            for keys in [operation.bolusVersion, operation.tempBasalVersion] {
                guard keys.count <= remaining / 3 else { return false }
                remaining -= 3 * keys.count
                remaining -= keys.utf8Bytes
                if remaining < 0 { return false }
            }
        }
        return true
    }

    static func encode(_ snapshot: PumpStoreSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let entries = snapshot.operations.reduce(0) {
            $0 + $1.bolusVersion.count + $1.tempBasalVersion.count
        }
        func plain() throws -> Data {
            guard mayFit(snapshot, in: fileLimit) else {
                throw PumpStoreError.unavailable(WalnutLocalized("журнал слишком велик"))
            }
            return try encoder.encode(snapshot)
        }
        guard entries >= compactAt else { return try plain() }

        // Without any insertion links, v1 remains the compact literal/delta path.
        // If multi-key batch updates force too many v2 checkpoints for v2's budget
        // or size cap, fall through to v1 prefix/suffix deltas before plain JSON.
        if snapshot.operations.contains(where: { $0.bolusVersion.parent != nil || $0.tempBasalVersion.parent != nil }),
           snapshot.operations.allSatisfy({ $0.bolusVersion.supportsVersions && $0.tempBasalVersion.supportsVersions }),
           let journal = try? PumpVersionedJournal(snapshot) {
            let payload = try encoder.encode(journal)
            if payload.count <= fileLimit / 4 * 3 {
                let data = try encoder.encode(Envelope(journalFormat: PumpVersionedJournal.format,
                                                       payload: payload, crc32: checksum(payload)))
                if data.count <= fileLimit { return data }
            }
        }

        var budget = Budget()
        var body = Payload(snapshot: snapshot, spans: [])
        var bolus: [String] = [], tempBasal: [String] = []
        for (i, operation) in snapshot.operations.enumerated() {
            let b = Span(&body.snapshot.operations[i].baselineBolusKeys, after: bolus)
            let t = Span(&body.snapshot.operations[i].baselineTempBasalKeys, after: tempBasal)
            do {
                try budget.charge(bolus.prefix(b.prefix), newlyAllocated: false)
                try budget.charge(body.snapshot.operations[i].baselineBolusKeys[...], newlyAllocated: true)
                try budget.charge(bolus.suffix(b.suffix), newlyAllocated: false)
                try budget.charge(tempBasal.prefix(t.prefix), newlyAllocated: false)
                try budget.charge(body.snapshot.operations[i].baselineTempBasalKeys[...], newlyAllocated: true)
                try budget.charge(tempBasal.suffix(t.suffix), newlyAllocated: false)
            } catch {
                // Small legacy files with millions of short strings can still fit.
                return try plain()
            }
            body.spans.append(Spans(bolus: b, tempBasal: t))
            bolus = operation.baselineBolusKeys
            tempBasal = operation.baselineTempBasalKeys
        }
        // The envelope uses base64. Check before allocating an oversized payload.
        guard mayFit(body.snapshot, in: fileLimit / 4 * 3) else { return try plain() }
        let payload = try encoder.encode(body)
        guard payload.count <= fileLimit / 4 * 3 else { return try plain() }
        let data = try encoder.encode(Envelope(journalFormat: format, payload: payload, crc32: checksum(payload)))
        // Incompressible lists may fit the original format but exceed the file
        // limit after adding the envelope. Keep the existing size check in write.
        if data.count > fileLimit { return try plain() }
        return data
    }

    static func decode(_ data: Data) throws -> PumpStoreSnapshot {
        do {
            return try JSONDecoder().decode(Record.self, from: data).snapshot
        } catch PumpStoreError.unsupportedSchema {
            throw PumpStoreError.unsupportedSchema
        } catch {
            throw PumpStoreError.corruptStore
        }
    }

    private struct Record: Decodable {
        enum Keys: String, CodingKey { case journalFormat, payload, crc32, schemaVersion }
        let snapshot: PumpStoreSnapshot

        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: Keys.self)
            guard root.contains(.journalFormat) || root.contains(.payload) || root.contains(.crc32) else {
                var legacy = try PumpStoreSnapshot(from: decoder)
                var previous: PumpOperation?
                for i in legacy.operations.indices {
                    legacy.operations[i].shareBaselines(after: previous)
                    previous = legacy.operations[i]
                }
                snapshot = legacy
                return
            }
            let envelope = try Envelope(from: decoder)
            guard !root.contains(.schemaVersion), !envelope.journalFormat.isEmpty,
                  checksum(envelope.payload) == envelope.crc32 else { throw PumpStoreError.corruptStore }
            if envelope.journalFormat == PumpVersionedJournal.format {
                let decoder = JSONDecoder()
                decoder.userInfo[PumpLiteralBudget.userKey] = PumpLiteralBudget()
                var journal = try decoder.decode(PumpVersionedJournal.self, from: envelope.payload)
                snapshot = try journal.restore()
                return
            }
            guard envelope.journalFormat == format else { throw PumpStoreError.unsupportedSchema }
            var body = try JSONDecoder().decode(Payload.self, from: envelope.payload)
            guard body.spans.count == body.snapshot.operations.count else { throw PumpStoreError.corruptStore }
            var budget = Budget()
            var bolus: [String] = [], tempBasal: [String] = []
            var previous: PumpOperation?
            for (i, spans) in body.spans.enumerated() {
                let operation = body.snapshot.operations[i]
                bolus = try spans.bolus.expand(operation.baselineBolusKeys, after: bolus, budget: &budget)
                tempBasal = try spans.tempBasal.expand(operation.baselineTempBasalKeys, after: tempBasal, budget: &budget)
                body.snapshot.operations[i].baselineBolusKeys = bolus
                body.snapshot.operations[i].baselineTempBasalKeys = tempBasal
                body.snapshot.operations[i].shareBaselines(after: previous)
                previous = body.snapshot.operations[i]
            }
            snapshot = body.snapshot
        }
    }

    // CRC-32/ISO-HDLC over the exact stored payload detects accidental changes
    // to valid strings or ranges too. It is not an authentication mechanism.
    private static let crcTable: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 0 ? 0 : 0xedb88320) }
        return value
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc = UInt32.max
        for byte in data {
            crc = (crc >> 8) ^ crcTable[Int((crc ^ UInt32(byte)) & 255)]
        }
        return ~crc
    }
}
