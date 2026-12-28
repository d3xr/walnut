// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import WalnutProtocol
import WalnutState
import CryptoKit
import Foundation
import HealthKit
import LoopKit
import LoopKitUI
import UIKit

extension PumpStoreSnapshot {
    var unknownTempBasalEndCount: Int {
        historyIssues.lazy.filter { $0.kind == .tempBasalEndUnknown }.count
    }
}

enum WalnutAutomaticRead {
    case notRequested
    case requiresRead
    case requested(UUID)
    case confirmed(Int)

    func permits(revision: Int) -> Bool {
        switch self {
        case .notRequested: return true
        case .requested, .requiresRead: return false
        case .confirmed(let observed): return revision == observed
        }
    }
}

struct WalnutReadCommit {
    let generation: Int
    let result: WalnutReadResult
    let journal: PumpStoreSnapshot
}

struct WalnutPublishedReadReceipt: Equatable {
    let generation: Int
    let readAt: Date
}

struct WalnutPublicationWaiter {
    let generation: Int
    let requiredReceipt: PumpEventReceipt?
    let completion: (Error?) -> Void
}

public final class WalnutPumpManager: PumpManagerUI {
    // Stable storage keys from the first Apex and Walnut drivers. These identify
    // serialized managers, never the app, its signing team or an App Group.
    private static let storageOwner = "d3xr"
    public static let legacyService = ["org", storageOwner, "apex"].joined(separator: ".")
    public static let pluginIdentifier = ["org", storageOwner, "walnut", "native", "v1"].joined(separator: ".")
    public var pluginIdentifier: String { Self.pluginIdentifier }
    public static let legacyPluginIdentifier = legacyService + ".native.v1"
    public static var localizedTitle: String { "Walnut" }
    public static var licensesTitle: String { WalnutLocalized("Лицензии") }
    public static var pumpModelTitle: String { WalnutLocalized("Помпа") }
    public static let onboardingMaximumBasalScheduleEntryCount = 48
    public static var onboardingSupportedBasalRates: [Double] { (0...1200).map { Double($0) / 40 } }
    public static var onboardingSupportedBolusVolumes: [Double] { (1...1200).map { Double($0) / 40 } }
    public static var onboardingSupportedMaximumBolusVolumes: [Double] { onboardingSupportedBolusVolumes }
    public static var onboardingImage: UIImage? { UIImage(systemName: "wave.3.right.circle.fill") }
    public var localizedTitle: String { Self.localizedTitle }
    public var smallImage: UIImage? { Self.onboardingImage }
    public var debugDescription: String { "WalnutPumpManager(reading: \(isReading), executing: \(isExecuting))" }
    public internal(set) var instanceID: UUID
    public internal(set) var pumpStore: PumpStore? {
        didSet {
            guard oldValue !== pumpStore else { return }
            lastHeartbeatPicture = nil
            pictureReconciled = false
            publishedReadReceipt = nil
            readCommits = [:]
            readPublicationErrors = [:]
            clockSynchronization = nil
            switch automaticRead {
            case .notRequested: break
            default: automaticRead = .requiresRead
            }
        }
    }
    let lock = NSRecursiveLock()
    let transport: WalnutReadTransport
    let credentials: WalnutCredentialStore
    var storedSerial = ""
    var onboarded = false
    var lastHeartbeatPicture: WalnutReadResult?
    var pictureReconciled = false
    var configurationVerified = false
    var storedSnapshot: WalnutReadResult?
    var storedState: WalnutConnectionState = .idle
    var storedError: String?
    var storageError: Error?
    var automaticRead: WalnutAutomaticRead = .notRequested
    var clockSynchronization: UUID?
    var reading = false
    var generation = 0
    var readCommits: [Int: WalnutReadCommit] = [:]
    var readPublicationErrors: [Int: Error] = [:]
    private(set) var publishedReadReceipt: WalnutPublishedReadReceipt?
    var activeCommands: [String: WalnutCommand] = [:]
    var storedInsulinType: InsulinType?
    /// Set when the pump explicitly asked for B/P again or rejected it.
    /// Drives the password field without comparing localized error strings.
    private(set) var passwordRequestedByPump = false
    /// Locked read for presentation state.
    var isPasswordRequestedByPump: Bool { locked { passwordRequestedByPump } }
    /// Records any pump-side B/P request or rejection, including ones raised
    /// from heartbeat and command preflight failures.
    func notePasswordRequest(from error: Error) {
        switch error {
        case WalnutConnectionError.passwordRequired, WalnutConnectionError.passwordRejected,
             WalnutProtocolError.passwordRequired, WalnutProtocolError.passwordRejected:
            passwordRequestedByPump = true
        case let failure as WalnutCommandFailure:
            notePasswordRequest(from: failure.underlyingError)
        default: break
        }
    }
    var historyPublishing = false
    private enum DeactivationState { case active, pending, complete }
    private var deactivationState = DeactivationState.active
    private var deletionWaiters: [(Error?) -> Void] = []
    private var deferredDeletions: [(Error?) -> Void] = []
    private var commandPublications = 0

    // Keep the command live through its final host publication. A pending
    // deactivation would invalidate BLE callbacks before the evidence is saved.
    func beginCommandPublication(_ id: String, succeeded: Bool) {
        locked {
            activeCommands.removeValue(forKey: id)
            commandPublications += 1
            storedState = succeeded ? .complete : .idle
        }
    }

    func resumeDeferredDeletions(afterPublication: Bool = false, error: Error? = nil) {
        let waiting = locked { () -> [(Error?) -> Void] in
            if afterPublication { commandPublications -= 1 }
            guard error != nil || (activeCommands.isEmpty && commandPublications == 0) else { return [] }
            defer { deferredDeletions.removeAll() }
            return deferredDeletions
        }
        guard !waiting.isEmpty else { return }
        if let error {
            delegateQueue.async { waiting.forEach { $0(error) } }
            return
        }
        beginDeactivation(joinPending: true) { error in
            waiting.forEach { $0(error) }
        }
    }

