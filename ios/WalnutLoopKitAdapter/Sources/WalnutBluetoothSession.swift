// SPDX-License-Identifier: AGPL-3.0-only
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
// Swift adaptation (2026-11-10) of atc3 a09dc607db210e8745e7f6f331b4a8793236691a.
// Includes MIT-derived material: Copyright (c) 2026 Yang Li; see Licenses/ApexKit-MIT.txt.
import WalnutProtocol
import WalnutState
import CoreBluetooth
import Foundation
import OSLog
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// Bounded UIBackgroundTask wrapper preventing suspension during BLE settle/handshake gaps
/// without risking indefinite background holds or expiration leaks.
final class WalnutBackgroundActivity {
    typealias BeginHandler = (_ name: String, _ expiration: @escaping () -> Void) -> Int
    typealias EndHandler = (_ id: Int) -> Void
    static var beginOverride: BeginHandler?
    static var endOverride: EndHandler?
    private static let invalidToken = -1

    private let lock = NSLock()
    private var token: Int = WalnutBackgroundActivity.invalidToken
    private var expiryTimer: DispatchWorkItem?

    private var generation: UUID?

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return token != Self.invalidToken
    }

    func begin(name: String, maxDuration: TimeInterval) {
        let next = UUID()
        lock.lock()
        generation = next
        expiryTimer?.cancel()
        expiryTimer = nil
        let previous = token
        token = Self.invalidToken
        lock.unlock()

        // External expiration callbacks can fire before begin returns or after a newer begin.
        let expire: () -> Void = { [weak self] in self?.end(ifCurrent: next) }
        let id: Int
        if let beginHandler = Self.beginOverride {
            id = beginHandler(name, expire)
        } else {
            #if canImport(UIKit) && !os(watchOS)
            let raw = UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expire)
            id = raw == .invalid ? Self.invalidToken : raw.rawValue
            #else
            id = Self.invalidToken
            #endif
        }
        lock.lock()
        let current = generation == next
        if current {
            token = id
            if maxDuration > 0, id != Self.invalidToken {
                let timer = DispatchWorkItem(block: expire)
                expiryTimer = timer
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + maxDuration, execute: timer)
            }
        }
        lock.unlock()
        releaseToken(previous)
        if !current { releaseToken(id) }
    }

    func end() { end(ifCurrent: nil) }

    private func end(ifCurrent expected: UUID?) {
        lock.lock()
        guard expected == nil || generation == expected else {
            lock.unlock()
            return
        }
        generation = nil
        expiryTimer?.cancel()
        expiryTimer = nil
        let id = token
        token = Self.invalidToken
        lock.unlock()
        releaseToken(id)
    }

    private func releaseToken(_ id: Int) {
        guard id != Self.invalidToken else { return }
        if let endHandler = Self.endOverride {
            endHandler(id)
            return
        }
        #if canImport(UIKit) && !os(watchOS)
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: id))
        #endif
    }

    deinit {
        end()
    }
}

// BLE UUIDs and packet transport derived from ApexKit 80fc0171 (MIT).
// B/P handshake order and timing cross-checked with atc3 a09dc607 (AGPL-3.0).
// A single connection serializes reads and commands. Bolus cancellation preempts the live bolus watch.
/// Short-lived, opt-in export of responses from history requests only.
/// Never includes GATT writes, credentials, serial numbers, or auth notifications.
public struct WalnutReadTraceEntry: Codable {
    public let receivedAt: Date
    public let request: String
    public let recordCount: Int
    public let payloadHex: String
}
public protocol WalnutReadTraceProvider: AnyObject {
    func readTrace() -> [WalnutReadTraceEntry]
}

/// Sanitized in-memory bench log. No serial, password, raw GATT writes, or insulin amounts.
/// The associated operation journal lives in the manager and is exported on user action.
public struct WalnutSessionTraceEntry: Codable, Equatable, Sendable {
    public let receivedAt: Date
    public let stage: String
    public let outcome: String
    public let frameCount: Int?
    public let declaredCount: Int?
}
public protocol WalnutSessionTraceProvider: AnyObject {
    func sessionTrace() -> [WalnutSessionTraceEntry]
}

// An ATC3 BLE link may remain active on the radio briefly after CoreBluetooth releases it.
// The pinned Android donor waits three seconds after a released link before reconnecting.
// This guard schedules ONLY the next connection. It never sends another pump command.
enum WalnutBLEReconnectBackoff {
    static let releasedLinkSettle: TimeInterval = 3
    static func delay(afterRelease lastRelease: Date?, now: Date) -> TimeInterval {
        guard let lastRelease else { return 0 }
        let elapsed = max(0, now.timeIntervalSince(lastRelease))
        return max(0, releasedLinkSettle - elapsed)
    }
}

