// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import XCTest
@testable import WalnutProtocol

final class WalnutReadCollectorTests: XCTestCase {
    func testClosedDailyTailBeyondTheSavedOverlapDoesNotTriggerReadAgain() throws {
        // Apex v4 BrokenRecord.brokenDay inspects the new prefix and the closed
        // rows for which a retained copy exists. The old tail has neither role.
        let version = try WalnutVersion.decode(.init(type: 0xAA, commandID: 0xA3,
            payload: [0x31, 0, 0, 0, 0, 1, 1, 1, 4, 12]))
        var answer = WalnutReadCollector(request: .dailyStatistics)
        for (index, stamp) in [[26, 12, 2], [26, 12, 1], [0, 0, 0]].enumerated() {
            let payload: [UInt8] = [0x26, UInt8(index), 0, 0, index == 2 ? 0 : 20, 0, 0, 0] + stamp.map(UInt8.init) + [0]
            answer.accept(.init(type: 0xAA, commandID: 0xA3, payload: payload, recordCount: 3))
        }
        let kept = try answer.frames.prefix(2).map { try WalnutDailyStatistics.decode($0, version: version) }
        var overlap = WalnutJournalReads()
        let rows = try XCTUnwrap(overlap.daily(answer, version: version, kept: kept, all: true))
        XCTAssertFalse(rows.repeatedBroken)
        XCTAssertEqual(rows.days.count, 3)
        var firstRead = WalnutJournalReads()
        XCTAssertNil(try firstRead.daily(answer, version: version, kept: [], all: true))
        XCTAssertNil(try firstRead.daily(answer, version: version, kept: [], all: true))
        XCTAssertTrue(try XCTUnwrap(firstRead.daily(answer, version: version, kept: [], all: true)).repeatedBroken)
    }

    private func record(index: UInt8, count: UInt8, delivered: UInt8 = 4) -> ReceivedFrame {
        ReceivedFrame(type: 0xAA, commandID: 0xA3,
                      payload: [0x21,index,26,11,9,18,20,59,40,0,delivered,0,0,0,0,0], recordCount: count)
    }

    func testHistoryWaitsForTheRestOfTheDeclaredBurst() {
        var collector = WalnutReadCollector(request: .boluses)
        XCTAssertTrue(collector.accept(record(index: 0, count: 3)))
        XCTAssertFalse(collector.ended)
        XCTAssertEqual(collector.quietInterval, 0.5)
        XCTAssertTrue(collector.accept(record(index: 1, count: 3)))
        XCTAssertFalse(collector.ended)
        XCTAssertTrue(collector.accept(record(index: 2, count: 3)))
        XCTAssertTrue(collector.ended)
        XCTAssertFalse(collector.isPartial)
        XCTAssertEqual(collector.quietInterval, 0.2)
        XCTAssertEqual(collector.frames.count, 3)
    }

    func testFullAndShortJournalRequireEveryDeclaredPositionEvenWithTwoDecodedFrames() {
        for request: WalnutReadRequest in [.fullBoluses, .boluses] {
            var broken = WalnutReadCollector(request: request)
            var valid = WalnutReadCollector(request: request)
            func row(_ index: UInt8, delivered: UInt8) -> ReceivedFrame {
                .init(type: 0xAA, commandID: 0xA3,
                    payload: [request.rawValue,index,26,11,30,13,1,59,4,0,delivered,0,0,0,0,0], recordCount: 2)
            }
            broken.accept(row(0, delivered: 4))
            broken.accept(row(request == .fullBoluses ? 0 : 2, delivered: 2))
            XCTAssertTrue(broken.isPartial, "Position 1 was never received for \(request)")
            valid.accept(row(1, delivered: 2))
            valid.accept(row(0, delivered: 4))
            XCTAssertFalse(valid.isPartial, "Out-of-order arrival includes all declared positions")
        }
    }