    var deactivated: Bool { locked { deactivationState != .active } }
    var callbacks: [(Result<WalnutReadResult, Error>) -> Void] = []
    var callbackQueue = DispatchQueue.main
    // Trio attaches pumpManagerDelegate before assigning its private processQueue.
    // Never dispatch delegate callbacks on our main-queue fallback during that gap.
    var delegateQueueConfigured = false
    var progressReporters: [WalnutDoseProgressReporter] = []
    var heartbeatMinutes: Int?
    var heartbeatGeneration = 0
    let overriddenStoreURL: URL?
    var benchContext: WalnutBenchContext?
    var publicationCallbacks: [WalnutPublicationWaiter] = []
    var publicationGeneration: Int?
    struct Observer { weak var target: PumpManagerStatusObserver?; let queue: DispatchQueue }
    var lastReportedStatus: PumpManagerStatus?
    private var cachedEncodedObservation: (observation: WalnutReadResult, data: Data)?
    /// Start of the current read, so a failed read's diagnostic trail covers the whole attempt.
    var readStartedAt: Date?
    var observers: [Observer] = []
    private var storedOnChange: (() -> Void)?
    private var changeObservers: [UUID: () -> Void] = [:]
    public var onChange: (() -> Void)? {
        get {
            locked {
                if let storedOnChange { return storedOnChange }
                return changeObservers.isEmpty ? nil : { [weak self] in self?.invokeChangeObservers() }
            }
        }
        set {
            locked { storedOnChange = newValue }
        }
    }
    func addChangeObserver(_ observer: @escaping () -> Void) -> UUID {
        let id = UUID()
        locked { changeObservers[id] = observer }
        return id
    }
    func removeChangeObserver(_ id: UUID) {
        locked { changeObservers.removeValue(forKey: id) }
    }
    private func invokeChangeObservers() {
        let (legacy, handlers) = locked { (storedOnChange, Array(changeObservers.values)) }
        legacy?()
        handlers.forEach { $0() }
    }
    func recordDiagnosticActionError(_ error: Error) {
        locked { storedError = error.localizedDescription }
    }
    /// The host supplies the currently saved Trio basal schedule. An empty new pump
    /// must be configurable from this source without importing its zero-filled slots.
    /// Not persisted: the host reattaches it whenever the manager is restored.
    /// This read-only association is needed even for restored managers: an old
    /// journal may have a pump profile but no expected Trio schedule.
    public var trioBasalScheduleProvider: (() -> BasalRateSchedule?)? {
        didSet { updateExpectedBasalFromTrio() }
    }

    /// Compare the local Trio schedule against the pump's ACTIVE 48-slot profile.
    /// Never write a schedule to the pump or adopt its values automatically.
    /// Called on attachment and before each read, so a changed Trio schedule
    /// is revalidated instead of retaining an outdated "matched" result.
    func validateBasalProfileRates(_ rates: [Double], maximumBasalRate: Double? = nil) throws -> [Int] {
        guard rates.count == 48 else { throw WalnutCommandError.invalidProfile }
        var steps: [Int] = []
        steps.reserveCapacity(48)
        for rate in rates {
            let raw = try WalnutCommand.rawAmount(rate, allowZero: false)
            if let maximumBasalRate, rate > maximumBasalRate + 0.000001 {
                throw WalnutCommandError.invalidProfile
            }
            steps.append(Int(raw))
        }
        return steps
    }

    func updateExpectedBasalFromTrio() {
        do {
            guard let provider = trioBasalScheduleProvider else { return }
            guard let schedule = provider() else {
                try requireStore().clearExpectedProfile()
                return
            }
            let items = schedule.items
            guard !items.isEmpty, items.first?.startTime == 0,
                  zip(items, items.dropFirst()).allSatisfy({ $0.startTime < $1.startTime }),
                  items.allSatisfy({
                      $0.startTime.isFinite && $0.startTime >= 0 && $0.startTime < 86400 &&
                      $0.startTime.truncatingRemainder(dividingBy: 1800) == 0 &&
                      $0.value.isFinite && $0.value > 0
                  }) else { throw WalnutCommandError.invalidProfile }
            let rates = (0..<48).compactMap { slot in
                items.last { $0.startTime <= Double(slot) * 1800 }?.value
            }
            let steps = try validateBasalProfileRates(rates)
            try requireStore().setExpectedProfile(steps)
        } catch {
            try? requireStore().clearExpectedProfile()
            locked { storedError = WalnutLocalized("Проверь базальный профиль Trio и настройки помпы.") }
            changed()
        }
    }

    public weak var pumpManagerDelegate: PumpManagerDelegate? {
        didSet {
            locked { lastReportedStatus = nil }
            // The host sets the delegate first, then the delegateQueue. Do not
            // start history reconciliation until the host has supplied its queue.
            if pumpManagerDelegate != nil, locked({ delegateQueueConfigured && !deactivated }) {
                publishPendingEvents()
            }
        }
    }
    public var delegateQueue: DispatchQueue! {
        get { locked { callbackQueue } }
        set {
            let (shouldPublish, queue) = locked { () -> (Bool, DispatchQueue) in
                callbackQueue = newValue ?? .main
                delegateQueueConfigured = newValue != nil
                return (delegateQueueConfigured && !deactivated && pumpManagerDelegate != nil, callbackQueue)
            }
            if shouldPublish {
                let currentStatus = status
                locked { lastReportedStatus = currentStatus }
                publishPendingEvents()
                queue.async { [weak self] in
                    guard let self, self.locked({ !self.deactivated }) else { return }
                    self.pumpManagerDelegate?.pumpManagerDidUpdateState(self)
                    self.pumpManagerDelegate?.pumpManager(self, didUpdate: currentStatus, oldStatus: currentStatus)
                }
            }
        }
    }
    public convenience init(transport: WalnutReadTransport = WalnutBluetoothSession(),
                            credentials: WalnutCredentialStore = WalnutKeychainStore(), storeURL: URL? = nil) {
        self.init(instanceID: UUID(), transport: transport, credentials: credentials, storeURL: storeURL, requireExisting: false)
    }
    init(instanceID: UUID, transport: WalnutReadTransport, credentials: WalnutCredentialStore,
         storeURL: URL?, requireExisting: Bool) {
        self.instanceID = instanceID; self.transport = transport; self.credentials = credentials; overriddenStoreURL = storeURL
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Apex", isDirectory: true)
        let storeFile = storeURL ?? directory.appendingPathComponent(instanceID.uuidString + ".json")
        (transport as? WalnutBluetoothSession)?.setSessionTraceFileURL(
            storeFile.deletingLastPathComponent().appendingPathComponent("ble-session-trace.json")
        )
        do { pumpStore = try PumpStore(file: storeFile,
                                       deviceID: instanceID.uuidString, requireExisting: requireExisting) }
        catch { storageError = error; storedError = error.localizedDescription }
    }
    public convenience init?(rawState: RawStateValue) {
        self.init(rawState: rawState, transport: WalnutBluetoothSession(), credentials: WalnutKeychainStore(), storeURL: nil)
    }
    public convenience init?(rawState: RawStateValue, transport: WalnutReadTransport, credentials: WalnutCredentialStore, storeURL: URL?) {
        guard let schema = rawState["schemaVersion"] as? Int, [1, 2].contains(schema),
              let identifier = rawState["managerIdentifier"] as? String,
              [Self.pluginIdentifier, Self.legacyPluginIdentifier].contains(identifier),
              let id = rawState["instanceID"] as? String, let uuid = UUID(uuidString: id),
              let serial = rawState["serialNumber"] as? String, WalnutReadRequest.validSerial(serial),
              let onboarded = rawState["onboarded"] as? Bool else { return nil }
        self.init(instanceID: uuid, transport: transport, credentials: credentials,
                  storeURL: storeURL, requireExisting: onboarded)
        storedSerial = serial; self.onboarded = onboarded
        if let insulin = rawState["insulinType"] as? Int { storedInsulinType = InsulinType(rawValue: insulin) }
        if let data = rawState["observation"] as? Data, data.count <= 1024 * 1024 {
            storedSnapshot = try? JSONDecoder().decode(WalnutReadResult.self, from: data)
        }
        restoreBenchContext()
        let adoptedFinishedBenchExit = adoptFinishedBenchExit()
        if benchContext != nil || adoptedFinishedBenchExit { storedSnapshot = nil; configurationVerified = false }
    }
    deinit { transport.cancel() }
    public var rawState: RawStateValue {
        locked {
            var state: RawStateValue = ["schemaVersion": 2, "managerIdentifier": Self.pluginIdentifier,
                                       "instanceID": instanceID.uuidString, "serialNumber": storedSerial,
                                       "onboarded": onboarded, "storeRegistered": pumpStore != nil || storageError != nil]
            if let insulin = storedInsulinType { state["insulinType"] = insulin.rawValue }
            if let snapshot = storedSnapshot {
                if let cached = cachedEncodedObservation, cached.observation == snapshot {
                    state["observation"] = cached.data
                } else if let data = try? JSONEncoder().encode(snapshot) {
                    cachedEncodedObservation = (snapshot, data)
                    state["observation"] = data
                }
            }
            return state
        }
    }
    func locked<T>(_ operation: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try operation() }
    struct ControlSnapshot {
        let configurationVerified: Bool
        let commands: [String: WalnutCommand]
    }
    var controlSnapshot: ControlSnapshot {
        locked { ControlSnapshot(configurationVerified: configurationVerified, commands: activeCommands) }
    }
    public var serialNumber: String { locked { storedSerial } }
    public var inSignalLoss: Bool {
        locked {
            guard onboarded else { return false }
            guard let readAt = storedSnapshot?.readAt else { return true }
            let age = Date().timeIntervalSince(readAt)
            // The command freshness window is shorter than a normal heartbeat cycle.
            // Report prolonged loss only after two missed reads and a two-minute grace period.
            let expected = TimeInterval(heartbeatMinutes ?? 5) * 60
            return age < 0 || age >= 2 * expected + 120
        }
    }

