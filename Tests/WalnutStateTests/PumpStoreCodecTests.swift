// SPDX-License-Identifier: MIT
import Foundation
@testable import WalnutState
import XCTest

final class PumpStoreCodecTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var file: URL { directory.appendingPathComponent("journal.json") }
    private let device = "codec-test"
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func reopen() throws -> PumpStore {
        try PumpStore(file: file, deviceID: device, requireExisting: true, recoverOnLoad: false)
    }

    private func fixture() throws -> PumpStoreSnapshot {
        let store = try PumpStore(file: file, deviceID: device, timeZoneIdentifier: "UTC")
        let repeated = Array(repeating: "repeated", count: 1024)
        try store.reconcilePicture {
            for i in 0..<140 {
                let at = now.addingTimeInterval(Double(i))
                let composed = i.isMultiple(of: 2) ? "\u{E9}" : "e\u{301}"
                let temp = i.isMultiple(of: 3) ? [] : ["z", composed, "\u{0}", "", "z", "a"]
                let op = try store.prepare(kind: .tempBasal, parameters: .init(rateSteps: 40, durationSeconds: 1800),
                    at: at, pumpTime: at, baselineBolusKeys: repeated, baselineTempBasalKeys: temp, id: "op-\(i)")
                if i < 139 {
                    try store.markNotSent(op.id, reason: "fixture")
                } else {
                    try store.markTransmissionStarted(op.id, at: at)
                    try store.markUncertain(op.id, reason: "disconnect")
                }
            }
        }
        return store.snapshot
    }

    func testLegacyReadSmallWriteAndMigrationOnNextMutation() throws {
        let small = try PumpStore(file: file, deviceID: device, timeZoneIdentifier: "UTC")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try Data(contentsOf: file), try encoder.encode(small.snapshot))
        let original = try fixture()
        let legacy = try encoder.encode(original)
        try legacy.write(to: file)
        let store = try reopen()
        XCTAssertEqual(store.snapshot, original)
        XCTAssertEqual(try Data(contentsOf: file), legacy)
        try store.invalidateDosingDecision()
        XCTAssertThrowsError(try JSONDecoder().decode(PumpStoreSnapshot.self, from: Data(contentsOf: file)))
        XCTAssertEqual(try reopen().snapshot, store.snapshot)
    }

    func testExactRoundTripIncludingUncertainOperationAndDistinctUTF8Spellings() throws {
        let original = try fixture()
        let data = try Data(contentsOf: file)
        XCTAssertLessThan(data.count, try JSONEncoder().encode(original).count)
        XCTAssertThrowsError(try JSONDecoder().decode(PumpStoreSnapshot.self, from: data))
        let restored = try reopen().snapshot
        XCTAssertEqual(restored, original)
        XCTAssertEqual(restored.pendingOperations.map(\.id), ["op-139"])
        XCTAssertTrue(restored.hasUncertainDelivery)
        for (lhs, rhs) in zip(original.operations, restored.operations) {
            XCTAssertEqual(lhs.baselineBolusKeys.map { Array($0.utf8) }, rhs.baselineBolusKeys.map { Array($0.utf8) })
            XCTAssertEqual(lhs.baselineTempBasalKeys.map { Array($0.utf8) }, rhs.baselineTempBasalKeys.map { Array($0.utf8) })
        }
    }

    private typealias Object = [String: Any]
    private func object(_ data: Data) throws -> Object {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
    }

    private func assertRejected(_ envelope: Object, as expected: PumpStoreError = .corruptStore,
                                file source: StaticString = #filePath, line: UInt = #line) throws {
        let raw = try JSONSerialization.data(withJSONObject: envelope)
        try raw.write(to: file)
        XCTAssertThrowsError(try reopen(), file: source, line: line) {
            XCTAssertEqual($0 as? PumpStoreError, expected, file: source, line: line)
        }
        XCTAssertEqual(try Data(contentsOf: file), raw, file: source, line: line)
    }

    func testUnknownFormatBlocksRecoveryAndDistinguishesMalformedEnvelopes() throws {
        _ = try fixture()
        let envelope = try object(Data(contentsOf: file))
        var future = envelope
        future["journalFormat"] = "future"
        try assertRejected(future, as: .unsupportedSchema)
        let raw = try Data(contentsOf: file)
        XCTAssertThrowsError(try PumpStore(file: file, deviceID: device, requireExisting: true)) {
            XCTAssertEqual($0 as? PumpStoreError, .unsupportedSchema)
        }
        XCTAssertEqual(try Data(contentsOf: file), raw)
        for key in ["journalFormat", "payload", "crc32"] {
            var broken = envelope
            broken[key] = nil
            try assertRejected(broken)
        }
        for invalid in [NSNull(), 1, ""] as [Any] {
            var broken = envelope
            broken["journalFormat"] = invalid
            try assertRejected(broken)
        }
    }

    func testRejectsCorruptPayloadAndInvalidSpansEvenWithValidChecksum() throws {
        _ = try fixture()
        let envelope = try object(Data(contentsOf: file))
        XCTAssertEqual(PumpStoreCodec.checksum(Data("123456789".utf8)), 0xcbf43926)
        var broken = envelope
        broken["crc32"] = UInt32.max ^ (try XCTUnwrap(envelope["crc32"] as? UInt32))
        try assertRejected(broken)
        for (prefix, suffix) in [(-1, 0), (Int.max, 0), (0, -1), (1024, 1), (1, Int.max)] {
            try assertRejected(repacked(envelope) { _, spans in
                spans[1]["bolus"] = ["prefix": prefix, "suffix": suffix]
            })
        }
        try assertRejected(repacked(envelope) { _, spans in spans.removeLast() })
    }

    private func repacked(_ envelope: Object, edit: (inout [Object], inout [Object]) -> Void) throws -> Object {
        let base64 = try XCTUnwrap(envelope["payload"] as? String)
        var payload = try object(XCTUnwrap(Data(base64Encoded: base64)))
        var snapshot = try XCTUnwrap(payload["snapshot"] as? Object)
        var operations = try XCTUnwrap(snapshot["operations"] as? [Object])
        var spans = try XCTUnwrap(payload["spans"] as? [Object])
        edit(&operations, &spans)
        snapshot["operations"] = operations
        payload["snapshot"] = snapshot
        payload["spans"] = spans
        let data = try JSONSerialization.data(withJSONObject: payload)
        var result = envelope
        result["payload"] = data.base64EncodedString()
        result["crc32"] = PumpStoreCodec.checksum(data)
        return result
    }

    func testLegacyFallbackForShortKeysBeyondCompactEntryBudget() throws {
        var original = try fixture()
        // 8,400,000 entries exceed the compact budget but fit a plain 32 MiB JSON file.
        let keys = Array(repeating: "", count: 60_000)
        for i in original.operations.indices { original.operations[i].baselineBolusKeys = keys }
        _ = try PumpStore(file: file, snapshot: original)
        let raw = try Data(contentsOf: file)
        XCTAssertLessThan(raw.count, 32 * 1024 * 1024)
        XCTAssertEqual(try JSONDecoder().decode(PumpStoreSnapshot.self, from: raw), original)
    }

    func testOversizedExpandedFallbackRefusesWriteAndPreservesPreviousFile() throws {
        var original = try fixture()
        let raw = try Data(contentsOf: file)
        let big = String(repeating: "a", count: 1_048_576)
        for i in original.operations.indices { original.operations[i].baselineBolusKeys[0] = big }
        XCTAssertThrowsError(try PumpStore(file: file, snapshot: original)) {
            guard case PumpStoreError.unavailable = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertEqual(try Data(contentsOf: file), raw)
    }

    func testExpansionCapsCountAndBytesAcrossOperations() throws {
        _ = try fixture()
        let envelope = try object(Data(contentsOf: file))
        for keys in [Array(repeating: "", count: 65_536), [String(repeating: "a", count: 1_048_576)]] {
            let large = try repacked(envelope) { operations, spans in
                operations[0]["baselineBolusKeys"] = keys
                for index in 1..<spans.count {
                    spans[index]["bolus"] = ["prefix": keys.count, "suffix": 0]
                }
            }
            try assertRejected(large)
        }
    }
}
