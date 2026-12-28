// SPDX-License-Identifier: MIT
import Foundation

/// A checkpoint or one immutable insertion. Equal lists share the same node.
/// The chain is bounded even when the file contains many thousands of operations.
final class PumpKeyVersion: Sendable {
    static let checkpointInterval = 32
    let parent: PumpKeyVersion?
    let insertion: Int?
    let stored: [String]
    let count: Int
    let utf8Bytes: Int
    let depth: Int
    // Oversized arbitrary strings stay on v1 and its full expansion budget.
    // The usual protocol keys are a clock, a sequence and numeric fields.
    private static let keyByteLimit = 1024
    let supportsVersions: Bool

    init(literal: [String]) {
        parent = nil
        insertion = nil
        stored = literal
        count = literal.count
        utf8Bytes = literal.reduce(0) { $0 + $1.utf8.count }
        depth = 0
        supportsVersions = literal.allSatisfy { $0.utf8.count <= Self.keyByteLimit }
    }

    init?(adding key: String, at index: Int, after previous: PumpKeyVersion) {
        guard index >= 0, index <= previous.count, previous.depth < Self.checkpointInterval - 1 else {
            return nil
        }
        parent = previous
        insertion = index
        stored = [key]
        count = previous.count + 1
        utf8Bytes = previous.utf8Bytes + key.utf8.count
        depth = previous.depth + 1
        supportsVersions = previous.supportsVersions && key.utf8.count <= Self.keyByteLimit
    }

    var keys: [String] {
        guard let parent, let insertion else { return stored }
        var changes: [(Int, String)] = [(insertion, stored[0])]
        var node = parent
        while let prior = node.parent, let offset = node.insertion {
            changes.append((offset, node.stored[0]))
            node = prior
        }
        var result = node.stored
        result.reserveCapacity(count)
        for (index, key) in changes.reversed() { result.insert(key, at: index) }
        return result
    }

    // Membership preserves the original Array<String>.contains semantics.
    func contains(_ key: String) -> Bool {
        stored.contains(key) || parent?.contains(key) == true
    }

    /// The common case is a single insertion in a sorted list. Neither ordering
    /// nor uniqueness is assumed. Non-insertion edits become fresh checkpoints.
    func sharing(after previous: PumpKeyVersion?) -> PumpKeyVersion {
        guard let previous, self !== previous, parent == nil,
              count == previous.count || count == previous.count + 1 else { return self }
        let prior = previous.keys
        var position = 0
        while position < prior.count && stored[position].utf8.elementsEqual(prior[position].utf8) {
            position += 1
        }
        if count == prior.count { return position == count ? previous : self }
        for i in position..<prior.count where !stored[i + 1].utf8.elementsEqual(prior[i].utf8) {
            return self
        }
        return PumpKeyVersion(adding: stored[position], at: position, after: previous) ?? self
    }
}

/// Decoder-local preflight for literal arrays. Reject oversized slot counts
/// before allocating them, independently of the link validation after decode.
final class PumpLiteralBudget {
    static let userKey = CodingUserInfoKey(rawValue: "walnut.versioned-key-budget")!
    private var bytes = 128 * 1024 * 1024

    func reserve(count: Int) throws {
        let cost = 2 * MemoryLayout<String>.stride + 32
        guard count >= 0, bytes >= 256, count <= (bytes - 256) / cost else {
            throw PumpStoreError.corruptStore
        }
        bytes -= 256 + cost * count
    }

    func charge(_ value: PumpKeyVersion) throws {
        guard value.supportsVersions, value.utf8Bytes <= bytes else { throw PumpStoreError.corruptStore }
        bytes -= value.utf8Bytes
    }
}

/// Keep the public array and its original Codable shape. Mutating a copy replaces
/// just its own version, without changing any shared history.
@propertyWrapper
public struct PumpBaselineKeys: Codable, Equatable, Sendable {
    var version: PumpKeyVersion

    public init(wrappedValue: [String]) { version = PumpKeyVersion(literal: wrappedValue) }
    public var wrappedValue: [String] {
        get { version.keys }
        set { version = PumpKeyVersion(literal: newValue) }
    }

    public init(from decoder: Decoder) throws {
        let budget = decoder.userInfo[PumpLiteralBudget.userKey] as? PumpLiteralBudget
        if let budget {
            guard let count = try decoder.unkeyedContainer().count else { throw PumpStoreError.corruptStore }
            try budget.reserve(count: count)
        }
        self.init(wrappedValue: try [String](from: decoder))
        try budget?.charge(version)
    }

    public func encode(to encoder: Encoder) throws {
        try wrappedValue.encode(to: encoder)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.version === rhs.version || lhs.wrappedValue == rhs.wrappedValue
    }
}
