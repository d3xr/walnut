// SPDX-License-Identifier: MIT
import CryptoKit
import Foundation
import WalnutProtocol
import WalnutState

private let walnutBenchOriginRecoveryMessage = WalnutLocalized("Не удалось восстановить происхождение стендовой истории.")

struct WalnutBenchManifest: Codable {
    let schemaVersion: Int
    let sessionID: String
    let originInstanceID: String
    let benchInstanceID: String
    let originFileName: String
    let startedAt: Date
    var finishedAt: Date?
    let originSHA256: String
}

struct WalnutBenchContext {
    var manifest: WalnutBenchManifest
    let originStore: PumpStore
    let originURL: URL
    let directory: URL

    var manifestURL: URL { directory.appendingPathComponent("manifest.json") }
    var benchURL: URL { directory.appendingPathComponent("journal.json") }
    var logURL: URL { directory.appendingPathComponent("events.jsonl") }

    func saveManifest() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(manifest).write(to: manifestURL, options: .atomic)
    }

    func saveRejectedRead(_ observation: WalnutReadResult, journal: PumpStoreSnapshot) throws {
        struct Capture: Encodable {
            let journal: PumpStoreSnapshot
            let observation: WalnutReadResult
        }
        let capture = Capture(journal: journal, observation: observation)
        try JSONEncoder().encode(capture).write(to: directory.appendingPathComponent("last-rejected-read.json"),
                                                options: .atomic)
    }

    func log(_ event: String, operation: PumpOperation? = nil, readback: [String: Any]? = nil) throws {
        var entry: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date()), "event": event]
        if let readback { entry["readback"] = readback }
        if let operation {
            entry["operationID"] = operation.id
            entry["kind"] = operation.kind.rawValue
            entry["phase"] = operation.phase.rawValue
        }
        let data = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
        if !FileManager.default.fileExists(atPath: logURL.path) {
            guard FileManager.default.createFile(atPath: logURL.path, contents: nil,
                attributes: [.posixPermissions: 0o600]) else { throw PumpStoreError.unavailable("bench log") }
        }
        let handle = try FileHandle(forWritingTo: logURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data + Data([0x0A]))
        try handle.synchronize()
    }
}