    func testReadAgainAcceptsStableBrokenRowOnlyAfterThreeCompleteAnswers() throws {
        // Vectors from Apex v4 ReadAgainTest/BrokenRecordTest. All positions are
        // present. The middle record has a physically complete payload and no calendar date.
        let broken = journalAnswer(middleDay: 0)
        var stable = WalnutJournalReads()
        XCTAssertNil(try stable.boluses(broken))
        XCTAssertNil(try stable.boluses(broken))
        let rows = try XCTUnwrap(stable.boluses(broken))
        XCTAssertEqual(rows.map(\.index), [0, 1, 2])
        XCTAssertEqual(rows.map(\.repeatedBroken), [false, true, false])
        XCTAssertEqual(rows[1].deliveredUnits, 0.1, accuracy: 1e-8)

        var changing = WalnutJournalReads()
        XCTAssertNil(try changing.boluses(broken))
        XCTAssertNil(try changing.boluses(broken))
        XCTAssertThrowsError(try changing.boluses(journalAnswer(middleDay: 0, middleSteps: 3)))

        var holes = WalnutJournalReads()
        let missing = journalAnswer(middleDay: nil)
        XCTAssertNil(try holes.boluses(missing))
        XCTAssertNil(try holes.boluses(missing))
        XCTAssertThrowsError(try holes.boluses(missing))

        var repairsDifferentPlaces = WalnutJournalReads()
        XCTAssertNil(try repairsDifferentPlaces.boluses(broken))
        let recovered = try XCTUnwrap(repairsDifferentPlaces.boluses(journalAnswer(middleDay: 30, brokenHead: true)))
        XCTAssertEqual(recovered.map(\.index), [0, 1, 2])
        XCTAssertFalse(recovered.contains { $0.repeatedBroken })

        var empty = WalnutReadCollector(request: .fullBoluses)
        var emptyReader = WalnutJournalReads()
        XCTAssertNil(try emptyReader.boluses(empty), "No notification is silence")
        empty.accept(.init(type: 0xAA, commandID: 0xA3, payload: [1,0,0xFF,0xFF], recordCount: 0))
        var completeEmpty = WalnutJournalReads()
        XCTAssertEqual(try completeEmpty.boluses(empty), [], "Explicit count=0 is accepted on the first attempt")

        var recovers = WalnutJournalReads()
        XCTAssertNil(try recovers.boluses(missing))
        let repaired = try XCTUnwrap(recovers.boluses(journalAnswer(middleDay: 30)))
        XCTAssertEqual(repaired.map(\.index), [0, 1, 2])
        XCTAssertFalse(repaired.contains { $0.repeatedBroken })
    }

    private func journalAnswer(middleDay: UInt8?, middleSteps: UInt8 = 4, brokenHead: Bool = false) -> WalnutReadCollector {
        var answer = WalnutReadCollector(request: .fullBoluses)
        for i: UInt8 in 0..<3 {
            if i == 1, middleDay == nil { continue }
            let day: UInt8 = i == 1 ? middleDay ?? 0 : (i == 0 && brokenHead ? 0 : 30)
            let month: UInt8 = day == 0 ? 0 : 11
            let steps: UInt8 = i == 1 ? middleSteps : 8
            answer.accept(.init(type: 0xAA, commandID: 0xA3,
                payload: [0x01,i,26,month,day,13,9-i,59,steps,0,steps,0,0,0,0,0], recordCount: 3))
        }
        return answer
    }

    func testTenRecordWindowWithElevenDeclaredIsCompleteWithoutBeingTheWholeHistory() {
        for request: WalnutReadRequest in [.boluses, .tempBasals, .fullBoluses] {
            var collector = WalnutReadCollector(request: request)
            for index: UInt8 in 0..<10 {
                _ = collector.accept(.init(type: 0xAA, commandID: 0xA3,
                                           payload: [request.rawValue, index, 1], recordCount: 11))
            }
            XCTAssertEqual(collector.frames.count, 10)
            XCTAssertEqual(collector.declaredCount, 11)
            XCTAssertEqual(collector.isPartial, request == .fullBoluses)
        }
    }