public final class WalnutBluetoothSession: WalnutPreflightTransport, WalnutHeartbeatTransport,
                                           WalnutReadTraceProvider, WalnutSessionTraceProvider {
    private let queue: DispatchQueue
    private let callbackQueue: DispatchQueue
    private let launchConnection: (WalnutBLEConnection, TimeInterval) -> Void
    private let uptime: () -> TimeInterval?
    // Bound the lifetime of a manual approval across both preflight connections.
    private static let bolusPreflightBudget: TimeInterval = 120
    private static let maxJournalPersistenceWriteDelay: TimeInterval = 5
    private var connection: WalnutBLEConnection?
    // Owned by the serialized transport queue; set when the previous BLE session ends.
    private var lastLinkReleaseAt: Date?
    private var lastCompletedReadOrCommandAt: Date?
    private var lastHeartbeatSignalAt: Date?
    private var currentSessionBackground: WalnutBackgroundActivity?
    private let heartbeatBackground = WalnutBackgroundActivity()
    var heartbeatWatchdogIntervalOverride: TimeInterval?
    var heartbeatInitialConnectTimeoutOverride: TimeInterval?
    private let traceLock = NSLock()
    private let tracePersistenceQueue = DispatchQueue(label: "org.trioplus.walnut.ble-trace-io", qos: .utility)
    private var sessionTraceFileURL: URL?
    private var traceEntries: [WalnutReadTraceEntry] = []
    private var sessionEntries: [WalnutSessionTraceEntry] = []
    public func sessionTrace() -> [WalnutSessionTraceEntry] {
        traceLock.lock()
        defer { traceLock.unlock() }
        return sessionEntries
    }
    func setSessionTraceFileURL(_ url: URL?) {
        traceLock.lock()
        sessionTraceFileURL = url
        traceLock.unlock()
    }
    func currentSessionTraceFileURL() -> URL? {
        traceLock.lock()
        defer { traceLock.unlock() }
        return sessionTraceFileURL
    }
    private func scheduleSessionTraceFlush() {
        traceLock.lock()
        let entries = sessionEntries
        let targetURL = sessionTraceFileURL
        traceLock.unlock()
        guard let targetURL, !entries.isEmpty else { return }
        tracePersistenceQueue.async {
            Self.writeSessionTrace(entries, to: targetURL)
        }
    }
    func flushSessionTraceForTesting() {
        scheduleSessionTraceFlush()
        tracePersistenceQueue.sync {}
    }
    private static func writeSessionTrace(_ entries: [WalnutSessionTraceEntry], to url: URL) {
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(entries) else { return }
        try? data.write(to: url, options: .atomic)
    }
    func recordSessionEvent(stage: String, outcome: String,
                            frameCount: Int? = nil, declaredCount: Int? = nil) {
        let entry = WalnutSessionTraceEntry(receivedAt: Date(), stage: stage,
                                            outcome: outcome, frameCount: frameCount,
                                            declaredCount: declaredCount)
        traceLock.lock()
        sessionEntries.append(entry)
        if sessionEntries.count > 512 { sessionEntries.removeFirst(sessionEntries.count - 512) }
        traceLock.unlock()
    }
    public func readTrace() -> [WalnutReadTraceEntry] {
        traceLock.lock()
        defer { traceLock.unlock() }
        return traceEntries
    }
    func recordDiagnosticFrame(request: WalnutReadRequest, frame: ReceivedFrame) {
        // Whitelist read-only records relevant to TBR parse failures.
        guard [.tempBasals, .activeTempBasal, .finishedTempBasal, .refills].contains(request) else { return }
        let entry = WalnutReadTraceEntry(
            receivedAt: Date(),
            request: String(format: "%02X", request.rawValue),
            recordCount: Int(frame.recordCount),
            payloadHex: frame.payload.map { String(format: "%02X", $0) }.joined(separator: " "))
        traceLock.lock()
        traceEntries.append(entry)
        if traceEntries.count > 256 { traceEntries.removeFirst(traceEntries.count - 256) }
        traceLock.unlock()
    }
    private struct HeartbeatConfiguration {
        let serial: String, minutes: Int, generation: UUID
        let passwordProvider: () throws -> String?
        let received: (Date) -> Void
        let error: (Error) -> Void
    }
    // Configuration changes run on the BLE queue. The callback queue reads a
    // snapshot under this lock so a same-period refresh can replace its handlers.
    private let heartbeatLock = NSLock()
    private var heartbeatConfiguration: HeartbeatConfiguration?
    private var heartbeatReconnect: DispatchWorkItem?
    private var heartbeatWatchdog: DispatchWorkItem?
    private var heartbeatWatchdogDeadline: Date?
    private let heartbeatNow: () -> Date
    private let scheduleWatchdog: (TimeInterval, DispatchWorkItem) -> Void
    private var heartbeatBlocked = false
    var heartbeatUnavailableRetryIntervalOverride: TimeInterval?
    public convenience init() {
        let defaultTraceURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Apex", isDirectory: true)
            .appendingPathComponent("ble-session-trace.json")
        self.init(
            queue: DispatchQueue(label: "org.trioplus.walnut.bluetooth"),
            callbackQueue: DispatchQueue(label: "org.trioplus.walnut.session-callbacks", qos: .userInitiated),
            sessionTraceFileURL: defaultTraceURL
        ) { connection, delay in
            connection.start(settleDelay: delay)
        }
    }
    init(queue: DispatchQueue,
         callbackQueue: DispatchQueue = .main,
         uptime: @escaping () -> TimeInterval? = { ProcessInfo.processInfo.systemUptime },
         sessionTraceFileURL: URL? = nil,
         heartbeatNow: @escaping () -> Date = Date.init,
         scheduleWatchdog: ((TimeInterval, DispatchWorkItem) -> Void)? = nil,
         launchConnection: @escaping (WalnutBLEConnection, TimeInterval) -> Void) {
        self.queue = queue
        self.callbackQueue = callbackQueue
        self.uptime = uptime
        self.sessionTraceFileURL = sessionTraceFileURL
        self.heartbeatNow = heartbeatNow
        self.scheduleWatchdog = scheduleWatchdog ?? { delay, work in
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
        self.launchConnection = launchConnection
    }
    deinit {
        heartbeatReconnect?.cancel()
        cancelHeartbeatWatchdog()
        currentSessionBackground?.end()
        currentSessionBackground = nil
        heartbeatBackground.end()
        let connection = connection
        queue.async { connection?.stop(with: WalnutConnectionError.cancelled) }
    }
    private func prepare(_ connection: WalnutBLEConnection, serial: String) {
        connection.observedReadFrame = { [weak self] request, frame in
            self?.recordDiagnosticFrame(request: request, frame: frame)
        }
        connection.observedDiagnosticEvent = { [weak self] stage, outcome, frames, declared in
            self?.recordSessionEvent(stage: stage, outcome: outcome,
                                     frameCount: frames, declaredCount: declared)
        }
        let key = "apex.peripheral." + serial
        connection.knownPeripheralID = UserDefaults.standard.string(forKey: key).flatMap(UUID.init(uuidString:))
        connection.identified = { id in UserDefaults.standard.set(id.uuidString, forKey: key) }
        connection.heartbeat = { [weak self] _ in
            self?.recordSessionEvent(stage: "heartbeat", outcome: "pump-0xA5")
            self?.receivedHeartbeat(from: serial, at: Date())
        }
    }
    private func startConnection(_ connection: WalnutBLEConnection) {
        let delay = WalnutBLEReconnectBackoff.delay(afterRelease: lastLinkReleaseAt, now: Date())
        launchConnection(connection, delay)
    }
    private func heartbeatCallbacks(for generation: UUID) -> HeartbeatConfiguration? {
        heartbeatLock.lock()
        defer { heartbeatLock.unlock() }
        guard heartbeatConfiguration?.generation == generation else { return nil }
        return heartbeatConfiguration
    }
    private func receivedHeartbeat(from serial: String, at date: Date) {
        guard let configuration = heartbeatConfiguration, configuration.serial == serial else { return }
        lastHeartbeatSignalAt = date
        let generation = configuration.generation
        callbackQueue.async { [weak self] in
            self?.heartbeatCallbacks(for: generation)?.received(date)
        }
    }
    private func reportHeartbeatError(_ error: Error, configuration: HeartbeatConfiguration) {
        let generation = configuration.generation
        callbackQueue.async { [weak self] in
            self?.heartbeatCallbacks(for: generation)?.error(error)
        }
    }
    private func cancelHeartbeatWatchdog() {
        heartbeatWatchdog?.cancel()
        heartbeatWatchdog = nil
        heartbeatWatchdogDeadline = nil
    }
    private func armHeartbeatWatchdog(for connection: WalnutBLEConnection, until deadline: Date) {
        heartbeatWatchdog?.cancel()
        heartbeatWatchdogDeadline = deadline
        let watchdog = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection,
                  self.connection === connection,
                  self.heartbeatWatchdogDeadline == deadline,
                  !connection.isWaitingForBluetooth,
                  !connection.hasReachedKeepAliveIdle else { return }
            self.recordSessionEvent(stage: "heartbeat", outcome: "watchdog-restart")
            self.cancelHeartbeatWatchdog()
            connection.stop(with: WalnutConnectionError.cancelled)
            self.scheduleHeartbeat(after: self.heartbeatWatchdogIntervalOverride != nil ? 0.01 : 1)
        }
        heartbeatWatchdog = watchdog
        scheduleWatchdog(max(0, deadline.timeIntervalSince(heartbeatNow())), watchdog)
    }
    private func preemptHeartbeat() {
        if let pending = heartbeatReconnect {
            pending.cancel()
            heartbeatReconnect = nil
            // A cancelled settle never reaches startHeartbeat() to replace its assertion.
            heartbeatBackground.end()
        }
        cancelHeartbeatWatchdog()
        if connection?.isHeartbeatOnly == true {
            connection?.markPreempted()
            connection?.stop(with: WalnutConnectionError.cancelled)
        }
    }
    public func configureHeartbeat(serialNumber: String, minutes: Int?,
                                   passwordProvider: @escaping () throws -> String?,
                                   heartbeat: @escaping (Date) -> Void, error: @escaping (Error) -> Void) {
        queue.async {
            guard let minutes else {
                self.heartbeatLock.lock()
                self.heartbeatConfiguration = nil
                self.heartbeatLock.unlock()
                self.heartbeatBlocked = false
                self.preemptHeartbeat()
                return
            }
            guard WalnutReadRequest.validSerial(serialNumber), (1...255).contains(minutes) else {
                self.callbackQueue.async { error(WalnutCommandError.invalidHeartbeat) }; return
            }
            // Callback/password providers are refreshed without interrupting a working same-period link.
            let old = self.heartbeatConfiguration
            let generation = old?.serial == serialNumber && old?.minutes == minutes ? old!.generation : UUID()
            self.heartbeatLock.lock()
            self.heartbeatConfiguration = HeartbeatConfiguration(serial: serialNumber, minutes: minutes,
                generation: generation,
                passwordProvider: passwordProvider, received: heartbeat, error: error)
            self.heartbeatLock.unlock()
            self.heartbeatBlocked = false
            if old?.serial != serialNumber || old?.minutes != minutes {
                self.preemptHeartbeat()
            } else if self.connection?.isHeartbeatOnly == true,
                      self.connection?.hasReachedKeepAliveIdle == false,
                      let deadline = self.heartbeatWatchdogDeadline, self.heartbeatNow() >= deadline {
                self.recordSessionEvent(stage: "heartbeat", outcome: "watchdog-restart")
                self.preemptHeartbeat()
            }
            self.scheduleHeartbeat()
        }
    }
    static func shouldEmitCatchUpHeartbeat(lastCompletedReadOrCommandAt: Date?,
                                           lastHeartbeatSignalAt: Date?,
                                           minutes: Int,
                                           now: Date) -> Bool {
        guard let lastActivity = [lastCompletedReadOrCommandAt, lastHeartbeatSignalAt].compactMap({ $0 }).max() else {
            return false
        }
        return now.timeIntervalSince(lastActivity) >= TimeInterval(minutes * 60)
    }
    private func scheduleHeartbeat(after delay: TimeInterval = 0.3) {
        guard heartbeatConfiguration != nil, !heartbeatBlocked, connection == nil else { return }
        heartbeatBackground.begin(name: "walnut.heartbeat.settle", maxDuration: 8)
        heartbeatReconnect?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.startHeartbeat() }
        heartbeatReconnect = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }
    private func startHeartbeat() {
        heartbeatReconnect = nil
        guard let configuration = heartbeatConfiguration, !heartbeatBlocked, connection == nil else {
            heartbeatBackground.end()
            return
        }
        heartbeatBackground.begin(name: "walnut.heartbeat.connect", maxDuration: 30)
        do {
            let password = try configuration.passwordProvider()
            let operation = WalnutBLEOperation(command: .heartbeat(minutes: configuration.minutes),
                                               callbackQueue: callbackQueue,
                                               beforeWrite: {}, event: { _ in }, completion: { _ in })
            let connection = WalnutBLEConnection(queue: queue, serial: configuration.serial, password: password,
                progress: { _ in }, operation: operation) { [weak self] result in
                guard let self else { return }
                self.cancelHeartbeatWatchdog()
                self.lastLinkReleaseAt = Date()
                self.connection = nil
                self.heartbeatBackground.end()
                self.scheduleSessionTraceFlush()
                    guard self.heartbeatConfiguration?.generation == configuration.generation else { return }
                    if case .failure(let failure) = result {
                        if case WalnutConnectionError.cancelled = failure { return }
                        switch failure {
                        case WalnutConnectionError.passwordRequired, WalnutConnectionError.passwordRejected,
                             WalnutConnectionError.bluetoothDenied,
                             WalnutConnectionError.commandRejected,
                             WalnutConnectionError.unsupportedVersion, WalnutProtocolError.passwordRequired,
                             WalnutProtocolError.passwordRejected, WalnutProtocolError.invalidPassword:
                            self.heartbeatBlocked = true
                        default: break
                        }
                        self.reportHeartbeatError(failure, configuration: configuration)
                        let retryDelay: TimeInterval
                        if case WalnutConnectionError.bluetoothUnavailable = failure {
                            retryDelay = self.heartbeatUnavailableRetryIntervalOverride ?? 5
                        } else {
                            retryDelay = 1
                        }
                        // Reconnection repeats only the idempotent heartbeat configuration, never a dose.
                        self.scheduleHeartbeat(after: retryDelay)
                    }
                }
            prepare(connection, serial: configuration.serial)
            if let timeout = heartbeatInitialConnectTimeoutOverride {
                connection.heartbeatInitialConnectTimeout = timeout
            }
            connection.restorationIdentifier = (Bundle.main.bundleIdentifier ?? WalnutPumpManager.legacyService) + ".heartbeat." + configuration.serial
            let watchdogDelay = heartbeatWatchdogIntervalOverride ?? TimeInterval(max(2, configuration.minutes) * 60)
            let initialDeadline = heartbeatNow().addingTimeInterval(watchdogDelay)
            connection.onHeartbeatConnectingWait = { [weak self, weak connection] passive in
                guard let self, let connection, self.connection === connection else { return }
                // The pump can start advertising just after the next 0xA5 period. Extend only
                // the post-scan passive connect, once relative to the original deadline.
                if passive, self.heartbeatWatchdogIntervalOverride == nil,
                   self.heartbeatWatchdogDeadline == initialDeadline {
                    self.armHeartbeatWatchdog(for: connection, until: initialDeadline.addingTimeInterval(90))
                }
                self.heartbeatBackground.end()
            }
            connection.onHeartbeatWokeFromConnect = { [weak self] in
                self?.cancelHeartbeatWatchdog()
                self?.heartbeatBackground.begin(name: "walnut.heartbeat.handshake", maxDuration: 8)
            }
            connection.keepAliveReady = { [weak self] snapshot in
                operation.finish(snapshot: snapshot, error: nil)
                guard let self else { return }
                self.cancelHeartbeatWatchdog()
                self.heartbeatBackground.end()
                self.scheduleSessionTraceFlush()
                let now = Date()
                if Self.shouldEmitCatchUpHeartbeat(lastCompletedReadOrCommandAt: self.lastCompletedReadOrCommandAt,
                                                   lastHeartbeatSignalAt: self.lastHeartbeatSignalAt,
                                                   minutes: configuration.minutes,
                                                   now: now) {
                    self.recordSessionEvent(stage: "heartbeat", outcome: "catchup-overdue")
                    self.receivedHeartbeat(from: configuration.serial, at: now)
                }
            }
            connection.linkUnavailable = { [weak self] failure in
                // poweredOn starts a fresh authenticated link. While powered off, neither
                // the timer nor a same-period refresh should restart this central.
                self?.cancelHeartbeatWatchdog()
                self?.heartbeatBackground.end()
                self?.reportHeartbeatError(failure, configuration: configuration)
            }
            self.connection = connection
            self.armHeartbeatWatchdog(for: connection, until: initialDeadline)
            self.startConnection(connection)
        } catch {
            heartbeatBlocked = true
            heartbeatBackground.end()
            reportHeartbeatError(error, configuration: configuration)
        }
    }
    public func read(serialNumber: String, password: String?, progress: @escaping (WalnutConnectionState) -> Void,
                     completion: @escaping (Result<WalnutReadResult, Error>) -> Void) {
        read(serialNumber: serialNumber, password: password, requireInactiveTempBasalRecord: false,
             progress: progress, completion: completion)
    }

    func read(serialNumber: String, password: String?, previous: WalnutReadResult? = nil, journal: PumpStoreSnapshot? = nil, includeServiceHistory: Bool = true, requireInactiveTempBasalRecord: Bool, readClockActiveBasal: Bool = false,
              progress: @escaping (WalnutConnectionState) -> Void,
              completion: @escaping (Result<WalnutReadResult, Error>) -> Void) {
        queue.async {
            self.preemptHeartbeat()
            guard self.connection == nil else {
                self.callbackQueue.async { completion(.failure(WalnutConnectionError.busy)) }; return
            }
            let sessionBackground = WalnutBackgroundActivity()
            sessionBackground.begin(name: "walnut.read", maxDuration: 25)
            self.currentSessionBackground = sessionBackground
            let connection = WalnutBLEConnection(queue: self.queue, serial: serialNumber, password: password,
                progress: progress, requireInactiveTempBasalRecord: requireInactiveTempBasalRecord) { result in
                let finishedAt = Date()
                self.lastLinkReleaseAt = finishedAt
                if case .success = result { self.lastCompletedReadOrCommandAt = finishedAt }
                self.connection = nil
                if self.currentSessionBackground === sessionBackground { self.currentSessionBackground = nil }
                self.scheduleSessionTraceFlush()
                self.callbackQueue.async { completion(result) }
                self.scheduleHeartbeat()
                sessionBackground.end()
            }
            connection.readClockActiveBasal = readClockActiveBasal
            connection.includeServiceHistory = includeServiceHistory
            connection.previousPicture = previous
            connection.previousJournal = journal
            self.prepare(connection, serial: serialNumber)
            self.connection = connection
            self.startConnection(connection)
        }
    }
    public func execute(serialNumber: String, password: String?, command: WalnutCommand,
                        beforeWrite: @escaping () throws -> Void, writeCompleted: @escaping () throws -> Void,
                        event: @escaping (WalnutCommandObservation) -> Void,
                        completion: @escaping (Result<WalnutCommandResult, Error>) -> Void) {
        execute(serialNumber: serialNumber, password: password, command: command, validatePreflight: { _ in },
                beforeWrite: beforeWrite, writeCompleted: writeCompleted, event: event, completion: completion)
    }
    public func execute(serialNumber: String, password: String?, command: WalnutCommand,
                        validatePreflight: @escaping (WalnutReadResult) throws -> Void,
                        beforeWrite: @escaping () throws -> Void, writeCompleted: @escaping () throws -> Void,
                        event: @escaping (WalnutCommandObservation) -> Void,
                        completion: @escaping (Result<WalnutCommandResult, Error>) -> Void) {
        execute(serialNumber: serialNumber, password: password, command: command, reconnectPreflight: false,
                validatePreflight: validatePreflight, beforeWrite: beforeWrite, writeCompleted: writeCompleted,
                event: event, completion: completion)
    }
    func execute(serialNumber: String, password: String?, command: WalnutCommand, reconnectPreflight: Bool,
                 needsFullBolusPreflight: Bool = false, synchronizingClock: Bool = false,
                 clockPacket: (() throws -> Data)? = nil,
                 validatePreflight: @escaping (WalnutReadResult) throws -> Void,
                 beforeWrite: @escaping () throws -> Void, writeCompleted: @escaping () throws -> Void,
                 event: @escaping (WalnutCommandObservation) -> Void,
                 completion: @escaping (Result<WalnutCommandResult, Error>) -> Void) {
        let guardedBeforeWrite: () throws -> Void = { [uptime = self.uptime] in
            let started = uptime()
            try beforeWrite()
            if let started, let finished = uptime(), finished - started > Self.maxJournalPersistenceWriteDelay {
                throw WalnutConnectionError.notRead
            }
        }
        let operation = WalnutBLEOperation(command: command, needsFullBolusPreflight: needsFullBolusPreflight,
                                         callbackQueue: callbackQueue,
                                         validatePreflight: validatePreflight,
                                         beforeWrite: guardedBeforeWrite, writeCompleted: writeCompleted, event: event, completion: completion)
        operation.synchronizingClock = synchronizingClock
        operation.clockPacket = clockPacket
        let writeBefore = uptime().map { $0 + Self.bolusPreflightBudget }
        let reconnectBefore = reconnectPreflight && command.isBolus ? writeBefore : nil
        if let writeBefore {
            operation.canWriteAfterReconnect = { [uptime = self.uptime] in
                uptime().map { $0 < writeBefore } == true
            }
        }
        queue.async {
            do { _ = try command.packet(serialNumber: serialNumber) }
            catch { operation.finish(snapshot: nil, error: error); return }
            self.preemptHeartbeat()
            if let current = self.connection {
                if command.isCancelBolus && current.requestBolusCancellation(operation, serial: serialNumber) { return }
                if command.isCancelBolus && current.isReadingOnly {
                    current.stop(with: WalnutConnectionError.cancelled)
                } else {
                    operation.finish(snapshot: nil, error: WalnutConnectionError.busy); return
                }
            }
            let sessionBackground = WalnutBackgroundActivity()
            sessionBackground.begin(name: "walnut.command", maxDuration: 25)
            self.currentSessionBackground = sessionBackground
            self.startCommandConnection(serial: serialNumber, password: password, operation: operation,
                                        reconnectBefore: reconnectBefore, sessionBackground: sessionBackground)
        }
    }

    private func startCommandConnection(serial: String, password: String?, operation: WalnutBLEOperation,
                                        reconnectBefore: TimeInterval?,
                                        sessionBackground: WalnutBackgroundActivity) {
        let connection = WalnutBLEConnection(queue: queue, serial: serial, password: password,
            progress: { _ in }, operation: operation) { result in
            let finishedAt = Date()
            self.lastLinkReleaseAt = finishedAt
            if case .success = result { self.lastCompletedReadOrCommandAt = finishedAt }
            self.connection = nil
            switch result {
            case .success(let snapshot):
                operation.finish(snapshot: snapshot, error: nil)
            case .failure(let timeout as WalnutDosingPreflightTimeout):
                if timeout.permitsManualBolusReconnect, let reconnectBefore,
                   let now = self.uptime(), now < reconnectBefore, !operation.boundary.wasSent {
                    self.recordSessionEvent(stage: "read-0B", outcome: "restart-preflight-on-new-link")
                    self.scheduleSessionTraceFlush()
                    operation.preflightSnapshot = nil
                    operation.canWriteAfterReconnect = { [uptime = self.uptime] in
                        uptime().map { $0 < reconnectBefore } == true
                    }
                    sessionBackground.begin(name: "walnut.command.reconnect", maxDuration: 25)
                    self.startCommandConnection(serial: serial, password: password, operation: operation,
                                                reconnectBefore: nil, sessionBackground: sessionBackground)
                    return
                }
                operation.finish(snapshot: nil, error: timeout)
            case .failure(let error):
                operation.finish(snapshot: nil, error: error)
            }
            self.scheduleSessionTraceFlush()
            if self.currentSessionBackground === sessionBackground { self.currentSessionBackground = nil }
            self.scheduleHeartbeat()
            sessionBackground.end()
        }
        prepare(connection, serial: serial)
        self.connection = connection
        startConnection(connection)
    }

    // The manager's read also includes credential lookup and callback delivery.
    // During either step a retained heartbeat may own the BLE link.
    func cancelRead() {
        queue.async {
            guard let connection = self.connection, connection.isReadingOnly else { return }
            connection.stop(with: WalnutConnectionError.cancelled)
        }
    }
    public func cancel() { queue.async { self.connection?.stop(with: WalnutConnectionError.cancelled) } }
}

