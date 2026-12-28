// Regression checks for finalizing unmeasured `:basal-continued:` projections
// across multi-day counter gaps and when reopening legacy journals.
import Foundation
import XCTest
import WalnutProtocol
@testable import WalnutState

final class ContinuedBasalReviewTests: XCTestCase {
    let origin = Date(timeIntervalSince1970: 1795089600)

    func counter(day: Int, minute: Int, basal: Int) throws -> PumpDailyCounterAnchor {
        func frame(_ bytes: [UInt8]) -> ReceivedFrame {
            ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: bytes)
        }
        let version = try WalnutVersion.decode(frame([0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
        let rows = try (0 ... day + 1).map { offset -> WalnutDailyStatistics in
            let bytes: [UInt8] = [0x26, UInt8(offset), 0, 0, UInt8(offset == 0 ? basal : 50), 0, 0, 0, 26, 11, UInt8(19 + day - offset), 0]
            return try WalnutDailyStatistics.decode(frame(bytes), version: version)
        }
        var status = [UInt8](repeating: 0, count: 90)
        status[18] = UInt8(basal)
        status.replaceSubrange(46 ..< 52, with: [26, 11, UInt8(19 + day), 12, UInt8(minute), 0])
        return try XCTUnwrap(PumpDailyCounterAnchor(
            days: rows,
            status: try WalnutStatus.decode(frame(status)),
            capturedAt: origin.addingTimeInterval(Double(day * 86400 + minute * 60))
        ))
    }

    func check(day: Int, rate: Int) throws -> (event: PumpEvent, active: Bool, pendingCount: Int) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("synthetic-\(rate).json")
        var store = try PumpStore(file: url, deviceID: "fixture", timeZoneIdentifier: "UTC")
        try store.setExactBasal(true)
        try store.closeExactBasalPeriod(counter(day: 0, minute: 0, basal: 4))
        let live = PumpTempBasalEvidence(rawClockKey: "test", startDate: origin.addingTimeInterval(60),
                                         plannedDuration: 1800, rateSteps: rate, active: true)
        try store.ingestTempBasals([live], receivedAt: origin.addingTimeInterval(60))
        try store.closeExactBasalPeriod(counter(day: 0, minute: 4, basal: 5))
        let old = try XCTUnwrap(store.snapshot.events.first { $0.id.contains(":basal-continued:") })
        XCTAssertTrue(old.isMutable)
        try store.acknowledgeEvents(store.pendingEvents().map(\.receipt))
        store = try PumpStore(file: url, deviceID: "fixture", timeZoneIdentifier: "UTC")
        let current = try counter(day: day, minute: 40, basal: 10)
        XCTAssertNotNil(current.interval(since: try counter(day: 0, minute: 4, basal: 5)))
        try store.reconcileTempBasalStatus(activeKey: nil, at: current.capturedAt, pumpDate: current.capturedAt)
        try store.closeExactBasalPeriod(current)
        try store.closeExactBasalPeriod(counter(day: day, minute: 45, basal: 12))
        let row = try XCTUnwrap(store.snapshot.events.first { $0.id == old.id })
        return (row, store.snapshot.tempBasals.contains { $0.active }, store.pendingEvents().count)
    }

    func testControlMeasuredSameDay() throws {
        for rate in [0, 20] {
            let result = try check(day: 0, rate: rate)
            XCTAssertFalse(result.event.isMutable)
            XCTAssertEqual(result.event.revision, 2)
            XCTAssertEqual(result.event.deliveredSteps, 0)
            XCTAssertEqual(result.event.startDate, result.event.endDate)
            XCTAssertFalse(result.active)
        }
    }

    func testThreeMidnightsFinalizesContinuedProjectionWithoutFabricatingDelivery() throws {
        for rate in [0, 20] {
            let result = try check(day: 3, rate: rate)
            XCTAssertFalse(result.event.isMutable, "Stale :basal-continued: must finalize across multi-day gap")
            XCTAssertEqual(result.event.revision, 2)
            XCTAssertNil(result.event.deliveredSteps, "Must never fabricate delivered volume across an unmeasured gap")
            XCTAssertGreaterThan(result.event.endDate, result.event.startDate)
            XCTAssertFalse(result.active)
            XCTAssertGreaterThanOrEqual(result.pendingCount, 1)
        }
    }

    func testReopeningSnapshotWithAlreadyAdvancedAnchorMigratesStaleContinuedBasalToOutbox() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("legacy-xr.json")
        let start = origin.addingTimeInterval(240)
        let end = origin.addingTimeInterval(1860)
        let eventID = "apex:fixture:basal-continued:\(Int(start.timeIntervalSince1970))"
        let staleEvent = PumpEvent(id: eventID, revision: 1, kind: .tempBasal, startDate: start, endDate: end,
                                   valueSteps: 0, deliveredSteps: nil, isMutable: true, automatic: true)
        let settledRecord = PumpTempBasalEvidence(rawClockKey: "old", startDate: origin.addingTimeInterval(60),
                                                  plannedDuration: 1800, rateSteps: 0, deliveredSteps: 0,
                                                  actualEndDate: end.addingTimeInterval(120), active: false,
                                                  finality: .completed)
        let anchor = try counter(day: 3, minute: 40, basal: 10)
        let seed = try PumpStore(file: url, deviceID: "fixture", timeZoneIdentifier: "UTC")
        var snapshot = seed.snapshot
        snapshot.revision = 10
        snapshot.decisionRevision = 5
        snapshot.events = [staleEvent]
        snapshot.outbox = []
        snapshot.tempBasals = [settledRecord]
        snapshot.exactBasal = true
        snapshot.exactBasalAnchor = anchor
        snapshot.lastTempBasalPumpDate = anchor.capturedAt
        snapshot.lastHistoryReadAt = anchor.capturedAt
        _ = try PumpStore(file: url, snapshot: snapshot)

        let reopened = try PumpStore(file: url, deviceID: "fixture", timeZoneIdentifier: "UTC")
        XCTAssertEqual(reopened.snapshot.events.count, 1, "Original event must be preserved, never deleted")
        let migrated = try XCTUnwrap(reopened.snapshot.events.first { $0.id == eventID })
        XCTAssertFalse(migrated.isMutable)
        XCTAssertEqual(migrated.revision, 2)
        XCTAssertNil(migrated.deliveredSteps)
        XCTAssertEqual(migrated.startDate, start)
        XCTAssertEqual(migrated.endDate, end)
        XCTAssertEqual(reopened.pendingEvents().count, 1)
        XCTAssertEqual(reopened.pendingEvents().first?.event.id, eventID)
    }

