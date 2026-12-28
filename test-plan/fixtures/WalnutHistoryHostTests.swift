// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import Combine
import CoreData
import Foundation
import LoopKit
import Swinject
import UserNotifications
import WalnutLoopKitAdapter
import WalnutState
import XCTest
@testable import Trio

final class WalnutHistoryHostTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        // The isolated app skips normal launch. Some Trio services also use the shared in-memory store.
        try await CoreDataStack.shared.initializeStack()
    }

    private struct Rig {
        let stack: CoreDataStack
        let context: NSManagedObjectContext
        let storage: BasePumpHistoryStorage
        let settings: HistorySettings
        let resolver: Resolver
    }

    private func makeRig() async throws -> Rig {
        let stack = try await CoreDataStack.createForTests()
        let context = stack.newTaskContext()
        let settings = HistorySettings()
        let container = Container()
        container.register(FileStorage.self) { _ in BaseFileStorage() }
        container.register(Broadcaster.self) { _ in BaseBroadcaster() }
        container.register(SettingsManager.self) { _ in settings }
        let storage = BasePumpHistoryStorage(resolver: container, contextProvider: { context })
        XCTAssertEqual(settings.preferences.bolusIncrement, Decimal(string: "0.1"))
        return Rig(stack: stack, context: context, storage: storage, settings: settings, resolver: container)
    }

    private func bolus(id: String, date: Date, programmed: Double = 1,
                       delivered: Double?, mutable: Bool, programmedOnPump: Bool = false) -> NewPumpEvent {
        NewPumpEvent(date: date,
            dose: DoseEntry(type: .bolus, startDate: date, endDate: date.addingTimeInterval(20),
                            value: programmed, unit: .units, decisionId: nil, deliveredUnits: delivered,
                            insulinType: .novolog, automatic: false, isMutable: mutable,
                            wasProgrammedByPumpUI: programmedOnPump),
            raw: Data("apex:test-pump:op:\(id)".utf8), title: "Walnut bolus")
    }

    private func tempBasal(id: String, date: Date, delivered: Double?, mutable: Bool) -> NewPumpEvent {
        NewPumpEvent(date: date,
            dose: DoseEntry(type: .tempBasal, startDate: date, endDate: date.addingTimeInterval(1800),
                            value: 1, unit: .unitsPerHour, decisionId: nil, deliveredUnits: delivered,
                            insulinType: .novolog, automatic: false, isMutable: mutable),
            raw: Data("apex:test-pump:op:\(id)".utf8), title: "Walnut temp basal")
    }

    private func rawID(_ event: NewPumpEvent) -> String { String(decoding: event.raw, as: UTF8.self) }

    private struct StoredRow {
        let id: String?
        let syncIdentifier: String?
        let amount: Double?
        let isExternal: Bool?
        let programmed: Double?
        let delivered: Double?
        let mutable: Bool
        let uploaded: Bool
        let uploadedToHealth: Bool
        let uploadedToTidepool: Bool
        let suppressed: Bool
    }
    private func rows(_ rig: Rig) async throws -> [StoredRow] {
        try await rig.context.perform {
            try rig.context.fetch(PumpEventStored.fetchRequest()).map {
                StoredRow(id: $0.id, syncIdentifier: $0.syncIdentifier,
                          amount: $0.bolus?.amount?.doubleValue, isExternal: $0.bolus?.isExternal,
                          programmed: $0.bolus?.programmedAmount?.doubleValue,
                          delivered: $0.tempBasal?.deliveredUnits?.doubleValue,
                          mutable: $0.isMutable, uploaded: $0.isUploadedToNS,
                          uploadedToHealth: $0.isUploadedToHealth, uploadedToTidepool: $0.isUploadedToTidepool,
                          suppressed: $0.isExternalUploadSuppressed)
            }
        }
    }

    func testTwoWalnutBolusesAtTheSameTimestampKeepDistinctStableIdentities() async throws {
        let rig = try await makeRig()
        let date = Date().addingTimeInterval(-60)
        let first = bolus(id: "first", date: date, delivered: 0.025, mutable: false)
        let second = bolus(id: "second", date: date, delivered: 0.075, mutable: false)
        try await rig.storage.storePumpEvents([first, second], replacePendingEvents: false)
        let saved = try await rows(rig)
        XCTAssertEqual(saved.count, 2, "A pump's record identity takes precedence over timestamp equality")
        XCTAssertEqual(Set(saved.compactMap(\.syncIdentifier)), Set([first, second].compactMap(\.dose?.syncIdentifier)))
        XCTAssertEqual(saved.first { $0.syncIdentifier == first.dose?.syncIdentifier }?.amount ?? -1, 0.025, accuracy: 1e-9)
        XCTAssertEqual(saved.first { $0.syncIdentifier == second.dose?.syncIdentifier }?.amount ?? -1, 0.075, accuracy: 1e-9)
        try await rig.storage.storePumpEvents([first, second], replacePendingEvents: false)
        let replayed = try await rows(rig)
        XCTAssertEqual(replayed.count, 2)
        XCTAssertEqual(Set(replayed.compactMap(\.id)), Set(saved.compactMap(\.id)))
    }

    func testPumpProgrammedBolusIsCountedOnceAndExportedAsPumpInsulin() async throws {
        let rig = try await makeRig()
        let date = Date().addingTimeInterval(-60)
        let fromPump = bolus(id: "pump-ui", date: date, delivered: 0.275, mutable: false, programmedOnPump: true)
        try await rig.storage.storePumpEvents([fromPump], replacePendingEvents: false)
        try await rig.storage.storePumpEvents([fromPump], replacePendingEvents: false)
        let updated = try await rows(rig)
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual(updated.first?.isExternal, false)
        XCTAssertEqual(updated.first?.amount ?? -1, 0.275, accuracy: 1e-9)
        let history = try await rig.storage.getPumpHistory().filter { $0.type == .bolus }
        XCTAssertEqual(history.map(\.amount), [Decimal(string: "0.275")])
        let health = try await rig.storage.getPumpHistoryNotYetUploadedToHealth()
        let tidepool = try await rig.storage.getPumpHistoryNotYetUploadedToTidepool()
        XCTAssertEqual(health.first?.isExternal, false)
        XCTAssertEqual(tidepool.first?.isExternal, false)
        XCTAssertEqual(health.first?.amount, Decimal(string: "0.275"))
        XCTAssertEqual(tidepool.first?.amount, Decimal(string: "0.275"))
    }

    func testMutableWalnutBolusFinalizesAtTheActualPumpIncrementDespiteHostPreference() async throws {
        let rig = try await makeRig()
        let date = Date().addingTimeInterval(-60)
        let pending = bolus(id: "partial", date: date, delivered: nil, mutable: true)
        let final = bolus(id: "partial", date: date, delivered: 0.025, mutable: false)
        try await rig.storage.storePumpEvents([pending], replacePendingEvents: false)
        let pendingRows = try await rows(rig)
        let original = try XCTUnwrap(pendingRows.first)
        XCTAssertTrue(original.mutable)
        try await rig.storage.storePumpEvents([final], replacePendingEvents: false)
        let finalRows = try await rows(rig)
        XCTAssertEqual(finalRows.count, 1)
        let saved = try XCTUnwrap(finalRows.first)
        XCTAssertEqual(saved.id, original.id)
        XCTAssertEqual(saved.syncIdentifier, original.syncIdentifier)
        XCTAssertFalse(saved.mutable)
        XCTAssertEqual(saved.amount ?? -1, 0.025, accuracy: 1e-9)
        XCTAssertEqual(saved.programmed ?? -1, 1, accuracy: 1e-9)
        XCTAssertEqual(rig.settings.preferences.bolusIncrement, Decimal(string: "0.1"))
    }

    func testCorrectedFinalWalnutAmountUpdatesTheExistingRowAndRequestsReupload() async throws {
        let rig = try await makeRig()
        let date = Date().addingTimeInterval(-60)
        let first = bolus(id: "correction", date: date, delivered: 0.025, mutable: false)
        try await rig.storage.storePumpEvents([first], replacePendingEvents: false)
        let initialRows = try await rows(rig)
        let original = try XCTUnwrap(initialRows.first)
        try await rig.context.perform {
            let stored = try XCTUnwrap(rig.context.fetch(PumpEventStored.fetchRequest()).first)
            stored.isUploadedToNS = true
            try rig.context.save()
        }
        // The pump later reports more than was requested. Preserve the fact instead of capping it.
        let corrected = bolus(id: "correction", date: date, delivered: 1.025, mutable: false)
        try await rig.storage.storePumpEvents([corrected], replacePendingEvents: false)
        let correctedRows = try await rows(rig)
        XCTAssertEqual(correctedRows.count, 1)
        let saved = try XCTUnwrap(correctedRows.first)
        XCTAssertEqual(saved.id, original.id)
        XCTAssertEqual(saved.syncIdentifier, original.syncIdentifier)
        XCTAssertEqual(saved.amount ?? -1, 1.025, accuracy: 1e-9)
        XCTAssertEqual(saved.programmed ?? -1, 1, accuracy: 1e-9)
        XCTAssertFalse(saved.mutable)
        XCTAssertFalse(saved.uploaded, "Changed pump evidence must update the existing uploaded treatment")
    }

    func testAllHistoryIsAvailableToExternalUploadChannels() async throws {
        let rig = try await makeRig()
        let date = Date().addingTimeInterval(-60)
        let benchEvent = bolus(id: "bench", date: date, delivered: 0.025, mutable: false)
        let originEvent = bolus(id: "origin", date: date, delivered: 0.025, mutable: false)
        try await rig.storage.storePumpEvents([benchEvent], replacePendingEvents: false,
            suppressedExternalUploadEventIDs: [rawID(benchEvent)])
        try await rig.storage.storePumpEvents([originEvent], replacePendingEvents: false)
        let saved = try await rows(rig)
        let bench = try XCTUnwrap(saved.first { $0.syncIdentifier == benchEvent.dose?.syncIdentifier })
        XCTAssertFalse(bench.suppressed)
        XCTAssertFalse(bench.uploaded)
        XCTAssertFalse(bench.uploadedToHealth)
        XCTAssertFalse(bench.uploadedToTidepool)
        let origin = try XCTUnwrap(saved.first { $0.syncIdentifier == originEvent.dose?.syncIdentifier })
        XCTAssertFalse(origin.uploaded)
        XCTAssertFalse(origin.uploadedToHealth)
        XCTAssertFalse(origin.uploadedToTidepool)
    }

    func testLateCorrectionsRemainExportableAfterExitAndRestart() async throws {
        let rig = try await makeRig()
        let date = Date().addingTimeInterval(-120)
        let benchBolus = bolus(id: "bench-bolus", date: date, delivered: 0.025, mutable: true)
        let benchTBR = tempBasal(id: "bench-tbr", date: date, delivered: 0.25, mutable: true)
        let ordinaryBolus = bolus(id: "ordinary-bolus", date: date, delivered: 0.025, mutable: false)
        let ordinaryTBR = tempBasal(id: "ordinary-tbr", date: date, delivered: 0.5, mutable: false)
        let benchIDs: Set<String> = [rawID(benchBolus), rawID(benchTBR)]
        try await rig.storage.storePumpEvents([benchBolus, benchTBR, ordinaryBolus, ordinaryTBR],
            replacePendingEvents: false, suppressedExternalUploadEventIDs: benchIDs)
        try await rig.context.perform {
            let ordinary = try rig.context.fetch(PumpEventStored.fetchRequest()).first {
                $0.syncIdentifier == ordinaryBolus.dose?.syncIdentifier
            }
            ordinary?.isUploadedToNS = true
            ordinary?.isUploadedToHealth = true
            ordinary?.isUploadedToTidepool = true
            let ordinaryBasal = try rig.context.fetch(PumpEventStored.fetchRequest()).first {
                $0.syncIdentifier == ordinaryTBR.dose?.syncIdentifier
            }
            ordinaryBasal?.isUploadedToNS = true
            ordinaryBasal?.isUploadedToHealth = true
            ordinaryBasal?.isUploadedToTidepool = true
            try rig.context.save()
        }

        let restartedStorage = BasePumpHistoryStorage(resolver: rig.resolver, contextProvider: { rig.context })
        let correctedBenchBolus = bolus(id: "bench-bolus", date: date, delivered: 0.075, mutable: false)
        let correctedBenchTBR = tempBasal(id: "bench-tbr", date: date, delivered: 0.4, mutable: false)
        let correctedOrdinary = bolus(id: "ordinary-bolus", date: date, delivered: 1.025, mutable: false)
        let correctedOrdinaryTBR = tempBasal(id: "ordinary-tbr", date: date, delivered: 0.6, mutable: false)
        try await restartedStorage.storePumpEvents([correctedBenchBolus, correctedBenchTBR, correctedOrdinary, correctedOrdinaryTBR],
            replacePendingEvents: false, suppressedExternalUploadEventIDs: [])

        let saved = try await rows(rig)
        XCTAssertEqual(saved.count, 4)
        for event in [correctedBenchBolus, correctedBenchTBR] {
            let row = try XCTUnwrap(saved.first { $0.syncIdentifier == event.dose?.syncIdentifier })
            XCTAssertFalse(row.suppressed)
            XCTAssertFalse(row.uploaded)
            XCTAssertFalse(row.uploadedToHealth)
            XCTAssertFalse(row.uploadedToTidepool)
            XCTAssertFalse(row.mutable)
        }
        XCTAssertEqual(saved.first { $0.syncIdentifier == correctedBenchBolus.dose?.syncIdentifier }?.amount ?? -1, 0.075, accuracy: 1e-9)
        XCTAssertEqual(saved.first { $0.syncIdentifier == correctedBenchTBR.dose?.syncIdentifier }?.delivered ?? -1, 0.4, accuracy: 1e-9)
        let ordinaryBasal = try XCTUnwrap(saved.first { $0.syncIdentifier == correctedOrdinaryTBR.dose?.syncIdentifier })
        XCTAssertFalse(ordinaryBasal.suppressed)
        XCTAssertFalse(ordinaryBasal.uploaded)
        XCTAssertFalse(ordinaryBasal.uploadedToHealth)
        XCTAssertFalse(ordinaryBasal.uploadedToTidepool)
        XCTAssertEqual(ordinaryBasal.delivered ?? -1, 0.6, accuracy: 1e-9)
        let ordinary = try XCTUnwrap(saved.first { $0.syncIdentifier == correctedOrdinary.dose?.syncIdentifier })
        XCTAssertFalse(ordinary.suppressed)
        XCTAssertFalse(ordinary.uploaded)
        XCTAssertFalse(ordinary.uploadedToHealth)
        XCTAssertFalse(ordinary.uploadedToTidepool)
        XCTAssertEqual(ordinary.amount ?? -1, 1.025, accuracy: 1e-9)

        let expectedIDs = Set([correctedBenchBolus, correctedBenchTBR, correctedOrdinary, correctedOrdinaryTBR].compactMap { event in
            saved.first { $0.syncIdentifier == event.dose?.syncIdentifier }?.id
        })
        let nightscout = try await restartedStorage.getPumpHistoryNotYetUploadedToNightscout()
        let health = try await restartedStorage.getPumpHistoryNotYetUploadedToHealth()
        let tidepool = try await restartedStorage.getPumpHistoryNotYetUploadedToTidepool()
        XCTAssertEqual(Set(nightscout.compactMap(\.id)), expectedIDs)
        XCTAssertEqual(Set(health.map(\.id)), expectedIDs)
        XCTAssertEqual(Set(tidepool.map(\.id)), expectedIDs)
        let predecessorRows = try await rig.context.perform {
            let request = PumpEventStored.fetchRequest()
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate.pumpHistoryLast24h,
                NSPredicate(format: "tempBasal != nil")
            ])
            return try rig.context.fetch(request)
        }
        let basalIDs = Set([correctedBenchTBR, ordinaryTBR].compactMap { event in
            saved.first { $0.syncIdentifier == event.dose?.syncIdentifier }?.id
        })
        XCTAssertEqual(Set(predecessorRows.compactMap(\.id)), basalIDs)
    }

    func testTempBasalTimelinePredecessorIsPreserved() async throws {
        let rig = try await makeRig()
        let date = Date().addingTimeInterval(-3600)
        let ordinaryA = tempBasal(id: "ordinary-a", date: date, delivered: 0.5, mutable: false)
        let benchB = tempBasal(id: "bench-b", date: date.addingTimeInterval(60), delivered: 0.25, mutable: false)
        let ordinaryC = tempBasal(id: "ordinary-c", date: date.addingTimeInterval(120), delivered: 0.5, mutable: false)
        try await rig.storage.storePumpEvents([ordinaryA, benchB, ordinaryC], replacePendingEvents: false,
            suppressedExternalUploadEventIDs: [rawID(benchB)])
        let timeline = try await rig.context.perform {
            let request = PumpEventStored.fetchRequest()
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate.pumpHistoryLast24h,
                NSPredicate(format: "tempBasal != nil")
            ])
            request.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: true)]
            return try rig.context.fetch(request)
        }
        try await rig.context.perform {
            XCTAssertEqual(timeline.count, 3)
            XCTAssertFalse(timeline[1].isExternalUploadSuppressed)
            XCTAssertEqual(timeline[1].syncIdentifier, benchB.dose?.syncIdentifier)
            let predecessor = timeline[1]
            let basal = try XCTUnwrap(predecessor.tempBasal)
            func includesPredecessor(_ target: PumpEventStored.InsulinDestination) -> Bool {
                let request = timeline[2].insulinUploadEvent(for: target)
                return PumpEventStored.basalUploads(for: [request].compactMap { $0 }, in: timeline, to: target)
                    .contains { $0.event.id == predecessor.id }
            }
            XCTAssertTrue(includesPredecessor(.health))
            XCTAssertTrue(includesPredecessor(.tidepool))
            func assertSkipped() {
                XCTAssertFalse(includesPredecessor(.health))
                XCTAssertFalse(includesPredecessor(.tidepool))
            }
            predecessor.isMutable = true
            assertSkipped()
            predecessor.isMutable = false
            basal.isScheduledBasal = true
            assertSkipped()
            basal.isScheduledBasal = false
            predecessor.timestamp = timeline[2].timestamp
            assertSkipped()
            rig.context.rollback()
        }
    }

    func testTimestampFallbackSelectsCompatibleOrdinaryCandidateOnReplay() async throws {
        for benchFirst in [false, true] {
            let rig = try await makeRig()
            let date = Date().addingTimeInterval(-60)
            let bench = NewPumpEvent(date: date, dose: nil,
                raw: Data("apex:test-pump:service:bench-same-time".utf8), title: "Bench refill", type: .rewind)
            let ordinary = NewPumpEvent(date: date, dose: nil,
                raw: Data("other-pump:same-time".utf8), title: "Ordinary refill", type: .rewind)
            XCTAssertNil(ordinary.dose?.syncIdentifier)
            let initial = benchFirst ? [bench, ordinary] : [ordinary, bench]
            try await rig.storage.storePumpEvents(initial, replacePendingEvents: false,
                suppressedExternalUploadEventIDs: [rawID(bench)])
            try await rig.storage.storePumpEvents([ordinary], replacePendingEvents: false,
                suppressedExternalUploadEventIDs: [])
            let saved = try await rows(rig)
            XCTAssertEqual(saved.count, 2, "benchFirst=\(benchFirst)")
            XCTAssertTrue(saved.allSatisfy { !$0.suppressed })
        }
    }

    func testPreviouslyUploadedIDsRemainEligibleForNightscoutDeletion() async throws {
        let rig = try await makeRig()
        let date = Date().addingTimeInterval(-60)
        let bench = bolus(id: "bench-purge", date: date, delivered: 0.025, mutable: true)
        let ordinary = bolus(id: "ordinary-purge", date: date, delivered: 0.025, mutable: true)
        try await rig.storage.storePumpEvents([bench, ordinary], replacePendingEvents: false,
            suppressedExternalUploadEventIDs: [rawID(bench)])
        let ordinaryID = try await rig.context.perform {
            let row = try rig.context.fetch(PumpEventStored.fetchRequest()).first {
                $0.syncIdentifier == ordinary.dose?.syncIdentifier
            }
            row?.isUploadedToNS = true
            try rig.context.save()
            return row?.id
        }
        let purged = try await rig.storage.storePumpEvents([], replacePendingEvents: true,
            suppressedExternalUploadEventIDs: [])
        XCTAssertEqual(purged, [try XCTUnwrap(ordinaryID)])
        let remaining = try await rows(rig)
        XCTAssertEqual(remaining.count, 0)
    }

    func testServiceReplayAndNonWalnutTimestampKeepRowsDistinct() async throws {
        let rig = try await makeRig()
        let date = Date().addingTimeInterval(-60)
        let service = NewPumpEvent(date: date, dose: nil, raw: Data("apex:test-pump:service:bench".utf8),
            title: "Bench refill", type: .rewind)
        try await rig.storage.storePumpEvents([service], replacePendingEvents: false,
            suppressedExternalUploadEventIDs: [rawID(service)])
        let other = NewPumpEvent(date: date,
            dose: DoseEntry(type: .bolus, startDate: date, endDate: date, value: 0.1, unit: .units, decisionId: nil,
                            deliveredUnits: 0.1, insulinType: .novolog, isMutable: false),
            raw: Data("other-pump:ordinary".utf8), title: "Ordinary bolus")
        try await rig.storage.storePumpEvents([service, other], replacePendingEvents: false,
            suppressedExternalUploadEventIDs: [])
        let saved = try await rows(rig)
        XCTAssertEqual(saved.count, 2)
        let bench = try XCTUnwrap(saved.first { $0.amount == nil })
        XCTAssertFalse(bench.suppressed)
        XCTAssertFalse(bench.uploaded)
        XCTAssertFalse(bench.uploadedToHealth)
        XCTAssertFalse(bench.uploadedToTidepool)
        let ordinary = try XCTUnwrap(saved.first { $0.syncIdentifier == other.dose?.syncIdentifier })
        XCTAssertFalse(ordinary.suppressed)
        XCTAssertFalse(ordinary.uploaded)
    }

    func testSQLiteRestartKeepsEventsExportable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("walnut-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("history.sqlite")
        let date = Date().addingTimeInterval(-60)
        let bench = bolus(id: "persistent-bench", date: date, delivered: 0.025, mutable: true)
        let ordinary = bolus(id: "persistent-ordinary", date: date, delivered: 0.025, mutable: false)
        let corrected = bolus(id: "persistent-bench", date: date, delivered: 0.075, mutable: false)
        let correctedOrdinary = bolus(id: "persistent-ordinary", date: date, delivered: 0.075, mutable: false)

        do {
            let stack = try await CoreDataStack.createForTests(storeURL: storeURL)
            let context = stack.newTaskContext()
            let container = Container()
            container.register(FileStorage.self) { _ in BaseFileStorage() }
            container.register(Broadcaster.self) { _ in BaseBroadcaster() }
            container.register(SettingsManager.self) { _ in HistorySettings() }
            let storage = BasePumpHistoryStorage(resolver: container, contextProvider: { context })
            try await storage.storePumpEvents([bench, ordinary], replacePendingEvents: false,
                suppressedExternalUploadEventIDs: [rawID(bench)])
            for store in stack.persistentContainer.persistentStoreCoordinator.persistentStores {
                try stack.persistentContainer.persistentStoreCoordinator.remove(store)
            }
        }
        do {
            let stack = try await CoreDataStack.createForTests(storeURL: storeURL)
            let context = stack.newTaskContext()
            let container = Container()
            container.register(FileStorage.self) { _ in BaseFileStorage() }
            container.register(Broadcaster.self) { _ in BaseBroadcaster() }
            container.register(SettingsManager.self) { _ in HistorySettings() }
            let storage = BasePumpHistoryStorage(resolver: container, contextProvider: { context })
            try await storage.storePumpEvents([corrected, correctedOrdinary], replacePendingEvents: false,
                suppressedExternalUploadEventIDs: [])
            let saved = try await context.perform { try context.fetch(PumpEventStored.fetchRequest()) }
            XCTAssertEqual(saved.count, 2)
            let benchRow = try XCTUnwrap(saved.first { $0.syncIdentifier == corrected.dose?.syncIdentifier })
            XCTAssertFalse(benchRow.isExternalUploadSuppressed)
            XCTAssertFalse(benchRow.isUploadedToNS)
            XCTAssertFalse(benchRow.isUploadedToHealth)
            XCTAssertFalse(benchRow.isUploadedToTidepool)
            XCTAssertEqual(benchRow.bolus?.amount?.doubleValue ?? -1, 0.075, accuracy: 1e-9)
            let ordinaryRow = try XCTUnwrap(saved.first { $0.syncIdentifier == correctedOrdinary.dose?.syncIdentifier })
            XCTAssertFalse(ordinaryRow.isExternalUploadSuppressed)
            XCTAssertFalse(ordinaryRow.isUploadedToNS)
            XCTAssertFalse(ordinaryRow.isUploadedToHealth)
            XCTAssertFalse(ordinaryRow.isUploadedToTidepool)
            for store in stack.persistentContainer.persistentStoreCoordinator.persistentStores {
                try stack.persistentContainer.persistentStoreCoordinator.remove(store)
            }
        }
    }

    func testGlucoseIsExportableAfterSaving() async throws {
        for suppressed in [false, true] {
            let stack = try await CoreDataStack.createForTests()
            let context = stack.newTaskContext()
            let container = Container()
            container.register(FileStorage.self) { _ in BaseFileStorage() }
            container.register(Broadcaster.self) { _ in BaseBroadcaster() }
            container.register(SettingsManager.self) { _ in HistorySettings() }
            let storage = BaseGlucoseStorage(resolver: container, contextProvider: { context },
                suppressExternalUploads: { suppressed })
            try await storage.storeGlucose([
                BloodGlucose(direction: .flat, date: 123, dateString: Date(), glucose: 126),
                BloodGlucose(direction: .flat, date: 456, dateString: Date().addingTimeInterval(300), glucose: 130)
            ])
            storage.addManualGlucose(glucose: 140)
            let flags = try await context.perform {
                try context.fetch(GlucoseStored.fetchRequest()).map {
                    [$0.isUploadedToNS, $0.isUploadedToHealth, $0.isUploadedToTidepool]
                }
            }
            XCTAssertEqual(flags.count, 3)
            XCTAssertTrue(flags.allSatisfy { $0.allSatisfy { !$0 } }, "suppressed=\(suppressed)")
        }
    }

    func testServiceEventsWithoutADoseKeepRawIdentityWhenReplayed() async throws {
        let rig = try await makeRig()
        let date = Date().addingTimeInterval(-60)
        let firstRaw = Data("apex:test-pump:service:first".utf8)
        let secondRaw = Data("apex:test-pump:service:second".utf8)
        let events = [
            NewPumpEvent(date: date, dose: nil, raw: firstRaw, title: "Reservoir refill", type: .rewind),
            NewPumpEvent(date: date, dose: nil, raw: secondRaw, title: "Another reservoir refill", type: .rewind)
        ]
        try await rig.storage.storePumpEvents(events, replacePendingEvents: false)
        let firstRows = try await rows(rig)
        XCTAssertEqual(firstRows.count, 2)
        XCTAssertTrue(firstRows.allSatisfy { $0.amount == nil && $0.programmed == nil })
        XCTAssertEqual(Set(firstRows.compactMap(\.syncIdentifier)).count, 2)
        XCTAssertTrue(firstRows.allSatisfy { $0.syncIdentifier?.hasPrefix("617065783a") == true })
        try await rig.storage.storePumpEvents(events, replacePendingEvents: false)
        let replayed = try await rows(rig)
        XCTAssertEqual(replayed.count, 2, "Replaying an unacknowledged refill cannot manufacture another refill")
        XCTAssertEqual(Set(firstRows.compactMap(\.id)), Set(replayed.compactMap(\.id)))
        XCTAssertEqual(Set(firstRows.compactMap(\.syncIdentifier)), Set(replayed.compactMap(\.syncIdentifier)))
    }
    /// Codex TBR: a delivered temp basal above the host `maxBasal` must survive the real
    /// `BaseDeviceDataManager.pumpManager(_:hasNewPumpEvents:)` entry point driven by a real
    /// `WalnutPumpManager`. The previous version wrote through `BasePumpHistoryStorage`
    /// directly, which never exercised the host filter that used to discard such events.
    func testDeliveredTBRAboveHostLimitIsPreservedAndExportable() async throws {
        // The application store must stay untouched: the whole scenario lives on a
        // per-test in-memory stack, including the BaseDeviceDataManager history storage.
        UserDefaults.standard.removeObject(forKey: "PumpManagerState")
        UserDefaults.standard.removeObject(forKey: "com.rileylink.PumpManagerRawValue")

        let settings = HistorySettings()
        let stack = try await CoreDataStack.createForTests()
        let container = Container()
        container.register(FileStorage.self) { _ in BaseFileStorage() }
        container.register(Broadcaster.self) { _ in BaseBroadcaster() }
        container.register(SettingsManager.self) { _ in settings }
        container.register(PumpHistoryStorage.self) { resolver in
            BasePumpHistoryStorage(resolver: resolver, contextProvider: { stack.newTaskContext() })
        }
        container.register(AlertHistoryStorage.self) { _ in QuietAlertHistoryStorage() }
        container.register(GlucoseStorage.self) { resolver in BaseGlucoseStorage(resolver: resolver) }
        container.register(DeviceLogStore.self) { _ in DeviceLogStore() }.inObjectScope(.container)
        container.register(PumpStatusStorage.self) {
            BasePumpStatusStorage(resolver: $0, contextProvider: stack.newTaskContext)
        }.inObjectScope(.container)
        container.register(BluetoothStateManager.self) { _ in BaseBluetoothStateManager(resolver: Container()) }
        container.register(TrioAlertManager.self) { _ in QuietTrioAlertManager() }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("walnut-tbr-above-limit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = WalnutPumpManager(
            transport: QuietReadTransport(),
            credentials: QuietCredentials(),
            storeURL: folder.appendingPathComponent("pump.json")
        )
        try manager.configure(serialNumber: "12345678")
        let store = try XCTUnwrap(manager.pumpStore)

        // 6 U/h = 240 steps of 0.025; 30 min; the pump reports 6 U delivered even
        // though the host setting caps future commands at maxBasal = 2 U/h.
        let start = Date().addingTimeInterval(-3600)
        let clockKey = "170c0b19082f"
        let reported = PumpTempBasalEvidence(
            rawClockKey: clockKey, startDate: start, plannedDuration: 1800,
            rateSteps: 240, deliveredSteps: 240,
            actualEndDate: start.addingTimeInterval(1800), finality: .completed
        )
        try store.ingestTempBasals([reported], receivedAt: Date())
        let expectedEventID = "apex:\(manager.instanceID.uuidString):tbr:0:\(clockKey):240:1800"
        let expectedSyncIdentifier = historyHex(expectedEventID)

        let deviceData = BaseDeviceDataManager(resolver: container, coreDataStack: stack)
        deviceData.pumpManager = manager

        let publishedRow = await waitForTempBasalRow(syncIdentifier: expectedSyncIdentifier, in: stack)
        let row = try XCTUnwrap(
            publishedRow,
            "The Walnut event must reach Core Data through the real delegate entry point"
        )
        XCTAssertNil(manager.lastError)
        XCTAssertEqual(row.rate ?? -1, 6, accuracy: 1e-9, "Rate above maxBasal must not be capped on ingest")
        XCTAssertEqual(row.duration ?? -1, 30)
        XCTAssertEqual(row.delivered ?? -1, 6, accuracy: 1e-9, "Pump-reported delivery must be preserved")
        XCTAssertNotNil(row.id)
        try await waitForDrained(store)

        // Re-reporting the identical record must not manufacture a second event:
        // the store dedups it and nothing reaches the delegate again.
        try store.ingestTempBasals([reported], receivedAt: Date())
        deviceData.pumpManager = manager
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(store.pendingEvents().isEmpty)
        let replayed = try await tempBasalRows(syncIdentifier: expectedSyncIdentifier, in: stack)
        XCTAssertEqual(replayed.count, 1, "An identical re-report must not duplicate the stored row")
        XCTAssertEqual(replayed.first?.id, row.id, "Re-reporting must not change the stable event id")

        // A late correction of the same record re-enters through the same entry point
        // with the same stable id and updates the delivered amount in place.
        let corrected = PumpTempBasalEvidence(
            rawClockKey: clockKey, startDate: start, plannedDuration: 1800,
            rateSteps: 240, deliveredSteps: 244,
            actualEndDate: start.addingTimeInterval(1800), finality: .completed
        )
        try store.ingestTempBasals([corrected], receivedAt: Date())
        deviceData.pumpManager = manager
        try await waitForDrained(store)
        let correctedRows = try await tempBasalRows(syncIdentifier: expectedSyncIdentifier, in: stack)
        XCTAssertEqual(correctedRows.count, 1, "A corrected re-report must update the existing row")
        XCTAssertEqual(correctedRows.first?.id, row.id, "Corrections keep the stable Walnut event id")
        XCTAssertEqual(correctedRows.first?.delivered ?? -1, 6.1, accuracy: 1e-9)
        XCTAssertEqual(correctedRows.first?.rate ?? -1, 6, accuracy: 1e-9)
        XCTAssertEqual(correctedRows.first?.duration ?? -1, 30)
        XCTAssertFalse(correctedRows.first?.uploaded ?? true)
        XCTAssertFalse(correctedRows.first?.uploadedToHealth ?? true)
        XCTAssertFalse(correctedRows.first?.uploadedToTidepool ?? true)

        let exportStorage = BasePumpHistoryStorage(resolver: container, contextProvider: { stack.newTaskContext() })
        let id = try XCTUnwrap(row.id)
        let nightscout = try await exportStorage.getPumpHistoryNotYetUploadedToNightscout()
        let treatment = try XCTUnwrap(nightscout.first { $0.id == id })
        XCTAssertEqual(treatment.rate, 6, "Nightscout rate carries the factual rate; corrections only changed delivery")
        XCTAssertEqual(treatment.absolute, 6)
        XCTAssertEqual(treatment.duration, 30)
        XCTAssertEqual(treatment.id, id, "Nightscout treatment keeps the stable event id")
        let health = try await exportStorage.getPumpHistoryNotYetUploadedToHealth()
        let healthEvent = try XCTUnwrap(health.first { $0.id == id })
        XCTAssertEqual(
            healthEvent.deliveredUnits, Decimal(string: "6.1"),
            "Health queue carries the corrected pump-reported delivery"
        )
        XCTAssertEqual(healthEvent.duration, 30)
        let tidepool = try await exportStorage.getPumpHistoryNotYetUploadedToTidepool()
        let tidepoolEvent = try XCTUnwrap(tidepool.first { $0.id == id })
        XCTAssertEqual(
            tidepoolEvent.deliveredUnits, Decimal(string: "6.1"),
            "Tidepool queue carries the corrected pump-reported delivery"
        )
        XCTAssertEqual(tidepoolEvent.duration, 30)
    }

    private struct TempBasalRow {
        let id: String?
        let rate: Double?
        let duration: Int?
        let delivered: Double?
        let uploaded: Bool
        let uploadedToHealth: Bool
        let uploadedToTidepool: Bool
    }

    private func tempBasalRows(syncIdentifier: String, in stack: CoreDataStack) async throws -> [TempBasalRow] {
        let context = stack.newTaskContext()
        return try await context.perform {
            let request = PumpEventStored.fetchRequest() as NSFetchRequest<PumpEventStored>
            request.predicate = NSPredicate(format: "syncIdentifier == %@", syncIdentifier)
            request.relationshipKeyPathsForPrefetching = ["tempBasal"]
            return try context.fetch(request).map {
                TempBasalRow(
                    id: $0.id,
                    rate: $0.tempBasal?.rate?.doubleValue,
                    duration: $0.tempBasal.map { Int($0.duration) },
                    delivered: $0.tempBasal?.deliveredUnits?.doubleValue,
                    uploaded: $0.isUploadedToNS,
                    uploadedToHealth: $0.isUploadedToHealth,
                    uploadedToTidepool: $0.isUploadedToTidepool
                )
            }
        }
    }

    private func waitForTempBasalRow(
        syncIdentifier: String,
        in stack: CoreDataStack,
        timeout: TimeInterval = 5
    ) async -> TempBasalRow? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let row = try? await tempBasalRows(syncIdentifier: syncIdentifier, in: stack).first {
                return row
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return nil
    }

    private func waitForDrained(_ store: PumpStore, timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if store.pendingEvents().isEmpty { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Walnut event publication did not drain within \(timeout)s")
    }

    // Home shows OpenAPS_Battery.date as the last pump communication. For Walnut it must be the time
    // the pump last answered, never the time of a status update or of a failed read.
    func testFailedPumpReadDoesNotAdvanceHomeLastPumpCommunication() async throws {
        UserDefaults.standard.removeObject(forKey: "PumpManagerState")
        UserDefaults.standard.removeObject(forKey: "com.rileylink.PumpManagerRawValue")
        let stack = try await CoreDataStack.createForTests()
        let container = Container()
        container.register(FileStorage.self) { _ in BaseFileStorage() }
        container.register(Broadcaster.self) { _ in BaseBroadcaster() }
        container.register(SettingsManager.self) { _ in HistorySettings() }
        container.register(PumpHistoryStorage.self) { resolver in
            BasePumpHistoryStorage(resolver: resolver, contextProvider: { stack.newTaskContext() })
        }
        container.register(AlertHistoryStorage.self) { _ in QuietAlertHistoryStorage() }
        container.register(GlucoseStorage.self) { resolver in BaseGlucoseStorage(resolver: resolver) }
        container.register(DeviceLogStore.self) { _ in DeviceLogStore() }.inObjectScope(.container)
        container.register(PumpStatusStorage.self) {
            BasePumpStatusStorage(resolver: $0, contextProvider: stack.newTaskContext)
        }.inObjectScope(.container)
        container.register(BluetoothStateManager.self) { _ in BaseBluetoothStateManager(resolver: Container()) }
        container.register(TrioAlertManager.self) { _ in QuietTrioAlertManager() }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("walnut-failed-read-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let transport = FailingReadTransport()
        let manager = WalnutPumpManager(transport: transport, credentials: QuietCredentials(),
                                        storeURL: folder.appendingPathComponent("pump.json"))
        try manager.configure(serialNumber: "12345678")
        let deviceData = BaseDeviceDataManager(resolver: container, coreDataStack: stack)
        deviceData.pumpManager = manager

        // Attaching the manager sends its initial status. The pump has never answered, so Home must
        // not get a last-communication time from it.
        try await Task.sleep(nanoseconds: 1_200_000_000)
        let stamped = try await batteryDate(in: stack)
        XCTAssertNil(stamped, "a status update without pump contact is not a communication time")

        for _ in 0 ..< 2 {
            let failed = expectation(description: "read failed")
            manager.refresh { result in
                if case .failure = result { failed.fulfill() }
            }
            await fulfillment(of: [failed], timeout: 5)
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(transport.reads, 2)
        XCTAssertNotNil(manager.lastError)
        let after = try await batteryDate(in: stack)
        XCTAssertEqual(after, stamped, "a read the pump never answered is not pump communication")
    }

    func testAnsweredReadSetsHomeLastPumpCommunicationAndLaterFailuresKeepIt() async throws {
        UserDefaults.standard.removeObject(forKey: "PumpManagerState")
        UserDefaults.standard.removeObject(forKey: "com.rileylink.PumpManagerRawValue")
        let stack = try await CoreDataStack.createForTests()
        let container = Container()
        container.register(FileStorage.self) { _ in BaseFileStorage() }
        container.register(Broadcaster.self) { _ in BaseBroadcaster() }
        container.register(SettingsManager.self) { _ in HistorySettings() }
        container.register(PumpHistoryStorage.self) { resolver in
            BasePumpHistoryStorage(resolver: resolver, contextProvider: { stack.newTaskContext() })
        }
        container.register(AlertHistoryStorage.self) { _ in QuietAlertHistoryStorage() }
        container.register(GlucoseStorage.self) { resolver in BaseGlucoseStorage(resolver: resolver) }
        container.register(DeviceLogStore.self) { _ in DeviceLogStore() }.inObjectScope(.container)
        container.register(PumpStatusStorage.self) {
            BasePumpStatusStorage(resolver: $0, contextProvider: stack.newTaskContext)
        }.inObjectScope(.container)
        container.register(BluetoothStateManager.self) { _ in BaseBluetoothStateManager(resolver: Container()) }
        container.register(TrioAlertManager.self) { _ in QuietTrioAlertManager() }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("walnut-answered-read-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let transport = FailingReadTransport()
        let manager = WalnutPumpManager(transport: transport, credentials: QuietCredentials(),
                                        storeURL: folder.appendingPathComponent("pump.json"))
        try manager.configure(serialNumber: "12345678")
        let deviceData = BaseDeviceDataManager(resolver: container, coreDataStack: stack)
        deviceData.pumpManager = manager

        let answeredAt = Date().addingTimeInterval(-5)
        transport.answer = makeNightscoutReadResult(readAt: answeredAt)
        await refreshOnce(manager)
        XCTAssertEqual(manager.snapshot?.readAt, answeredAt)
        try await Task.sleep(nanoseconds: 800_000_000)
        let stamped = try await batteryDate(in: stack)
        XCTAssertEqual(stamped?.timeIntervalSince1970 ?? 0, answeredAt.timeIntervalSince1970, accuracy: 0.001,
                       "Home shows when the pump answered")

        transport.answer = nil
        try await Task.sleep(nanoseconds: 1_200_000_000)
        await refreshOnce(manager)
        await refreshOnce(manager)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(transport.reads, 3)
        let after = try await batteryDate(in: stack)
        XCTAssertEqual(after?.timeIntervalSince1970 ?? 0, answeredAt.timeIntervalSince1970, accuracy: 0.001,
                       "failed reads leave the previous answer as the last communication")
        XCTAssertNotNil(manager.lastError)

        // A later real answer moves it forward.
        let answeredAgainAt = Date().addingTimeInterval(-1)
        transport.answer = makeNightscoutReadResult(readAt: answeredAgainAt)
        await refreshOnce(manager)
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(transport.reads, 4)
        XCTAssertEqual(manager.snapshot?.readAt, answeredAgainAt)
        let refreshed = try await batteryDate(in: stack)
        XCTAssertEqual(refreshed?.timeIntervalSince1970 ?? 0, answeredAgainAt.timeIntervalSince1970, accuracy: 0.001,
                       "an answered read refreshes the last communication")
        XCTAssertNil(manager.lastError, "the answered read clears the read error")
    }

    private func refreshOnce(_ manager: WalnutPumpManager) async {
        let done = expectation(description: "read finished")
        manager.refresh { _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 5)
    }

    private func batteryDate(in stack: CoreDataStack) async throws -> Date? {
        let context = stack.newTaskContext()
        return try await context.perform {
            let request: NSFetchRequest<OpenAPS_Battery> = OpenAPS_Battery.fetchRequest()
            request.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
            request.fetchLimit = 1
            return try context.fetch(request).first?.date
        }
    }

    private func historyHex(_ string: String) -> String {
        string.utf8.map { String(format: "%02x", $0) }.joined()
    }

    func testWalnutSyncIDContractFiltersSupersededZeroProjectionAndKeepsMeasuredPeriod() async throws {
        let rig = try await makeRig()
        let start = Date(timeIntervalSince1970: 1_790_000_400)
        let end = start.addingTimeInterval(300)

        let measured = NewPumpEvent(
            date: start,
            dose: DoseEntry(
                type: .tempBasal, startDate: start, endDate: end,
                value: 1.0, unit: .unitsPerHour, decisionId: nil,
                deliveredUnits: 0.075, insulinType: .novolog, automatic: true, isMutable: false
            ),
            raw: Data("apex:test-pump:basal-period:\(Int(start.timeIntervalSince1970))".utf8),
            title: "Walnut measured basal"
        )
        let superseded = NewPumpEvent(
            date: start,
            dose: DoseEntry(
                type: .tempBasal, startDate: start, endDate: start,
                value: 0.5, unit: .unitsPerHour, decisionId: nil,
                deliveredUnits: 0, insulinType: .novolog, automatic: true, isMutable: false
            ),
            raw: Data("apex:test-pump:basal-continued:\(Int(start.timeIntervalSince1970))".utf8),
            title: "Walnut superseded projection"
        )

        _ = try await rig.storage.storePumpEvents([measured, superseded], replacePendingEvents: false)
        let filtered = try await rig.context.perform {
            let ids = try rig.context.fetch(PumpEventStored.fetchRequest()).map(\.objectID)
            return OpenAPS.nativePumpHistory(ids, orphanedResumes: [], from: rig.context)
        }
        // Only the measured `:basal-period:` temp basal survives; zero-duration `:basal-continued:` is dropped.
        XCTAssertEqual(filtered.filter { $0.type == .tempBasal }.count, 1)
        XCTAssertEqual(filtered.filter { $0.type == .tempBasalDuration }.count, 1)
        XCTAssertEqual(filtered.first(where: { $0.type == .tempBasal })?.rate, 1.0)
        XCTAssertEqual(filtered.first(where: { $0.type == .tempBasalDuration })?.durationMin, 5)
    }
}

private final class QuietReadTransport: WalnutReadTransport {
    func read(
        serialNumber _: String,
        password _: String?,
        progress _: @escaping (WalnutConnectionState) -> Void,
        completion _: @escaping (Result<WalnutReadResult, Error>) -> Void
    ) {}
    func cancel() {}
}

private final class FailingReadTransport: WalnutReadTransport {
    private(set) var reads = 0
    /// Answers with this read when set; otherwise the pump is not found.
    var answer: WalnutReadResult?
    func read(
        serialNumber _: String,
        password _: String?,
        progress _: @escaping (WalnutConnectionState) -> Void,
        completion: @escaping (Result<WalnutReadResult, Error>) -> Void
    ) {
        reads += 1
        let answer = answer
        DispatchQueue.main.async {
            completion(answer.map { .success($0) } ?? .failure(WalnutConnectionError.notFound))
        }
    }
    func cancel() {}
}

private final class QuietCredentials: WalnutCredentialStore {
    func password(for _: String) throws -> String? { nil }
    func save(password _: String, for _: String) throws {}
    func deletePassword(for _: String) throws {}
}

private final class QuietAlertHistoryStorage: AlertHistoryStorage {
    let unacknowledgedAlertsPublisher = PassthroughSubject<Bool, Never>()
    func addAlert(_: AlertEntry) {}
    func acknowledgeAlert(_: Date, _: String?) {}
    func acknowledgeAllEntries(managerIdentifier _: String, alertIdentifier _: String) {}
    func removeAlert(identifier _: String) {}
    func unacknowledgedAlertsWithinLast24Hours() -> [AlertEntry] { [] }
    func broadcastAlertUpdates() {}
    func syncDate() -> Date { .distantPast }
}

private final class QuietTrioAlertManager: TrioAlertManager {
    let muter = AlertMuter()
    let modalScheduler = TrioModalAlertScheduler()
    func issueAlert(_: LoopKit.Alert) {}
    func retractAlert(identifier _: LoopKit.Alert.Identifier) {}
    func replayUnacknowledgedAlerts() {}
    func register(responder _: LoopKit.AlertResponder, for _: String) {}
    func register(soundVendor _: LoopKit.AlertSoundVendor, for _: String) {}
    func unregister(managerIdentifier _: String) {}
    func handleAcknowledgement(identifier _: LoopKit.Alert.Identifier) {}
    func handleNotificationResponse(_: UNNotificationResponse) {}
    func acknowledgeAllOutstanding() {}
    @MainActor func applySnooze(for _: TimeInterval) async {}
    func clearPendingNonCriticalNotifications() {}
    func soundURL(for _: LoopKit.Alert) -> URL? { nil }
}

private final class HistorySettings: SettingsManager {
    var settings = TrioSettings()
    var preferences: Preferences = {
        var value = Preferences()
        value.bolusIncrement = Decimal(string: "0.1")!
        return value
    }()
    var pumpSettings = PumpSettings(insulinActionCurve: 10, maxBolus: 10, maxBasal: 2)
    func updateInsulinCurve(_ insulinType: InsulinType?) {}
}