struct WalnutDosingPreflightTimeout: LocalizedError {
    let request: WalnutReadRequest
    let cause: Error
    let permitsManualBolusReconnect: Bool

    var errorDescription: String? { cause.localizedDescription }
}

final class WalnutBLEOperation {
    var synchronizingClock = false
    var clockPacket: (() throws -> Data)?
    var preflightRequests: [WalnutReadRequest] {
        if synchronizingClock && command == .cancelTempBasal {
            return [.version, .status, .boluses, .activeTempBasal]
        }
        return command.preflightRequests
    }
    let command: WalnutCommand
    let needsFullBolusPreflight: Bool
    let beforeWrite: () throws -> Void
    let writeCompleted: () throws -> Void
    let validatePreflight: (WalnutReadResult) throws -> Void
    var preflightSnapshot: WalnutReadResult?
    var canWriteAfterReconnect: (() -> Bool)?
    private let callbackQueue: DispatchQueue
    private let eventHandler: (WalnutCommandObservation) -> Void
    private var completion: ((Result<WalnutCommandResult, Error>) -> Void)?
    let boundary = WalnutTransmissionBoundary()
    var accepted = false, rejected = false
    var acknowledged = false
    var deliveredUnits: Double?
    var terminalObserved = false
    init(command: WalnutCommand, needsFullBolusPreflight: Bool = false,
         callbackQueue: DispatchQueue = .main,
         validatePreflight: @escaping (WalnutReadResult) throws -> Void = { _ in },
         beforeWrite: @escaping () throws -> Void, writeCompleted: @escaping () throws -> Void = {},
         event: @escaping (WalnutCommandObservation) -> Void,
         completion: @escaping (Result<WalnutCommandResult, Error>) -> Void) {
        self.command = command; self.beforeWrite = beforeWrite; self.writeCompleted = writeCompleted
        self.needsFullBolusPreflight = needsFullBolusPreflight
        self.callbackQueue = callbackQueue
        self.validatePreflight = validatePreflight
        eventHandler = event; self.completion = completion
    }
    func emit(_ event: WalnutCommandObservation) { callbackQueue.async { self.eventHandler(event) } }
    func accept() {
        guard !accepted else { return }; accepted = true; emit(.accepted)
    }
    func finishCancellationWithoutWrite(snapshot: WalnutReadResult?) {
        guard let completion else { return }; self.completion = nil
        let result = WalnutCommandResult(command: command, snapshot: snapshot, wasSent: false, accepted: false)
        callbackQueue.async { completion(.success(result)) }
    }
    func finish(snapshot: WalnutReadResult?, error: Error?) {
        guard let completion else { return }; self.completion = nil
        let result: Result<WalnutCommandResult, Error>
        if let error {
            result = .failure(WalnutCommandFailure(kind: rejected ? .rejected : boundary.wasSent ? .unknown : .notSent,
                                                underlyingError: error, wasSent: boundary.wasSent))
        } else if accepted || terminalObserved {
            result = .success(WalnutCommandResult(command: command, snapshot: snapshot, wasSent: boundary.wasSent,
                                               accepted: accepted, deliveredUnits: deliveredUnits))
        } else {
            result = .failure(WalnutCommandFailure(kind: boundary.wasSent ? .unknown : .notSent,
                                                underlyingError: WalnutConnectionError.cancelled, wasSent: boundary.wasSent))
        }
        callbackQueue.async { completion(result) }
    }
}