    public var isInoperable: Bool {
        locked { onboarded && (storageError != nil || pumpStore == nil || pumpStore?.isPoisoned == true) }
    }

    public var isOnboarded: Bool { locked { onboarded } }
    public var snapshot: WalnutReadResult? { locked { storedSnapshot } }
    public var connectionState: WalnutConnectionState { locked { storedState } }
    public var lastError: String? { locked { storedError } }
    public var isReading: Bool { locked { reading } }
    public var isExecuting: Bool { locked { !activeCommands.isEmpty } }
    var activeBolusOperationID: String? { locked { activeBolusOperationLocked()?.id } }
    func activeBolusOperationLocked() -> PumpOperation? {
        guard let operations = pumpStore?.snapshot.pendingOperations else { return nil }
        return operations.last { op in
            op.kind == .bolus &&
            activeCommands[op.id]?.isBolus == true &&
            [.prepared, .transmissionStarted, .accepted, .delivering].contains(op.phase) &&
            op.completedAt == nil
        }
    }
    public var lastReadTime: Date? { snapshot?.readAt }
    var decisionRevision: Int { pumpStore?.snapshot.decisionRevision ?? -1 }
    public var hasPendingHistory: Bool {
        locked { historyPublishing || pumpStore?.snapshot.outbox.isEmpty == false }
    }
    public var insulinType: InsulinType? { locked { storedInsulinType } }
    public var pumpTimeZone: TimeZone {
        locked { TimeZone(identifier: pumpStore?.snapshot.timeZoneIdentifier ?? "") ?? .current }
    }
    public var hasSavedPassword: Bool { (try? credentials.password(for: serialNumber)) != nil }
    public func setInsulinType(_ type: InsulinType) { let old = status; locked { storedInsulinType = type }; notify(oldStatus: old) }
    public func configure(serialNumber: String, password: String? = nil) throws {
        guard WalnutReadRequest.validSerial(serialNumber) else { throw WalnutProtocolError.invalidSerial }
        let oldStatus = status
        try locked {
            guard !reading, activeCommands.isEmpty else { throw WalnutConnectionError.busy }
            guard !onboarded || serialNumber == storedSerial else { throw WalnutManagerError.message(WalnutLocalized("Сначала удали прежнюю помпу из Trio.")) }
            if serialNumber != storedSerial, !storedSerial.isEmpty, clockSynchronization != nil { throw WalnutConnectionError.busy }
            if let password { _ = try WalnutAuthentication.payload(password: password); try credentials.save(password: password, for: serialNumber) }
            if serialNumber != storedSerial, !storedSerial.isEmpty {
                let newID = UUID()
                let directory = overriddenStoreURL?.deletingLastPathComponent() ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appendingPathComponent("Apex", isDirectory: true)
                (transport as? WalnutBluetoothSession)?.setSessionTraceFileURL(
                    directory.appendingPathComponent("ble-session-trace.json")
                )
                let replacement = try PumpStore(file: directory.appendingPathComponent(newID.uuidString + ".json"),
                                                deviceID: newID.uuidString,
                                                timeZoneIdentifier: pumpStore?.snapshot.timeZoneIdentifier ?? TimeZone.current.identifier)
                if let previous = pumpStore?.snapshot {
                    try replacement.setLocalLimits(maximumBolusSteps: previous.localMaximumBolusSteps,
                                                   maximumBasalSteps: previous.localMaximumBasalSteps)
                    try replacement.setInsulinActionDuration(previous.insulinActionDuration)
                    if let expected = previous.expectedProfileSteps { try replacement.setExpectedProfile(expected) }
                }
                instanceID = newID; pumpStore = replacement; storageError = nil; storedSnapshot = nil
            }
            if serialNumber != storedSerial || password != nil { configurationVerified = false }
            passwordRequestedByPump = false
            storedSerial = serialNumber; storedError = storageError?.localizedDescription; storedState = .idle
        }
        notify(oldStatus: oldStatus)
        updateHeartbeat()
    }
    public func confirmOnboarding() throws {
        try locked {
            guard canCompleteOnboarding(serialNumber: storedSerial, pendingPassword: nil) else { throw WalnutConnectionError.notRead }
            onboarded = true
        }
        notify(oldStatus: status)
    }
    public func canCompleteOnboarding(serialNumber: String, pendingPassword: String?) -> Bool {
        locked {
            guard serialNumber == storedSerial, pendingPassword == nil || pendingPassword == "",
                  storedState == .complete, !reading, activeCommands.isEmpty, storageError == nil,
                  let snapshot = storedSnapshot else { return false }
            let age = Date().timeIntervalSince(snapshot.readAt)
            return age >= 0 && age < 120
        }
    }
    public func refresh(includeServiceHistory: Bool = true, completion: ((Result<WalnutReadResult, Error>) -> Void)? = nil) {
        refresh(includeServiceHistory: includeServiceHistory, joinedGeneration: nil, completion: completion)
    }

