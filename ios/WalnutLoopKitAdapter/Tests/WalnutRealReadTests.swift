// SPDX-License-Identifier: MIT
import XCTest
import WalnutProtocol
import WalnutState
@testable import WalnutLoopKitAdapter

final class WalnutRealReadTests: XCTestCase {
    private func realResult() throws -> WalnutReadResult {
        print("Real read fixture:", ProcessInfo.processInfo.environment["WALNUT_REAL_FULL_READ"] ?? "synthetic")
        if let path = ProcessInfo.processInfo.environment["WALNUT_REAL_FULL_READ"] {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var object = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as! [String: Any]
            object["readAt"] = ISO8601DateFormatter().string(from: Date())
            let data = try JSONSerialization.data(withJSONObject: object)
            return try decoder.decode(WalnutReadResult.self, from: data)
        }
        let active = try makeWalnutUIResult()
        let finished = try makeWalnutUIFinishedTempBasal(at: Date().addingTimeInterval(-86400),
            resultCode: 1, rate: 0, delivered: 0)
        var payload = [UInt8](repeating: 0, count: 22)
        payload[0] = 0x0A
        payload.replaceSubrange(2..<8, with: finished!.pumpClock.rawStamp)
        payload[15] = 1
        payload[16] = 2
        let activeRecord = try WalnutActiveTempBasal.decode(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: payload))
        var result = WalnutReadResult(version: active.version, status: active.status,
            statusV2: active.statusV2, profiles: active.profiles, boluses: active.boluses,
            tempBasals: active.tempBasals, readAt: active.readAt,
            bolusRecordCount: active.bolusRecordCount, tempBasalRecordCount: active.tempBasalRecordCount,
            fullBoluses: active.fullBoluses, fullBolusRecordCount: active.fullBolusRecordCount,
            fullBolusHistoryComplete: true, activeTempBasal: activeRecord, finishedTempBasal: finished,
            readRequestsCompleted: active.readRequestsCompleted, readRequestsPlanned: active.readRequestsPlanned)
        result.dailyCounterAnchor = active.dailyCounterAnchor
        return result
    }

    @MainActor
    func testRealFullReadAcceptsFinishedPairButLegacy0921RemainsBlocked() async throws {
        let result = try realResult()
        for record in result.boluses + (result.fullBoluses ?? []) {
            if record.pumpClock.date(in: .current) == nil { print("Invalid bolus clock", record) }
        }
        for record in result.tempBasals {
            if record.pumpClock.date(in: .current) == nil { print("Invalid TBR clock", record) }
        }
        if let active = result.activeTempBasal, active.pumpClock.date(in: .current) == nil { print("Invalid active clock", active) }
        if let finished = result.finishedTempBasal {
            if finished.pumpClock.date(in: .current) == nil { print("Invalid finished clock", finished) }
            if finished.endClock.date(in: .current) == nil { print("Invalid end clock", finished) }
        }
        for record in result.refills {
            if record.pumpClock.date(in: .current) == nil { print("Invalid refill clock", record) }
        }
        let rig = try await makeWalnutUIRig(onboarding: true, result: result)
        defer { rig.cleanup() }
        let store = try XCTUnwrap(rig.manager.pumpStore)
        let sentAt = Date(timeIntervalSince1970: 1_795_253_276)
        let operation = try store.prepare(kind: .tempBasal,
            parameters: .init(rateSteps: 0, durationSeconds: 1800),
            at: sentAt.addingTimeInterval(-10), pumpTime: sentAt,
            automatic: true, id: "F03EE5DA-E94C-4B0B-B504-2E0E7E8DB5B1")
        try store.markTransmissionStarted(operation.id, at: sentAt)
        try store.markUncertain(operation.id, reason: "restart")
        var legacy = store.snapshot
        legacy.operations[0].clockEpoch = nil
        try JSONEncoder().encode(legacy).write(to: rig.folder.appendingPathComponent("pump.json"))
        rig.manager.pumpStore = try PumpStore(file: rig.folder.appendingPathComponent("pump.json"),
            deviceID: rig.manager.instanceID.uuidString, requireExisting: true)
        let model = WalnutPumpViewModel(manager: rig.manager)

        model.recoverControl()
        let done = XCTestExpectation(description: "Real full read evaluated")
        DispatchQueue.main.async { done.fulfill() }
        await fulfillment(of: [done], timeout: 2)

        XCTAssertNil(rig.manager.lastError)
        XCTAssertEqual(rig.manager.pumpStore?.operation(operation.id)?.phase, .uncertain)
        XCTAssertNil(rig.manager.pumpStore?.operation(operation.id)?.dosingBlockReleasedAt)
        XCTAssertEqual(model.controlRecovery?.succeeded, false)
        XCTAssertTrue(model.controlRecovery?.detail.contains(WalnutFormat.operationKind(.tempBasal)) == true)
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)
        XCTAssertTrue(rig.transport.executions.isEmpty)
    }
}
