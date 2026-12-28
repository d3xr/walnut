// SPDX-License-Identifier: MIT
import Foundation

/// A serial description of two independent immutable chains. A link can
/// reference only the immediately preceding version of its own list.
struct PumpVersionedJournal: Codable {
    static let format = "walnut-baseline-versions-v2"
    private enum Change: String, Codable { case checkpoint, reuse, insert }

    private struct Step: Codable {
        let version: Int
        let change: Change
        let index: Int?

        init(_ value: PumpKeyVersion, previous: PumpKeyVersion?, version: Int) {
            if let previous, value === previous {
                self.version = version
                change = .reuse
                index = nil
            } else if let previous, value.parent === previous, let position = value.insertion {
                self.version = version + 1
                change = .insert
                index = position
            } else {
                self.version = version + 1
                change = .checkpoint
                index = nil
            }
        }

        func contents(_ value: PumpKeyVersion) -> [String] {
            switch change {
            case .checkpoint: return value.keys
            case .reuse: return []
            case .insert: return value.stored
            }
        }

        func restore(_ contents: PumpKeyVersion, previous: PumpKeyVersion?,
                     version prior: Int) throws -> PumpKeyVersion {
            switch change {
            case .checkpoint:
                guard version == prior + 1, index == nil else { throw PumpStoreError.corruptStore }
                return contents
            case .reuse:
                guard let previous, version == prior, index == nil, contents.count == 0 else {
                    throw PumpStoreError.corruptStore
                }
                return previous
            case .insert:
                guard let previous, version == prior + 1, let index, contents.count == 1,
                      let next = PumpKeyVersion(adding: contents.stored[0], at: index, after: previous)
                else { throw PumpStoreError.corruptStore }
                return next
            }
        }
    }

    private struct Pair: Codable {
        let id: String
        let bolus: Step
        let temp: Step
    }

    /// The reference count is still logical. Charge retained bytes for every
    /// checkpoint and edit, array slots, both operation references, node and
    /// allocation overhead, plus space for random reads of both lists at once.
    /// No UTF-8 bytes are shared across checkpoints for accounting purposes.
    private struct Budget {
        var entries = 8 * 1024 * 1024
        var bytes = 128 * 1024 * 1024
        var maxBolus = 0
        var maxTemp = 0

        mutating func charge(_ value: PumpKeyVersion, change: Change, bolus: Bool) throws {
            guard value.count <= entries else { throw PumpStoreError.corruptStore }
            entries -= value.count
            let slot = MemoryLayout<String>.stride
            // Node, array header, allocator slack and temporary edit metadata.
            // Include even the empty placeholders used while loading a reuse.
            bytes -= MemoryLayout<PumpKeyVersion>.stride + 256
            if change != .reuse {
                let stored = change == .checkpoint ? value.count : 1
                let utf8 = change == .checkpoint ? value.utf8Bytes : value.stored[0].utf8.count
                bytes -= stored * (2 * slot + 32) + utf8
            }
            let scratch = value.count * 2 * slot + value.utf8Bytes + 1024
            if bolus { maxBolus = max(maxBolus, scratch) } else { maxTemp = max(maxTemp, scratch) }
            guard bytes >= maxBolus + maxTemp else { throw PumpStoreError.corruptStore }
        }
    }

    private var snapshot: PumpStoreSnapshot
    private var versions: [Pair]

    init(_ source: PumpStoreSnapshot) throws {
        snapshot = source
        versions = []
        var previous: PumpOperation?
        var budget = Budget()
        for (i, op) in source.operations.enumerated() {
            let b = Step(op.bolusVersion, previous: previous?.bolusVersion, version: versions.last?.bolus.version ?? 0)
            let t = Step(op.tempBasalVersion, previous: previous?.tempBasalVersion, version: versions.last?.temp.version ?? 0)
            try budget.charge(op.bolusVersion, change: b.change, bolus: true)
            try budget.charge(op.tempBasalVersion, change: t.change, bolus: false)
            snapshot.operations[i].baselineBolusKeys = b.contents(op.bolusVersion)
            snapshot.operations[i].baselineTempBasalKeys = t.contents(op.tempBasalVersion)
            versions.append(Pair(id: op.id, bolus: b, temp: t))
            previous = op
        }
    }

    mutating func restore() throws -> PumpStoreSnapshot {
        guard versions.count == snapshot.operations.count else { throw PumpStoreError.corruptStore }
        var previous: PumpOperation?
        var prior: Pair?
        var budget = Budget()
        for (i, pair) in versions.enumerated() {
            var op = snapshot.operations[i]
            guard pair.id.utf8.elementsEqual(op.id.utf8),
                  op.bolusVersion.supportsVersions, op.tempBasalVersion.supportsVersions
            else { throw PumpStoreError.corruptStore }
            op.bolusVersion = try pair.bolus.restore(op.bolusVersion, previous: previous?.bolusVersion,
                                                    version: prior?.bolus.version ?? 0)
            op.tempBasalVersion = try pair.temp.restore(op.tempBasalVersion, previous: previous?.tempBasalVersion,
                                                       version: prior?.temp.version ?? 0)
            try budget.charge(op.bolusVersion, change: pair.bolus.change, bolus: true)
            try budget.charge(op.tempBasalVersion, change: pair.temp.change, bolus: false)
            snapshot.operations[i] = op
            previous = op
            prior = pair
        }
        return snapshot
    }
}