final class WalnutBLEConnection: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private static let log = os.Logger(subsystem: "org.trioplus.walnut.native.v1", category: "Bluetooth")
    private static let readService = CBUUID(string: "FFE0")
    private static let writeService = CBUUID(string: "FFE5")
    private static let authService = CBUUID(string: "FFC0")
    private static let readCharacteristic = CBUUID(string: "FFE4")
    private static let writeCharacteristic = CBUUID(string: "FFE9")
    private static let authWrite = CBUUID(string: "FFC1")
    private static let authNotify = CBUUID(string: "FFC2")
    private let queue: DispatchQueue
    private let serial: String
    private var password: String?
    private let progress: (WalnutConnectionState) -> Void
    private var completion: ((Result<WalnutReadResult, Error>) -> Void)?
    var includeServiceHistory = false
    var readClockActiveBasal = false
    var previousPicture: WalnutReadResult?
    var previousJournal: PumpStoreSnapshot?
    private var runningBolusSamples = 0
    private var quietBolusStatus = false
    private var journalReads = WalnutJournalReads()
    private var readAttempts = 0
    var knownPeripheralID: UUID?
    var identified: ((UUID) -> Void)?
    var heartbeat: ((WalnutHeartbeat) -> Void)?
    var restorationIdentifier: String?
    var keepAliveReady: ((WalnutReadResult) -> Void)?
    var onHeartbeatConnectingWait: ((_ passive: Bool) -> Void)?
    var onHeartbeatWokeFromConnect: (() -> Void)?
    var linkUnavailable: ((Error) -> Void)?
    var observedReadFrame: ((WalnutReadRequest, ReceivedFrame) -> Void)?
    var observedDiagnosticEvent: ((String, String, Int?, Int?) -> Void)?
    var commandReplyTimeoutOverride: TimeInterval?
    private func diagnostic(stage: String, outcome: String, frames: Int? = nil, declared: Int? = nil) {
        observedDiagnosticEvent?(stage, outcome, frames, declared)
    }
    private static func commandName(_ command: WalnutCommand) -> String {
        switch command {
        case .bolus: return "bolus"
        case .cancelBolus: return "cancelBolus"
        case .tempBasal: return "tempBasal"
        case .cancelTempBasal: return "cancelTempBasal"
        case .suspend: return "suspend"
        case .resume: return "resume"
        case .writeProfile: return "writeProfile"
        case .selectProfile: return "selectProfile"
        case .clock: return "clock"
        case .settings: return "settings"
        case .heartbeat: return "heartbeat"
        }
    }
    private var phaseName: String {
        switch phase {
        case .read: return "refresh"
        case .preflight: return "preflight"
        case .control: return "control"
        case .postflight: return "postflight"
        case .idle: return "idle"
        }
    }
    private var waitingForBluetooth = false
    private var reportedIdleReady = false
    var heartbeatInitialConnectTimeout: TimeInterval = 12
    private var passiveHeartbeatWait = false
    private var preemptedHeartbeat = false
    func markPreempted() { preemptedHeartbeat = true }
    var isWaitingForBluetooth: Bool { waitingForBluetooth }
    var hasReachedKeepAliveIdle: Bool { reportedIdleReady }
    var isHeartbeatOnly: Bool { keepAliveReady != nil }
    private enum Phase { case read, preflight, control, postflight, idle }
    private var phase: Phase
    private let operation: WalnutBLEOperation?
    private var cancellingOperation: WalnutBLEOperation?
    private var activeControl: WalnutBLEOperation?
    private var controlWrite: WriteEndpoint?
    private var postflightStatusRead = false
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var tryingCachedPeer = false
    private var advertisementRetryPeer: UUID?
    private var reportedIgnoredIdentifier = false
    private var write: CBCharacteristic?, read: CBCharacteristic?, authWrite: CBCharacteristic?, authNotify: CBCharacteristic?
    private var dataWriteEndpoint: WriteEndpoint?
    private var discoveriesRemaining = 0
    private var authenticationRequired = false
    private var authenticationAccepted = false
    private var waitingForAuth = false
    private var stage: WalnutConnectionState = .idle
    private var deadline: DispatchWorkItem?, quiet: DispatchWorkItem?, settle: DispatchWorkItem?
    private var request: WalnutReadRequest?
    private var collector: WalnutReadCollector?
    private var decoder = ReceivedFrameDecoder()
    private var handshake = WalnutHandshake()
    struct WriteEndpoint {
        let responseCharacteristic: CBCharacteristic?
        let capacity: () -> Int
        let isReady: () -> Bool
        let write: (Data) -> Void
    }
    private struct WriteJob {
        var data: Data
        let endpoint: WriteEndpoint
        let clockPacket: (() throws -> Data)?
        let readRequest: WalnutReadRequest?
        let boundary: WalnutTransmissionBoundary?
        let beforeWrite: (() throws -> Void)?
        let canContinueWrite: (() -> Bool)?
        let writeCompleted: (() throws -> Void)?
        let lastChunkQueued: (() -> Void)?
        let replyTimeout: (TimeInterval, Error)?
        var offset = 0
        var awaitingResponse = false
    }
    private var writeJob: WriteJob?
    private var pendingWriteJobs: [WriteJob] = []
    private var version: WalnutVersion?, status: WalnutStatus?, statusV2: WalnutStatusV2?
    private var profiles: [WalnutBasalProfile] = [], boluses: [WalnutBolusRecord] = [], tempBasals: [WalnutTempBasalRecord] = []
    private var issues: [String] = []
    private var bolusCount = 0, tempBasalCount = 0
    private var statusReadAt: Date?
    private var interruptedRead: WalnutReadInterruption?
    private var inactiveTempBasalStatusConfirmedAt: Date?
    private let requireInactiveTempBasalRecord: Bool
    private var fullBoluses: [WalnutBolusRecord]?, fullBolusCount: Int?
    private var fullBolusComplete = false
    private var dailyCounterAnchor: PumpDailyCounterAnchor?
    private var activeTempBasal: WalnutActiveTempBasal?, finishedTempBasal: WalnutFinishedTempBasal?
    private var alarms: [WalnutAlarmRecord] = [], refills: [WalnutRefillRecord] = []
    private var completedReads: [UInt8] = []
    private var requests: [WalnutReadRequest] = [.version, .status, .statusV2, .profiles, .boluses, .tempBasals]
    private var requestIndex = 0

    init(queue: DispatchQueue, serial: String, password: String?, progress: @escaping (WalnutConnectionState) -> Void,
         operation: WalnutBLEOperation? = nil, requireInactiveTempBasalRecord: Bool = false,
         completion: @escaping (Result<WalnutReadResult, Error>) -> Void) {
        self.queue = queue; self.serial = serial; self.password = password
        self.progress = progress; self.completion = completion; self.operation = operation
        self.requireInactiveTempBasalRecord = requireInactiveTempBasalRecord
        phase = operation == nil ? .read : .preflight
        if let operation { requests = operation.preflightRequests }
    }
    // Test-visible observation only; querying it never starts a BLE connection.
    var hasStartedBluetooth: Bool { central != nil }
    func start(settleDelay: TimeInterval = 0) {
        guard WalnutReadRequest.validSerial(serial) else { finish(.failure(WalnutProtocolError.invalidSerial)); return }
        if settleDelay > 0 {
            diagnostic(stage: "connection", outcome: "release-settle")
            queue.asyncAfter(deadline: .now() + settleDelay) { [weak self] in
                self?.startBluetoothIfActive()
            }
        } else {
            startBluetoothIfActive()
        }
    }
    private func startBluetoothIfActive() {
        // A cancelled delayed attempt must never create a new CoreBluetooth connection.
        guard completion != nil else { return }
        var options: [String: Any] = [CBCentralManagerOptionShowPowerAlertKey: true]
        if let restorationIdentifier { options[CBCentralManagerOptionRestoreIdentifierKey] = restorationIdentifier }
        central = CBCentralManager(delegate: self, queue: queue, options: options)
        armTimeout(10, error: WalnutConnectionError.bluetoothUnavailable)
    }
    private func report(_ state: WalnutConnectionState) {
        // Log only fixed categories; associated values include doses and command payloads.
        if stage.traceCategory != state.traceCategory {
            Self.log.debug("stage \(self.stage.traceCategory, privacy: .public) -> \(state.traceCategory, privacy: .public)")
        }
        if stage.traceCategory != state.traceCategory {
            diagnostic(stage: "connection", outcome: state.traceCategory)
        }
        stage = state
        DispatchQueue.main.async { self.progress(state) }
    }
    /// Fixed diagnostic categories for a read that falls back to scanning.
    static func scanReason(afterCachedFailure: Bool, knownPeripheralNotRetrieved: Bool) -> String {
        if afterCachedFailure { return "scan-after-cached-failure" }
        return knownPeripheralNotRetrieved ? "scan-known-peer-not-retrieved" : "scan-no-known-peer"
    }

    /// How late the scan timeout fired: a large delay means the app was suspended while scanning.
    static func scanTimerOutcome(elapsed: TimeInterval, scheduled: TimeInterval) -> String {
        let late = elapsed - scheduled
        if late < 2 { return "scan-timer-on-time" }
        return late < 30 ? "scan-timer-late-2-30s" : "scan-timer-late-over-30s"
    }

    /// Diagnostics only: a CoreBluetooth error code at a fixed place, never its message.
    private func recordBluetoothError(_ error: Error?, at place: String) {
        guard let outcome = Self.bluetoothErrorOutcome(error, at: place) else { return }
        diagnostic(stage: "connection", outcome: outcome)
    }
    static func bluetoothErrorOutcome(_ error: Error?, at place: String) -> String? {
        guard let failure = error as NSError? else { return nil }
        switch failure.domain {
        case CBErrorDomain: return "\(place)-cb-\(failure.code)"
        case CBATTErrorDomain: return "\(place)-att-\(failure.code)"
        default: return "\(place)-error"
        }
    }

    static func traceFailureCategory(_ error: Error) -> String {
        switch error {
        case WalnutConnectionError.timeout, is WalnutDosingPreflightTimeout: return "timeout"
        case WalnutConnectionError.notFound: return "notFound"
        case WalnutConnectionError.disconnected: return "disconnected"
        case WalnutConnectionError.bluetoothUnavailable, WalnutConnectionError.bluetoothDenied: return "bluetoothUnavailable"
        case WalnutConnectionError.passwordRequired, WalnutConnectionError.passwordRejected: return "authentication"
        case WalnutConnectionError.cancelled: return "cancelled"
        case WalnutConnectionError.bolusCancelledBeforeWrite: return "cancelledBeforeWrite"
        case WalnutConnectionError.cancellationAwaitingBolusReply: return "cancellationAwaitingReply"
        case WalnutConnectionError.commandRejected: return "commandRejected"
        case WalnutConnectionError.readbackMismatch: return "readbackMismatch"
        case WalnutConnectionError.missingServices: return "missingServices"
        case WalnutConnectionError.readFailed: return "readFailed"
        case WalnutConnectionError.busy: return "busy"
        case WalnutConnectionError.notRead: return "notRead"
        case WalnutConnectionError.unsupportedVersion: return "unsupportedVersion"
        case is WalnutProtocolError: return "protocolError"
        case is FrameError: return "frameError"
        default: return "other"
        }
    }
    static func mayContinueOrdinaryRead(afterTimeoutOf request: WalnutReadRequest, status: WalnutStatus?) -> Bool {
        // The inactive register can retain the last TBR command or give no response.
        // Keep it absent from completedReads so it cannot become readback evidence.
        request == .activeTempBasal && status?.tempBasalActive == false
    }
    static func canRetryCachedReadConnection(ordinaryRead: Bool, connecting: Bool,
                                             cachedPeer: Bool, hasRetried: Bool, error: Error,
                                             isUnsentPreflight: Bool = false,
                                             isInitialHeartbeatConnect: Bool = false) -> Bool {
        guard ordinaryRead || isUnsentPreflight || isInitialHeartbeatConnect, connecting, cachedPeer, !hasRetried else { return false }
        switch error {
        case WalnutConnectionError.timeout, WalnutConnectionError.disconnected: return true
        default: return false
        }
    }

    private func retryCachedReadConnection(after error: Error) -> Bool {
        let isUnsentPreflight = phase == .preflight && !isHeartbeatOnly && operation?.boundary.wasSent == false
        guard Self.canRetryCachedReadConnection(ordinaryRead: phase == .read && !isHeartbeatOnly,
                connecting: stage == .connecting, cachedPeer: tryingCachedPeer,
                hasRetried: advertisementRetryPeer != nil, error: error,
                isUnsentPreflight: isUnsentPreflight,
                isInitialHeartbeatConnect: isHeartbeatOnly && !passiveHeartbeatWait),
              let previousCentral = central, let previousPeer = peripheral else { return false }
        advertisementRetryPeer = previousPeer.identifier
        tryingCachedPeer = false
        diagnostic(stage: "connection", outcome: "cached-peer-" + Self.traceFailureCategory(error) + "-rescan")
        deadline?.cancel(); quiet?.cancel(); settle?.cancel()
        previousPeer.delegate = nil
        previousCentral.delegate = nil
        if previousPeer.state != .disconnected { previousCentral.cancelPeripheralConnection(previousPeer) }
        peripheral = nil
        central = nil
        stage = .idle
        let retry = DispatchWorkItem { [weak self] in self?.startBluetoothIfActive() }
        settle = retry
        queue.asyncAfter(deadline: .now() + WalnutBLEReconnectBackoff.releasedLinkSettle, execute: retry)
        return true
    }
    private func armTimeout(_ seconds: TimeInterval, error: Error) {
        deadline?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.stop(with: error) }
        deadline = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }
    private func finish(_ result: Result<WalnutReadResult, Error>) {
        guard let completion else { return }
        switch result {
        case .success: diagnostic(stage: "session", outcome: "completed")
        case .failure(WalnutConnectionError.cancelled) where preemptedHeartbeat:
            diagnostic(stage: "session", outcome: "preempted-heartbeat")
        case .failure(let error): diagnostic(stage: "session", outcome: "failed-" + Self.traceFailureCategory(error))
        }
        self.completion = nil
        deadline?.cancel(); quiet?.cancel(); settle?.cancel()
        deadline = nil; quiet = nil; settle = nil
        password = nil; controlWrite = nil; writeJob = nil; pendingWriteJobs.removeAll()
        central?.stopScan()
        peripheral?.delegate = nil
        central?.delegate = nil
        if let peripheral, peripheral.state != .disconnected { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        write = nil; read = nil; authWrite = nil; authNotify = nil; dataWriteEndpoint = nil
        central = nil
        let finishPrimaryFirst = cancellingOperation?.boundary.wasSent == false
        if finishPrimaryFirst { completion(result) }
        if let cancellingOperation {
            switch result {
            case .success(let snapshot) where !cancellingOperation.boundary.wasSent && operation?.terminalObserved == true:
                cancellingOperation.finishCancellationWithoutWrite(snapshot: snapshot)
            case .failure(WalnutConnectionError.bolusCancelledBeforeWrite):
                cancellingOperation.finishCancellationWithoutWrite(snapshot: nil)
            case .success(let snapshot):
                cancellingOperation.finish(snapshot: snapshot, error: nil)
            case .failure(let error):
                cancellingOperation.finish(snapshot: nil, error: error)
            }
        }
        if !finishPrimaryFirst { completion(result) }
    }
    func stop(with error: Error) {
        guard completion != nil else { return }
        if retryCachedReadConnection(after: error) { return }
        let cleanReadBoundary = collector?.frames.isEmpty == true && !decoder.hasPendingBytes &&
            writeJob == nil && pendingWriteJobs.isEmpty
        if (phase == .read || phase == .preflight || phase == .postflight), let request, readAttempts < 3, writeJob == nil, pendingWriteJobs.isEmpty,
           error is WalnutProtocolError || error is FrameError || Self.traceFailureCategory(error) == "timeout" ||
               Self.traceFailureCategory(error) == "readbackMismatch" {
            deadline?.cancel()
            quiet?.cancel()
            decoder = ReceivedFrameDecoder()
            self.request = nil
            collector = nil
            diagnostic(stage: String(format: "read-%02X", request.rawValue), outcome: "retry-read")
            nextRequest()
            return
        }
        if phase == .read, let request, [.alarms, .refills].contains(request), cleanReadBoundary,
           case WalnutConnectionError.timeout = error {
            issues.append(error.localizedDescription)
            self.request = nil
            collector = nil
            readAttempts = 0
            requestIndex += 1
            nextRequest()
            return
        }
        interruptedRead = .init(request: request?.rawValue, stage: stage.traceCategory,
            reason: Self.traceFailureCategory(error), frames: collector?.frames.count,
            declared: collector?.declaredCount, hasIncompleteFrame: decoder.hasPendingBytes)
        if let request {
            diagnostic(stage: String(format: "read-%02X", request.rawValue),
                outcome: "stop-" + Self.traceFailureCategory(error),
                frames: collector?.frames.count, declared: collector?.declaredCount)
        }
        Self.log.debug("stop stage=\(self.stage.traceCategory, privacy: .public) reason=\(Self.traceFailureCategory(error), privacy: .public)")
        diagnostic(stage: "connection", outcome: "stop-" + Self.traceFailureCategory(error))
        if case WalnutConnectionError.cancelled = error { finish(.failure(error)); return }
        if case WalnutConnectionError.timeout = error, phase == .preflight,
           let request, [.finishedTempBasal, .tempBasals].contains(request),
           cancellingOperation == nil, let operation, operation.preflightRequests.contains(request),
           !operation.boundary.wasSent {
            let canRestartManualBolus = operation.command.isBolus && request == .finishedTempBasal &&
                readAttempts >= 3 &&
                status?.tempBasalActive == false && cleanReadBoundary
            finish(.failure(WalnutDosingPreflightTimeout(request: request, cause: error,
                permitsManualBolusReconnect: canRestartManualBolus)))
            return
        }
        // A valid status remains useful when an optional history query fails. The completed-read list
        // tells the manager which readbacks actually arrived; pre-command status never counts as readback.
        if phase == .read, let version, let status {
            finish(.failure(WalnutReadWithUnverifiedStatus(observation: makeResult(version: version, status: status), reason: error)))
        } else if let version, let status, phase == .postflight && postflightStatusRead {
            issues.append(error.localizedDescription)
            finish(.success(makeResult(version: version, status: status)))
        } else { finish(.failure(error)) }
    }
    private func makeResult(version: WalnutVersion, status: WalnutStatus) -> WalnutReadResult {
        var result = WalnutReadResult(version: version, status: status, statusV2: statusV2, profiles: profiles,
                       boluses: boluses, tempBasals: tempBasals, issues: issues, readAt: statusReadAt ?? Date(),
                       bolusRecordCount: bolusCount, tempBasalRecordCount: tempBasalCount,
                       fullBoluses: fullBoluses, fullBolusRecordCount: fullBolusCount, fullBolusHistoryComplete: fullBolusComplete,
                       activeTempBasal: activeTempBasal, finishedTempBasal: finishedTempBasal, alarms: alarms, refills: refills,
                       readRequestsCompleted: completedReads,
                       readRequestsPlanned: requests.enumerated().compactMap { index, request in
                           requests.firstIndex(of: request) == index ? request.rawValue : nil
                       },
                       inactiveTempBasalStatusConfirmedAt: inactiveTempBasalStatusConfirmedAt)
        result.quietBolusStatus = quietBolusStatus
        result.dailyCounterAnchor = dailyCounterAnchor
        result.interruptedRead = interruptedRead
        return result
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard completion != nil, central === self.central else { return }
        switch central.state {
        case .poweredOn:
            if waitingForBluetooth {
                waitingForBluetooth = false
                // A fresh heartbeat-only connection authenticates again after the radio returns.
                stop(with: WalnutConnectionError.disconnected); return
            }
            guard stage == .idle else { return }
            var retrieved = false
            if advertisementRetryPeer == nil {
                if let restored = peripheral {
                    diagnostic(stage: "connection", outcome: "connect-restored")
                    connectKnown(restored, cached: true); return
                }
                if let knownPeripheralID, let known = central.retrievePeripherals(withIdentifiers: [knownPeripheralID]).first {
                    diagnostic(stage: "connection", outcome: "connect-retrieved")
                    connectKnown(known, cached: true); return
                }
                let connected = central.retrieveConnectedPeripherals(withServices: [Self.readService, Self.writeService, Self.authService])
                if let existing = connected.first(where: { item in
                    if let knownPeripheralID { return item.identifier == knownPeripheralID }
                    return item.name == "APEX" + serial
                }) {
                    diagnostic(stage: "connection", outcome: "connect-already-connected")
                    connectKnown(existing, cached: true); return
                }
                retrieved = knownPeripheralID != nil
            }
            // Diagnostics only: why this read scans instead of connecting to a known peer.
            diagnostic(stage: "connection", outcome: Self.scanReason(afterCachedFailure: advertisementRetryPeer != nil,
                                                                     knownPeripheralNotRetrieved: retrieved))
            reportedIgnoredIdentifier = false
            report(.scanning)
            // Some Walnut revisions omit the services from their advertisement; match both advertised name
            // and CoreBluetooth's cached name, then verify actual GATT services after connecting.
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            let scanStartedAt = Date()
            deadline?.cancel()
            let scanTimeout: TimeInterval = isHeartbeatOnly ? 10 : 15
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.completion != nil else { return }
                // A timer that fires long after scanTimeout means the app was suspended while scanning.
                self.diagnostic(stage: "connection",
                                outcome: Self.scanTimerOutcome(elapsed: Date().timeIntervalSince(scanStartedAt), scheduled: scanTimeout))
                if self.isHeartbeatOnly, !self.passiveHeartbeatWait,
                   let knownID = self.knownPeripheralID,
                   let known = self.central?.retrievePeripherals(withIdentifiers: [knownID]).first {
                    self.central?.stopScan()
                    self.passiveHeartbeatWait = true
                    self.advertisementRetryPeer = nil
                    self.diagnostic(stage: "connection", outcome: "heartbeat-passive-wait")
                    self.connectKnown(known, cached: true)
                    return
                }
                self.stop(with: WalnutConnectionError.notFound)
            }
            deadline = timeout
            queue.asyncAfter(deadline: .now() + scanTimeout, execute: timeout)
        case .unauthorized: stop(with: WalnutConnectionError.bluetoothDenied)
        case .poweredOff:
            if isHeartbeatOnly {
                if !waitingForBluetooth { linkUnavailable?(WalnutConnectionError.bluetoothUnavailable) }
                waitingForBluetooth = true
                deadline?.cancel(); quiet?.cancel(); settle?.cancel()
                deadline = nil; quiet = nil; settle = nil
                central.stopScan(); peripheral?.delegate = nil; peripheral = nil
                writeJob = nil; pendingWriteJobs.removeAll()
            } else { stop(with: WalnutConnectionError.bluetoothUnavailable) }
        case .unsupported: stop(with: WalnutConnectionError.bluetoothUnavailable)
        case .resetting: if stage != .idle { stop(with: WalnutConnectionError.disconnected) }
        case .unknown: break
        @unknown default: stop(with: WalnutConnectionError.bluetoothUnavailable)
        }
    }
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard completion != nil, central === self.central, stage == .scanning else { return }
        let target = "APEX" + serial
        guard advertisementRetryPeer.map({ peripheral.identifier == $0 }) ?? true else {
            // Diagnostics only (the filter is unchanged): the expected name under another identifier.
            let named = peripheral.name == target || advertisementData[CBAdvertisementDataLocalNameKey] as? String == target
            if named, !reportedIgnoredIdentifier {
                reportedIgnoredIdentifier = true
                diagnostic(stage: "connection", outcome: "scan-ignored-name-match-other-identifier")
            }
            return
        }
        guard peripheral.name == target || advertisementData[CBAdvertisementDataLocalNameKey] as? String == target else { return }
        central.stopScan()
        identified?(peripheral.identifier)
        connectKnown(peripheral, cached: false)
    }
    private func connectKnown(_ peripheral: CBPeripheral, cached: Bool) {
        tryingCachedPeer = cached
        self.peripheral = peripheral; peripheral.delegate = self
        identified?(peripheral.identifier)
        if peripheral.state == .connected {
            if isHeartbeatOnly { onHeartbeatWokeFromConnect?() }
            report(.discovering)
            armTimeout(10, error: WalnutConnectionError.timeout(WalnutLocalized("службы Bluetooth")))
            peripheral.discoverServices([Self.readService, Self.writeService, Self.authService])
        } else {
            report(.connecting)
            if isHeartbeatOnly {
                if cached && advertisementRetryPeer == nil && !passiveHeartbeatWait {
                    // Bound the initial cached reconnect so a post-disconnect stall triggers a
                    // rescan quickly instead of waiting minutes for the heartbeat watchdog.
                    armTimeout(heartbeatInitialConnectTimeout, error: WalnutConnectionError.timeout(WalnutLocalized("подключение")))
                    central.connect(peripheral)
                } else {
                    // CoreBluetooth keeps a passive central.connect request alive in bluetoothd
                    // across background suspension with zero CPU. Release the short background task
                    // while waiting; didConnect acquires a new one for authentication and 0xA5 setup.
                    deadline?.cancel()
                    deadline = nil
                    central.connect(peripheral)
                    onHeartbeatConnectingWait?(passiveHeartbeatWait)
                }
            } else {
                armTimeout(15, error: WalnutConnectionError.timeout(WalnutLocalized("подключение")))
                central.connect(peripheral)
            }
        }
    }
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard completion != nil, isHeartbeatOnly else { return }
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        peripheral = restored.first { item in
            if let knownPeripheralID { return item.identifier == knownPeripheralID }
            return item.name == "APEX" + serial
        }
        peripheral?.delegate = self
        if let peripheral, central.state == .poweredOn, stage == .idle { connectKnown(peripheral, cached: true) }
    }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard completion != nil, central === self.central, peripheral === self.peripheral else { return }
        if isHeartbeatOnly { onHeartbeatWokeFromConnect?() }
        report(.discovering)
        armTimeout(10, error: WalnutConnectionError.timeout(WalnutLocalized("службы Bluetooth")))
        peripheral.discoverServices([Self.readService, Self.writeService, Self.authService])
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard completion != nil, central === self.central, peripheral === self.peripheral else { return }
        recordBluetoothError(error, at: "connect")
        stop(with: WalnutConnectionError.disconnected)
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard completion != nil, central === self.central, peripheral === self.peripheral else { return }
        if let failure = error as NSError?, failure.domain == CBErrorDomain {
            diagnostic(stage: "connection", outcome: "disconnect-code-\(failure.code)")
        }
        stop(with: WalnutConnectionError.disconnected)
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard completion != nil, peripheral === self.peripheral else { return }
        recordBluetoothError(error, at: "services")
        guard error == nil, let services = peripheral.services,
              services.contains(where: { $0.uuid == Self.readService }),
              services.contains(where: { $0.uuid == Self.writeService }) else { stop(with: WalnutConnectionError.missingServices); return }
        let selected = services.filter { [Self.readService, Self.writeService, Self.authService].contains($0.uuid) }
        authenticationRequired = selected.contains { $0.uuid == Self.authService }
        discoveriesRemaining = selected.count
        for service in selected { peripheral.discoverCharacteristics(nil, for: service) }
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard completion != nil, peripheral === self.peripheral, stage == .discovering else { return }
        recordBluetoothError(error, at: "characteristics")
        guard error == nil else { stop(with: WalnutConnectionError.missingServices); return }
        for c in service.characteristics ?? [] {
            if service.uuid == Self.readService && c.uuid == Self.readCharacteristic { read = c }
            if service.uuid == Self.writeService && c.uuid == Self.writeCharacteristic { write = c }
            if service.uuid == Self.authService && c.uuid == Self.authWrite { authWrite = c }
            if service.uuid == Self.authService && c.uuid == Self.authNotify { authNotify = c }
        }
        discoveriesRemaining -= 1
        guard discoveriesRemaining == 0 else { return }
        guard let read, let write, read.properties.contains(.notify),
              write.properties.contains(.write) || write.properties.contains(.writeWithoutResponse) else {
            stop(with: WalnutConnectionError.missingServices); return
        }
        do {
            _ = try handshake.begin(authenticationRequired: authenticationRequired, passwordAvailable: password.flatMap { try? WalnutAuthentication.payload(password: $0) } != nil)
        } catch { stop(with: error); return }
        if authenticationRequired {
            guard let authWrite, let authNotify, authNotify.properties.contains(.notify),
                  authWrite.properties.contains(.write) || authWrite.properties.contains(.writeWithoutResponse) else {
                stop(with: WalnutConnectionError.missingServices); return
            }
            guard let password, (try? WalnutAuthentication.payload(password: password)) != nil else {
                stop(with: WalnutConnectionError.passwordRequired); return
            }
            report(.authenticating)
            armTimeout(5, error: WalnutConnectionError.timeout(WalnutLocalized("авторизация B/P")))
            if authNotify.isNotifying { self.peripheral(peripheral, didUpdateNotificationStateFor: authNotify, error: nil) }
            else { peripheral.setNotifyValue(true, for: authNotify) }
        } else { subscribeToData() }
    }
    private func subscribeToData() {
        guard let peripheral, let read else { stop(with: WalnutConnectionError.missingServices); return }
        armTimeout(5, error: WalnutConnectionError.timeout(WalnutLocalized("подписка на ответы")))
        if read.isNotifying { self.peripheral(peripheral, didUpdateNotificationStateFor: read, error: nil) }
        else { peripheral.setNotifyValue(true, for: read) }
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard completion != nil, peripheral === self.peripheral else { return }
        recordBluetoothError(error, at: "notify")
        guard error == nil, characteristic.isNotifying else { stop(with: WalnutConnectionError.missingServices); return }
        if characteristic === authNotify {
            guard !waitingForAuth, !authenticationAccepted, let authWrite, let password else { return }
            do {
                _ = try handshake.authenticationNotificationEnabled()
                waitingForAuth = true
                armTimeout(5, error: WalnutConnectionError.timeout(WalnutLocalized("ответ B/P")))
                try send(WalnutAuthentication.payload(password: password), to: authWrite)
            } catch { stop(with: error) }
        } else if characteristic === read {
            guard !authenticationRequired || authenticationAccepted else { stop(with: WalnutConnectionError.passwordRejected); return }
            let endpoint: WriteEndpoint
            do {
                _ = try handshake.dataNotificationEnabled()
                guard let write else { throw WalnutConnectionError.missingServices }
                endpoint = try writeEndpoint(for: write)
            } catch { stop(with: error); return }
            deadline?.cancel()
            let item = DispatchWorkItem { [weak self] in self?.beginReadExchange(writingTo: endpoint) }
            settle = item
            queue.asyncAfter(deadline: .now() + 3, execute: item)
        }
    }
    func beginReadExchange(writingTo endpoint: WriteEndpoint) {
        guard completion != nil else { return }
        dataWriteEndpoint = endpoint
        nextRequest()
    }
    private func writeEndpoint(for characteristic: CBCharacteristic) throws -> WriteEndpoint {
        guard let peripheral else { throw WalnutConnectionError.disconnected }
        let type: CBCharacteristicWriteType
        if characteristic.properties.contains(.write) { type = .withResponse }
        else if characteristic.properties.contains(.writeWithoutResponse) { type = .withoutResponse }
        else { throw WalnutConnectionError.missingServices }
        return WriteEndpoint(responseCharacteristic: type == .withResponse ? characteristic : nil,
            capacity: { peripheral.maximumWriteValueLength(for: type) },
            isReady: { type == .withResponse || peripheral.canSendWriteWithoutResponse },
            write: { peripheral.writeValue($0, for: characteristic, type: type) })
    }
    private func send(_ data: Data, to characteristic: CBCharacteristic) throws {
        try send(data, to: writeEndpoint(for: characteristic))
    }
    private func send(_ data: Data, to endpoint: WriteEndpoint, operation: WalnutBLEOperation? = nil,
                      readRequest: WalnutReadRequest? = nil,
                      lastChunkQueued: (() -> Void)? = nil,
                      replyTimeout: (TimeInterval, Error)? = nil) throws {
        guard pendingWriteJobs.count < 4 else { throw WalnutConnectionError.busy }
        guard endpoint.capacity() > 0 else { throw WalnutConnectionError.missingServices }
        let beforeWrite: (() throws -> Void)? = operation.map { operation in
            return {
                guard let snapshot = operation.preflightSnapshot else { throw WalnutConnectionError.notRead }
                try operation.validatePreflight(snapshot)
                guard operation.canWriteAfterReconnect?() != false else { throw WalnutConnectionError.notRead }
                try operation.beforeWrite()
                // Journal persistence can delay transmission past an already issued deadline.
                guard operation.canWriteAfterReconnect?() != false else { throw WalnutConnectionError.notRead }
            }
        }
        let job = WriteJob(data: data, endpoint: endpoint, clockPacket: operation?.clockPacket, readRequest: readRequest, boundary: operation?.boundary,
                           beforeWrite: beforeWrite, canContinueWrite: operation?.canWriteAfterReconnect,
                           writeCompleted: operation?.writeCompleted,
                           lastChunkQueued: lastChunkQueued, replyTimeout: replyTimeout)
        if writeJob == nil { writeJob = job } else { pendingWriteJobs.append(job) }
        try drainWriteJob()
    }
    func drainWriteJob() throws {
        do {
        while var job = writeJob, !job.awaitingResponse {
            if job.offset >= job.data.count {
                try job.writeCompleted?()
                writeJob = pendingWriteJobs.isEmpty ? nil : pendingWriteJobs.removeFirst()
                if writeJob == nil { return }
                continue
            }
            guard job.endpoint.isReady() else { return }
            if job.offset == 0, let clockPacket = job.clockPacket { job.data = try clockPacket() }
            let count = min(job.endpoint.capacity(), job.data.count - job.offset)
            guard count > 0 else { throw WalnutConnectionError.missingServices }
            let chunk = job.data.subdata(in: job.offset..<(job.offset + count))
            let writeChunk = { job.endpoint.write(chunk) }
            if job.offset == 0, let boundary = job.boundary, let beforeWrite = job.beforeWrite {
                try boundary.perform(beforeWrite: beforeWrite, write: writeChunk)
                if let (seconds, error) = job.replyTimeout {
                    armTimeout(seconds, error: error)
                }
            } else {
                if job.offset > 0, job.canContinueWrite?() == false {
                    throw WalnutConnectionError.timeout(WalnutLocalized("передача команды Bluetooth"))
                }
                writeChunk()
            }
            job.offset += count
            if job.offset == job.data.count {
                if job.readRequest == .finishedTempBasal { diagnostic(stage: "read-0B", outcome: "write-queued") }
                job.lastChunkQueued?()
            }
            job.awaitingResponse = job.endpoint.responseCharacteristic != nil
            writeJob = job
            if job.awaitingResponse { return }
        }
        } catch {
            writeJob = nil; pendingWriteJobs.removeAll()
            throw error
        }
    }
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard completion != nil, peripheral === self.peripheral else { return }
        do { try drainWriteJob() } catch { stop(with: error) }
    }
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard completion != nil, peripheral === self.peripheral else { return }
        recordBluetoothError(error, at: "write")
        guard error == nil else { stop(with: WalnutConnectionError.readFailed(WalnutLocalized("передача команды Bluetooth"))); return }
        guard var job = writeJob, characteristic === job.endpoint.responseCharacteristic, job.awaitingResponse else { return }
        if let request = job.readRequest, request == .version || request == .finishedTempBasal,
           characteristic === write, job.offset == job.data.count {
            diagnostic(stage: String(format: "read-%02X", request.rawValue), outcome: "write-confirmed")
        }
        job.awaitingResponse = false; writeJob = job
        do { try drainWriteJob() } catch { stop(with: error) }
    }
    var isReadingOnly: Bool { operation == nil }
    func requestBolusCancellation(_ cancel: WalnutBLEOperation, serial: String) -> Bool {
        guard completion != nil, self.serial == serial, let operation, operation.command.isBolus,
              !operation.terminalObserved, cancellingOperation == nil, phase != .postflight else { return false }
        cancellingOperation = cancel
        if !operation.boundary.wasSent {
            finish(.failure(WalnutConnectionError.bolusCancelledBeforeWrite))
        } else if operation.acknowledged {
            sendCancellation()
        } else {
            // Progress belongs to the bolus but does not consume its untagged reply.
            armTimeout(9, error: WalnutConnectionError.cancellationAwaitingBolusReply)
        }
        return true
    }
    private func beginCommand() {
        do {
            guard let endpoint = dataWriteEndpoint, let version, let status else { throw WalnutConnectionError.notRead }
            try beginCommand(preflight: makeResult(version: version, status: status), writingTo: endpoint)
        } catch { stop(with: error) }
    }
    func beginCommand(preflight: WalnutReadResult, writingTo endpoint: WriteEndpoint) throws {
        guard let operation else { throw WalnutConnectionError.missingServices }
        self.request = nil; collector = nil; phase = .control
        activeControl = operation
        controlWrite = endpoint
        operation.preflightSnapshot = preflight
        try validateAgainstStatus(operation.command, status: preflight.status)
        let packet = try operation.command.packet(serialNumber: serial)
        report(.sending(operation.command))
        diagnostic(stage: "command", outcome: "send-" + Self.commandName(operation.command))
        let timeoutSeconds = commandReplyTimeoutOverride ?? 5
        let timeoutError = WalnutConnectionError.timeout(operation.command.title.lowercased())
        armTimeout(timeoutSeconds, error: timeoutError)
        try send(packet, to: endpoint, operation: operation, replyTimeout: (timeoutSeconds, timeoutError))
    }
    private func validateAgainstStatus(_ command: WalnutCommand, status: WalnutStatus) throws {
        switch command {
        case .bolus(let units):
            guard !status.locked else { throw WalnutConnectionError.readFailed(WalnutLocalized("помпа заблокирована")) }
            guard !status.suspended else { throw WalnutConnectionError.readFailed(WalnutLocalized("подача на помпе остановлена")) }
            guard status.alarmCodes.isEmpty else { throw WalnutConnectionError.readFailed(WalnutLocalized("на помпе активна тревога")) }
            guard status.settings?.extendedBolusAllowed != true else {
                throw WalnutConnectionError.readFailed(WalnutLocalized("на помпе включён продлённый болюс"))
            }
            if let maximum = status.maximumBolus, units > maximum + 0.000001 {
                throw WalnutConnectionError.readFailed(WalnutLocalized("болюс превышает лимит, прочитанный из помпы"))
            }
        case .tempBasal(let rate, let duration) where duration > 0:
            guard !status.locked else { throw WalnutConnectionError.readFailed(WalnutLocalized("помпа заблокирована")) }
            guard !status.suspended else { throw WalnutConnectionError.readFailed(WalnutLocalized("подача на помпе остановлена")) }
            guard status.alarmCodes.isEmpty else { throw WalnutConnectionError.readFailed(WalnutLocalized("на помпе активна тревога")) }
            guard status.settings?.extendedBolusAllowed != true else {
                throw WalnutConnectionError.readFailed(WalnutLocalized("на помпе включён продлённый болюс"))
            }
            if let maximum = status.maximumBasalRate, rate > maximum + 0.000001 {
                throw WalnutConnectionError.readFailed(WalnutLocalized("временный базал превышает лимит, прочитанный из помпы"))
            }
        case .resume:
            guard !status.locked else { throw WalnutConnectionError.readFailed(WalnutLocalized("помпа заблокирована")) }
            guard status.alarmCodes.isEmpty else { throw WalnutConnectionError.readFailed(WalnutLocalized("на помпе активна тревога")) }
        case .writeProfile(let rates):
            guard !status.locked else { throw WalnutConnectionError.readFailed(WalnutLocalized("помпа заблокирована")) }
            guard status.alarmCodes.isEmpty else { throw WalnutConnectionError.readFailed(WalnutLocalized("на помпе активна тревога")) }
            if let maximum = status.maximumBasalRate, rates.contains(where: { $0 > maximum + 0.000001 }) {
                throw WalnutCommandError.invalidProfile
            }
        default: break
        }
    }
    private func sendCancellation() {
        guard let cancel = cancellingOperation, let controlWrite, let operation, !cancel.boundary.wasSent else { return }
        activeControl = cancel; phase = .control; request = nil; collector = nil
        do {
            cancel.preflightSnapshot = operation.preflightSnapshot
            report(.sending(.cancelBolus))
            let timeoutSeconds = commandReplyTimeoutOverride ?? 9
            let timeoutError = WalnutConnectionError.timeout(WalnutLocalized("остановка болюса"))
            armTimeout(timeoutSeconds, error: timeoutError)
            try send(cancel.command.packet(serialNumber: serial), to: controlWrite, operation: cancel,
                     replyTimeout: (timeoutSeconds, timeoutError))
        } catch {
            if cancel.boundary.wasSent { stop(with: error); return }
            cancel.finish(snapshot: nil, error: error)
            cancellingOperation = nil
            if operation.boundary.wasSent {
                activeControl = operation
                armTimeout(15, error: WalnutConnectionError.timeout(WalnutLocalized("прогресс болюса")))
            } else { stop(with: error) }
        }
    }
    func receivedControl(_ reply: WalnutControlReply) {
        switch reply {
        case .accepted:
            guard phase == .control, let activeControl, activeControl.boundary.wasSent else { return }
            diagnostic(stage: "control", outcome: "accepted-" + Self.commandName(activeControl.command))
            activeControl.acknowledged = true
            activeControl.accept()
            if activeControl.command.isBolus {
                if cancellingOperation != nil { sendCancellation() }
                else { armTimeout(15, error: WalnutConnectionError.timeout(WalnutLocalized("прогресс болюса"))) }
            } else { beginPostflight(for: activeControl.command) }
        case .rejected:
            guard phase == .control, let activeControl, activeControl.boundary.wasSent else { return }
            diagnostic(stage: "control", outcome: "rejected-" + Self.commandName(activeControl.command))
            // A rejection after observed delivery is contradictory evidence for the same bolus.
            activeControl.rejected = !activeControl.accepted
            if activeControl === cancellingOperation, let operation, operation.accepted {
                activeControl.finish(snapshot: nil, error: WalnutConnectionError.commandRejected)
                cancellingOperation = nil; self.activeControl = operation
                if operation.terminalObserved { beginPostflight(for: operation.command) }
                else { armTimeout(15, error: WalnutConnectionError.timeout(WalnutLocalized("прогресс болюса"))) }
            } else { stop(with: WalnutConnectionError.commandRejected) }
        case .progress(let units, let extended):
            // Progress cannot identify any arbitrary command. It belongs to the one bolus whose
            // request was actually sent on this connection; cancellation has no separate progress.
            guard !extended, let operation, operation.command.isBolus, operation.boundary.wasSent else { return }
            diagnostic(stage: "control", outcome: "bolus-progress")
            operation.accept(); operation.deliveredUnits = units
            operation.emit(.progress(deliveredUnits: units, extended: extended))
            report(.delivering(units))
            if phase == .control && activeControl === operation && cancellingOperation == nil {
                armTimeout(15, error: WalnutConnectionError.timeout(WalnutLocalized("прогресс болюса")))
            }
        case .completed(let units):
            guard let operation else { return }
            let primaryBolus = operation.command.isBolus && operation.boundary.wasSent
            let primaryCancellation = operation.command.isCancelBolus && operation.acknowledged
            let priorityCancellation = cancellingOperation?.boundary.wasSent == true
            guard primaryBolus || primaryCancellation || priorityCancellation else { return }
            diagnostic(stage: "control", outcome: "bolus-completed")
            if primaryBolus {
                operation.accept(); operation.terminalObserved = true; operation.deliveredUnits = units
                operation.emit(.completed(deliveredUnits: units))
            } else if primaryCancellation {
                operation.terminalObserved = true; operation.deliveredUnits = units
                operation.emit(.completed(deliveredUnits: units))
            }
            if let cancel = cancellingOperation, cancel.acknowledged {
                cancel.terminalObserved = true; cancel.deliveredUnits = units
                cancel.emit(.completed(deliveredUnits: units))
            } else if cancellingOperation?.boundary.wasSent == true {
                // A natural completion can precede the untagged reply to the cancellation.
                return
            } else if let cancel = cancellingOperation {
                // The bolus completed while cancellation was waiting for its first write.
                pendingWriteJobs.removeAll { $0.boundary === cancel.boundary }
                if writeJob?.boundary === cancel.boundary {
                    writeJob = pendingWriteJobs.isEmpty ? nil : pendingWriteJobs.removeFirst()
                }
            }
            if phase == .control { beginPostflight(for: cancellingOperation?.command ?? operation.command) }
        }
    }
    private func beginPostflight(for command: WalnutCommand) {
        guard phase != .postflight else { return }
        phase = .postflight; activeControl = nil; postflightStatusRead = false
        request = nil; collector = nil; requestIndex = 0; completedReads.removeAll()
        status = nil; statusReadAt = nil
        inactiveTempBasalStatusConfirmedAt = nil
        profiles.removeAll(); boluses.removeAll(); tempBasals.removeAll()
        activeTempBasal = nil; finishedTempBasal = nil
        bolusCount = 0; tempBasalCount = 0
        // Every mutation reads back status and the relevant pump records. No clock/heartbeat setter
        // is inserted by this path, and ACK alone never becomes a DoseEntry.
        switch command {
        case .bolus, .cancelBolus: requests = [.status, .boluses, .activeTempBasal, .finishedTempBasal, .fullBoluses]
        case .tempBasal, .cancelTempBasal: requests = [.status, .activeTempBasal, .finishedTempBasal, .tempBasals]
        case .writeProfile, .selectProfile: requests = [.status, .profiles]
        case .suspend, .resume: requests = [.status, .activeTempBasal, .finishedTempBasal, .fullBoluses]
        case .clock: requests = [.status]
        case .heartbeat, .settings: requests = [.status]
        }
        deadline?.cancel(); quiet?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.nextRequest() }
        settle = item
        queue.asyncAfter(deadline: .now() + 0.3, execute: item)
    }
    private func nextRequest() {
        guard completion != nil else { return }
        guard requestIndex < requests.count else {
            if phase == .preflight { beginCommand(); return }
            guard let version, let status else { stop(with: WalnutConnectionError.notRead); return }
            let snapshot = makeResult(version: version, status: status)
            if snapshot.interruptedRead == nil && snapshot.issues.isEmpty { report(.complete) }
            if let keepAliveReady, operation?.accepted == true, !reportedIdleReady {
                reportedIdleReady = true; phase = .idle
                request = nil; collector = nil; activeControl = nil
                deadline?.cancel(); deadline = nil; quiet?.cancel(); quiet = nil
                keepAliveReady(snapshot)
                return
            }
            finish(.success(snapshot)); return
        }
        let request = requests[requestIndex]
        if request == .activeTempBasal, status?.tempBasalActive == false,
           phase == .postflight || !requireInactiveTempBasalRecord {
            requests.remove(at: requestIndex)
            inactiveTempBasalStatusConfirmedAt = statusReadAt
            diagnostic(stage: "read-0A", outcome: "skipped-inactive-" + phaseName)
            nextRequest()
            return
        }
        self.request = request
        if readAttempts == 0 { journalReads = WalnutJournalReads() }
        readAttempts += 1
        collector = WalnutReadCollector(request: request)
        diagnostic(stage: String(format: "read-%02X", request.rawValue), outcome: "start-" + phaseName)
        report(.reading(request))
        let error = WalnutConnectionError.timeout(stage.title.lowercased())
        let packet: Data
        do {
            guard let endpoint = dataWriteEndpoint else { throw WalnutConnectionError.missingServices }
            packet = try request.packet(serialNumber: serial)
            armTimeout(request.isSeries ? 30 : 5, error: error)
            try send(packet, to: endpoint, readRequest: request)
        } catch { stop(with: error) }
    }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard completion != nil, peripheral === self.peripheral else { return }
        recordBluetoothError(error, at: "value")
        guard error == nil, let data = characteristic.value else { stop(with: WalnutConnectionError.readFailed(WalnutLocalized("ответ Bluetooth"))); return }
        if characteristic === authNotify {
            guard waitingForAuth, !authenticationAccepted else { return }
            waitingForAuth = false
            do { _ = try handshake.authenticationReply(Array(data)) } catch { stop(with: error); return }
            authenticationAccepted = true
            password = nil
            subscribeToData()
            return
        }
        guard characteristic === read, (!authenticationRequired || authenticationAccepted) else { return }
        receiveData(data)
    }
    func receiveData(_ data: Data) {
        guard completion != nil else { return }
        quiet?.cancel(); quiet = nil
        do {
            for frame in try decoder.append(Array(data)) {
                guard completion != nil else { break }
                if let notification = WalnutHeartbeat.decode(frame) { heartbeat?(notification); continue }
                if phase == .idle { continue }
                if frame.commandID == 0xA1 { receivedControl(try WalnutControlReply.decode(frame)); continue }
                guard let request else { continue }
                guard collector?.accept(frame) == true else {
                    if request == .version { diagnostic(stage: "read-31", outcome: "unmatched-response") }
                    continue
                }
                observedReadFrame?(request, frame)
                if !request.isSeries { completeRequest(); continue }
            }
            scheduleQuietIfReady()
        } catch { stop(with: error) }
    }
    private func scheduleQuietIfReady() {
        guard completion != nil, let collector,
              let interval = collector.quietIntervalWhenReady(hasPendingBytes: decoder.hasPendingBytes) else { return }
        quiet?.cancel()
        let requestID = requestIndex
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.requestIndex == requestID, !self.decoder.hasPendingBytes else { return }
            self.completeRequest()
        }
        quiet = item
        queue.asyncAfter(deadline: .now() + interval, execute: item)
    }
    private static func sameRunningTempBasal(_ left: WalnutStatus, _ right: WalnutStatus) -> Bool {
        let utc = TimeZone(secondsFromGMT: 0)!
        guard left.tempBasalActive, right.tempBasalActive, left.tempBasalRate == right.tempBasalRate,
              left.tempBasalMode == right.tempBasalMode, left.tempBasalDurationMinutes == right.tempBasalDurationMinutes,
              let first = left.pumpClock.date(in: utc), let second = right.pumpClock.date(in: utc) else { return false }
        let minutes = floor(second.timeIntervalSince1970 / 60) - floor(first.timeIntervalSince1970 / 60)
        return abs(minutes - Double(right.tempBasalElapsedMinutes - left.tempBasalElapsedMinutes)) <= 1
    }

    private func completeRequest() {
        guard completion != nil, let collector, let request else { return }
        deadline?.cancel(); quiet?.cancel()
        do {
            if phase == .read && collector.isPartial { throw WalnutConnectionError.readbackMismatch }
            switch request {
            case .version:
                guard let frame = collector.frames.first else { throw WalnutProtocolError.truncated }
                let value = try WalnutVersion.decode(frame)
                guard value.hasKnownReadLayout else { throw WalnutConnectionError.unsupportedVersion(value.protocolText) }
                version = value
                if phase == .read {
                    requests = [.version, .status, .dailyStatistics]
                    if value.protocolMinor >= 11 { requests.append(.statusV2) }
                    requests.append(.finishedTempBasal)
                    requests.append(.boluses)
                    if previousPicture == nil { requests.append(.profiles) }
                    if includeServiceHistory { requests += [.alarms, .refills] }
                }
            case .status:
                guard let frame = collector.frames.first else { throw WalnutProtocolError.truncated }
                let current = try WalnutStatus.decode(frame)
                if (phase == .read || phase == .preflight && operation?.synchronizingClock == true), !quietBolusStatus {
                    let before = status
                    status = current
                    statusReadAt = Date()
                    let sameDay = before.map {
                        $0.pumpClock.year == current.pumpClock.year &&
                        $0.pumpClock.month == current.pumpClock.month &&
                        $0.pumpClock.day == current.pumpClock.day
                    } ?? false
                    let moved = before.map { current.deliveredTodayUnits - $0.deliveredTodayUnits >= 0.0125 } ?? true
                    if let before, sameDay, current.deliveredTodayUnits + 0.0001 >= before.deliveredTodayUnits, !moved {
                        quietBolusStatus = true
                    } else if before != nil && sameDay && ((before!.tempBasalActive && before!.tempBasalRate < 0.0125) || runningBolusSamples >= 2) {
                        finish(.failure(WalnutConnectionError.busy))
                        return
                    } else if runningBolusSamples >= 3 {
                        finish(.failure(WalnutConnectionError.busy))
                        return
                    } else {
                        readAttempts = 0
                        runningBolusSamples += 1
                        self.request = nil
                        self.collector = nil
                        let wait = DispatchWorkItem { [weak self] in self?.nextRequest() }
                        settle = wait
                        queue.asyncAfter(deadline: .now() + (current.settings?.lowBolusSpeed == false ? 2 : 6), execute: wait)
                        return
                    }
                }
                statusReadAt = Date()
                status = current
                if phase == .read {
                    let awaitsTempBasalStart = previousJournal?.pendingOperations.contains(where: \.awaitsTempBasalStart) == true
                    let readRetainedProgram = previousJournal?.pendingOperations.contains { op in
                        guard op.awaitsTempBasalStart, let sent = op.sentAt, let duration = op.parameters.durationSeconds else { return false }
                        return op.preflightInactiveTempBasalKey == nil || Date() >= sent.addingTimeInterval(duration)
                    } == true
                    // Status reports whole elapsed minutes. Across :59 → :00 its
                    // inferred start can land in the next minute. Ask the pump for
                    // the exact start instead of inventing or merging a program.
                    let conflictingStart: Bool
                    if let journal = previousJournal, current.tempBasalActive, !current.suspended,
                       let stamp = current.runningTempBasalStart,
                       let start = journal.date(of: stamp, readAt: statusReadAt ?? Date()) {
                        conflictingStart = journal.tempBasals.contains {
                            $0.active && !(0..<60).contains($0.startDate.timeIntervalSince(start))
                        }
                    } else { conflictingStart = false }
                    if readRetainedProgram || (current.tempBasalActive &&
                        (awaitsTempBasalStart || readClockActiveBasal || conflictingStart)) {
                        if !requests.contains(.activeTempBasal) { requests.append(.activeTempBasal) }
                    }
                    let hasHealableAmbiguousTbr = previousJournal?.hasHealablyDuplicatedAmbiguousTempBasal == true
                    if (awaitsTempBasalStart && current.tempBasalActive) || readRetainedProgram || hasHealableAmbiguousTbr {
                        if !requests.contains(.tempBasals) { requests.append(.tempBasals) }
                    }
                }
                if phase == .preflight, operation?.synchronizingClock == true, current.tempBasalActive,
                   !requests.contains(.finishedTempBasal) { requests.append(.finishedTempBasal) }
                if phase == .postflight { postflightStatusRead = true }
            case .statusV2:
                guard let frame = collector.frames.first else { throw WalnutProtocolError.truncated }
                statusV2 = try WalnutStatusV2.decode(frame)
            case .dailyStatistics:
                guard !collector.isPartial, let version, let status else { throw WalnutConnectionError.notRead }
                let kept = (previousJournal?.dailyCounterAnchor ?? previousPicture?.dailyCounterAnchor)?.retainedDays ?? []
                guard let read = try journalReads.daily(collector, version: version, kept: kept, all: previousPicture == nil),
                      var anchor = PumpDailyCounterAnchor(days: read.days, status: status, capturedAt: statusReadAt ?? Date()) else {
                    throw WalnutConnectionError.readbackMismatch
                }
                anchor.repeatedBroken = read.repeatedBroken ? true : nil
                dailyCounterAnchor = anchor
                if let previous = previousPicture {
                    if previous.status.activeProfileIndex == status.activeProfileIndex,
                       previous.profiles.contains(where: { $0.index == status.activeProfileIndex }) {
                        profiles = previous.profiles
                    } else if !requests.contains(.profiles) { requests.append(.profiles) }
                }
                if let previous = previousPicture, let prior = previous.dailyCounterAnchor {
                    // A change of day, a reset or a new bolus requires the journal.
                    if let delta = anchor.interval(since: prior), anchor.today.day == prior.today.day {
                        if delta.bolusSteps == 0 && (anchor.statusGapSteps ?? 0) <= 1 { requests.removeAll { $0 == .fullBoluses || $0 == .boluses } }
                        let last = previous.status
                        let elapsed = max(0, (statusReadAt ?? Date()).timeIntervalSince(previous.readAt))
                        let scheduled = min(last.scheduledBasalRate, status.scheduledBasalRate) * elapsed / 3600
                        let noTbr = !last.tempBasalActive && !status.tempBasalActive && delta.tempBasalSteps == 0 &&
                            scheduled - Double(delta.basalSteps) / 40 < 0.075 - 0.000001
                        let sameTbr = Self.sameRunningTempBasal(last, status)
                        let closesExact = previousJournal?.exactBasalEnabled == true &&
                            previousJournal?.exactBasalAnchor.map { anchor.interval(since: $0) != nil &&
                                floor(anchor.capturedAt.timeIntervalSince1970 / 60) > floor($0.capturedAt.timeIntervalSince1970 / 60) } == true &&
                            anchor.repeatedBroken != true
                        let hasPendingTempBasalStart = previousJournal?.pendingOperations.contains(where: \.awaitsTempBasalStart) == true
                        let hasHealableAmbiguousTbr = previousJournal?.hasHealablyDuplicatedAmbiguousTempBasal == true
                        if !hasPendingTempBasalStart && !hasHealableAmbiguousTbr && (noTbr || sameTbr || closesExact) {
                            requests.removeAll { $0 == .finishedTempBasal || $0 == .tempBasals }
                        }
                    }
                    if previous.statusV2 != nil, Calendar.current.component(.minute, from: statusReadAt ?? Date()) % 30 != 0 {
                        requests.removeAll { $0 == .statusV2 }
                        statusV2 = previous.statusV2
                    }
                }
            case .profiles:
                profiles = try collector.frames.map(WalnutBasalProfile.decode).sorted { $0.index < $1.index }
            case .boluses:
                if phase == .read {
                    guard let rows = try journalReads.boluses(collector) else { throw WalnutConnectionError.readbackMismatch }
                    boluses = rows
                } else { boluses = try collector.frames.map(WalnutBolusRecord.decode).sorted { $0.index < $1.index } }
                bolusCount = collector.declaredCount
                if phase == .read, boluses.count < bolusCount || boluses.contains(where: \.repeatedBroken) {
                    let prior = previousPicture?.fullBoluses ?? previousPicture?.boluses ?? []
                    let matches = boluses.indices.contains { i in
                        !prior.isEmpty && zip(boluses[i...], prior).allSatisfy { $0.journalIdentity == $1.journalIdentity }
                    }
                    if !matches || previousPicture == nil || boluses.contains(where: \.repeatedBroken) { requests.insert(.fullBoluses, at: requestIndex + 1) }
                }
                if phase == .preflight, operation?.needsFullBolusPreflight == true,
                   !collector.isPartial, boluses.count < bolusCount,
                   let tempBasalIndex = requests.firstIndex(of: .tempBasals) {
                    requests.insert(.fullBoluses, at: tempBasalIndex)
                }
            case .tempBasals:
                tempBasals = try collector.frames.map(WalnutTempBasalRecord.decode).sorted { $0.index < $1.index }
                tempBasalCount = collector.declaredCount
            case .fullBoluses:
                if phase == .read {
                    guard let rows = try journalReads.boluses(collector) else { throw WalnutConnectionError.readbackMismatch }
                    fullBoluses = rows
                } else {
                    let decoded = try collector.frames.map(WalnutBolusRecord.decode)
                    fullBoluses = decoded.count > 256
                        ? decoded
                        : decoded.sorted { $0.index < $1.index }
                }
                fullBolusCount = max(collector.declaredCount, fullBoluses?.count ?? 0); fullBolusComplete = !collector.isPartial
            case .activeTempBasal:
                guard let frame = collector.frames.first else { throw WalnutProtocolError.truncated }
                activeTempBasal = try WalnutActiveTempBasal.decode(frame)
            case .finishedTempBasal:
                guard let frame = collector.frames.first else { throw WalnutProtocolError.truncated }
                finishedTempBasal = try WalnutFinishedTempBasal.decode(frame)
            case .alarms: alarms = try collector.frames.map(WalnutAlarmRecord.decode)
            case .refills: refills = try collector.frames.map(WalnutRefillRecord.decode)
            }
            // Only a complete, decoded read may satisfy the command preflight gate.
            // A partial history can be kept for diagnostics but cannot authorize dosing.
            diagnostic(stage: String(format: "read-%02X", request.rawValue),
                       outcome: collector.isPartial ? "partial" : "complete",
                       frames: collector.frames.count, declared: collector.declaredCount)
            if !collector.isPartial, !completedReads.contains(request.rawValue) { completedReads.append(request.rawValue) }
            if collector.isPartial {
                let detail = collector.declaredCount > 0
                    ? WalnutLocalized("получено \(collector.frames.count) из \(collector.declaredCount) записей.")
                    : WalnutLocalized("конец ответа не подтверждён; прочитано \(collector.frames.count) записей.")
                issues.append("\(stage.title): \(detail)")
            }
        } catch {
            diagnostic(stage: String(format: "read-%02X", request.rawValue),
                       outcome: "decode-error", frames: collector.frames.count, declared: collector.declaredCount)
            if phase == .read || request == .version || request == .status { stop(with: error); return }
            issues.append("\(stage.title): \(error.localizedDescription)")
        }
        self.request = nil
        self.collector = nil
        readAttempts = 0
        requestIndex += 1
        nextRequest()
    }
}