    func refresh(includeServiceHistory: Bool, joinedGeneration: ((Int) -> Void)?,
                 completion: ((Result<WalnutReadResult, Error>) -> Void)?) {
        if locked({ deactivated }) {
            DispatchQueue.main.async { completion?(.failure(WalnutConnectionError.cancelled)) }
            return
        }
        updateExpectedBasalFromTrio()
        lock.lock()
        guard !deactivated else {
            lock.unlock()
            DispatchQueue.main.async { completion?(.failure(WalnutConnectionError.cancelled)) }
            return
        }
        if !activeCommands.isEmpty { lock.unlock(); completion?(.failure(WalnutConnectionError.busy)); return }
        joinedGeneration?(reading ? generation : generation + 1)
        if let completion { callbacks.append(completion) }
        if reading { lock.unlock(); return }
        reading = true; configurationVerified = false; generation += 1; readStartedAt = Date()
        let currentGeneration = generation, serial = storedSerial, readStore = pumpStore
        storedError = storageError?.localizedDescription; storedState = .scanning
        lock.unlock(); changed()
        do {
            guard WalnutReadRequest.validSerial(serial) else { throw WalnutProtocolError.invalidSerial }
            let password = try credentials.password(for: serial)
            lock.lock(); defer { lock.unlock() }
            guard generation == currentGeneration, reading else { return }
            let progress: (WalnutConnectionState) -> Void = { [weak self] state in
                guard let self else { return }
                let accepted = self.locked { () -> Bool in
                    guard self.generation == currentGeneration, self.reading else { return false }
                    self.storedState = state; return true
                }
                if accepted { self.changed() }
            }
            let finished: (Result<WalnutReadResult, Error>) -> Void = { [weak self] result in
                self?.readFinished(result, generation: currentGeneration, readStore: readStore)
            }
            if let bluetooth = transport as? WalnutBluetoothSession {
                let requiresFullTBRRead = pumpStore?.snapshot.pendingOperations.contains {
                    [.tempBasal, .cancelTempBasal].contains($0.kind) && $0.sentAt != nil
                } ?? false
                let hasHealableAmbiguousTbr = pumpStore?.snapshot.hasHealablyDuplicatedAmbiguousTempBasal == true
                let mustReadAll = requiresFullTBRRead || pumpStore?.snapshot.pendingOperations.isEmpty == false || hasHealableAmbiguousTbr
                bluetooth.read(serialNumber: serial, password: password, previous: mustReadAll ? nil : lastHeartbeatPicture,
                               journal: pumpStore?.snapshot, includeServiceHistory: includeServiceHistory,
                               requireInactiveTempBasalRecord: requiresFullTBRRead,
                               readClockActiveBasal: clockSynchronization != nil ||
                                   pumpStore?.snapshot.pendingOperations.contains(where: { $0.kind == .clock }) == true ||
                                   pumpStore?.snapshot.tempBasals.contains(where: { $0.active && $0.key == pumpStore?.snapshot.clockRunningBasal?.key }) == true,
                               progress: progress, completion: finished)
            } else {
                transport.read(serialNumber: serial, password: password, progress: progress, completion: finished)
            }
        } catch { readFinished(.failure(error), generation: currentGeneration, readStore: readStore) }
    }
    func readFinished(_ transportResult: Result<WalnutReadResult, Error>, generation: Int, readStore: PumpStore?) {
        let oldStatus = status
        lock.lock(); guard self.generation == generation, reading else { lock.unlock(); return }
        reading = false
        let result: Result<WalnutReadResult, Error> = pumpStore === readStore ? transportResult : .failure(WalnutConnectionError.cancelled)
        configurationVerified = false
        pictureReconciled = false
        var resolved = result
        switch result {
        case .success(let observation):
            let benchJournal = benchContext == nil ? nil : pumpStore?.snapshot
            recordBenchTempBasalReadback(observation, journal: benchJournal)
            do {
                guard readIsComplete(observation) else {
                    let missing = observation.missingDeliveryStateRequests.map { WalnutConnectionState.reading($0).title }
                    let reason: Error = missing.isEmpty ? WalnutConnectionError.notRead :
                        WalnutManagerError.message(WalnutLocalized("Не прочитаны необходимые данные: \(missing.joined(separator: ", "))."))
                    throw WalnutReadWithUnverifiedStatus(observation: observation, reason: reason)
                }
                let store = try requireStore()
                // A proven physical clock write survives a later failure to attribute a dose in that picture.
                try settleClockReadback(observation)
                let settled = try ingest(observation, heartbeat: true)
                guard settled else {
                    if let mismatch = store.snapshot.counterMismatch, store.snapshot.historyIssues.contains(where: { $0.kind == .counterMismatch }) {
                        if mismatch.observedAt == observation.dailyCounterAnchor?.capturedAt { reportCounterMismatch(mismatch) }
                        throw mismatch
                    }
                    throw PumpStoreError.invalidEvidence
                }
                storedSnapshot = merge(observation, previous: storedSnapshot)
                pictureReconciled = true
                storedState = observation.issues.isEmpty ? .complete : .idle
                storedError = observation.issues.first
                passwordRequestedByPump = false
                // Authenticated status proves pairing. Dosing is enabled only after
                // a read of the control state and successful Trio history publication.
                if let journal = pumpStore?.snapshot {
                    readCommits[generation] = WalnutReadCommit(generation: generation, result: observation,
                        journal: journal)
                    readCommits = readCommits.filter { $0.key > generation - 8 }
                }
            }
            catch {
                if let benchJournal, !(error is WalnutReadWithUnverifiedStatus) {
                    try? benchContext?.saveRejectedRead(observation, journal: benchJournal)
                }
                storedState = .idle
                storedError = error.localizedDescription
                resolved = .failure(error)
            }
        case .failure:
            storedState = .idle
        }
        if case .failure(let error) = resolved {
            if let partial = error as? WalnutReadWithUnverifiedStatus {
                let observation = partial.observation
                recordBenchTempBasalReadback(observation, journal: pumpStore?.snapshot)
                do {
                    if pumpStore?.snapshot.pendingOperations.contains(where: { $0.kind == .clock && $0.sentAt != nil }) == false {
                        try reconcileReadbackOfKnownTempBasal(observation)
                    }
                    storedSnapshot = merge(observation, previous: storedSnapshot)
                    if let journal = pumpStore?.snapshot {
                        readCommits[generation] = WalnutReadCommit(generation: generation, result: observation, journal: journal)
                    }
                    resolved = .failure(partial.reason)
                } catch { resolved = .failure(error) }
            }
            if let error = resolved.failure {
                storedError = error.localizedDescription
                notePasswordRequest(from: error)
            }
        }
        if case .failure = resolved { lastHeartbeatPicture = nil }
        switch resolved {
        case .success(let observation):
            recordBenchReadOutcome(readContainsControlState(observation) && observation.interruptedRead == nil
                ? "read-finished" : "read-partial")
        case .failure:
            recordBenchReadOutcome("read-failed")
        }
        let pending = callbacks; callbacks.removeAll(); lock.unlock()
        // A read the pump never answered is not pump contact: status goes out only if it changed.
        // The state and error are still published.
        let answered = (try? transportResult.get()) != nil
        notify(oldStatus: oldStatus, reportUnchangedStatus: answered)
        let finished = resolved
        publishPendingEvents { publicationError in
            self.locked {
                if let publicationError {
                    self.readPublicationErrors[generation] = publicationError
                    if self.generation == generation { self.lastHeartbeatPicture = nil }
                }
                else { self.readPublicationErrors.removeValue(forKey: generation) }
                guard self.generation == generation else { return }
                if publicationError == nil,
                   case .success(let observation) = finished,
                   self.readContainsControlState(observation),
                   self.pumpStore?.snapshot.lastReconciledAt == observation.readAt,
                   self.pumpStore?.snapshot.outbox.isEmpty == true,
                   self.pumpStore?.snapshot.hasBlockingPendingOperation == false,
                   self.pumpStore?.snapshot.hasUncertainDelivery == false {
                    self.configurationVerified = true
                } else {
                    self.configurationVerified = false
                }
            }
            DispatchQueue.main.async { pending.forEach { $0(finished) } }
        }
    }
    private func reportCounterMismatch(_ mismatch: PumpCounterMismatch) {
        guard delegateQueueConfigured else { return }
        callbackQueue.async { [weak self] in
            guard let self, !self.locked({ self.deactivated }) else { return }
            self.pumpManagerDelegate?.pumpManager(self, didError: .communication(mismatch))
        }
    }

