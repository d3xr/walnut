// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import WalnutProtocol
import WalnutState
import Foundation
import XCTest
@testable import WalnutLoopKitAdapter

final class WalnutBLETraceTests: XCTestCase {
    func testReviewExpiredApprovalBeforeInitialWrite() throws {
        let serial = "00000001"
        let command = WalnutCommand.bolus(units: 1)
        let bolusPacket = try command.packet(serialNumber: serial)
        let reads = try Dictionary(uniqueKeysWithValues: WalnutReadRequest.allCases.map {
            (try $0.packet(serialNumber: serial), $0)
        })
        let finished = expectation(description: "one terminal outcome")
        var uptime: TimeInterval = 1000
        var approvals = 0
        var writes = 0
        let session = WalnutBluetoothSession(queue: .main, uptime: { uptime }) { connection, _ in
            let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil,
                capacity: { 256 }, isReady: { true }) { packet in
                DispatchQueue.main.async {
                    if packet == bolusPacket {
                        writes += 1
                        connection.stop(with: WalnutConnectionError.timeout("bolus reply"))
                        return
                    }
                    guard let request = reads[packet] else { return XCTFail("Unexpected write") }
                    switch request {
                    case .version:
                        uptime = 1040
                        connection.receiveData(self.readFrame([0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
                    case .status:
                        var payload = [UInt8](repeating: 0, count: 90)
                        payload[1] = 0xAA
                        payload.replaceSubrange(46..<52, with: [26, 11, 30, 1, 31, 0])
                        payload[78] = 40
                        payload[28] = 80
                        connection.receiveData(self.readFrame(payload, count: 1))
                    case .profiles:
                        let profile = [UInt8](repeating: 0, count: 2) +
                            Array(repeating: [UInt8(40), 0], count: 48).flatMap { $0 }
                        connection.receiveData(self.readFrame([0x08] + profile.dropFirst(), count: 1))
                    case .boluses, .tempBasals:
                        if request == .tempBasals { uptime = 1125 }
                        connection.receiveData(self.readFrame([request.rawValue, 0, 0xFF, 0xFF]))
                    case .finishedTempBasal:
                        connection.receiveData(self.readFrame([request.rawValue, 0xAA]))
                    default:
                        XCTFail("Unexpected request")
                    }
                }
            }
            connection.beginReadExchange(writingTo: endpoint)
        }
        session.execute(serialNumber: serial, password: nil, command: command,
                        reconnectPreflight: true, validatePreflight: { _ in approvals += 1 },
                        beforeWrite: {}, writeCompleted: {}, event: { _ in }) { result in
            XCTAssertEqual((result.failure as? WalnutCommandFailure)?.wasSent, false)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 6)
        XCTAssertEqual(approvals, 1)
        XCTAssertEqual(writes, 0, "expired at 1120, write at 1125")
    }

    func testBusyReadDoesNotEndInFlightCommandBackgroundActivity() throws {
        var nextID = 1
        var active: [Int: String] = [:]
        var ended: [Int] = []
        WalnutBackgroundActivity.beginOverride = { name, _ in
            let id = nextID
            nextID += 1
            active[id] = name
            return id
        }
        WalnutBackgroundActivity.endOverride = { id in
            active.removeValue(forKey: id)
            ended.append(id)
        }
        defer {
            WalnutBackgroundActivity.beginOverride = nil
            WalnutBackgroundActivity.endOverride = nil
        }

        var commandConnection: WalnutBLEConnection?
        let session = WalnutBluetoothSession(queue: .main) { link, _ in
            commandConnection = link
        }
        let commandDone = expectation(description: "command completes")
        session.execute(serialNumber: "00000001", password: nil,
                        command: .tempBasal(unitsPerHour: 1, duration: 1800),
                        validatePreflight: { _ in }, beforeWrite: {}, writeCompleted: {}, event: { _ in }) { _ in
            commandDone.fulfill()
        }
        let readBusy = expectation(description: "concurrent read returns busy")
        session.read(serialNumber: "00000001", password: nil, progress: { _ in }) { result in
            if case .failure(let error) = result {
                if case WalnutConnectionError.busy = error {} else { XCTFail("Expected busy error, got \(error)") }
            } else {
                XCTFail("Expected busy error")
            }
            readBusy.fulfill()
        }
        wait(for: [readBusy], timeout: 2)
        XCTAssertEqual(active.values.sorted(), ["walnut.command"], "Busy read must never end command background task")
        XCTAssertTrue(ended.isEmpty)
        commandConnection?.stop(with: WalnutConnectionError.cancelled)
        wait(for: [commandDone], timeout: 2)
        XCTAssertTrue(active.isEmpty)
        XCTAssertEqual(ended.count, 1)
    }

    func testCancelBolusPreemptingReadPreservesCancelBackgroundActivity() throws {
        var nextID = 1
        var active: [Int: String] = [:]
        var endedNames: [String] = []
        var names: [Int: String] = [:]
        WalnutBackgroundActivity.beginOverride = { name, _ in
            let id = nextID
            nextID += 1
            active[id] = name
            names[id] = name
            return id
        }
        WalnutBackgroundActivity.endOverride = { id in
            active.removeValue(forKey: id)
            if let name = names[id] { endedNames.append(name) }
        }
        defer {
            WalnutBackgroundActivity.beginOverride = nil
            WalnutBackgroundActivity.endOverride = nil
        }

        var connections: [WalnutBLEConnection] = []
        let session = WalnutBluetoothSession(queue: .main) { link, _ in
            connections.append(link)
        }
        let readDone = expectation(description: "read cancelled")
        session.read(serialNumber: "00000001", password: nil, progress: { _ in }) { _ in
            readDone.fulfill()
        }
        let cancelDone = expectation(description: "cancelBolus completes")
        session.execute(serialNumber: "00000001", password: nil, command: .cancelBolus,
                        validatePreflight: { _ in }, beforeWrite: {}, writeCompleted: {}, event: { _ in }) { _ in
            cancelDone.fulfill()
        }
        wait(for: [readDone], timeout: 2)
        XCTAssertEqual(active.values.sorted(), ["walnut.command"], "Preempting read must keep cancelBolus background task alive")
        XCTAssertEqual(endedNames, ["walnut.read"])
        connections.last?.stop(with: WalnutConnectionError.cancelled)
        wait(for: [cancelDone], timeout: 2)
        XCTAssertTrue(active.isEmpty)
        XCTAssertEqual(endedNames, ["walnut.read", "walnut.command"])
    }

    func testTargetedCancelTempBasalRequestsActiveRegisterInPreflight() throws {
        let serial = "00000001"
        let reads = try Dictionary(uniqueKeysWithValues: WalnutReadRequest.allCases.map {
            (try $0.packet(serialNumber: serial), $0)
        })
        for (tempBasalActive, syncClock, expected) in [
            (true, false, [WalnutReadRequest.version, .status, .activeTempBasal]),
            (false, false, [WalnutReadRequest.version, .status]),
            (true, true, [WalnutReadRequest.version, .status, .status, .boluses, .activeTempBasal, .finishedTempBasal]),
        ] {
            var requested: [WalnutReadRequest] = []
            let finished = expectation(description: "cancel preflight active=\(tempBasalActive) clock=\(syncClock)")
            let session = WalnutBluetoothSession(queue: .main) { link, _ in
                let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil,
                    capacity: { 256 }, isReady: { true }) { bytes in
                    DispatchQueue.main.async {
                        guard let req = reads[bytes] else {
                            link.stop(with: WalnutConnectionError.cancelled)
                            return
                        }
                        requested.append(req)
                        switch req {
                        case .version:
                            link.receiveData(self.readFrame([0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
                        case .status:
                            var status = [UInt8](repeating: 0, count: 90)
                            status[1] = 0xAA
                            status.replaceSubrange(46..<52, with: [26, 12, 22, 6, 5, 0])
                            status[78] = 40
                            if tempBasalActive {
                                status[53] = 1; status[82] = 60; status[84] = 1; status[86] = 30; status[88] = 5
                            }
                            link.receiveData(self.readFrame(status, count: 1))
                        case .boluses:
                            link.receiveData(self.readFrame([0x21, 0, 0xFF, 0xFF]))
                        case .activeTempBasal:
                            var active = [UInt8](repeating: 0, count: 22)
                            active[0] = 0x0A; active[1] = 0xAA
                            active.replaceSubrange(2..<8, with: [26, 12, 22, 6, 0, 0])
                            active[15] = 1; active[16] = 2; active[18] = 60
                            link.receiveData(self.readFrame(active, count: 1))
                        case .finishedTempBasal:
                            link.receiveData(self.readFrame([0x0B, 0xAA] + Array(repeating: 0, count: 26), count: 0))
                        default:
                            link.stop(with: WalnutConnectionError.cancelled)
                        }
                    }
                }
                link.beginReadExchange(writingTo: endpoint)
            }
            session.execute(serialNumber: serial, password: nil, command: .cancelTempBasal,
                            reconnectPreflight: false, synchronizingClock: syncClock,
                            validatePreflight: { _ in throw WalnutConnectionError.cancelled },
                            beforeWrite: {}, writeCompleted: {}, event: { _ in }) { _ in
                finished.fulfill()
            }
            wait(for: [finished], timeout: 5)
            XCTAssertEqual(requested, expected)
        }
    }

    func testAdjacentMinuteConsultsActiveRegisterBeforeInferringAReplacement() throws {
        // Start at :57. At :02 two whole minutes have elapsed but status alone
        // puts the start three seconds into the next minute.
        let serial = String(repeating: "0", count: 7) + "1"
        let prior = try makeWalnutUIResult(readAt: Date().addingTimeInterval(-1))
        let stamp: [UInt8] = [26, 12, 21, 12, 3, 2]
        let exact: [UInt8] = [26, 12, 21, 12, 0, 57]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 12, minute: 0, second: 57)))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try PumpStore(file: folder.appendingPathComponent("pump.json"), deviceID: "test", timeZoneIdentifier: "UTC")
        let baseline = PumpTempBasalEvidence(rawClockKey: exact.map { String(format: "%02x", $0) }.joined(),
                                             startDate: start, plannedDuration: 7200, rateSteps: 0, deliveredSteps: 0, active: true)
        try store.ingestTempBasals([baseline], receivedAt: start.addingTimeInterval(60))
        let reads = try Dictionary(uniqueKeysWithValues: WalnutReadRequest.allCases.map {
            (try $0.packet(serialNumber: serial), $0)
        })
        var requested: [WalnutReadRequest] = []
        let finished = expectation(description: "read across the minute boundary")
        let session = WalnutBluetoothSession(queue: .main) { link, _ in
            let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil,
                capacity: { 256 }, isReady: { true }) { bytes in
                DispatchQueue.main.async {
                    guard let req = reads[bytes] else {
                        link.stop(with: WalnutConnectionError.cancelled)
                        return
                    }
                    requested.append(req)
                    switch req {
                    case .version:
                        link.receiveData(self.readFrame([0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
                    case .status:
                        var status = [UInt8](repeating: 0, count: 90)
                        status[1] = 0xAA
                        status.replaceSubrange(46..<52, with: stamp)
                        status[53] = 1; status[78] = 40; status[82] = 0; status[84] = 1; status[86] = 120; status[88] = 2
                        status[18] = 4
                        link.receiveData(self.readFrame(status, count: 1))
                    case .dailyStatistics:
                        link.receiveData(self.readFrame([0x26, 0, 0, 0, 4, 0, 0, 0] + Array(stamp.prefix(3)) + [0], count: 1))
                    case .statusV2:
                        link.receiveData(self.readFrame([0x0C, 0, 0, 0, 0, 125], count: 1))
                    case .finishedTempBasal:
                        link.receiveData(self.readFrame([0x0B, 0xAA], count: 0))
                    case .activeTempBasal:
                        var active = [UInt8](repeating: 0, count: 22)
                        active[0] = 0x0A; active[1] = 0xAA
                        active.replaceSubrange(2..<8, with: exact)
                        active[15] = 1; active[16] = 8; active[18] = 0
                        link.receiveData(self.readFrame(active, count: 1))
                    case .tempBasals:
                        link.receiveData(self.readFrame([0x27, 0, 0xFF, 0xFF]))
                    case .boluses:
                        link.receiveData(self.readFrame([0x21, 0, 0xFF, 0xFF]))
                    default:
                        link.receiveData(self.readFrame([req.rawValue, 0xAA]))
                    }
                }
            }
            link.beginReadExchange(writingTo: endpoint)
        }
        session.read(serialNumber: serial, password: nil, previous: prior, journal: store.snapshot,
                     includeServiceHistory: false, requireInactiveTempBasalRecord: false,
                     progress: { _ in }) { result in
            defer { finished.fulfill() }
            do {
                let read = try result.get()
                let active = try XCTUnwrap(read.activeTempBasal)
                XCTAssertEqual((active.actualStartClock ?? active.pumpClock).rawStamp, exact)
            } catch {
                XCTFail("Expected exact active register: \(error)")
            }
        }
        wait(for: [finished], timeout: 12)
        XCTAssertTrue(requested.contains(.status))
        XCTAssertEqual(requested.filter { $0 == .activeTempBasal }.count, 1)
    }

    func testPendingTempBasalStartReadsActiveAndFinishedRegistersEvenWhenStatusLooksUnchanged() throws {
        let serial = "00000001"
        let baseDate = Date().addingTimeInterval(-600)
        let prior = try makeWalnutUIResult(readAt: Date().addingTimeInterval(-1))
        let stamp = prior.status.pumpClock.rawStamp
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try PumpStore(file: folder.appendingPathComponent("pump.json"), deviceID: "test", timeZoneIdentifier: "UTC")
        let baseline = PumpTempBasalEvidence(rawClockKey: "1a0c16023600", startDate: baseDate,
                                             plannedDuration: 7200, rateSteps: 0, deliveredSteps: 0, active: true)
        try store.ingestTempBasals([baseline], receivedAt: baseDate.addingTimeInterval(60))
        let op = try store.prepare(kind: .tempBasal, parameters: .init(rateSteps: 12, durationSeconds: 1800),
                                   at: baseDate.addingTimeInterval(300), pumpTime: baseDate.addingTimeInterval(300), automatic: true)
        try store.markTransmissionStarted(op.id, freshPumpTime: baseDate.addingTimeInterval(300), at: baseDate.addingTimeInterval(305))
        try store.recordLatestPossibleStart(op.id, at: baseDate.addingTimeInterval(306))
        try store.markUncertain(op.id, reason: "Response lost")

        let reads = try Dictionary(uniqueKeysWithValues: WalnutReadRequest.allCases.map {
            (try $0.packet(serialNumber: serial), $0)
        })
        var requested: [WalnutReadRequest] = []
        let finished = expectation(description: "read keeps finishedTempBasal and fetches activeTempBasal + tempBasals")
        let session = WalnutBluetoothSession(queue: .main) { link, _ in
            let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil,
                capacity: { 256 }, isReady: { true }) { bytes in
                DispatchQueue.main.async {
                    guard let req = reads[bytes] else {
                        link.stop(with: WalnutConnectionError.cancelled)
                        return
                    }
                    requested.append(req)
                    switch req {
                    case .version:
                        link.receiveData(self.readFrame([0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
                    case .status:
                        var status = [UInt8](repeating: 0, count: 90)
                        status[1] = 0xAA
                        status.replaceSubrange(46..<52, with: stamp)
                        status[53] = 1; status[78] = 40; status[82] = 0; status[84] = 1; status[86] = 120; status[88] = 10
                        status[18] = 4
                        link.receiveData(self.readFrame(status, count: 1))
                    case .dailyStatistics:
                        link.receiveData(self.readFrame([0x26, 0, 0, 0, 4, 0, 0, 0] + Array(stamp.prefix(3)) + [0], count: 1))
                    case .statusV2:
                        link.receiveData(self.readFrame([0x0C, 0, 0, 0, 0, 125], count: 1))
                    case .finishedTempBasal:
                        link.receiveData(self.readFrame([0x0B, 0xAA], count: 0))
                    case .activeTempBasal:
                        var active = [UInt8](repeating: 0, count: 22)
                        active[0] = 0x0A; active[1] = 0xAA
                        active.replaceSubrange(2..<8, with: stamp)
                        active[15] = 1; active[16] = 8; active[18] = 0
                        link.receiveData(self.readFrame(active, count: 1))
                    case .tempBasals:
                        link.receiveData(self.readFrame([0x27, 0, 0xFF, 0xFF]))
                    case .boluses:
                        link.receiveData(self.readFrame([0x21, 0, 0xFF, 0xFF]))
                    default:
                        link.receiveData(self.readFrame([req.rawValue, 0xAA]))
                    }
                }
            }
            link.beginReadExchange(writingTo: endpoint)
        }
        session.read(serialNumber: serial, password: nil, previous: prior, journal: store.snapshot,
                     includeServiceHistory: false, requireInactiveTempBasalRecord: false,
                     progress: { _ in }) { _ in
            finished.fulfill()
        }
        wait(for: [finished], timeout: 12)
        XCTAssertTrue(requested.contains(.finishedTempBasal))
        XCTAssertTrue(requested.contains(.activeTempBasal))
        XCTAssertTrue(requested.contains(.tempBasals))

        // Verify empty 0x0A skip is preserved when !tempBasalActive && preflightInactiveTempBasalKey != nil && now < sent + duration.
        let inactiveFolder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: inactiveFolder) }
        let inactiveStore = try PumpStore(file: inactiveFolder.appendingPathComponent("pump.json"),
                                          deviceID: "test-off", timeZoneIdentifier: "UTC")
        let now = Date()
        let finishedPrior = PumpTempBasalEvidence(rawClockKey: "1a0c16010000", startDate: now.addingTimeInterval(-3600),
                                                  plannedDuration: 1800, rateSteps: 0, deliveredSteps: 0,
                                                  actualEndDate: now.addingTimeInterval(-1800), finality: .completed)
        try inactiveStore.ingestTempBasals([finishedPrior], receivedAt: now.addingTimeInterval(-60))
        let opOff = try inactiveStore.prepare(kind: .tempBasal, parameters: .init(rateSteps: 20, durationSeconds: 1800),
                                              at: now.addingTimeInterval(-10), pumpTime: now.addingTimeInterval(-10), automatic: true)
        try inactiveStore.markTransmissionStarted(opOff.id, preflightInactiveTempBasalKey: finishedPrior.key,
                                                  at: now.addingTimeInterval(-5))
        try inactiveStore.markUncertain(opOff.id, reason: "Response lost")

        var inactiveRequested: [WalnutReadRequest] = []
        let inactiveDone = expectation(description: "inactive TBR within duration skips 0x0A")
        let inactiveSession = WalnutBluetoothSession(queue: .main) { link, _ in
            let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil,
                capacity: { 256 }, isReady: { true }) { bytes in
                DispatchQueue.main.async {
                    guard let req = reads[bytes] else {
                        link.stop(with: WalnutConnectionError.cancelled)
                        return
                    }
                    inactiveRequested.append(req)
                    switch req {
                    case .version:
                        link.receiveData(self.readFrame([0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
                    case .status:
                        var status = [UInt8](repeating: 0, count: 90)
                        status[1] = 0xAA
                        status.replaceSubrange(46..<52, with: stamp)
                        status[78] = 40; status[18] = 4
                        link.receiveData(self.readFrame(status, count: 1))
                    case .dailyStatistics:
                        link.receiveData(self.readFrame([0x26, 0, 0, 0, 4, 0, 0, 0] + Array(stamp.prefix(3)) + [0], count: 1))
                    case .statusV2:
                        link.receiveData(self.readFrame([0x0C, 0, 0, 0, 0, 125], count: 1))
                    case .finishedTempBasal:
                        link.receiveData(self.readFrame([0x0B, 0xAA] + Array(repeating: 0, count: 26), count: 0))
                    case .boluses:
                        link.receiveData(self.readFrame([0x21, 0, 0xFF, 0xFF]))
                    default:
                        link.receiveData(self.readFrame([req.rawValue, 0xAA]))
                    }
                }
            }
            link.beginReadExchange(writingTo: endpoint)
        }
        inactiveSession.read(serialNumber: serial, password: nil, previous: prior, journal: inactiveStore.snapshot,
                             includeServiceHistory: false, requireInactiveTempBasalRecord: true,
                             progress: { _ in }) { _ in
            inactiveDone.fulfill()
        }
        wait(for: [inactiveDone], timeout: 12)
        XCTAssertFalse(inactiveRequested.contains(.activeTempBasal))
    }

    func testDisconnectDuringCredentialLookupOnlyCancelsThePendingRead() throws {
        final class Credentials: WalnutCredentialStore {
            var onLookup: (() -> Void)?
            func password(for serialNumber: String) throws -> String? {
                onLookup?()
                return nil
            }
            func save(password: String, for serialNumber: String) throws {}
            func deletePassword(for serialNumber: String) throws {}
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let credentials = Credentials()
        let started = expectation(description: "only heartbeat launched")
        let session = WalnutBluetoothSession(queue: .main) { link, _ in
            XCTAssertTrue(link.isHeartbeatOnly)
            started.fulfill()
        }
        let manager = WalnutPumpManager(transport: session, credentials: credentials,
                                        storeURL: directory.appendingPathComponent("pump.json"))
        session.setSessionTraceFileURL(nil)
        try manager.configure(serialNumber: String(repeating: "0", count: 8))
        manager.setMustProvideBLEHeartbeat(true)
        wait(for: [started], timeout: 2)

        credentials.onLookup = { [weak manager] in manager?.disconnect() }
        let cancelled = expectation(description: "read cancelled before transport start")
        manager.refresh { result in
            guard case .failure(WalnutConnectionError.cancelled) = result else {
                XCTFail("Expected the pending read to be cancelled")
                return
            }
            cancelled.fulfill()
        }
        credentials.onLookup = nil
        wait(for: [cancelled], timeout: 2)
        XCTAssertFalse(manager.isReading)
        XCTAssertFalse(session.sessionTrace().contains { $0.outcome == "failed-cancelled" })

        manager.disconnect()
        let closed = expectation(description: "explicit disconnect processed")
        DispatchQueue.main.async { closed.fulfill() }
        wait(for: [closed], timeout: 2)
        XCTAssertTrue(session.sessionTrace().contains { $0.outcome == "failed-cancelled" })
    }

    func testDelayedReadCancellationPreservesNewHeartbeatUntilExplicitDisable() {
        let callbacks = DispatchQueue(label: "walnut.test.delayed-read")
        callbacks.suspend()
        defer { callbacks.resume() }
        let started = expectation(description: "heartbeat resumed while read callback was queued")
        let session = WalnutBluetoothSession(queue: .main, callbackQueue: callbacks) { link, _ in
            if link.isHeartbeatOnly {
                started.fulfill()
            } else {
                link.stop(with: WalnutConnectionError.disconnected)
            }
        }
        session.configureHeartbeat(serialNumber: String(repeating: "0", count: 8), minutes: 5,
                                   passwordProvider: { nil }, heartbeat: { _ in }, error: { _ in })
        session.read(serialNumber: String(repeating: "0", count: 8), password: nil, progress: { _ in }) { _ in }
        wait(for: [started], timeout: 2)
        session.cancelRead()
        session.configureHeartbeat(serialNumber: String(repeating: "0", count: 8), minutes: nil,
                                   passwordProvider: { nil }, heartbeat: { _ in }, error: { _ in })
        let disabled = expectation(description: "heartbeat stopped by explicit disable")
        DispatchQueue.main.async { disabled.fulfill() }
        wait(for: [disabled], timeout: 2)
        let outcomes = session.sessionTrace().filter { $0.stage == "session" }.map(\.outcome)
        XCTAssertTrue(outcomes.contains("preempted-heartbeat"))
        XCTAssertFalse(outcomes.contains("failed-cancelled"))
    }

    func testSamePeriodRefreshUsesLatestHeartbeatErrorHandlerWithoutReconnecting() throws {
        let started = expectation(description: "one heartbeat link")
        var links: [WalnutBLEConnection] = []
        let session = WalnutBluetoothSession(queue: .main) { link, _ in
            links.append(link)
            started.fulfill()
        }
        session.configureHeartbeat(serialNumber: String(repeating: "0", count: 8), minutes: 5,
                                   passwordProvider: { nil }, heartbeat: { _ in },
                                   error: { _ in XCTFail("Stale error handler") })
        wait(for: [started], timeout: 2)
        let link = try XCTUnwrap(links.first)
        let refreshed = expectation(description: "new callbacks installed")
        let errors = expectation(description: "radio and terminal errors reach the current handler")
        errors.expectedFulfillmentCount = 2
        session.configureHeartbeat(serialNumber: String(repeating: "0", count: 8), minutes: 5,
                                   passwordProvider: { nil }, heartbeat: { _ in }, error: { _ in errors.fulfill() })
        DispatchQueue.main.async { refreshed.fulfill() }
        wait(for: [refreshed], timeout: 2)
        link.linkUnavailable?(WalnutConnectionError.bluetoothUnavailable)
        link.stop(with: WalnutConnectionError.bluetoothDenied)
        wait(for: [errors], timeout: 2)
        XCTAssertEqual(links.count, 1)
    }

    func testCancellingHeartbeatBeforeLaunchReleasesSettleAssertionImmediately() {
        var began: [String] = []
        var ended: [Int] = []
        WalnutBackgroundActivity.beginOverride = { name, _ in
            began.append(name)
            return 42
        }
        WalnutBackgroundActivity.endOverride = { ended.append($0) }
        defer {
            WalnutBackgroundActivity.beginOverride = nil
            WalnutBackgroundActivity.endOverride = nil
        }
        let session = WalnutBluetoothSession(queue: .main) { _, _ in XCTFail("Cancelled settle launched a link") }
        session.configureHeartbeat(serialNumber: String(repeating: "0", count: 8), minutes: 5,
                                   passwordProvider: { nil }, heartbeat: { _ in }, error: { _ in })
        session.configureHeartbeat(serialNumber: String(repeating: "0", count: 8), minutes: nil,
                                   passwordProvider: { nil }, heartbeat: { _ in }, error: { _ in })
        let disabled = expectation(description: "disabled before delayed start")
        DispatchQueue.main.async { disabled.fulfill() }
        wait(for: [disabled], timeout: 2)
        XCTAssertEqual(began, ["walnut.heartbeat.settle"])
        XCTAssertEqual(ended, [42])
    }

    func testRadioOffCancelsWatchdogAndSamePeriodRefreshKeepsTheCentral() throws {
        var now = Date(timeIntervalSinceReferenceDate: 1_000)
        var timer: DispatchWorkItem?
        var links: [WalnutBLEConnection] = []
        let launched = expectation(description: "one initial heartbeat")
        let session = WalnutBluetoothSession(queue: .main, heartbeatNow: { now }, scheduleWatchdog: { _, work in
            timer = work
        }) { link, _ in
            links.append(link)
            launched.fulfill()
        }
        func configure(minutes: Int?) {
            session.configureHeartbeat(serialNumber: String(repeating: "0", count: 8), minutes: minutes,
                                       passwordProvider: { nil }, heartbeat: { _ in }, error: { _ in })
        }
        configure(minutes: 5)
        defer { configure(minutes: nil) }
        wait(for: [launched], timeout: 2)
        let link = try XCTUnwrap(links.first)
        let watchdog = try XCTUnwrap(timer)
        link.linkUnavailable?(WalnutConnectionError.bluetoothUnavailable)
        XCTAssertTrue(watchdog.isCancelled)
        now = now.addingTimeInterval(301)
        configure(minutes: 5)
        let refreshed = expectation(description: "refresh after the former deadline")
        DispatchQueue.main.async { refreshed.fulfill() }
        wait(for: [refreshed], timeout: 2)
        watchdog.perform()
        XCTAssertEqual(links.count, 1)
        XCTAssertFalse(session.sessionTrace().contains { ["watchdog-restart", "preempted-heartbeat"].contains($0.outcome) })
    }

    func testPassiveHeartbeatSurvivesFirstPeriodAndSamePeriodRefreshUntilDidConnect() throws {
        let origin = Date(timeIntervalSinceReferenceDate: 1_000)
        var now = origin
        var timers: [(due: Date, work: DispatchWorkItem)] = []
        var links: [WalnutBLEConnection] = []
        let launched = expectation(description: "one initial heartbeat")
        let session = WalnutBluetoothSession(queue: .main, heartbeatNow: { now }, scheduleWatchdog: { delay, work in
            timers.append((now.addingTimeInterval(delay), work))
        }) { link, _ in
            links.append(link)
            launched.fulfill()
        }
        func configure(minutes: Int?) {
            session.configureHeartbeat(serialNumber: String(repeating: "0", count: 8), minutes: minutes,
                                       passwordProvider: { nil }, heartbeat: { _ in }, error: { _ in })
        }
        configure(minutes: 5)
        defer { configure(minutes: nil) }
        wait(for: [launched], timeout: 2)
        let link = try XCTUnwrap(links.first)
        let original = try XCTUnwrap(timers.first)
        XCTAssertEqual(link.heartbeatInitialConnectTimeout, 12)
        XCTAssertEqual(original.due, origin.addingTimeInterval(300))

        // Cached connect (12 s), link release (3 s), then scan (10 s) without an advertisement.
        now = origin.addingTimeInterval(25)
        link.onHeartbeatConnectingWait?(true)
        let passive = try XCTUnwrap(timers.last)
        XCTAssertTrue(original.work.isCancelled)
        XCTAssertEqual(passive.due, origin.addingTimeInterval(390))
        now = original.due
        original.work.perform()
        configure(minutes: 5)
        let refreshed = expectation(description: "same-period configuration processed")
        DispatchQueue.main.async { refreshed.fulfill() }
        wait(for: [refreshed], timeout: 2)
        XCTAssertFalse(passive.work.isCancelled)

        now = origin.addingTimeInterval(305)
        link.onHeartbeatWokeFromConnect?()
        XCTAssertTrue(passive.work.isCancelled)
        now = passive.due
        passive.work.perform()
        XCTAssertEqual(timers.count, 2)
        XCTAssertEqual(links.count, 1)
        XCTAssertFalse(session.sessionTrace().contains { $0.outcome == "watchdog-restart" })
    }

    func testStuckPendingHeartbeatConnectionRestartsViaWatchdog() throws {
        let relaunched = expectation(description: "watchdog restarts stuck pending heartbeat")
        var launchedCount = 0
        var firstStopped = false
        let session = WalnutBluetoothSession(queue: .main) { link, _ in
            launchedCount += 1
            if launchedCount == 1 {
                // Simulate a stalled initial connection before any passive fallback.
                _ = link
            } else {
                firstStopped = true
                link.stop(with: WalnutConnectionError.cancelled)
                relaunched.fulfill()
            }
        }
        session.heartbeatWatchdogIntervalOverride = 0.05
        session.configureHeartbeat(serialNumber: "00000001", minutes: 5,
                                   passwordProvider: { nil }, heartbeat: { _ in }, error: { _ in })
        wait(for: [relaunched], timeout: 3)
        XCTAssertTrue(firstStopped)
        XCTAssertGreaterThanOrEqual(launchedCount, 2)
        XCTAssertTrue(session.sessionTrace().contains { $0.stage == "heartbeat" && $0.outcome == "watchdog-restart" })
        session.configureHeartbeat(serialNumber: "00000001", minutes: nil,
                                   passwordProvider: { nil }, heartbeat: { _ in }, error: { _ in })
    }

    func testHeartbeatWakingOnDidConnectCancelsWatchdogSoHandshakeContinues() throws {
        var launchedLinks: [WalnutBLEConnection] = []
        let connected = expectation(description: "didConnect woke heartbeat handshake")
        let session = WalnutBluetoothSession(queue: .main) { link, _ in
            launchedLinks.append(link)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
                link.onHeartbeatWokeFromConnect?()
                connected.fulfill()
            }
        }
        session.heartbeatWatchdogIntervalOverride = 0.05
        session.configureHeartbeat(serialNumber: "00000001", minutes: 5,
                                   passwordProvider: { nil }, heartbeat: { _ in }, error: { _ in })
        wait(for: [connected], timeout: 2)
        let survivedPastWatchdog = expectation(description: "watchdog does not fire during active handshake")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            survivedPastWatchdog.fulfill()
        }
        wait(for: [survivedPastWatchdog], timeout: 2)
        XCTAssertEqual(launchedLinks.count, 1, "Watchdog must be cancelled upon didConnect so live handshake is not killed")
        XCTAssertFalse(session.sessionTrace().contains { $0.stage == "heartbeat" && $0.outcome == "watchdog-restart" })
        session.configureHeartbeat(serialNumber: "00000001", minutes: nil,
                                   passwordProvider: { nil }, heartbeat: { _ in }, error: { _ in })
    }

    func testSanitizedSessionTraceFlushesAtomicallyToBleSessionTraceJsonCappedAt512() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ble-trace-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let traceURL = folder.appendingPathComponent("Apex/ble-session-trace.json")
        let session = WalnutBluetoothSession(queue: .main, sessionTraceFileURL: traceURL) { link, _ in
            link.stop(with: WalnutConnectionError.disconnected)
        }
        for idx in 0..<520 {
            session.recordSessionEvent(stage: "bench-\(idx)", outcome: "step")
        }
        let readFailed = expectation(description: "failed BLE read triggers trace flush")
        session.read(serialNumber: "12345678", password: "654321", progress: { _ in }) { _ in
            readFailed.fulfill()
        }
        wait(for: [readFailed], timeout: 3)
        session.flushSessionTraceForTesting()

        let raw = try Data(contentsOf: traceURL)
        let text = try XCTUnwrap(String(data: raw, encoding: .utf8))
        XCTAssertFalse(text.contains("12345678"), "Serial number must never appear in ble-session-trace.json")
        XCTAssertFalse(text.contains("654321"), "Password must never appear in ble-session-trace.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode([WalnutSessionTraceEntry].self, from: raw)
        XCTAssertEqual(decoded.count, 512)
        XCTAssertEqual(decoded.last?.stage, "session")
        XCTAssertEqual(decoded.last?.outcome, "failed-disconnected")
    }

    func testSilentFinishedBasalReadRestartsBolusPreflightAndWritesOnlyOnce() throws {
        try checkFinishedBasalTimeout(.answerOnNewLink)
    }

    func testSilentFinishedBasalReadOnBothLinksLeavesBolusNotSent() throws {
        try checkFinishedBasalTimeout(.alsoSilentOnNewLink)
    }

    func testPartialFinishedBasalFrameDoesNotRestartBolusPreflight() throws {
        try checkFinishedBasalTimeout(.partialFrame)
    }

    func testCancelledBolusCannotWriteDuringPreflightReconnect() throws {
        try checkFinishedBasalTimeout(.cancelOnNewLink)
    }

    func testExpiredBolusApprovalCannotWriteAfterReconnect() throws {
        try checkFinishedBasalTimeout(.expiresOnNewLink)
    }

    func testBolusWithoutReconnectPermissionKeepsSingleLink() throws {
        try checkFinishedBasalTimeout(.retryNotAuthorized)
    }

    func testHeartbeatReadsQuietV1ThenDailyCountersAndOnlyOpensBolusGateForLargerGap() throws {
        // This is a synthetic GATT endpoint for the Apex v4 PictureReader/BolusGate sequence.
        for gap: UInt8 in [1, 3] {
            let serial = "00000001"
            let prior = try makeWalnutUIResult(readAt: Date().addingTimeInterval(-1))
            let complete = expectation(description: "Heartbeat with \(gap)-step status gap")
            let reads = try Dictionary(uniqueKeysWithValues: WalnutReadRequest.allCases.map {
                (try $0.packet(serialNumber: serial), $0)
            })
            var requests: [WalnutReadRequest] = []
            let session = WalnutBluetoothSession(queue: .main) { link, _ in
                let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil,
                    capacity: { 256 }, isReady: { true }) { bytes in
                    DispatchQueue.main.async {
                        guard let register = reads[bytes] else { return XCTFail("Only register reads are allowed") }
                        requests.append(register)
                        let stamp = prior.status.pumpClock.rawStamp
                        switch register {
                        case .version:
                            link.receiveData(self.readFrame([0x31,0,0,0,0,1,1,1,4,12]))
                        case .status:
                            var status = [UInt8](repeating: 0, count: 90)
                            status.replaceSubrange(46..<52, with: stamp)
                            status[78] = 40
                            status[18] = 4 + gap
                            link.receiveData(self.readFrame(status, count: 1))
                        case .dailyStatistics:
                            link.receiveData(self.readFrame([0x26,0,0,0,4,0,0,0] + Array(stamp.prefix(3)) + [0], count: 1))
                        case .statusV2:
                            link.receiveData(self.readFrame([0x0C,0,0,0,0,125], count: 1))
                        case .boluses:
                            link.receiveData(self.readFrame([0x21,0,0xFF,0xFF]))
                        default:
                            XCTFail("Unexpected request \(register)")
                            link.stop(with: WalnutConnectionError.readbackMismatch)
                        }
                    }
                }
                link.beginReadExchange(writingTo: endpoint)
            }
            session.read(serialNumber: serial, password: nil, previous: prior, includeServiceHistory: false,
                requireInactiveTempBasalRecord: false, progress: { _ in }) { result in
                do {
                    let picture = try result.get()
                    XCTAssertTrue(picture.quietBolusStatus)
                    XCTAssertEqual(picture.dailyCounterAnchor?.statusGapSteps, Int(gap))
                    XCTAssertEqual(picture.profiles, prior.profiles)
                    XCTAssertFalse(picture.readRequestsCompleted.contains(WalnutReadRequest.profiles.rawValue))
                    XCTAssertEqual(picture.readRequestsCompleted.contains(WalnutReadRequest.boluses.rawValue), gap > 1)
                } catch { XCTFail("Heartbeat failed: \(error)") }
                complete.fulfill()
            }
            wait(for: [complete], timeout: 12)
            XCTAssertEqual(requests, [.version, .status, .status, .dailyStatistics, .statusV2] + (gap > 1 ? [.boluses] : []))
        }
    }

    func testReopenedUncertainStartReadsBothPhysicalTBRRegistersWhileStatusIsOff() throws {
        // This synthetic endpoint checks the actual refresh plan. Stop at 0x0A to avoid
        // supplying the retained value that was missing from the release-33 capture.
        let serial = "00000001"
        let stamp: [UInt8] = [26, 12, 2, 22, 29, 0]
        let previousStart: [UInt8] = [26, 12, 2, 21, 30, 0]
        let byPacket = try Dictionary(uniqueKeysWithValues: WalnutReadRequest.allCases.map {
            (try $0.packet(serialNumber: serial), $0)
        })
        var reads: [WalnutReadRequest] = []
        let session = WalnutBluetoothSession(queue: .main) { link, _ in
            let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil, capacity: { 256 }, isReady: { true }) { bytes in
                DispatchQueue.main.async {
                    guard let register = byPacket[bytes] else { return XCTFail("Unexpected non-read packet") }
                    reads.append(register)
                    let payload: [UInt8]
                    switch register {
                    case .version: payload = [0x31,0,0,0,0,1,1,1,4,12]
                    case .status:
                        var status = [UInt8](repeating: 0, count: 90)
                        status.replaceSubrange(46..<52, with: stamp)
                        status[78] = 40
                        payload = status
                    case .dailyStatistics: payload = [0x26,0,0,0,4,0,0,0] + Array(stamp.prefix(3)) + [0]
                    case .statusV2: payload = [0x0C,0,0,0,0,125]
                    case .finishedTempBasal:
                        payload = [0x0B,0xAA,1] + previousStart + previousStart + [1,2,0,0,0,26,12,2,22,1,0,0,0]
                    case .boluses: payload = [0x21,0,0xFF,0xFF]
                    case .profiles: payload = [0x08,0] + Array(repeating: [UInt8(40),0], count: 48).flatMap { $0 }
                    case .activeTempBasal:
                        link.stop(with: WalnutConnectionError.disconnected)
                        return
                    default:
                        XCTFail("Unexpected register \(register)")
                        link.stop(with: WalnutConnectionError.readbackMismatch)
                        return
                    }
                    link.receiveData(self.readFrame(payload, count: register == .boluses ? 0 : 1))
                }
            }
            link.beginReadExchange(writingTo: endpoint)
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("pump.json")
        let credentials = WalnutUICredentials()
        let initial = WalnutPumpManager(transport: WalnutUITransport(result: try makeWalnutUIResult()),
                                        credentials: credentials, storeURL: file)
        try initial.configure(serialNumber: serial)
        let store = try XCTUnwrap(initial.pumpStore)
        let sent = Date().addingTimeInterval(-3600)
        let op = try store.prepare(kind: .tempBasal, parameters: .init(rateSteps: 80, durationSeconds: 1800),
                                   at: sent, pumpTime: sent, automatic: true)
        try store.markTransmissionStarted(op.id, at: sent)
        try store.markUncertain(op.id, reason: "lost reply")
        let manager = try XCTUnwrap(WalnutPumpManager(rawState: initial.rawState, transport: session, credentials: credentials, storeURL: file))
        let done = expectation(description: "The retained register was requested and disconnected")
        manager.refresh(includeServiceHistory: false) { result in
            if case .success = result { XCTFail("The interrupted read cannot be complete") }
            done.fulfill()
        }
        wait(for: [done], timeout: 12)
        XCTAssertEqual(reads, [.version, .status, .status, .dailyStatistics, .statusV2, .finishedTempBasal, .boluses, .profiles, .activeTempBasal])
        XCTAssertEqual(manager.pumpStore?.operation(op.id)?.phase, .uncertain)
        XCTAssertNil(manager.pumpStore?.operation(op.id)?.confirmedSteps)
    }

    private enum FinishedBasalTimeout {
        case answerOnNewLink, alsoSilentOnNewLink, partialFrame, cancelOnNewLink, expiresOnNewLink, retryNotAuthorized
    }

    private func checkFinishedBasalTimeout(_ scenario: FinishedBasalTimeout) throws {
        let serial = "00000001"
        let command = WalnutCommand.bolus(units: 1)
        let bolusPacket = try command.packet(serialNumber: serial)
        let reads = try Dictionary(uniqueKeysWithValues: WalnutReadRequest.allCases.map {
            (try $0.packet(serialNumber: serial), $0)
        })
        let finished = expectation(description: "One terminal bolus outcome")
        var links: [WalnutBLEConnection] = []
        var requests: [[WalnutReadRequest]] = []
        var bolusWrites: [Int] = []
        var validations = 0
        var beforeWrites = 0
        var uptime: TimeInterval = 1_000
        let answersOnNewLink = scenario == .answerOnNewLink || scenario == .expiresOnNewLink
        weak var cancellableSession: WalnutBluetoothSession?

        let session = WalnutBluetoothSession(queue: .main, uptime: { uptime }) { connection, delay in
            let link = links.count
            links.append(connection)
            requests.append([])
            XCTAssertLessThan(link, 2)
            if link == 1 {
                XCTAssertGreaterThan(delay, 0)
                XCTAssertFalse(connection === links[0])
                XCTAssertEqual(validations, 0)
                XCTAssertEqual(beforeWrites, 0)
                XCTAssertTrue(bolusWrites.isEmpty)
                if scenario == .expiresOnNewLink { uptime += 120 }
            }
            let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil,
                capacity: { 256 }, isReady: { true }) { packet in
                // A response is a separate notification after the write has drained.
                DispatchQueue.main.async {
                    if packet == bolusPacket {
                        bolusWrites.append(link)
                        XCTAssertEqual(beforeWrites, 1)
                        connection.stop(with: WalnutConnectionError.timeout("bolus reply"))
                        return
                    }
                    guard let request = reads[packet] else { return XCTFail("Unexpected write") }
                    requests[link].append(request)
                    switch request {
                    case .version:
                        connection.receiveData(self.readFrame([0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
                    case .status:
                        var payload = [UInt8](repeating: 0, count: 90)
                        payload[1] = 0xAA
                        let minute = UInt8(30 + 10 * link + requests[link].filter { $0 == .status }.count)
                        payload.replaceSubrange(46..<52, with: [26, 11, 30, 1, minute, 0])
                        payload[78] = 40
                        payload[28] = 80
                        connection.receiveData(self.readFrame(payload, count: 1))
                    case .profiles:
                        let profile = [UInt8](repeating: 0, count: 2) +
                            Array(repeating: [UInt8(40), 0], count: 48).flatMap { $0 }
                        connection.receiveData(self.readFrame([0x08] + profile.dropFirst(), count: 1))
                    case .boluses, .tempBasals:
                        connection.receiveData(self.readFrame([request.rawValue, 0, 0xFF, 0xFF]))
                    case .finishedTempBasal:
                        if link == 1, answersOnNewLink {
                            connection.receiveData(self.readFrame([request.rawValue, 0xAA]))
                        } else {
                            if scenario == .partialFrame { connection.receiveData(Data([0xAA, 28])) }
                            connection.stop(with: WalnutConnectionError.timeout("finished temporary basal"))
                        }
                    default:
                        XCTFail("Unexpected preflight read: \(request)")
                    }
                }
            }
            if link == 1, scenario == .cancelOnNewLink {
                cancellableSession?.cancel()
                DispatchQueue.main.async { connection.beginReadExchange(writingTo: endpoint) }
            } else {
                connection.beginReadExchange(writingTo: endpoint)
            }
        }
        cancellableSession = session

        session.execute(serialNumber: serial, password: nil, command: command,
                        reconnectPreflight: scenario != .retryNotAuthorized, validatePreflight: { result in
            validations += 1
            XCTAssertEqual(links.count, 2)
            XCTAssertTrue(result.confirmsInactiveTempBasal)
            XCTAssertTrue(result.missingDeliveryStateRequests.isEmpty)
            XCTAssertEqual(result.status.pumpClock.minute, 41)
        }, beforeWrite: {
            beforeWrites += 1
            XCTAssertEqual(validations, 1)
        }, writeCompleted: {}, event: { _ in XCTFail("No bolus response was simulated") }) { result in
            let failure = result.failure as? WalnutCommandFailure
            XCTAssertEqual(failure?.kind, scenario == .answerOnNewLink ? .unknown : .notSent)
            XCTAssertEqual(failure?.wasSent, scenario == .answerOnNewLink)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 6)

        let initial: [WalnutReadRequest] = [.version, .status, .profiles, .boluses, .finishedTempBasal]
        let threeReads = initial + [.finishedTempBasal, .finishedTempBasal]
        switch scenario {
        case .answerOnNewLink:
            XCTAssertEqual(requests, [threeReads, initial + [.tempBasals]])
            XCTAssertEqual(bolusWrites, [1])
            XCTAssertEqual(beforeWrites, 1)
        case .alsoSilentOnNewLink:
            XCTAssertEqual(requests, [threeReads, threeReads])
        case .partialFrame, .retryNotAuthorized:
            XCTAssertEqual(requests, [threeReads])
        case .cancelOnNewLink:
            XCTAssertEqual(requests, [threeReads, []])
        case .expiresOnNewLink:
            XCTAssertEqual(requests, [threeReads, initial + [.tempBasals]])
        }
        if scenario != .answerOnNewLink {
            XCTAssertTrue(bolusWrites.isEmpty)
            XCTAssertEqual(beforeWrites, 0)
        }
        XCTAssertEqual(validations, answersOnNewLink ? 1 : 0)
        let trace = session.sessionTrace().filter { $0.stage == "read-0B" }
        XCTAssertEqual(trace.filter { $0.outcome == "write-queued" }.count,
                       requests.flatMap { $0 }.filter { $0 == .finishedTempBasal }.count)
        XCTAssertEqual(trace.filter { $0.outcome == "restart-preflight-on-new-link" }.count,
                       scenario == .partialFrame || scenario == .retryNotAuthorized ? 0 : 1)
    }

    private func readFrame(_ payload: [UInt8], count: UInt8 = 0) -> Data {
        var bytes = [0xAA, UInt8(payload.count + 6), count, 0xA3] + payload
        let crc = ModbusCRC.checksum(bytes)
        bytes += [UInt8(truncatingIfNeeded: crc), UInt8(crc >> 8)]
        return Data(bytes)
    }

    func testReleasedLinkRequiresThreeSecondsButFreshLinkStartsImmediately() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        XCTAssertEqual(WalnutBLEReconnectBackoff.delay(afterRelease: nil, now: now), 0)
        XCTAssertEqual(WalnutBLEReconnectBackoff.delay(afterRelease: now, now: now), 3)
        XCTAssertEqual(WalnutBLEReconnectBackoff.delay(afterRelease: now, now: now.addingTimeInterval(1)), 2)
        XCTAssertEqual(WalnutBLEReconnectBackoff.delay(afterRelease: now, now: now.addingTimeInterval(2.9)), 0.1, accuracy: 0.0001)
        XCTAssertEqual(WalnutBLEReconnectBackoff.delay(afterRelease: now, now: now.addingTimeInterval(3)), 0)
        XCTAssertEqual(WalnutBLEReconnectBackoff.delay(afterRelease: now, now: now.addingTimeInterval(10)), 0)
        XCTAssertEqual(WalnutBLEReconnectBackoff.delay(afterRelease: now.addingTimeInterval(1), now: now), 3,
                       "A clock correction must not lengthen the release wait")
    }

    func testCancelledDelayedBLEStartNeverResurrectsConnection() {
        let queue = DispatchQueue(label: "walnut.tests.cancelled-link-settle")
        let connection = WalnutBLEConnection(queue: queue, serial: "00000001", password: nil,
                                             progress: { _ in }, completion: { _ in })
        queue.sync {
            connection.start(settleDelay: 0.02)
            XCTAssertFalse(connection.hasStartedBluetooth)
            connection.stop(with: WalnutConnectionError.cancelled)
        }
        let finished = expectation(description: "The delayed start was ignored after cancellation")
        queue.asyncAfter(deadline: .now() + 0.08) {
            XCTAssertFalse(connection.hasStartedBluetooth)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 2)
    }

    func testSessionTimelineBoundedAndOnlySanitizedStages() throws {
        let session = WalnutBluetoothSession()
        session.recordSessionEvent(stage: "connection", outcome: "scanning")
        session.recordSessionEvent(stage: "command", outcome: "send-bolus")
        for _ in 0..<530 {
            session.recordSessionEvent(stage: "read-27", outcome: "complete",
                                       frameCount: 0, declaredCount: 0)
        }
        let events = session.sessionTrace()
        XCTAssertEqual(events.count, 512)
        XCTAssertEqual(events.last?.stage, "read-27")
        XCTAssertEqual(events.last?.outcome, "complete")
        XCTAssertEqual(events.last?.frameCount, 0)
        let bytes = try JSONEncoder().encode(events)
        let json = String(decoding: bytes, as: UTF8.self)
        XCTAssertFalse(json.contains("01234567"))
        XCTAssertFalse(json.contains("123456"))
        XCTAssertFalse(json.contains("send-bolus"), "Old stages must expire at the ring buffer limit")
    }
    func testReadOnlyTraceHasNoCommandOrIdentityAndIsBounded() {
        let session = WalnutBluetoothSession()
        let emptyTBR = ReceivedFrame(type: 0xAA, commandID: 0xA3,
                                     payload: [0x27, 0, 0xFF, 0xFF], recordCount: 0)
        session.recordDiagnosticFrame(request: .status, frame: emptyTBR)
        XCTAssertTrue(session.readTrace().isEmpty, "Status and authentication must not enter the raw trace")
        for _ in 0..<300 {
            session.recordDiagnosticFrame(request: .tempBasals, frame: emptyTBR)
        }
        XCTAssertEqual(session.readTrace().count, 256)
        let latest = session.readTrace().last
        XCTAssertEqual(latest?.request, "27")
        XCTAssertEqual(latest?.recordCount, 0)
        XCTAssertEqual(latest?.payloadHex, "27 00 FF FF")
        session.recordDiagnosticFrame(request: .activeTempBasal,
            frame: ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: [0x0A,0,0,0]))
        XCTAssertEqual(session.readTrace().last?.request, "0A")
    }

    func testTraceDropsCommandPayloadsAndObservedAmounts() {
        let commands: [WalnutCommand] = [
            .bolus(units: 1.275), .tempBasal(unitsPerHour: 0.825, duration: 1800),
            .writeProfile(rates: Array(repeating: 0.725, count: 48)), .selectProfile(index: 7),
            .clock(date: Date(timeIntervalSince1970: 1_790_000_000), timeZone: TimeZone(secondsFromGMT: 0)!),
            .heartbeat(minutes: 5), .settings(payload: [1, 2, 3, 4])
        ]
        for command in commands { XCTAssertEqual(WalnutConnectionState.sending(command).traceCategory, "sending") }
        for amount in [0.0, 1.275, 10.0] { XCTAssertEqual(WalnutConnectionState.delivering(amount).traceCategory, "delivering") }
        XCTAssertEqual(WalnutConnectionState.reading(.boluses).traceCategory, "reading")
    }

    func testTraceDropsErrorDetailsIncludingArbitraryUnderlyingErrors() {
        XCTAssertEqual(WalnutBLEConnection.traceFailureCategory(WalnutConnectionError.timeout("synthetic-private-detail")), "timeout")
        XCTAssertEqual(WalnutBLEConnection.traceFailureCategory(WalnutConnectionError.readFailed("synthetic-private-detail")), "readFailed")
        XCTAssertEqual(WalnutBLEConnection.traceFailureCategory(NSError(domain: "synthetic-private-detail", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "synthetic-private-detail"])), "other")
        XCTAssertEqual(WalnutBLEConnection.traceFailureCategory(WalnutConnectionError.passwordRejected), "authentication")
    }

    func testBuild43HeartbeatRecoversAutomaticallyAfterTransientBluetoothUnavailable() throws {
        let serial = "00000001"
        let firstUnavailable = expectation(description: "initial bluetoothUnavailable reported")
        let recoveredReady = expectation(description: "heartbeat recovers automatically without UI re-entry")
        var attempts = 0
        var sessionRef: WalnutBluetoothSession?
        let session = WalnutBluetoothSession(queue: .main) { connection, _ in
            attempts += 1
            if attempts == 1 {
                DispatchQueue.main.async {
                    connection.stop(with: WalnutConnectionError.bluetoothUnavailable)
                }
            } else {
                DispatchQueue.main.async {
                    if let snap = try? makeWalnutUIResult(readAt: Date()) {
                        connection.keepAliveReady?(snap)
                    }
                    recoveredReady.fulfill()
                }
            }
        }
        session.heartbeatUnavailableRetryIntervalOverride = 0.05
        sessionRef = session
        defer { sessionRef?.configureHeartbeat(serialNumber: serial, minutes: nil, passwordProvider: { nil }, heartbeat: { _ in }, error: { _ in }) }

        var reportedUnavailable = false
        session.configureHeartbeat(serialNumber: serial, minutes: 5, passwordProvider: { nil }, heartbeat: { _ in }) { error in
            if case WalnutConnectionError.bluetoothUnavailable = error, !reportedUnavailable {
                reportedUnavailable = true
                firstUnavailable.fulfill()
            }
        }
        wait(for: [firstUnavailable, recoveredReady], timeout: 3)
        XCTAssertGreaterThanOrEqual(attempts, 2, "Transient bluetoothUnavailable on cold start must auto-reschedule heartbeat")
    }

    func testBuild43JournalDelayExceedingWriteWindowAbortsBeforeFirstByte() throws {
        let serial = "00000001"
        let command = WalnutCommand.bolus(units: 0.2)
        let bolusPacket = try command.packet(serialNumber: serial)
        let reads = try Dictionary(uniqueKeysWithValues: WalnutReadRequest.allCases.map {
            (try $0.packet(serialNumber: serial), $0)
        })
        let done = expectation(description: "stalled journal write blocked before GATT write")
        var uptime: TimeInterval = 500
        var writes = 0
        let session = WalnutBluetoothSession(queue: .main, uptime: { uptime }) { connection, _ in
            let endpoint = WalnutBLEConnection.WriteEndpoint(responseCharacteristic: nil,
                capacity: { 256 }, isReady: { true }) { packet in
                DispatchQueue.main.async {
                    if packet == bolusPacket {
                        writes += 1
                        connection.stop(with: WalnutConnectionError.cancelled)
                        return
                    }
                    guard let request = reads[packet] else { return XCTFail("Unexpected packet") }
                    switch request {
                    case .version:
                        connection.receiveData(self.readFrame([0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
                    case .status:
                        var payload = [UInt8](repeating: 0, count: 90)
                        payload[1] = 0xAA
                        payload.replaceSubrange(46..<52, with: [26, 12, 23, 12, 0, 0])
                        payload[78] = 40
                        payload[28] = 80
                        connection.receiveData(self.readFrame(payload, count: 1))
                    case .profiles:
                        let profile = [UInt8](repeating: 0, count: 2) +
                            Array(repeating: [UInt8(40), 0], count: 48).flatMap { $0 }
                        connection.receiveData(self.readFrame([0x08] + profile.dropFirst(), count: 1))
                    case .boluses, .tempBasals:
                        connection.receiveData(self.readFrame([request.rawValue, 0, 0xFF, 0xFF]))
                    case .finishedTempBasal:
                        connection.receiveData(self.readFrame([request.rawValue, 0xAA]))
                    default:
                        XCTFail("Unexpected request")
                    }
                }
            }
            connection.beginReadExchange(writingTo: endpoint)
        }
        session.execute(serialNumber: serial, password: nil, command: command,
                        validatePreflight: { _ in },
                        beforeWrite: { uptime += 106 },
                        writeCompleted: {}, event: { _ in }) { result in
            XCTAssertEqual((result.failure as? WalnutCommandFailure)?.wasSent, false)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(writes, 0)
    }
}

/// Field diagnostics for reads that end in notFound: why the session scanned, whether the scan timer
/// fired late (app suspended), and the connection steps written to the bench log. Categories only.
final class WalnutScanDiagnosticsTests: XCTestCase {
    func testFailureCategoriesNameEachCauseWithoutDetails() {
        let cases: [(Error, String)] = [
            (WalnutConnectionError.missingServices, "missingServices"),
            (WalnutConnectionError.readFailed("synthetic-private-detail"), "readFailed"),
            (WalnutConnectionError.busy, "busy"),
            (WalnutConnectionError.notRead, "notRead"),
            (WalnutConnectionError.unsupportedVersion("synthetic-private-detail"), "unsupportedVersion"),
            (WalnutProtocolError.truncated, "protocolError"),
            (NSError(domain: "synthetic-private-detail", code: 7,
                     userInfo: [NSLocalizedDescriptionKey: "synthetic-private-detail"]), "other"),
        ]
        for (error, category) in cases {
            XCTAssertEqual(WalnutBLEConnection.traceFailureCategory(error), category)
        }
    }

    // Adapter tests stay free of the CoreBluetooth module (scripts/guard.py); the domains are the
    // documented values of CBErrorDomain and CBATTErrorDomain.
    func testBluetoothErrorOutcomeKeepsOnlyDomainAndCode() {
        let private_ = [NSLocalizedDescriptionKey: "synthetic-private-detail"]
        XCTAssertNil(WalnutBLEConnection.bluetoothErrorOutcome(nil, at: "connect"))
        XCTAssertEqual(WalnutBLEConnection.bluetoothErrorOutcome(
            NSError(domain: "CBErrorDomain", code: 6, userInfo: private_), at: "connect"), "connect-cb-6")
        XCTAssertEqual(WalnutBLEConnection.bluetoothErrorOutcome(
            NSError(domain: "CBATTErrorDomain", code: 5, userInfo: private_), at: "write"), "write-att-5")
        XCTAssertEqual(WalnutBLEConnection.bluetoothErrorOutcome(
            NSError(domain: "synthetic-private-detail", code: 9, userInfo: private_), at: "value"), "value-error")
    }

    func testScanReasonSeparatesCachedFailureFromMissingPeer() {
        XCTAssertEqual(WalnutBLEConnection.scanReason(afterCachedFailure: true, knownPeripheralNotRetrieved: false),
                       "scan-after-cached-failure")
        XCTAssertEqual(WalnutBLEConnection.scanReason(afterCachedFailure: false, knownPeripheralNotRetrieved: true),
                       "scan-known-peer-not-retrieved")
        XCTAssertEqual(WalnutBLEConnection.scanReason(afterCachedFailure: false, knownPeripheralNotRetrieved: false),
                       "scan-no-known-peer")
    }

    func testScanTimerLatenessBuckets() {
        XCTAssertEqual(WalnutBLEConnection.scanTimerOutcome(elapsed: 15.4, scheduled: 15), "scan-timer-on-time")
        XCTAssertEqual(WalnutBLEConnection.scanTimerOutcome(elapsed: 25, scheduled: 15), "scan-timer-late-2-30s")
        XCTAssertEqual(WalnutBLEConnection.scanTimerOutcome(elapsed: 120, scheduled: 15), "scan-timer-late-over-30s")
    }

    func testReadFailureTrailCoversTheWholeAttemptEvenAfterALongSuspension() {
        let now = Date()
        let start = now.addingTimeInterval(-400)
        func entry(_ age: TimeInterval, _ stage: String, _ outcome: String) -> WalnutSessionTraceEntry {
            WalnutSessionTraceEntry(receivedAt: now.addingTimeInterval(-age), stage: stage, outcome: outcome,
                                    frameCount: nil, declaredCount: nil)
        }
        let entries = [
            entry(900, "connection", "stop-notFound"), // previous attempt
            entry(399, "connection", "connect-retrieved"),
            entry(380, "connection", "cached-peer-timeout-rescan"),
            entry(376, "connection", "scan-after-cached-failure"),
            entry(1, "connection", "scan-timer-late-over-30s"),
            entry(1, "connection", "stop-notFound"),
        ]
        XCTAssertEqual(WalnutPumpManager.readFailureTrail(entries, since: start), [
            "connection/connect-retrieved", "connection/cached-peer-timeout-rescan",
            "connection/scan-after-cached-failure", "connection/scan-timer-late-over-30s", "connection/stop-notFound",
        ])
        let register = [entry(10, "read-00", "retry-read"), entry(9, "read-00", "stop-timeout")]
        XCTAssertEqual(WalnutPumpManager.readFailureTrail(register, since: start), ["read-00/retry-read", "read-00/stop-timeout"])
        XCTAssertEqual(WalnutPumpManager.readFailureTrail(entries, since: nil), [])
        let many = (0 ..< 40).map { entry(Double(399 - $0), "connection", "step-\($0)") }
        let trail = WalnutPumpManager.readFailureTrail(many, since: start)
        XCTAssertEqual(trail.count, 24)
        XCTAssertEqual(trail.first, "connection/step-0")
        XCTAssertEqual(trail[8], "…")
        XCTAssertEqual(trail.last, "connection/step-39")
    }

    func testInitialHeartbeatConnectAllowsSingleCachedPeerRetryAndProductionCallbacksStayOffMain() {
        XCTAssertTrue(WalnutBLEConnection.canRetryCachedReadConnection(
            ordinaryRead: false, connecting: true, cachedPeer: true, hasRetried: false,
            error: WalnutConnectionError.timeout("connection"), isInitialHeartbeatConnect: true
        ))
        XCTAssertTrue(WalnutBLEConnection.canRetryCachedReadConnection(
            ordinaryRead: false, connecting: true, cachedPeer: true, hasRetried: false,
            error: WalnutConnectionError.disconnected, isInitialHeartbeatConnect: true
        ))
        XCTAssertFalse(WalnutBLEConnection.canRetryCachedReadConnection(
            ordinaryRead: false, connecting: true, cachedPeer: true, hasRetried: true,
            error: WalnutConnectionError.timeout("connection"), isInitialHeartbeatConnect: true
        ))
        XCTAssertFalse(WalnutBLEConnection.canRetryCachedReadConnection(
            ordinaryRead: false, connecting: true, cachedPeer: true, hasRetried: false,
            error: WalnutConnectionError.timeout("connection"), isInitialHeartbeatConnect: false
        ))

        let session = WalnutBluetoothSession()
        let finished = expectation(description: "production read completion runs off main thread")
        var ranOnMain: Bool?
        session.read(serialNumber: "INVALID", password: nil, progress: { _ in }) { _ in
            ranOnMain = Thread.isMainThread
            finished.fulfill()
        }
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(ranOnMain, false)
    }

    func testPreemptedHeartbeatLogsPreemptedOutcomeInsteadOfFailedCancelled() throws {
        let heartbeatLaunched = expectation(description: "heartbeat launched")
        let readFinished = expectation(description: "read preempted heartbeat")
        var launched = 0
        let session = WalnutBluetoothSession(queue: .main) { link, _ in
            launched += 1
            if launched == 1 {
                heartbeatLaunched.fulfill()
            } else {
                link.stop(with: WalnutConnectionError.disconnected)
            }
        }
        session.configureHeartbeat(serialNumber: "00000001", minutes: 5,
                                   passwordProvider: { nil }, heartbeat: { _ in }, error: { _ in })
        wait(for: [heartbeatLaunched], timeout: 3)
        session.read(serialNumber: "00000001", password: nil, progress: { _ in }) { _ in
            readFinished.fulfill()
        }
        wait(for: [readFinished], timeout: 3)
        let outcomes = session.sessionTrace().filter { $0.stage == "session" }.map(\.outcome)
        XCTAssertTrue(outcomes.contains("preempted-heartbeat"), "Expected preempted-heartbeat, got \(outcomes)")
        XCTAssertFalse(outcomes.contains("failed-cancelled"), "Did not expect failed-cancelled for normal preemption: \(outcomes)")
        session.configureHeartbeat(serialNumber: "00000001", minutes: nil,
                                   passwordProvider: { nil }, heartbeat: { _ in }, error: { _ in })
    }
}
