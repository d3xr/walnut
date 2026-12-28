// SPDX-License-Identifier: MIT
import Foundation
import WalnutProtocol
import WalnutState
import XCTest

final class PumpStoreLongevityTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent("longevity.json") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("walnut-longevity-" + UUID().uuidString)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func fileSizeBytes() throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        return try XCTUnwrap(attrs[.size] as? Int)
    }

    func test30And90DayJournalSizeLatencyRestartAndDiskFullSafety() throws {
        let maxJournalBytes = 32 * 1024 * 1024
        let origin = Date(timeIntervalSince1970: 1_790_000_000)
        let store = try PumpStore(file: file, deviceID: "longevity-pump", timeZoneIdentifier: "UTC")
        let profile = Array(repeating: 40, count: 48)
        try store.setExpectedProfile(profile)
        try store.recordProfileReadback(steps: profile, at: origin)

        var sizeDay30 = 0
        var writeMsDay30 = 0.0
        var sizeDay90 = 0
        var writeMsDay90 = 0.0
        var totalBoluses = 0
        var totalTempBasals = 0

        for day in 1...90 {
            let dayStart = origin.addingTimeInterval(Double(day - 1) * 86_400)
            var dayBoluses: [PumpBolusEvidence] = []
            var dayTBRs: [PumpTempBasalEvidence] = []
            try store.reconcilePicture {
                // Reconcile each command against history before preparing the next one.
                for t in 0..<20 {
                    if t.isMultiple(of: 2) {
                        let b = t / 2
                        let at = dayStart.addingTimeInterval(Double(b) * 7_200 + 300)
                        let steps = 8 + (b % 6) * 4
                        let op = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: steps),
                                                   at: at, pumpTime: at, automatic: b % 3 != 0,
                                                   id: "d\(day)-b\(b)")
                        try store.markTransmissionStarted(op.id, at: at)
                        try store.markAccepted(op.id, at: at)
                        let completedAt = at.addingTimeInterval(20)
                        try store.markCompletionObserved(op.id, deliveredSteps: steps, at: completedAt)
                        let record = PumpBolusEvidence(rawClockKey: "d\(day)b\(b)", date: at,
                                                       requestedSteps: steps, deliveredSteps: steps,
                                                       finality: .completed)
                        // Short reads overlap the last known row, including across day boundaries.
                        let previous = store.snapshot.boluses.last
                        try store.ingestBoluses(previous.map { [$0, record] } ?? [record],
                                                receivedAt: completedAt, fullHistory: previous == nil)
                        XCTAssertEqual(store.operation(op.id)?.phase, .confirmed)
                        XCTAssertEqual(store.operation(op.id)?.historyKey, record.key)
                        dayBoluses.append(record)
                        totalBoluses += 1
                    }
                    let at = dayStart.addingTimeInterval(Double(t) * 3_600 + 600)
                    let rate = (t % 5) * 20
                    let op = try store.prepare(kind: .tempBasal,
                                               parameters: .init(rateSteps: rate, durationSeconds: 1800),
                                               at: at, pumpTime: at, automatic: true,
                                               id: "d\(day)-t\(t)")
                    try store.markTransmissionStarted(op.id, at: at)
                    try store.markAccepted(op.id, at: at)
                    let endedAt = at.addingTimeInterval(1800)
                    let record = PumpTempBasalEvidence(rawClockKey: "d\(day)t\(t)", startDate: at,
                                                       plannedDuration: 1800, rateSteps: rate,
                                                       deliveredSteps: rate / 2, actualEndDate: endedAt,
                                                       finality: .completed)
                    try store.ingestTempBasals([record], receivedAt: endedAt)
                    XCTAssertEqual(store.operation(op.id)?.phase, .confirmed)
                    XCTAssertEqual(store.operation(op.id)?.historyKey, record.key)
                    dayTBRs.append(record)
                    totalTempBasals += 1
                }
                let endOfDay = dayStart.addingTimeInterval(85_000)
                try store.ingestBoluses(dayBoluses, receivedAt: endOfDay, fullHistory: true)
                try store.ingestTempBasals(dayTBRs, receivedAt: endOfDay)
                XCTAssertEqual(store.snapshot.events.count, day * 30)
                XCTAssertEqual(store.pendingEvents().count, 30)
                try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
                try store.finishPicture(at: endOfDay)
            }

            if day.isMultiple(of: 5) {
                print("LONGEVITY_PROGRESS: day=\(day) bytes=\(try fileSizeBytes())")
            }
            if day == 30 || day == 90 {
                let probeAt = dayStart.addingTimeInterval(85_500)
                let t0 = Date()
                try store.finishPicture(at: probeAt)
                let elapsedMs = Date().timeIntervalSince(t0) * 1000.0
                let bytes = try fileSizeBytes()
                print("LONGEVITY_PROBE: day=\(day) bytes=\(bytes) writeMs=\(elapsedMs)")
                if day == 30 {
                    sizeDay30 = bytes
                    writeMsDay30 = elapsedMs
                } else {
                    sizeDay90 = bytes
                    writeMsDay90 = elapsedMs
                }
            }
        }

        print(String(format: "LONGEVITY_METRICS: day30=%d bytes (%.2f MiB, write=%.1f ms) | day90=%d bytes (%.2f MiB, write=%.1f ms) | ops=%d events=%d",
                     sizeDay30, Double(sizeDay30) / (1024 * 1024), writeMsDay30,
                     sizeDay90, Double(sizeDay90) / (1024 * 1024), writeMsDay90,
                     store.snapshot.operations.count, store.snapshot.events.count))

        XCTAssertEqual(totalBoluses, 900)
        XCTAssertEqual(totalTempBasals, 1800)
        XCTAssertLessThan(sizeDay30, maxJournalBytes)
        XCTAssertLessThan(sizeDay90, maxJournalBytes)
        XCTAssertLessThan(writeMsDay30, 5_000)
        XCTAssertLessThan(writeMsDay90, 5_000)
        XCTAssertEqual(store.snapshot.operations.count, 2700)
        XCTAssertEqual(store.snapshot.events.count, 2700)
        XCTAssertEqual(Set(store.snapshot.events.map(\.id)).count, 2700)

        // Add 1 unacknowledged event in outbox + 1 open uncertain operation at day 90.
        let day90At = origin.addingTimeInterval(90 * 86_400)
        let pendingTBR = PumpTempBasalEvidence(rawClockKey: "d90-outbox", startDate: day90At.addingTimeInterval(-1800),
                                               plannedDuration: 1800, rateSteps: 40, deliveredSteps: 20,
                                               actualEndDate: day90At, finality: .completed)
        try store.ingestTempBasals([pendingTBR], receivedAt: day90At)
        let outboxReceipt = try XCTUnwrap(store.pendingEvents().last?.receipt)

        let openSentAt = day90At.addingTimeInterval(60)
        let openOp = try store.prepare(kind: .bolus, parameters: .init(requestedSteps: 20),
                                       at: openSentAt, pumpTime: openSentAt, automatic: true,
                                       id: "open-day90-bolus")
        try store.markTransmissionStarted(openOp.id, at: openSentAt)
        try store.markUncertain(openOp.id, reason: "Simulated disconnect at day 90")

        // Restart from disk preserves open operation, stable IDs, and outbox.
        let reopened = try PumpStore(file: file, deviceID: "longevity-pump", requireExisting: true)
        XCTAssertEqual(reopened.operation(openOp.id)?.phase, .uncertain)
        XCTAssertEqual(reopened.operation(openOp.id)?.sentAt, openSentAt)
        XCTAssertEqual(reopened.pendingEvents().map(\.receipt), [outboxReceipt])
        XCTAssertTrue(reopened.snapshot.hasUncertainDelivery)
        XCTAssertNil(reopened.snapshot.lastReconciledAt)
        XCTAssertEqual(reopened.snapshot.events.count, 2701)
        XCTAssertEqual(Set(reopened.snapshot.events.map(\.id)).count, 2701)

        // Disk-full fault injection at .beforeWrite and .afterFileSync must never corrupt the on-disk journal.
        let beforeFaultBytes = try Data(contentsOf: file)
        for stage in [PumpStoreWriteStage.beforeWrite, .afterFileSync] {
            let faulty = try PumpStore(file: file, deviceID: "longevity-pump",
                                       requireExisting: true, recoverOnLoad: false) { currentStage in
                if currentStage == stage {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
            }
            XCTAssertThrowsError(try faulty.invalidateDosingDecision()) { error in
                guard case PumpStoreError.unavailable = error else {
                    return XCTFail("Expected .unavailable on disk-full at \(stage), got \(error)")
                }
            }
            XCTAssertEqual(try Data(contentsOf: file), beforeFaultBytes,
                           "Failed write at \(stage) must leave persisted 90-day journal byte-for-byte intact")
        }

        // Reopen after failed writes confirms zero corruption and full preservation.
        let afterFault = try PumpStore(file: file, deviceID: "longevity-pump", requireExisting: true)
        XCTAssertEqual(afterFault.operation(openOp.id)?.phase, .uncertain)
        XCTAssertEqual(afterFault.pendingEvents().map(\.receipt), [outboxReceipt])
        XCTAssertEqual(afterFault.snapshot.operations.count, 2701)
        XCTAssertEqual(afterFault.snapshot.events.count, 2701)
    }
}
