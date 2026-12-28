// SPDX-License-Identifier: AGPL-3.0-only
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
// Swift adaptation (2026-11-10) of atc3 a09dc607db210e8745e7f6f331b4a8793236691a.
import Foundation

// Additional readback layouts adapted from atc3 a09dc607 (AGPL-3.0).
// Empty records are represented by nil; missing data is never converted into a zero dose.
private func readObject(_ frame: ReceivedFrame, object: UInt8, count: Int) throws -> [UInt8] {
    guard frame.type == 0xAA, frame.commandID == 0xA3 else { throw WalnutProtocolError.invalidMarker }
    guard frame.payload.first == object else { throw WalnutProtocolError.wrongObject }
    guard frame.payload.count >= count else { throw WalnutProtocolError.truncated }
    return frame.payload
}
private func word(_ data: [UInt8], _ offset: Int) -> Int { Int(data[offset]) | Int(data[offset + 1]) << 8 }
private func clockOffset(_ data: [UInt8], first: Int, repeated: Int) -> Int {
    data[first..<(first + 6)].allSatisfy { $0 == 0 } ? repeated : first
}

public struct WalnutActiveTempBasal: Equatable, Codable, Sendable {
    public let pumpClock: WalnutPumpClock
    public private(set) var actualStartClock: WalnutPumpClock?
    public let rate: Double?, percent: Int?
    public let durationMinutes: Int
    public let deliveredUnits: Double
    public static func decode(_ frame: ReceivedFrame) throws -> Self? {
        let p = try readObject(frame, object: 0x0A, count: 2)
        // Real Apex 4.12 returns a *full 22-byte zero-filled slot* when no
        // active temporary basal exists (recordCount=0). The short 2/4-byte
        // empty variants are also valid. Never parse a zero clock as a date.
        // Require both zero count and entirely zero body for full-size empties,
        // so malformed nonempty records still fail safely.
        if p.count == 2 ||
           (frame.recordCount == 0 && (p.count == 4 || p.count == 22) &&
            p.dropFirst().allSatisfy({ $0 == 0 })) { return nil }
        guard p.count >= 22 else { throw WalnutProtocolError.truncated }
        let mode = p[15], amount = word(p, 18)
        guard mode == 0 || mode == 1 else { throw WalnutProtocolError.invalidMode }
        return Self(pumpClock: try WalnutPumpClock.decode(p, offset: clockOffset(p, first: 2, repeated: 9)),
                    actualStartClock: p[9..<15].contains(where: { $0 != 0 }) ? try WalnutPumpClock.decode(p, offset: 9) : nil,
                    rate: mode == 1 ? Double(amount) / 40 : nil, percent: mode == 0 ? amount : nil,
                    durationMinutes: word(p, 16) * 15, deliveredUnits: Double(word(p,20)) / 40)
    }
}
public struct WalnutFinishedTempBasal: Equatable, Codable, Sendable {
    public let resultCode: UInt8
    public let pumpClock: WalnutPumpClock, endClock: WalnutPumpClock
    /// The pump's actual start, independent of the optional app-origin clock.
    public let actualStartClock: WalnutPumpClock?
    public let rate: Double?, percent: Int?
    public let durationMinutes: Int
    public let deliveredUnits: Double
    public static func decode(_ frame: ReceivedFrame) throws -> Self? {
        let p = try readObject(frame, object: 0x0B, count: 2)
        // Apex 4.12 likewise sends 28 zero bytes for an absent completed
        // temporary basal. An explicit empty readback must not generate a dose
        // or a bogus invalid-date error. Nonzero records remain strict.
        if p.count == 2 ||
           (frame.recordCount == 0 && (p.count == 4 || p.count == 28) &&
            p.dropFirst().allSatisfy({ $0 == 0 })) { return nil }
        guard p.count >= 28 else { throw WalnutProtocolError.truncated }
        let mode = p[15], amount = word(p,18)
        guard mode == 0 || mode == 1 else { throw WalnutProtocolError.invalidMode }
        let actualStart = p[9..<15].allSatisfy { $0 == 0 } ? nil : try WalnutPumpClock.decode(p, offset: 9)
        return Self(resultCode: p[2], pumpClock: try WalnutPumpClock.decode(p, offset: clockOffset(p, first: 3, repeated: 9)),
                    endClock: try WalnutPumpClock.decode(p, offset: 20), actualStartClock: actualStart,
                    rate: mode == 1 ? Double(amount) / 40 : nil,
                    percent: mode == 0 ? amount : nil, durationMinutes: word(p,16) * 15,
                    deliveredUnits: Double(word(p,26)) / 40)
    }
}
public struct WalnutAlarmRecord: Equatable, Codable, Sendable {
    public let index: Int, pumpClock: WalnutPumpClock, code: Int
    public static func decode(_ frame: ReceivedFrame) throws -> Self {
        let p = try readObject(frame, object: 0x03, count: 10)
        return Self(index: Int(p[1]), pumpClock: try WalnutPumpClock.decode(p, offset: 2), code: word(p,8))
    }
}
public struct WalnutRefillRecord: Equatable, Codable, Sendable {
    public let index: Int, pumpClock: WalnutPumpClock, units: Double, kind: Int
    public var isPrime: Bool { kind == 0 }
    public var isRefill: Bool { kind == 1 }
    public static func decode(_ frame: ReceivedFrame) throws -> Self {
        let p = try readObject(frame, object: 0x04, count: 12)
        return Self(index: Int(p[1]), pumpClock: try WalnutPumpClock.decode(p, offset: 2),
                    units: Double(word(p,8)) / 40, kind: word(p,10))
    }
}