    func testDuplicatePositionUpdatesARecordWithoutManufacturingAnother() {
        var collector = WalnutReadCollector(request: .boluses)
        collector.accept(record(index: 0, count: 2, delivered: 4))
        collector.accept(record(index: 0, count: 2, delivered: 9))
        XCTAssertEqual(collector.frames.count, 1)
        XCTAssertEqual(collector.frames.first?.payload[10], 9)
        XCTAssertFalse(collector.ended)
        XCTAssertTrue(collector.isPartial)
    }

    func testEmptyHistoryIsAnExplicitResponseNotAnInventedZeroDose() {
        var collector = WalnutReadCollector(request: .boluses)
        XCTAssertTrue(collector.accept(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: [0x21,0], recordCount: 0)))
        XCTAssertTrue(collector.ended)
        XCTAssertTrue(collector.frames.isEmpty)
        XCTAssertFalse(collector.isPartial)
    }

    func testEmptyTemporaryBasalHistoryMarkerDoesNotCreatePartialRecord() {
        var collector = WalnutReadCollector(request: .tempBasals)
        let empty = ReceivedFrame(type: 0xAA, commandID: 0xA3,
                                  payload: [0x27, 0x00, 0xFF, 0xFF], recordCount: 0)
        XCTAssertTrue(collector.accept(empty))
        XCTAssertTrue(collector.ended)
        XCTAssertTrue(collector.receivedEndMarker)
        XCTAssertTrue(collector.frames.isEmpty)
        XCTAssertEqual(collector.declaredCount, 0)
        XCTAssertFalse(collector.isPartial)
    }

    func testEmptyHistoryMarkerNeverErasesKnownMissingRecords() {
        var collector = WalnutReadCollector(request: .tempBasals)
        XCTAssertTrue(collector.accept(ReceivedFrame(type: 0xAA, commandID: 0xA3,
            payload: [0x27, 0, 26, 11, 9, 18, 20, 0, 1, 0, 2, 0, 40, 0, 7, 0],
            recordCount: 3)))
        XCTAssertTrue(collector.accept(ReceivedFrame(type: 0xAA, commandID: 0xA3,
            payload: [0x27, 0, 0xFF, 0xFF], recordCount: 0)))
        XCTAssertEqual(collector.frames.count, 1)
        XCTAssertEqual(collector.declaredCount, 3)
        XCTAssertTrue(collector.isPartial)
    }

    func testHistoryMarkerWithDeclaredRecordsCannotForgeEmptyHistory() {
        var collector = WalnutReadCollector(request: .tempBasals)
        XCTAssertTrue(collector.accept(ReceivedFrame(type: 0xAA, commandID: 0xA3,
            payload: [0x27, 0, 0xFF, 0xFF], recordCount: 2)))
        XCTAssertFalse(collector.ended)
        XCTAssertEqual(collector.frames.count, 1)
        XCTAssertTrue(collector.isPartial)
    }

    func testEndMarkerDoesNotEraseEvidenceOfMissingRecords() {
        var collector = WalnutReadCollector(request: .boluses)
        collector.accept(record(index: 0, count: 3))
        collector.accept(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: [0x21,0], recordCount: 0))
        XCTAssertEqual(collector.frames.count, 1)
        XCTAssertEqual(collector.declaredCount, 3)
        XCTAssertTrue(collector.ended)
        XCTAssertTrue(collector.isPartial)
    }

    func testForeignFramesCannotCompleteThePendingRequest() {
        var collector = WalnutReadCollector(request: .boluses)
        let foreign = [
            ReceivedFrame(type: 0x35, commandID: 0xA3, payload: [0x21,0]),
            ReceivedFrame(type: 0xAA, commandID: 0xA1, payload: [0x21,0]),
            ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: [0x27,0]),
            ReceivedFrame(type: 0xAA, commandID: 0xA5, payload: [0x21,0])
        ]
        for packet in foreign { XCTAssertFalse(collector.accept(packet)) }
        XCTAssertFalse(collector.ended)
        XCTAssertEqual(collector.declaredCount, 0)
        XCTAssertTrue(collector.frames.isEmpty)
    }

    func testUnknownRecordCountKeepsLongQuietInterval() {
        var collector = WalnutReadCollector(request: .boluses)
        collector.accept(record(index: 0, count: 0))
        XCTAssertFalse(collector.ended)
        XCTAssertEqual(collector.quietInterval, 0.5)
        XCTAssertTrue(collector.isPartial, "Unknown record count without an end marker cannot prove a complete history")
    }

    func testTruncatedEndMarkerCannotBecomeAnEmptyHistory() {
        var collector = WalnutReadCollector(request: .boluses)
        XCTAssertFalse(collector.accept(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: [0x21], recordCount: 0)))
        XCTAssertFalse(collector.ended)
        XCTAssertTrue(collector.frames.isEmpty)
    }

    func testUnknownCountNeedsAnExplicitEndMarkerToBeComplete() {
        var collector = WalnutReadCollector(request: .boluses)
        collector.accept(record(index: 0, count: 0))
        collector.accept(ReceivedFrame(type: 0xAA, commandID: 0xA3, payload: [0x21,0], recordCount: 0))
        XCTAssertTrue(collector.ended)
        XCTAssertFalse(collector.isPartial)
        XCTAssertEqual(collector.frames.count, 1)
    }

    func testCompletingAnUnrelatedHeartbeatRearmsAReadyHistoryBurst() throws {
        var collector = WalnutReadCollector(request: .boluses)
        collector.accept(record(index: 0, count: 1))
        var decoder = ReceivedFrameDecoder()
        var heartbeat: [UInt8] = [0xAA,8,0,0xA5,0,0,0,0]
        let crc = ModbusCRC.checksum(heartbeat)
        heartbeat += [UInt8(crc & 0xFF), UInt8(crc >> 8)]
        XCTAssertTrue(try decoder.append(Array(heartbeat.prefix(5))).isEmpty)
        XCTAssertNil(collector.quietIntervalWhenReady(hasPendingBytes: decoder.hasPendingBytes))
        let completedHeartbeat = try decoder.append(Array(heartbeat.dropFirst(5)))
        XCTAssertEqual(completedHeartbeat.count, 1)
        XCTAssertFalse(collector.accept(completedHeartbeat[0]))
        XCTAssertEqual(collector.quietIntervalWhenReady(hasPendingBytes: decoder.hasPendingBytes), 0.2)
        XCTAssertEqual(collector.frames.count, 1)
    }

    func testNoResponseCannotStartAQuietTimerThatCreatesEmptyHistory() {
        let collector = WalnutReadCollector(request: .boluses)
        XCTAssertNil(collector.quietIntervalWhenReady(hasPendingBytes: false))
    }

    func testFullHistoryPreservesDifferentRecordsEvenWhenEightBitPositionRepeats() {
        var collector = WalnutReadCollector(request: .fullBoluses)
        let first = ReceivedFrame(type: 0xAA, commandID: 0xA3,
                                  payload: [1,0,26,11,10,10,1,59,40,0,40,0,0,0,0,0], recordCount: 0)
        let older = ReceivedFrame(type: 0xAA, commandID: 0xA3,
                                  payload: [1,0,26,10,1,10,1,59,40,0,40,0,0,0,0,0], recordCount: 0)
        XCTAssertTrue(collector.accept(first))
        XCTAssertTrue(collector.accept(older))
        XCTAssertEqual(collector.frames.count, 2, "A position in the answer cannot erase a different pump record")
        collector.accept(first)
        XCTAssertEqual(collector.frames.count, 2, "An identical retransmitted frame need not create another observation")
    }
}
