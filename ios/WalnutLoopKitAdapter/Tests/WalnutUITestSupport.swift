// SPDX-License-Identifier: MIT
import Foundation
import HealthKit
import LoopKit
import XCTest
import WalnutProtocol
import WalnutState
@testable import WalnutLoopKitAdapter

struct WalnutUIRig {
    let manager: WalnutPumpManager
    let transport: WalnutUITransport
    let delegate: RecoveryDelegateSpy
    let folder: URL

    func cleanup() { try? FileManager.default.removeItem(at: folder) }
}

final class WalnutUITransport: WalnutPreflightTransport, WalnutHeartbeatTransport {
    struct Execution {
        let command: WalnutCommand
        let validatePreflight: ((WalnutReadResult) throws -> Void)?
        let beforeWrite: () throws -> Void
        let writeCompleted: () throws -> Void
        let event: (WalnutCommandObservation) -> Void
        let completion: (Result<WalnutCommandResult, Error>) -> Void
    }

    var result: WalnutReadResult
    var readError: Error?
    var reads = 0
    var completesReadsImmediately = true
    var pendingReadCompletions: [(Result<WalnutReadResult, Error>) -> Void] = []
    var cancellations = 0
    var executions: [Execution] = []
    var heartbeatErrorHandler: ((Error) -> Void)?

    init(result: WalnutReadResult) { self.result = result }

    func read(serialNumber: String, password: String?, progress: @escaping (WalnutConnectionState) -> Void,
              completion: @escaping (Result<WalnutReadResult, Error>) -> Void) {
        reads += 1
        guard completesReadsImmediately else {
            pendingReadCompletions.append(completion)
            return
        }
        if let readError {
            completion(.failure(readError))
            return
        }
        completion(.success(result))
    }

    func completeNextRead() {
        let completion = pendingReadCompletions.removeFirst()
        if let readError {
            completion(.failure(readError))
        } else {
            completion(.success(result))
        }
    }

    func execute(serialNumber: String, password: String?, command: WalnutCommand,
                 validatePreflight: @escaping (WalnutReadResult) throws -> Void,
                 beforeWrite: @escaping () throws -> Void, writeCompleted: @escaping () throws -> Void,
                 event: @escaping (WalnutCommandObservation) -> Void,
                 completion: @escaping (Result<WalnutCommandResult, Error>) -> Void) {
        executions.append(Execution(command: command, validatePreflight: validatePreflight,
                                    beforeWrite: beforeWrite, writeCompleted: writeCompleted, event: event, completion: completion))
    }

    func execute(serialNumber: String, password: String?, command: WalnutCommand,
                 beforeWrite: @escaping () throws -> Void, writeCompleted: @escaping () throws -> Void,
                 event: @escaping (WalnutCommandObservation) -> Void,
                 completion: @escaping (Result<WalnutCommandResult, Error>) -> Void) {
        executions.append(Execution(command: command, validatePreflight: nil,
                                    beforeWrite: beforeWrite, writeCompleted: writeCompleted, event: event, completion: completion))
    }

    func cancel() { cancellations += 1 }

    func configureHeartbeat(serialNumber: String, minutes: Int?,
                            passwordProvider: @escaping () throws -> String?,
                            heartbeat: @escaping (Date) -> Void,
                            error: @escaping (Error) -> Void) {
        heartbeatErrorHandler = error
    }
}

final class WalnutUICredentials: WalnutCredentialStore {
    var password: String?
    func password(for serialNumber: String) throws -> String? { password }
    func save(password: String, for serialNumber: String) throws { self.password = password }
    func deletePassword(for serialNumber: String) throws { password = nil }
}