    func testExactBasalWithoutAnchorKeepsContinuedProjectionMutableOnRecover() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("no-anchor.json")
        let start = origin.addingTimeInterval(240)
        let end = origin.addingTimeInterval(1860)
        let eventID = "apex:fixture:basal-continued:\(Int(start.timeIntervalSince1970))"
        let staleEvent = PumpEvent(id: eventID, revision: 1, kind: .tempBasal, startDate: start, endDate: end,
                                   valueSteps: 0, deliveredSteps: nil, isMutable: true, automatic: true)
        let seed = try PumpStore(file: url, deviceID: "fixture", timeZoneIdentifier: "UTC")
        var snapshot = seed.snapshot
        snapshot.events = [staleEvent]
        snapshot.exactBasal = true
        snapshot.exactBasalAnchor = nil
        snapshot.lastTempBasalPumpDate = end.addingTimeInterval(3600)
        _ = try PumpStore(file: url, snapshot: snapshot)

        let reopened = try PumpStore(file: url, deviceID: "fixture", timeZoneIdentifier: "UTC")
        let event = try XCTUnwrap(reopened.snapshot.events.first { $0.id == eventID })
        XCTAssertTrue(event.isMutable, "Projection must stay mutable while exactBasalAnchor is nil")
    }

    func testMatchingRecordStartingAtSplitMinuteIsNotTreatedAsSuccessor() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("same-start.json")
        let start = origin.addingTimeInterval(240)
        let plannedEnd = start.addingTimeInterval(3600)
        let actualEnd = start.addingTimeInterval(1200)
        let eventID = "apex:fixture:basal-continued:\(Int(start.timeIntervalSince1970))"
        let staleEvent = PumpEvent(id: eventID, revision: 1, kind: .tempBasal, startDate: start, endDate: plannedEnd,
                                   valueSteps: 20, deliveredSteps: nil, isMutable: true, automatic: true)
        let matching = PumpTempBasalEvidence(rawClockKey: "same", startDate: start, plannedDuration: 3600,
                                             rateSteps: 20, deliveredSteps: 0, actualEndDate: actualEnd,
                                             active: false, finality: .cancelled)
        let anchor = try counter(day: 3, minute: 40, basal: 10)
        let seed = try PumpStore(file: url, deviceID: "fixture", timeZoneIdentifier: "UTC")
        var snapshot = seed.snapshot
        snapshot.events = [staleEvent]
        snapshot.tempBasals = [matching]
        snapshot.exactBasal = true
        snapshot.exactBasalAnchor = anchor
        snapshot.lastTempBasalPumpDate = anchor.capturedAt
        _ = try PumpStore(file: url, snapshot: snapshot)

        let reopened = try PumpStore(file: url, deviceID: "fixture", timeZoneIdentifier: "UTC")
        let migrated = try XCTUnwrap(reopened.snapshot.events.first { $0.id == eventID })
        XCTAssertFalse(migrated.isMutable)
        XCTAssertEqual(migrated.endDate, actualEnd)
        XCTAssertNil(migrated.deliveredSteps, "Must not collapse matching record to zero duration/delivery")
    }
}