extension WalnutPumpManager {
    var benchStorageRoot: URL {
        if let overriddenStoreURL {
            let parent = overriddenStoreURL.deletingLastPathComponent()
            if parent.lastPathComponent == instanceID.uuidString,
               parent.deletingLastPathComponent().lastPathComponent == "Bench" {
                return parent.deletingLastPathComponent().deletingLastPathComponent()
            }
            return parent
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Apex", isDirectory: true)
    }

    func storeURL(for id: UUID) -> URL { benchStorageRoot.appendingPathComponent(id.uuidString + ".json") }
    public var isBenchActive: Bool { locked { benchContext != nil } }
    var benchStoreURL: URL? { locked { benchContext?.benchURL } }

    private func loadBenchManifest(from directory: URL, decoder: JSONDecoder) -> WalnutBenchManifest? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("manifest.json")),
              let manifest = try? decoder.decode(WalnutBenchManifest.self, from: data),
              manifest.schemaVersion == 1,
              manifest.benchInstanceID == directory.lastPathComponent,
              UUID(uuidString: manifest.benchInstanceID) != nil,
              UUID(uuidString: manifest.originInstanceID) != nil else { return nil }
        return manifest
    }

    private func adoptActiveBenchContext(from directory: URL, decoder: JSONDecoder) -> Bool {
        guard let manifest = loadBenchManifest(from: directory, decoder: decoder),
              manifest.finishedAt == nil,
              manifest.benchInstanceID == instanceID.uuidString || manifest.originInstanceID == instanceID.uuidString
              else { return false }
        let originURL = benchStorageRoot.appendingPathComponent(manifest.originFileName)
        guard let originStore = try? PumpStore(file: originURL, deviceID: manifest.originInstanceID,
                  requireExisting: true, recoverOnLoad: false),
              let benchStore = try? PumpStore(file: directory.appendingPathComponent("journal.json"),
                  deviceID: manifest.benchInstanceID, requireExisting: true) else { return false }
        instanceID = UUID(uuidString: manifest.benchInstanceID)!
        pumpStore = benchStore
        benchContext = WalnutBenchContext(manifest: manifest, originStore: originStore,
            originURL: originURL, directory: directory)
        do {
            try benchStore.activateBenchSession()
            storageError = nil
            storedError = nil
        } catch {
            storageError = WalnutManagerError.message(walnutBenchOriginRecoveryMessage)
            storedError = walnutBenchOriginRecoveryMessage
            configurationVerified = false
        }
        return true
    }

    func restoreBenchContext() {
        let root = benchStorageRoot.appendingPathComponent("Bench", isDirectory: true)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var candidates = [root.appendingPathComponent(instanceID.uuidString, isDirectory: true)]
        if let contents = try? FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            candidates += contents
        }
        let matches = candidates.compactMap { directory -> (URL, WalnutBenchManifest)? in
            guard let manifest = loadBenchManifest(from: directory, decoder: decoder),
                  manifest.finishedAt == nil,
                  manifest.benchInstanceID == instanceID.uuidString ||
                      manifest.originInstanceID == instanceID.uuidString else { return nil }
            return (directory, manifest)
        }
        guard let latest = matches.max(by: { $0.1.startedAt < $1.1.startedAt }) else { return }
        _ = adoptActiveBenchContext(from: latest.0, decoder: decoder)
    }

    /// A finished manifest whose bench instance matches the persisted rawState means the exit
    /// was committed before the rawState reached the host; the merged origin store is authoritative.
    @discardableResult
    func adoptFinishedBenchExit() -> Bool {
        guard benchContext == nil else { return false }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let directory = benchStorageRoot.appendingPathComponent("Bench", isDirectory: true)
            .appendingPathComponent(instanceID.uuidString, isDirectory: true)
        guard let manifest = loadBenchManifest(from: directory, decoder: decoder),
              manifest.finishedAt != nil,
              let originID = UUID(uuidString: manifest.originInstanceID) else { return false }
        let originURL = benchStorageRoot.appendingPathComponent(manifest.originFileName)
        guard let originStore = try? PumpStore(file: originURL, deviceID: manifest.originInstanceID,
                  requireExisting: true, recoverOnLoad: false) else { return false }
        instanceID = originID
        pumpStore = originStore
        storageError = nil
        storedError = nil
        return true
    }

    public func startIsolatedBench() throws {
        let oldStatus = status
        try locked {
            guard clockSynchronization == nil else { throw WalnutConnectionError.busy }
            if reading { disconnect() }
            if benchContext != nil {
                try persistBenchRawState()
                return
            }
            guard onboarded, activeCommands.isEmpty, !historyPublishing, !deactivated else {
                throw WalnutConnectionError.busy
            }
            let originID = instanceID
            let originStore = try requireStore()
            guard originStore.snapshot.outbox.isEmpty else {
                throw WalnutManagerError.message(WalnutLocalized("Сначала дождись сохранения исходной истории в Trio."))
            }
            let originURL = overriddenStoreURL ?? storeURL(for: originID)
            let benchID = UUID()
            let directory = benchStorageRoot.appendingPathComponent("Bench", isDirectory: true)
                .appendingPathComponent(benchID.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let originalData = try Data(contentsOf: originURL)
            let snapshotURL = directory.appendingPathComponent("origin.json")
            try originalData.write(to: snapshotURL, options: .atomic)
            let digest = SHA256.hash(data: originalData).map { String(format: "%02x", $0) }.joined()
            let copied = try Data(contentsOf: snapshotURL)
            guard SHA256.hash(data: copied).map({ String(format: "%02x", $0) }).joined() == digest else {
                throw PumpStoreError.unavailable("origin snapshot")
            }
            let bench = try PumpStore(file: directory.appendingPathComponent("journal.json"),
                snapshot: originStore.snapshot.benchSnapshot(deviceID: benchID.uuidString))
            let manifest = WalnutBenchManifest(schemaVersion: 1, sessionID: benchID.uuidString,
                originInstanceID: originID.uuidString, benchInstanceID: benchID.uuidString,
                originFileName: originURL.lastPathComponent,
                startedAt: Date(), finishedAt: nil, originSHA256: digest)
            let context = WalnutBenchContext(manifest: manifest, originStore: originStore,
                originURL: originURL, directory: directory)
            try context.saveManifest()
            instanceID = benchID
            pumpStore = bench
            storedSnapshot = nil
            configurationVerified = false
            storedError = nil
            storageError = nil
            benchContext = context
            try? context.log("started")
        }
        try persistBenchRawState()
        notify(oldStatus: oldStatus)
    }

    public func finishIsolatedBench() throws {
        let oldStatus = status
        let completed = try locked { () -> (context: WalnutBenchContext, bench: PumpStore) in
            guard clockSynchronization == nil else { throw WalnutConnectionError.busy }
            if reading { disconnect() }
            if let error = storageError {
                guard error.localizedDescription == walnutBenchOriginRecoveryMessage,
                      let bench = pumpStore, benchContext != nil else { throw error }
                try bench.activateBenchSession()
                storageError = nil
                storedError = nil
            }
            guard let context = benchContext else { throw WalnutConnectionError.cancelled }
            guard activeCommands.isEmpty, !historyPublishing, !deactivated,
                  let bench = pumpStore, instanceID.uuidString == context.manifest.benchInstanceID else {
                throw WalnutConnectionError.busy
            }
            guard bench.snapshot.outbox.isEmpty else {
                throw WalnutManagerError.message(WalnutLocalized("Дождись сохранения истории стенда в Trio перед возвратом."))
            }
            try context.originStore.mergeBenchHistory(bench.snapshot)
            instanceID = UUID(uuidString: context.manifest.originInstanceID)!
            pumpStore = context.originStore
            storedSnapshot = nil
            configurationVerified = false
            storedError = nil
            storageError = nil
            return (context, bench)
        }
        var finishedContext = completed.context
        finishedContext.manifest.finishedAt = Date()
        do {
            // The finished manifest is the proof that the exit boundary was crossed; persist it
            // before the rawState and keep the bench active in memory until both are durable.
            try finishedContext.saveManifest()
            try persistBenchRawState()
        } catch {
            locked {
                instanceID = UUID(uuidString: completed.context.manifest.benchInstanceID)!
                pumpStore = completed.bench
            }
            notify(oldStatus: oldStatus)
            throw error
        }
        locked { benchContext = nil }
        try? finishedContext.log("finished")
        notify(oldStatus: oldStatus)
        publishPendingEvents()
    }

    func persistBenchRawState() throws {
        guard let delegate = locked({ delegateQueueConfigured ? pumpManagerDelegate : nil }) else {
            throw WalnutManagerError.message(WalnutLocalized("Trio ещё не подключено к журналу стенда."))
        }
        let queue = locked { callbackQueue }
        let save = { delegate.pumpManagerDidUpdateState(self) }
        if queue === DispatchQueue.main { save() } else { queue.sync(execute: save) }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let persistedURL = documents.appendingPathComponent("PumpManagerState.plist")
        guard let data = try? Data(contentsOf: persistedURL),
              let root = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let state = root["state"] as? [String: Any],
              state["instanceID"] as? String == instanceID.uuidString else {
            throw WalnutManagerError.message(WalnutLocalized("Trio не подтвердило сохранение состояния помпы."))
        }
    }

    func recordBenchTempBasalReadback(_ observation: WalnutReadResult, journal: PumpStoreSnapshot?) {
        guard let context = benchContext, let journal else { return }
        let openBasals = journal.tempBasals.filter { $0.active && $0.actualEndDate == nil }
        guard !openBasals.isEmpty else { return }
        var readback: [String: Any] = [
            "statusActive": observation.status.tempBasalActive,
            "statusClock": observation.status.pumpClock.description,
            "finishedRead": observation.readRequestsCompleted.contains(WalnutReadRequest.finishedTempBasal.rawValue),
            "planned": observation.readRequestsPlanned ?? [],
            "completed": observation.readRequestsCompleted,
            "openStarts": openBasals.map(\.rawClockKey),
            "seriesStarts": observation.tempBasals.map { stamp($0.pumpClock) }
        ]
        if let confirmation = observation.inactiveTempBasalStatusConfirmedAt {
            readback["inactiveStatusConfirmedAt"] = confirmation.timeIntervalSince1970
        }
        if let stop = observation.interruptedRead {
            var detail: [String: Any] = ["stage": stop.stage, "reason": stop.reason]
            if let request = stop.request { detail["request"] = request }
            if let frames = stop.frames { detail["frames"] = frames }
            if let declared = stop.declared { detail["declared"] = declared }
            readback["interrupted"] = detail
        }
        if let finished = observation.finishedTempBasal {
            readback["legacyStart"] = stamp(finished.pumpClock)
            readback["actualStart"] = finished.actualStartClock.map(stamp) ?? stamp(finished.pumpClock)
            readback["end"] = finished.endClock.description
            readback["durationMinutes"] = finished.durationMinutes
            readback["result"] = Int(finished.resultCode)
            readback["deliveredSteps"] = steps(finished.deliveredUnits)
        }
        try? context.log("temp-basal-readback", readback: readback)
    }

    func recordBenchEvent(_ event: String, operation: PumpOperation? = nil) {
        guard let context = locked({ benchContext }) else { return }
        try? context.log(event, operation: operation)
    }

    /// The steps of the failed read since it started (fixed stage/outcome categories only, no bytes),
    /// so a field log shows whether it scanned after a cached-peer failure, whether the app was
    /// suspended, and on which register it stopped. A long suspension does not cut the start off.
    static func readFailureTrail(_ entries: [WalnutSessionTraceEntry], since start: Date?) -> [String] {
        guard let start else { return [] }
        let attempt = entries.filter { $0.receivedAt >= start }.map { "\($0.stage)/\($0.outcome)" }
        guard attempt.count > 24 else { return attempt }
        return Array(attempt.prefix(8)) + ["…"] + Array(attempt.suffix(15))
    }

    func recordBenchReadOutcome(_ event: String) {
        guard let context = benchContext else { return }
        let stops = (transport as? WalnutSessionTraceProvider)?.sessionTrace().filter {
            $0.outcome.hasPrefix("stop-") && (0..<3).contains(Date().timeIntervalSince($0.receivedAt))
        } ?? []
        if event != "read-finished",
           let last = stops.last(where: { $0.stage.hasPrefix("read-") }) ?? stops.last {
            var detail: [String: Any] = ["stage": last.stage, "outcome": last.outcome]
            if let count = last.frameCount { detail["frames"] = count }
            if let count = last.declaredCount { detail["declared"] = count }
            let trail = Self.readFailureTrail((transport as? WalnutSessionTraceProvider)?.sessionTrace() ?? [], since: readStartedAt)
            if !trail.isEmpty { detail["trail"] = trail }
            try? context.log(event, readback: detail)
        } else {
            try? context.log(event)
        }
    }
}