    func recordPublishedRead(_ receipt: WalnutPublishedReadReceipt) {
        locked {
            guard !deactivated, receipt.generation == generation,
                  readCommits[receipt.generation]?.result.readAt == receipt.readAt,
                  storedSnapshot?.readAt == receipt.readAt, pumpStore?.snapshot.outbox.isEmpty == true else { return }
            if pictureReconciled { lastHeartbeatPicture = readCommits[receipt.generation]?.result }
            publishedReadReceipt = receipt
        }
    }
    func readCommit(for generation: Int) -> WalnutReadCommit? { locked { readCommits[generation] } }
    func publicationError(for generation: Int) -> Error? { locked { readPublicationErrors[generation] } }
    public func disconnect() {
        lock.lock()
        let cancellingRead = reading
        generation += 1; reading = false; storedState = .idle; configurationVerified = false
        let pending = callbacks; callbacks.removeAll()
        if cancellingRead, let bluetooth = transport as? WalnutBluetoothSession {
            bluetooth.cancelRead()
        } else {
            transport.cancel()
        }
        lock.unlock(); changed()
        DispatchQueue.main.async { pending.forEach { $0(.failure(WalnutConnectionError.cancelled)) } }
    }
    public func forgetPassword() throws { try credentials.deletePassword(for: serialNumber); changed() }
    public func delete() async {
        await withCheckedContinuation { continuation in
            requestDeletion { [self] error in
                if let error {
                    locked { storedError = error.localizedDescription }
                    pumpManagerDelegate?.pumpManager(self, didError: .deviceState(error as? LocalizedError))
                    changed()
                }
                continuation.resume()
            }
        }
    }

    // Register the asynchronous removal before returning, even when a host
    // publication is in flight. Unlike delete(), this preserves its error.
    func requestDeletion(completion: @escaping (Error?) -> Void) {
        beginDeactivation(joinPending: true, completion: completion)
    }

    public func prepareForDeactivation(_ completion: @escaping (Error?) -> Void) { deactivate(completion: completion) }
    public func deactivate(completion: @escaping (Error?) -> Void) {
        beginDeactivation(joinPending: false, completion: completion)
    }

    private func finishDeactivation(_ error: Error?) {
        let callbacks = locked {
            deactivationState = error == nil ? .complete : .active
            defer { deletionWaiters.removeAll() }
            return deletionWaiters
        }
        callbacks.forEach { $0(error) }
    }

    private func beginDeactivation(joinPending: Bool, completion: @escaping (Error?) -> Void) {
        enum DeactivationStart { case proceed, busy, alreadyDone, joined }
        let start = locked { () -> DeactivationStart in
            if joinPending, deactivationState == .pending {
                deletionWaiters.append(completion)
                return .joined
            }
            if !activeCommands.isEmpty || commandPublications > 0 {
                guard joinPending else { return .busy }
                deferredDeletions.append(completion)
                return .joined
            }
            guard deactivationState != .pending else { return .busy }
            guard deactivationState != .complete else { return .alreadyDone }
            if joinPending, let snapshot = pumpStore?.snapshot,
               snapshot.hasBlockingPendingOperation || !snapshot.outbox.isEmpty { return .busy }
            deactivationState = .pending
            deletionWaiters.append(completion)
            return .proceed
        }
        switch start {
        case .joined:
            return
        case .busy:
            delegateQueue.async { completion(WalnutConnectionError.busy) }
            return
        case .alreadyDone:
            DispatchQueue.main.async { completion(nil) }
            return
        case .proceed:
            break
        }
        do {
            try credentials.deletePassword(for: serialNumber)
            setMustProvideBLEHeartbeat(false)
            disconnect()
            let queue = delegateQueue ?? .main
            queue.async { [self] in
                Task {
                    await self.pumpManagerDelegate?.pumpManagerWantsDeletion(self)
                    queue.async { self.finishDeactivation(nil) }
                }
            }
        } catch {
            delegateQueue.async { self.finishDeactivation(error) }
        }
    }