@MainActor
func makeWalnutUIRig(onboarding: Bool = false, readAt: Date = Date(),
                     result: WalnutReadResult? = nil) async throws -> WalnutUIRig {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WalnutUI-" + UUID().uuidString)
    let observation = try result ?? makeWalnutUIResult(readAt: readAt)
    let transport = WalnutUITransport(result: observation)
    let manager = WalnutPumpManager(transport: transport, credentials: WalnutUICredentials(),
                                    storeURL: folder.appendingPathComponent("pump.json"))
    try manager.configure(serialNumber: "12345678")
    manager.setInsulinType(.novolog)
    manager.trioBasalScheduleProvider = {
        BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 0, value: 1.0)])
    }
    manager.delegateQueue = .main
    let delegate = RecoveryDelegateSpy()
    manager.pumpManagerDelegate = delegate
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        manager.refresh { result in
            continuation.resume(with: result.map { _ in () })
        }
    }
    if onboarding { try manager.confirmOnboarding() }
    return WalnutUIRig(manager: manager, transport: transport, delegate: delegate, folder: folder)
}

// Synthetic successful-read fixtures have a dated 0x26 row and a V1 daily total
// matching the independently supplied full archive. Partial-read tests omit this row.
func makeTestDailyCounter(version: WalnutVersion, statusPayload: inout [UInt8],
                          archive: [WalnutBolusRecord], capturedAt: Date,
                          basalSteps: UInt16 = 4) throws -> PumpDailyCounterAnchor {
    let day = Array(statusPayload[46...48])
    let delivered = try XCTUnwrap(UInt16(exactly: archive.filter {
        Array($0.pumpClock.rawStamp.prefix(3)) == day
    }.reduce(0) { $0 + Int((($1.deliveredUnits + $1.extendedDeliveredUnits) * 40).rounded()) }))
    let bolus = [UInt8(truncatingIfNeeded: delivered), UInt8(delivered >> 8)]
    // Scheduled delivery is nonzero even on a day without a bolus.
    let total = delivered + basalSteps
    statusPayload[18] = UInt8(truncatingIfNeeded: total)
    statusPayload[19] = UInt8(total >> 8)
    let row = try WalnutDailyStatistics.decode(.init(type: 0xAA, commandID: 0xA3,
        payload: [0x26, 0] + bolus + [UInt8(truncatingIfNeeded: basalSteps), UInt8(basalSteps >> 8), 0, 0] + day + [0]), version: version)
    let status = try WalnutStatus.decode(.init(type: 0xAA, commandID: 0xA3, payload: statusPayload))
    return try XCTUnwrap(PumpDailyCounterAnchor(days: [row], status: status, capturedAt: capturedAt))
}