/// All mirrored settings from Status V1. Alarm duration is absent from that report and must be
/// supplied explicitly when writing the whole block; changing a limit cannot silently guess it.
public struct WalnutPumpSettings: Equatable, Codable, Sendable {
    private let mirroredPayload: [UInt8]
    public var maximumBasalRate: Double { Double(word(mirroredPayload,12)) / 40 }
    public var maximumBolus: Double { Double(word(mirroredPayload,14)) / 40 }
    public var lowBolusSpeed: Bool { mirroredPayload[0] & 1 != 0 }
    public var extendedBolusAllowed: Bool { mirroredPayload.count > 6 && (mirroredPayload[6] & 0x01) != 0 }
    public static func decode(_ frame: ReceivedFrame) throws -> Self {
        let p = try readObject(frame, object: 0, count: 53)
        var switches: UInt8 = 0
        for (offset, mask): (Int, UInt8) in [(4,1),(7,2),(8,4),(12,8),(15,32),(52,64)] {
            if p[offset] != 0 { switches |= mask }
        }
        var block: [UInt8] = [switches,p[3],p[5],p[9],p[10],p[11],p[6] >> 1,0]
        block += [p[16],p[17],p[22],p[23],p[26],p[27],p[28],p[29]]
        return Self(mirroredPayload: block)
    }
    public func payload(alarmDuration: UInt8) throws -> [UInt8] {
        guard alarmDuration <= 2 else { throw WalnutCommandError.invalidSettings }
        var result = mirroredPayload; result[7] = alarmDuration; return result
    }
    public func changingLimits(maximumBasalRate: Double, maximumBolus: Double, alarmDuration: UInt8) throws -> [UInt8] {
        var result = try payload(alarmDuration: alarmDuration)
        let basal = try WalnutCommand.rawAmount(maximumBasalRate)
        let bolus = try WalnutCommand.rawAmount(maximumBolus)
        result[12] = UInt8(basal & 0xFF); result[13] = UInt8(basal >> 8)
        result[14] = UInt8(bolus & 0xFF); result[15] = UInt8(bolus >> 8)
        return result
    }
    public func matchesWrittenPayload(_ written: [UInt8]) -> Bool {
        guard written.count == 16 else { return false }
        return mirroredPayload.indices.allSatisfy { $0 == 7 || mirroredPayload[$0] == written[$0] }
    }
}