    public func diagnosticData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        var report: [String: Any] = [:]
        if let snapshot {
            let data = try encoder.encode(snapshot)
            report = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        }
        let history = pumpStore?.snapshot
        report["reconciliation"] = [
            "configurationVerified": configurationVerified,
            "hasUncertainDelivery": history?.hasUncertainDelivery ?? true,
            "lastReconciledAt": history?.lastReconciledAt?.description ?? "",
            "clockDriftSeconds": clockDriftSeconds.map { $0 as Any } ?? NSNull(),
            "unknownTempBasalEndCount": history.map { $0.unknownTempBasalEndCount as Any } ?? NSNull(),
            "pendingEventCount": history?.outbox.count ?? 0,
            "pendingOperations": (history?.pendingOperations ?? []).map { "\($0.kind.rawValue):\($0.phase.rawValue)" },
            "activeIssues": (history?.activeHistoryIssues(at: Date()) ?? []).map {
                ["kind": $0.kind.rawValue, "detail": $0.detail]
            },
        ] as [String: Any]
        // The bench export includes the pump's *observed* history and operation lifecycle.
        // An ACK alone never implies delivery. No Keychain contents, serial, auth frames
        // or GATT writes are added to this report.
        let iso = ISO8601DateFormatter()
        func dateField(_ value: Date?) -> Any {
            guard let value else { return NSNull() }
            return iso.string(from: value)
        }
        func field<T>(_ value: T?) -> Any {
            guard let value else { return NSNull() }
            return value
        }
        let journalOperations = (history?.operations ?? []).map { op -> [String: Any] in
            [
                "id": op.id, "kind": op.kind.rawValue, "phase": op.phase.rawValue,
                "createdAt": dateField(op.createdAt), "sentAt": dateField(op.sentAt),
                "acceptedAt": dateField(op.acceptedAt), "completedAt": dateField(op.completedAt),
                "requestedSteps": op.parameters.requestedSteps,
                "rateSteps": field(op.parameters.rateSteps),
                "durationSeconds": field(op.parameters.durationSeconds),
                "profileSlotCount": field(op.parameters.profileSteps?.count),
                "profileIndex": field(op.parameters.profileIndex),
                "automatic": field(op.automatic),
                "observedSteps": field(op.observedSteps),
                "confirmedSteps": field(op.confirmedSteps),
                "targetOperationID": field(op.targetOperationID),
                "dosingBlockReleasedAt": dateField(op.dosingBlockReleasedAt),
                "clockEpoch": field(op.clockEpoch),
                "latestPossibleStartAt": dateField(op.latestPossibleStartAt),
                "latestPossibleEndAt": dateField(op.latestPossibleEndAt),
                "historyMatched": op.historyKey != nil
            ]
        }
        let journalEvents = (history?.events ?? []).map { event -> [String: Any] in
            [
                "id": event.id,
                "kind": event.kind.rawValue,
                "startAt": iso.string(from: event.startDate),
                "endAt": iso.string(from: event.endDate),
                "valueSteps": event.valueSteps,
                "deliveredSteps": field(event.deliveredSteps),
                "isMutable": event.isMutable,
                "automatic": event.automatic,
                "revision": event.revision
            ]
        }
        report["benchLogSchemaVersion"] = 1
        report["journal"] = [
            "totalOperationCount": history?.operations.count ?? 0,
            "operations": journalOperations,
            "totalEventCount": history?.events.count ?? 0,
            "events": journalEvents,
            "pendingOutboxCount": history?.outbox.count ?? 0,
            "lastHistoryReadAt": dateField(history?.lastHistoryReadAt),
            "lastFullBolusHistoryAt": dateField(history?.lastFullBolusHistoryAt),
            "expectedProfileSlots": field(history?.expectedProfileSteps?.count),
            "lastProfileReadAt": dateField(history?.lastProfileReadAt)
        ] as [String: Any]
        if let context = benchContext {
            let manifestData = try encoder.encode(context.manifest)
            var bench: [String: Any] = [
                "manifest": try JSONSerialization.jsonObject(with: manifestData),
                "logFile": "events.jsonl"
            ]
            if let log = try? Data(contentsOf: context.logURL), let text = String(data: log, encoding: .utf8) {
                bench["events"] = text.split(separator: "\n").compactMap { line in
                    try? JSONSerialization.jsonObject(with: Data(line.utf8))
                }
            }
            if let data = try? Data(contentsOf: context.originURL) {
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                bench["originMatchesStart"] = digest == context.manifest.originSHA256
            }
            report["bench"] = bench
        }
        let completed = Set(snapshot?.readRequestsCompleted ?? [])
        report["readCompletion"] = Dictionary(uniqueKeysWithValues: WalnutReadRequest.allCases.map {
            (String(format: "%02X", $0.rawValue), completed.contains($0.rawValue))
        })
        if let trace = (transport as? WalnutSessionTraceProvider)?.sessionTrace(), !trace.isEmpty {
            report["sessionTrace"] = trace.map { entry in
                [
                    "receivedAt": iso.string(from: entry.receivedAt),
                    "stage": entry.stage,
                    "outcome": entry.outcome,
                    "frameCount": field(entry.frameCount),
                    "declaredCount": field(entry.declaredCount)
                ] as [String: Any]
            }
        }
        // Only whitelisted read-response payloads are exported on user action.
        // GATT writes, authentication, and serial identifiers are never recorded.
        if let trace = (transport as? WalnutReadTraceProvider)?.readTrace(), !trace.isEmpty {
            let iso = ISO8601DateFormatter()
            report["bleReadTrace"] = trace.map { item in
                [
                    "receivedAt": iso.string(from: item.receivedAt),
                    "request": item.request,
                    "recordCount": item.recordCount,
                    "payloadHex": item.payloadHex
                ] as [String: Any]
            }
        }
        return try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    }
    func changed() {
        DispatchQueue.main.async { [weak self] in
            self?.invokeChangeObservers()
        }
    }
    /// Trio treats every status update as pump contact (Home restamps "last pump communication").
    /// Pass reportUnchangedStatus: false when nothing reached the pump; status is then sent only if it
    /// differs from the last status Trio received.
    func notify(oldStatus: PumpManagerStatus, reportUnchangedStatus: Bool = true) {
        guard locked({ !deactivated }) else { return }
        let currentStatus = status
        let reportStatus = locked { () -> Bool in
            // Before Trio has received anything, compare with the status before this change.
            let report = reportUnchangedStatus || (lastReportedStatus ?? oldStatus) != currentStatus
            if report, delegateQueueConfigured, pumpManagerDelegate != nil { lastReportedStatus = currentStatus }
            return report
        }
        let targets = locked { () -> [Observer] in observers.removeAll { $0.target == nil }; return reportStatus ? observers : [] }
        for observer in targets { observer.queue.async { [weak self, weak target = observer.target] in
            guard let self, let target else { return }; target.pumpManager(self, didUpdate: currentStatus, oldStatus: oldStatus)
        } }
        // A status update scheduled before Trio assigns processQueue must
        // never run on .main after Trio installs the delegate.
        let hostQueue = locked { delegateQueueConfigured ? callbackQueue : nil }
        hostQueue?.async { [weak self] in
            guard let self, self.locked({ !self.deactivated }) else { return }
            self.pumpManagerDelegate?.pumpManagerDidUpdateState(self)
            if reportStatus { self.pumpManagerDelegate?.pumpManager(self, didUpdate: currentStatus, oldStatus: oldStatus) }
        }
        changed()
    }
    public var supportedBasalRates: [Double] { Self.onboardingSupportedBasalRates.filter { $0 <= effectiveMaximumBasal } }
    public var supportedBolusVolumes: [Double] { Self.onboardingSupportedBolusVolumes.filter { $0 <= effectiveMaximumBolus } }
    public var supportedMaximumBolusVolumes: [Double] { Self.onboardingSupportedMaximumBolusVolumes.filter { $0 <= (snapshot?.status.maximumBolus ?? 30) } }
    public var maximumBasalScheduleEntryCount: Int { 48 }
    public var minimumBasalScheduleEntryDuration: TimeInterval { 1800 }
    public var pumpRecordsBasalProfileStartEvents: Bool { false }
    public var pumpReservoirCapacity: Double { 300 }
    public var lastSync: Date? { locked { configurationVerified ? pumpStore?.snapshot.lastReconciledAt : nil } }
    /// When the pump history last reached Trio, shown apart from lastSync, which also waits for an
    /// unknown command outcome and holds dosing until then.
    public var lastHistorySync: Date? { locked { pumpStore?.snapshot.lastHistorySyncAt } }
    public var effectiveMaximumBasal: Double { min(snapshot?.status.maximumBasalRate ?? 30, Double(pumpStore?.snapshot.localMaximumBasalSteps ?? 1200) / 40) }
    public var effectiveMaximumBolus: Double { min(snapshot?.status.maximumBolus ?? 30, Double(pumpStore?.snapshot.localMaximumBolusSteps ?? 1200) / 40) }
    public var status: PumpManagerStatus {
        locked {
            let observation = storedSnapshot, store = pumpStore?.snapshot
            let bolus = activeBolusOperationLocked()
            let bolusState: PumpManagerStatus.BolusState
            if activeCommands.values.contains(where: { $0.isCancelBolus }) { bolusState = .canceling }
            else if let bolus {
                bolusState = bolus.acceptedAt == nil ? .initiating : .inProgress(DoseEntry(type: .bolus,
                    startDate: bolus.createdAt, value: Double(bolus.parameters.requestedSteps) / 40, unit: .units,
                    decisionId: nil, deliveredUnits: bolus.observedSteps.map { Double($0) / 40 }, insulinType: storedInsulinType, isMutable: true))
            } else { bolusState = .noBolus }
            var basalState: PumpManagerStatus.BasalDeliveryState?
            if let observation {
                if observation.status.suspended { basalState = .suspended(observation.readAt) }
                else if observation.status.tempBasalActive, let event = store?.events.last(where: { $0.kind == .tempBasal && $0.endDate > observation.readAt }) {
                    basalState = .tempBasal(dose(for: event))
                } else { basalState = .active(observation.readAt) }
            }
            return PumpManagerStatus(timeZone: pumpTimeZone,
                device: HKDevice(name: Self.localizedTitle, manufacturer: "Walnut", model: WalnutLocalized("Помпа"), hardwareVersion: nil,
                    firmwareVersion: observation?.version.firmwareText, softwareVersion: "2", localIdentifier: instanceID.uuidString, udiDeviceIdentifier: nil),
                pumpBatteryChargeRemaining: nil, basalDeliveryState: basalState, bolusState: bolusState,
                insulinType: storedInsulinType,
                deliveryIsUncertain: storageError != nil || pumpStore?.isPoisoned == true || store == nil ||
                    store?.hasUncertainDelivery == true || !(store?.activeHistoryIssues(at: Date()).isEmpty ?? true))
        }
    }
    /// Dosing commands whose outcome the pump has not confirmed. A persisted
    /// pre-write transmission marker alone never makes them accepted or executed.
    /// Commands currently in flight keep their normal progress presentation.
    var unconfirmedDosingOperations: [PumpOperation] {
        locked {
            pumpStore?.snapshot.operations.filter {
                [.bolus, .tempBasal, .cancelTempBasal, .resume].contains($0.kind) &&
                [.transmissionStarted, .uncertain, .awaitingHistory].contains($0.phase) &&
                activeCommands[$0.id] == nil
            } ?? []
        }
    }
    public var pumpStatusHighlight: PumpStatusHighlight? {
        if !isInoperable, let alarms = snapshot?.status.alarmCodes, !alarms.isEmpty {
            let codes = alarms.map(String.init).joined(separator: ", ")
            return PumpStatusHighlight(localizedMessage: WalnutLocalized("Тревога помпы (коды: \(codes))."),
                                       imageName: "exclamationmark.triangle.fill", state: .critical)
        }
        if let lastError {
            return PumpStatusHighlight(localizedMessage: lastError, imageName: "exclamationmark.triangle", state: .warning)
        }
        if status.deliveryIsUncertain {
            let issues = pumpStore?.activeHistoryIssues() ?? []
            let message: String
            if issues.contains(where: { $0.kind == .profileMismatch }) {
                message = WalnutLocalized("Профили базала Trio и помпы различаются. Проверь настройки.")
            } else if issues.contains(where: { $0.kind == .profileUnknown }) {
                message = WalnutLocalized("Проверь базальный профиль в настройках Walnut.")
            } else if let operation = unconfirmedDosingOperations.last {
                // Only a pre-write transmission marker is known: the outcome is unknown,
                // never "accepted" or "executed".
                switch operation.kind {
                case .bolus: message = WalnutLocalized("Результат команды неизвестен: болюс.")
                case .tempBasal: message = WalnutLocalized("Результат команды неизвестен: временный базал.")
                case .cancelTempBasal: message = WalnutLocalized("Результат команды неизвестен: отмена временного базала.")
                case .resume: message = WalnutLocalized("Результат команды неизвестен: возобновление подачи.")
                default: message = WalnutLocalized("Проверь историю подачи помпы.")
                }
            } else {
                message = WalnutLocalized("Проверь историю подачи помпы.")
            }
            return PumpStatusHighlight(localizedMessage: message, imageName: "exclamationmark.triangle", state: .warning)
        }
        if snapshot?.status.settings?.extendedBolusAllowed == true {
            return PumpStatusHighlight(
                localizedMessage: WalnutLocalized("На помпе включён продлённый болюс. Отключи его в настройках помпы."),
                imageName: "exclamationmark.triangle", state: .warning)
        }
        if snapshot?.status.suspended == true {
            return PumpStatusHighlight(localizedMessage: WalnutLocalized("Подача остановлена"), imageName: "pause.circle", state: .warning)
        }
        return nil
    }
    public var pumpLifecycleProgress: DeviceLifecycleProgress? { nil }
    public var pumpStatusBadge: DeviceStatusBadge? { nil }
    public func addStatusObserver(_ observer: PumpManagerStatusObserver, queue: DispatchQueue) {
        locked { observers.removeAll { $0.target === observer || $0.target == nil }; observers.append(Observer(target: observer, queue: queue)) }
    }
    public func removeStatusObserver(_ observer: PumpManagerStatusObserver) { locked { observers.removeAll { $0.target === observer || $0.target == nil } } }
    public func ensureCurrentPumpData(completion: ((Date?) -> Void)?) {
        let requestID = UUID()
        let requestedStore = locked { () -> PumpStore? in
            automaticRead = .requested(requestID)
            return pumpStore
        }
        var requestedGeneration: Int?
        refresh(includeServiceHistory: false, joinedGeneration: { [weak self] generation in
            guard let self else { return }
            self.locked {
                if case .requested(requestID) = self.automaticRead { requestedGeneration = generation }
            }
        }) { [weak self] result in
            guard let self, case .success(let observation) = result else { completion?(nil); return }
            let syncedAt: Date? = self.locked {
                guard self.pumpStore === requestedStore, self.lastSync == observation.readAt, let receipt = self.publishedReadReceipt,
                      receipt.generation == requestedGeneration, receipt.generation == self.generation, receipt.readAt == observation.readAt,
                      let commit = self.readCommits[receipt.generation],
                      commit.journal.decisionRevision == self.pumpStore?.snapshot.decisionRevision else { return nil }
                if case .requested(requestID) = self.automaticRead {
                    self.automaticRead = .confirmed(commit.journal.decisionRevision)
                }
                return observation.readAt
            }
            completion?(syncedAt)
        }
    }
    public func setMustProvideBLEHeartbeat(_ mustProvideBLEHeartbeat: Bool) {
        locked { heartbeatMinutes = mustProvideBLEHeartbeat ? 5 : nil }; updateHeartbeat()
    }
    public func setBLEHeartbeatRequest(_ request: PumpHeartbeatRequest?) {
        locked {
            if let interval = request?.expectedCGMReadingInterval, interval.isFinite, interval > 0 {
                heartbeatMinutes = Int(min(255, max(1, ceil(interval / 60))))
            } else { heartbeatMinutes = nil }
        }
        updateHeartbeat()
    }
    func updateHeartbeat() {
        guard let heartbeatTransport = transport as? WalnutHeartbeatTransport else { return }
        let config = locked { () -> (String, Int?, Int) in
            heartbeatGeneration += 1
            return (storedSerial, !deactivated && WalnutReadRequest.validSerial(storedSerial) ? heartbeatMinutes : nil, heartbeatGeneration)
        }
        heartbeatTransport.configureHeartbeat(serialNumber: config.0, minutes: config.1, passwordProvider: { [weak self] in
            guard let self, self.serialNumber == config.0 else { throw WalnutConnectionError.cancelled }
            return try self.credentials.password(for: config.0)
        }, heartbeat: { [weak self] _ in
            guard let self, self.locked({ self.heartbeatGeneration == config.2 && !self.deactivated && self.heartbeatMinutes != nil }) else { return }
            let hostQueue = self.locked { !self.deactivated && self.delegateQueueConfigured ? self.callbackQueue : nil }
            hostQueue?.async { [weak self] in
                guard let self, self.locked({ self.heartbeatGeneration == config.2 && !self.deactivated && self.heartbeatMinutes != nil }) else { return }
                self.pumpManagerDelegate?.pumpManagerBLEHeartbeatDidFire(self)
            }
        }, error: { [weak self] error in
            guard let self, self.locked({ self.heartbeatGeneration == config.2 }) else { return }
            self.locked {
                self.storedError = error.localizedDescription
                self.notePasswordRequest(from: error)
            }
            self.changed()
        })
    }
    public func createBolusProgressReporter(reportingOn dispatchQueue: DispatchQueue) -> DoseProgressReporter? {
        guard let op = locked({ activeBolusOperationLocked() }) else { return nil }
        let reporter = WalnutDoseProgressReporter(operationID: op.id, requestedUnits: Double(op.parameters.requestedSteps) * 0.025, queue: dispatchQueue)
        reporter.update(delivered: Double(op.observedSteps ?? 0) * 0.025, complete: false)
        locked { progressReporters.append(reporter) }; return reporter
    }
    public func estimatedDuration(toBolus units: Double) -> TimeInterval { max(0, units) * 60 }
    public func acknowledgeAlert(alertIdentifier: Alert.AlertIdentifier) async throws {
        await pumpManagerDelegate?.retractAlert(identifier: .init(managerIdentifier: Self.pluginIdentifier, alertIdentifier: alertIdentifier))
    }
    public func getSoundBaseURL() -> URL? { nil }
    public func getSounds() -> [Alert.Sound] { [] }
    public static func connectionViewController() -> UIViewController { WalnutPumpViewController(manager: WalnutPumpManager(), onboarding: true) }
    public static func setupViewController(initialSettings settings: PumpManagerSetupSettings, bluetoothProvider: BluetoothProvider,
        colorPalette: LoopUIColorPalette, allowDebugFeatures: Bool, prefersToSkipUserInteraction: Bool,
        allowedInsulinTypes: [InsulinType]) -> SetupUIResult<PumpManagerViewController, PumpManagerUI> {
        let manager = WalnutPumpManager()
        do {
            try manager.requireStore().setLocalLimits(maximumBolusSteps: Int(try WalnutCommand.rawAmount(settings.maxBolusUnits)),
                                                     maximumBasalSteps: Int(try WalnutCommand.rawAmount(settings.maxBasalRateUnitsPerHour)))
            let rates = (0..<48).map { slot in settings.basalSchedule.items.last { $0.startTime <= Double(slot) * 1800 }?.value }
            guard rates.allSatisfy({ $0 != nil }) else { throw WalnutCommandError.invalidProfile }
            try manager.requireStore().setExpectedProfile(try rates.map { Int(try WalnutCommand.rawAmount($0!)) })
        } catch { manager.storedError = error.localizedDescription }
        return .userInteractionRequired(WalnutPumpViewController(manager: manager, onboarding: true))
    }
    public func settingsViewController(bluetoothProvider: BluetoothProvider, colorPalette: LoopUIColorPalette,
        allowDebugFeatures: Bool, allowedInsulinTypes: [InsulinType]) -> PumpManagerViewController { WalnutPumpViewController(manager: self, onboarding: false) }
    public func deliveryUncertaintyRecoveryViewController(colorPalette: LoopUIColorPalette,
        allowDebugFeatures: Bool) -> UIViewController & CompletionNotifying { WalnutPumpViewController(manager: self, onboarding: false) }
    public func hudProvider(bluetoothProvider: BluetoothProvider, colorPalette: LoopUIColorPalette, allowedInsulinTypes: [InsulinType]) -> HUDProvider? { nil }
    public static func createHUDView(rawValue: HUDProvider.HUDViewRawState) -> BaseHUDView? { nil }
}