func makeWalnutUIResult(readAt: Date = Date(), pumpClockDate: Date? = nil, boluses: [WalnutBolusRecord] = [],
                        fullBoluses: [WalnutBolusRecord]? = [], tempBasals: [WalnutTempBasalRecord] = [],
                        suspended: Bool = false, locked: Bool = false, alarm: UInt8 = 0,
                        refills: [WalnutRefillRecord] = [], basalSteps: UInt16 = 4) throws -> WalnutReadResult {
    let version = try WalnutVersion.decode(.init(type: 0xAA, commandID: 0xA3,
        payload: [0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
    var payload = [UInt8](repeating: 0, count: 90)
    payload[13] = locked ? 1 : 0
    payload[58] = alarm
    let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: pumpClockDate ?? readAt)
    payload.replaceSubrange(46..<52, with: [UInt8(components.year! - 2000), UInt8(components.month!),
        UInt8(components.day!), UInt8(components.hour!), UInt8(components.minute!), UInt8(components.second!)])
    payload[26] = 0x90
    payload[27] = 1
    payload[28] = 0x20
    payload[29] = 3
    payload.replaceSubrange(54..<57, with: [0x40, 0x0D, 3])
    let basal: UInt16 = suspended ? 0xFFFF : 40
    payload[78] = UInt8(basal & 255)
    payload[79] = UInt8(basal >> 8)
    let profile = try WalnutBasalProfile.decode(.init(type: 0xAA, commandID: 0xA3,
        payload: [8, 0] + Array(repeating: [40, 0] as [UInt8], count: 48).flatMap { $0 }))
    let counter = try makeTestDailyCounter(version: version, statusPayload: &payload,
                                           archive: fullBoluses ?? boluses, capturedAt: readAt, basalSteps: basalSteps)
    var result = WalnutReadResult(version: version,
        status: try WalnutStatus.decode(.init(type: 0xAA, commandID: 0xA3, payload: payload)),
        profiles: [profile], boluses: boluses, tempBasals: tempBasals, readAt: readAt,
        bolusRecordCount: boluses.count, tempBasalRecordCount: tempBasals.count,
        fullBoluses: fullBoluses, fullBolusRecordCount: fullBoluses?.count,
        fullBolusHistoryComplete: true, refills: refills,
        readRequestsCompleted: WalnutReadRequest.allCases.map(\.rawValue),
        readRequestsPlanned: WalnutReadRequest.allCases.map(\.rawValue))
    result.dailyCounterAnchor = counter
    return result
}

func makeWalnutUIBolus(at date: Date = Date(), requested: UInt16 = 40, delivered: UInt16 = 20,
                       extendedRequested: UInt16 = 0, extendedDelivered: UInt16 = 0) throws -> WalnutBolusRecord {
    let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    let payload: [UInt8] = [1, 0, UInt8(c.year! - 2000), UInt8(c.month!), UInt8(c.day!), UInt8(c.hour!),
        UInt8(c.minute!), UInt8(c.second!), UInt8(requested & 255), UInt8(requested >> 8),
        UInt8(delivered & 255), UInt8(delivered >> 8), UInt8(extendedRequested & 255),
        UInt8(extendedRequested >> 8), UInt8(extendedDelivered & 255), UInt8(extendedDelivered >> 8)]
    return try WalnutBolusRecord.decode(.init(type: 0xAA, commandID: 0xA3, payload: payload))
}

func makeWalnutUITempBasal(at date: Date = Date(), rate: UInt16 = 60,
                           delivered: UInt16 = 10) throws -> WalnutTempBasalRecord {
    let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    let payload: [UInt8] = [0x27, 0, UInt8(c.year! - 2000), UInt8(c.month!), UInt8(c.day!), UInt8(c.hour!),
        UInt8(c.minute!), UInt8(c.second!), 1, 0, 2, 0, UInt8(rate & 255), UInt8(rate >> 8),
        UInt8(delivered & 255), UInt8(delivered >> 8)]
    return try WalnutTempBasalRecord.decode(.init(type: 0xAA, commandID: 0xA3, payload: payload))
}

func makeWalnutUIFinishedTempBasal(at date: Date, resultCode: UInt8 = 1, rate: UInt16 = 60,
                                   delivered: UInt16 = 0, endingAt end: Date? = nil) throws -> WalnutFinishedTempBasal? {
    let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    var payload: [UInt8] = [0x0B, 0, resultCode,
        UInt8(c.year! - 2000), UInt8(c.month!), UInt8(c.day!), UInt8(c.hour!), UInt8(c.minute!), UInt8(c.second!)]
    payload += [UInt8](repeating: 0, count: 6) // repeated clock slot, unused while the first is set
    payload += [1] // mode: absolute rate
    payload += [2, 0] // duration: 2 × 15 min
    payload += [UInt8(rate & 255), UInt8(rate >> 8)]
    let e = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second],
                                            from: end ?? date.addingTimeInterval(1800))
    payload += [UInt8(e.year! - 2000), UInt8(e.month!), UInt8(e.day!), UInt8(e.hour!), UInt8(e.minute!), UInt8(e.second!)]
    payload += [UInt8(delivered & 255), UInt8(delivered >> 8)]
    return try WalnutFinishedTempBasal.decode(.init(type: 0xAA, commandID: 0xA3, payload: payload))
}

@MainActor
func makeWalnutUIWindow(_ root: UIViewController) throws -> (UIWindow, UIWindow?) {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let original = scene.windows.first { $0.isKeyWindow }
    let window = UIWindow(windowScene: scene)
    window.rootViewController = root
    window.makeKeyAndVisible()
    root.loadViewIfNeeded()
    window.layoutIfNeeded()
    return (window, original)
}