public enum WalnutManagerError: Error, LocalizedError {
    case message(String)
    public var errorDescription: String? { switch self { case .message(let text): return text } }
}

final class WalnutDoseProgressReporter: DoseProgressReporter {
    let operationID: String
    let requestedUnits: Double
    let queue: DispatchQueue
    private let lock = NSLock()
    private var value = DoseProgress(deliveredUnits: 0, percentComplete: 0)
    private struct Weak { weak var value: DoseProgressObserver? }
    private var observers: [Weak] = []
    init(operationID: String, requestedUnits: Double, queue: DispatchQueue) { self.operationID = operationID; self.requestedUnits = requestedUnits; self.queue = queue }
    var progress: DoseProgress { lock.lock(); defer { lock.unlock() }; return value }
    func addObserver(_ observer: DoseProgressObserver) { lock.lock(); observers.append(Weak(value: observer)); lock.unlock() }
    func removeObserver(_ observer: DoseProgressObserver) { lock.lock(); observers.removeAll { $0.value === observer || $0.value == nil }; lock.unlock() }
    func update(delivered: Double, complete: Bool) {
        lock.lock(); value = DoseProgress(deliveredUnits: delivered, percentComplete: complete ? 1 : min(0.999, delivered / max(0.025, requestedUnits)))
        let targets = observers.compactMap(\.value); lock.unlock()
        queue.async { [weak self] in guard let self else { return }; targets.forEach { $0.doseProgressReporterDidUpdate(self) } }
    }
}
