// SPDX-License-Identifier: AGPL-3.0-only
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
// Swift adaptation (2026-11-10) of atc3 a09dc607db210e8745e7f6f331b4a8793236691a.
// Includes MIT-derived material: Copyright (c) 2026 Yang Li; see Licenses/ApexKit-MIT.txt.
import Foundation

// Packet framing adapted from JetFoxy/apexkit 80fc0171 (MIT, © 2026 Yang Li).
// Field layouts/authentication adapted from aaps-apex-driver a09dc607 (AGPL-3.0).
// See THIRD_PARTY_NOTICES.md. These models retain pump observations, not inferred delivery.
public enum WalnutProtocolError: Error, Equatable, LocalizedError {
    case invalidSerial, invalidPassword, wrongObject, truncated, invalidDate, invalidMode, invalidMarker
    case handshakeOrder, passwordRequired, passwordRejected
    public var errorDescription: String? {
        switch self {
        case .invalidSerial: return WalnutLocalized("Серийный номер должен содержать 8 цифр.")
        case .invalidPassword: return WalnutLocalized("B/P должен содержать 6 цифр.")
        case .wrongObject: return WalnutLocalized("Помпа ответила данными другого типа.")
        case .truncated: return WalnutLocalized("Помпа передала неполные данные.")
        case .invalidDate: return WalnutLocalized("В записи помпы некорректная дата.")
        case .invalidMode: return WalnutLocalized("Неизвестный режим временного базала.")
        case .invalidMarker: return WalnutLocalized("Некорректный заголовок ответа помпы.")
        case .handshakeOrder: return WalnutLocalized("Нарушен порядок подключения. Повтори соединение.")
        case .passwordRequired: return WalnutLocalized("Помпа запросила B/P. Введи её текущий шестизначный пароль.")
        case .passwordRejected: return WalnutLocalized("Помпа отклонила B/P. Проверь пароль в меню помпы.")
        }
    }
}

public enum WalnutAuthentication {
    public static func payload(password: String) throws -> Data {
        let bytes = Array(password.utf8)
        guard bytes.count == 6, bytes.allSatisfy({ (48...57).contains($0) }) else {
            throw WalnutProtocolError.invalidPassword
        }
        return Data(bytes + bytes)
    }
}

public enum WalnutReadRequest: UInt8, CaseIterable, Sendable {
    case version = 0x31, status = 0x00, statusV2 = 0x0C, profiles = 0x08, boluses = 0x21, tempBasals = 0x27
    case dailyStatistics = 0x26
    case fullBoluses = 0x01, activeTempBasal = 0x0A, finishedTempBasal = 0x0B, alarms = 0x03, refills = 0x04
    public static let deliveryStateRequests: [WalnutReadRequest] =
        [.version, .status, .profiles, .boluses, .tempBasals, .activeTempBasal, .finishedTempBasal]
    public static func requests(for version: WalnutVersion) -> [WalnutReadRequest] {
        [.version, .status, .dailyStatistics] + (version.protocolMinor >= 11 ? [.statusV2] : []) +
            [.profiles, .activeTempBasal, .finishedTempBasal, .tempBasals, .alarms, .refills, .boluses, .fullBoluses]
    }
    public var isWholeHistory: Bool { self == .fullBoluses || self == .alarms || self == .refills }
    public var isSeries: Bool { self == .profiles || usesLatestWindow || isWholeHistory }
    fileprivate var usesLatestWindow: Bool { self == .boluses || self == .tempBasals || self == .dailyStatistics }
    public var maximumRecords: Int { isWholeHistory ? 4096 : (self == .profiles ? 8 : (isSeries ? 10 : 1)) }
    public static func validSerial(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        return bytes.count == 8 && bytes.allSatisfy { (48...57).contains($0) }
    }
    public func packet(serialNumber: String) throws -> Data {
        guard Self.validSerial(serialNumber) else { throw WalnutProtocolError.invalidSerial }
        let parameter: UInt8 = usesLatestWindow ? 1 : 0xAA
        var bytes: [UInt8] = [isWholeHistory ? 0x55 : 0x35, 20, 0, 0xA3, rawValue, parameter] + Array(("APEX" + serialNumber).utf8)
        let crc = ModbusCRC.checksum(bytes)
        bytes += [UInt8(crc & 0xFF), UInt8(crc >> 8)]
        return Data(bytes)
    }
}

private func payload(_ frame: ReceivedFrame, object: UInt8, minimum: Int) throws -> [UInt8] {
    guard frame.type == 0xAA, frame.commandID == 0xA3 else { throw WalnutProtocolError.invalidMarker }
    guard frame.payload.first == object else { throw WalnutProtocolError.wrongObject }
    guard frame.payload.count >= minimum else { throw WalnutProtocolError.truncated }
    return frame.payload
}
private func u16(_ p: [UInt8], _ offset: Int) -> Int { Int(p[offset]) | Int(p[offset + 1]) << 8 }

/// The pump has wall-clock time, not a timezone. Keep the fields, don't silently assign the phone's timezone.
public struct WalnutPumpClock: Equatable, Codable, Sendable, CustomStringConvertible {
    public let year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int
    public var description: String {
        String(format: "%02d.%02d.%04d %02d:%02d:%02d", day, month, year, hour, minute, second)
    }
    public var rawStamp: [UInt8] { [UInt8(year - 2000), UInt8(month), UInt8(day), UInt8(hour), UInt8(minute), UInt8(second)] }
    public func date(in timeZone: TimeZone) -> Date? {
        guard (2000...2255).contains(year), (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else { return nil }
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard let check = utc.date(from: components) else { return nil }
        let roundTrip = utc.dateComponents([.year, .month, .day], from: check)
        guard roundTrip.year == year, roundTrip.month == month, roundTrip.day == day else { return nil }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        return calendar.date(from: components)
    }
    public var minuteDescription: String { String(format: "%02d.%02d.%04d %02d:%02d", day, month, year, hour, minute) }
    public static func decode(_ p: [UInt8], offset: Int) throws -> Self {
        guard offset >= 0, offset <= p.count, p.count - offset >= 6 else { throw WalnutProtocolError.truncated }
        let c = Self(year: 2000 + Int(p[offset]), month: Int(p[offset + 1]), day: Int(p[offset + 2]),
                     hour: Int(p[offset + 3]), minute: Int(p[offset + 4]), second: Int(p[offset + 5]))
        guard (1...12).contains(c.month), (1...31).contains(c.day), c.hour < 24, c.minute < 60, c.second < 60 else {
            throw WalnutProtocolError.invalidDate
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = DateComponents(year: c.year, month: c.month, day: c.day, hour: c.hour, minute: c.minute, second: c.second)
        guard let date = calendar.date(from: components), calendar.dateComponents([.year,.month,.day,.hour,.minute,.second], from: date) == components else {
            throw WalnutProtocolError.invalidDate
        }
        return c
    }
}

public struct WalnutVersion: Equatable, Codable, Sendable {
    public let firmware: [UInt8]
    public let protocolMajor: UInt8, protocolMinor: UInt8
    public var firmwareText: String { firmware.map(String.init).joined(separator: ".") }
    public var protocolText: String { "\(protocolMajor).\(protocolMinor)" }
    public var hasKnownReadLayout: Bool { protocolMajor == 4 && [10, 11, 12].contains(protocolMinor) }
    public static func decode(_ frame: ReceivedFrame) throws -> Self {
        let p = try payload(frame, object: 0x31, minimum: 10)
        return Self(firmware: [p[7], p[6], p[5], p[4]], protocolMajor: p[8], protocolMinor: p[9])
    }
}
public struct WalnutStatus: Equatable, Codable, Sendable {
    public let activeProfileIndex: Int
    public let pumpClock: WalnutPumpClock
    public let reservoirUnits: Double, deliveredTodayUnits: Double, scheduledBasalRate: Double
    public let suspended: Bool, locked: Bool, tempBasalActive: Bool
    public let tempBasalRate: Double, tempBasalMode: UInt8
    public let tempBasalDurationMinutes: Int, tempBasalElapsedMinutes: Int
    public let alarmCodes: [UInt8]
    public let maximumBasalRate: Double?
    public let maximumBolus: Double?
    public let settings: WalnutPumpSettings?
    public var runningTempBasalStart: WalnutPumpClock? {
        let utc = TimeZone(secondsFromGMT: 0)!
        guard tempBasalActive, tempBasalDurationMinutes > 0, tempBasalElapsedMinutes <= tempBasalDurationMinutes,
              let wall = pumpClock.date(in: utc) else { return nil }
        let date = wall.addingTimeInterval(-Double(tempBasalElapsedMinutes * 60 + pumpClock.second))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let fields = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        guard let year = fields.year, let month = fields.month, let day = fields.day,
              let hour = fields.hour, let minute = fields.minute, (2000...2099).contains(year) else { return nil }
        return WalnutPumpClock(year: year, month: month, day: day, hour: hour, minute: minute, second: 0)
    }
    public static func decode(_ frame: ReceivedFrame) throws -> Self {
        let p = try payload(frame, object: 0x00, minimum: 90)
        let basal = u16(p, 78)
        return Self(activeProfileIndex: Int(p[14]), pumpClock: try WalnutPumpClock.decode(p, offset: 46),
                    reservoirUnits: Double(Int(p[54]) | Int(p[55]) << 8 | Int(p[56]) << 16) * 0.001,
                    deliveredTodayUnits: Double(u16(p, 18)) / 40,
                    scheduledBasalRate: basal == 0xFFFF ? 0 : Double(basal) / 40,
                    suspended: basal == 0xFFFF, locked: p[13] != 0, tempBasalActive: p[53] != 0,
                    tempBasalRate: Double(u16(p,82)) / 40, tempBasalMode: p[84],
                    tempBasalDurationMinutes: u16(p,86), tempBasalElapsedMinutes: u16(p,88),
                    alarmCodes: [p[58],p[60]].filter { $0 != 0 },
                    maximumBasalRate: Double(u16(p,26)) / 40, maximumBolus: Double(u16(p,28)) / 40,
                    settings: try WalnutPumpSettings.decode(frame))
    }
}
/// Apex v4 daily statistics. Quantities are integer pump steps (0.025 U).
public struct WalnutDailyStatistics: Codable, Equatable, Sendable {
    public let index: Int
    /// Midnight on the pump's calendar, encoded on a UTC calendar for comparison.
    public let day: Date?
    public let bolusSteps: Int
    public let basalSteps: Int
    public let tempBasalSteps: Int

    public var totalSteps: Int { bolusSteps + basalSteps + tempBasalSteps }

    public func holds(_ kept: Self) -> Bool {
        bolusSteps >= kept.bolusSteps && basalSteps >= kept.basalSteps && tempBasalSteps >= kept.tempBasalSteps
    }

    public static func indexOfKept(_ kept: Self, in rows: [Self?]) -> Int? {
        guard let day = kept.day, let index = rows.firstIndex(where: { $0?.day == day }) else { return nil }
        if rows[index]?.holds(kept) == true { return index }
        let next = index + 1
        guard next < rows.count, let cut = rows[next], cut.day == nil, cut.holds(kept) else { return nil }
        return next
    }

    public static func decode(_ frame: ReceivedFrame, version: WalnutVersion) throws -> Self {
        let bytes = try payload(frame, object: WalnutReadRequest.dailyStatistics.rawValue, minimum: 12)
        let stamp = Array(bytes[8...10])
        let day: Date?
        if stamp == [0, 0, 0] {
            day = nil
        } else {
            let digits = stamp.map { ($0 >> 4) * 10 + ($0 & 0x0F) }
            let usesDigits = version.protocolMinor == 10 &&
                stamp.allSatisfy { $0 >> 4 <= 9 && $0 & 0x0F <= 9 } &&
                (1...12).contains(digits[1]) && (1...31).contains(digits[2])
            let clock = try WalnutPumpClock.decode((usesDigits ? digits : stamp) + [0, 0, 0], offset: 0)
            day = clock.date(in: TimeZone(secondsFromGMT: 0)!)
        }
        return Self(index: Int(bytes[1]), day: day, bolusSteps: u16(bytes, 2),
                    basalSteps: u16(bytes, 4), tempBasalSteps: u16(bytes, 6))
    }
}

public struct WalnutStatusV2: Equatable, Codable, Sendable {
    public let activeInsulinUnits: Double, batteryVolts: Double
    public static func decode(_ frame: ReceivedFrame) throws -> Self {
        let p = try payload(frame, object: 0x0C, minimum: 6)
        return Self(activeInsulinUnits: Double(u16(p,2)) / 40, batteryVolts: Double(p[5]) * 0.01)
    }
}
public struct WalnutBasalProfile: Equatable, Codable, Sendable {
    public let index: Int, rates: [Double]
    public var dailyUnits: Double { rates.reduce(0,+) * 0.5 }
    public static func decode(_ frame: ReceivedFrame) throws -> Self {
        let p = try payload(frame, object: 0x08, minimum: 98)
        return Self(index: Int(p[1]), rates: (0..<48).map { Double(u16(p,2 + $0 * 2)) / 40 })
    }
}
public struct WalnutBolusRecord: Equatable, Codable, Sendable {
    public let index: Int, pumpClock: WalnutPumpClock
    public let requestedUnits: Double, deliveredUnits: Double, extendedRequestedUnits: Double, extendedDeliveredUnits: Double
    private var persistedBroken: Bool?
    public var repeatedBroken: Bool { persistedBroken == true }
    private var identityBytes: Data?
    public var journalIdentity: Data {
        if let identityBytes { return identityBytes }
        var bytes = Array(pumpClock.rawStamp.prefix(5))
        for value in [requestedUnits, deliveredUnits, extendedRequestedUnits, extendedDeliveredUnits] {
            let steps = UInt16((value * 40).rounded())
            bytes.append(UInt8(truncatingIfNeeded: steps))
            bytes.append(UInt8(steps >> 8))
        }
        return Data(bytes)
    }
    public func placed(at wall: Date, deliveredSteps: Int) throws -> Self {
        guard repeatedBroken, (0...65535).contains(deliveredSteps) else { throw WalnutProtocolError.invalidMode }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: wall)
        guard let year = parts.year, (2000...2255).contains(year), let month = parts.month, let day = parts.day,
              let hour = parts.hour, let minute = parts.minute else { throw WalnutProtocolError.invalidDate }
        let clock = WalnutPumpClock(year: year, month: month, day: day, hour: hour, minute: minute, second: 0)
        // The daily field cannot separate ordinary and extended delivery.
        guard extendedRequestedUnits == 0 && extendedDeliveredUnits == 0 else { throw WalnutProtocolError.invalidMode }
        let actual = Double(deliveredSteps) / 40
        return Self(index: index, pumpClock: clock, requestedUnits: max(requestedUnits, actual), deliveredUnits: actual,
            extendedRequestedUnits: 0, extendedDeliveredUnits: 0, persistedBroken: true, identityBytes: journalIdentity)
    }

    public static func decode(_ frame: ReceivedFrame) throws -> Self {
        try decode(frame, retainingBroken: false)
    }
    fileprivate static func decode(_ frame: ReceivedFrame, retainingBroken: Bool) throws -> Self {
        let object: UInt8 = frame.payload.first == 0x01 ? 0x01 : 0x21
        let p = try payload(frame, object: object, minimum: 16)
        let clock: WalnutPumpClock
        if let valid = try? WalnutPumpClock.decode(p, offset: 2) { clock = valid }
        else if retainingBroken {
            clock = WalnutPumpClock(year: 2000 + Int(p[2]), month: Int(p[3]), day: Int(p[4]),
                hour: Int(p[5]), minute: Int(p[6]), second: Int(p[7]))
        } else { throw WalnutProtocolError.invalidDate }
        return Self(index: Int(p[1]), pumpClock: clock,
                    requestedUnits: Double(u16(p,8)) / 40, deliveredUnits: Double(u16(p,10)) / 40,
                    extendedRequestedUnits: Double(u16(p,12)) / 40, extendedDeliveredUnits: Double(u16(p,14)) / 40,
                    persistedBroken: retainingBroken ? true : nil, identityBytes: Data(p[2..<7] + p[8...]))
    }
}
/// Three physical answers to one read of the bolus journal. A hole cannot
/// supply another answer's missing position. Only semantically bad rows of
/// otherwise complete, mutually consistent answers can be replaced.
public struct WalnutJournalReads {
    private var attempts = 0
    private var earlier = [[ReceivedFrame]]()
    public init() {}

    public mutating func boluses(_ answer: WalnutReadCollector) throws -> [WalnutBolusRecord]? {
        guard let result = try inspect(answer, sound: { $0.map { Self.sound($0) != nil } }) else { return nil }
        return try result.frames.enumerated().map { i, frame in
            try WalnutBolusRecord.decode(frame, retainingBroken: result.broken.contains(i))
        }
    }

    public mutating func daily(_ answer: WalnutReadCollector, version: WalnutVersion, kept: [WalnutDailyStatistics],
                               all: Bool) throws -> (days: [WalnutDailyStatistics], repeatedBroken: Bool)? {
        let sound: ([ReceivedFrame]) -> [Bool] = { frames in
            let rows = frames.map { try? WalnutDailyStatistics.decode($0, version: version) }
            let keptTop = kept.first
            let bound = keptTop.flatMap { WalnutDailyStatistics.indexOfKept($0, in: rows) }
            return rows.enumerated().map { i, row in
                guard let row else { return false }
                if let bound, i > bound {
                    let position = i - bound
                    return !all || position >= kept.count || Self.sameDay(row, kept[position])
                }
                if i == bound, let top = keptTop, row.day == nil || Self.sameDay(row, top) { return true }
                let opensDay = bound.map { i < $0 } == true &&
                    keptTop?.day.flatMap { previous in row.day.map { $0 > previous } } == true
                return row.day != nil && (opensDay || row.totalSteps > 0) &&
                    Array(frames[i].payload[8...10]) != [1, 1, 1]
            }
        }
        guard let result = try inspect(answer, sound: sound) else { return nil }
        var rows = try result.frames.map { try WalnutDailyStatistics.decode($0, version: version) }
        if !all, let top = kept.first, let bound = WalnutDailyStatistics.indexOfKept(top, in: rows) {
            for i in rows.indices where i > bound && i - bound < kept.count {
                let old = kept[i - bound]
                rows[i] = WalnutDailyStatistics(index: i, day: old.day, bolusSteps: old.bolusSteps,
                    basalSteps: old.basalSteps, tempBasalSteps: old.tempBasalSteps)
            }
        }
        return (rows, !result.broken.isEmpty)
    }

    private static func sameDay(_ a: WalnutDailyStatistics, _ b: WalnutDailyStatistics) -> Bool {
        a.day == b.day && a.bolusSteps == b.bolusSteps && a.basalSteps == b.basalSteps && a.tempBasalSteps == b.tempBasalSteps
    }

    private mutating func inspect(_ answer: WalnutReadCollector, sound: ([ReceivedFrame]) -> [Bool])
        throws -> (frames: [ReceivedFrame], broken: Set<Int>)? {
        attempts += 1
        let frames: [ReceivedFrame]
        if answer.request.isWholeHistory && answer.frames.count > 256 {
            frames = answer.frames
        } else {
            frames = answer.frames.sorted { $0.payload[1] < $1.payload[1] }
        }
        guard !answer.isPartial else {
            if attempts >= 3 { throw WalnutProtocolError.truncated }
            return nil
        }
        let good = sound(frames)
        let broken = Set(good.indices.filter { !good[$0] })
        if broken.isEmpty { return (frames, []) }
        var pending = broken, patched = frames
        for older in earlier where older.count == frames.count {
            let previous = sound(older)
            guard frames.indices.allSatisfy({ i in
                older[i].recordCount == frames[i].recordCount && (!previous[i] || !good[i] || older[i] == frames[i])
            }) else { continue }
            for i in pending where previous[i] { patched[i] = older[i]; pending.remove(i) }
        }
        if pending.isEmpty { return (patched, []) }
        earlier.append(frames)
        guard attempts >= 3 else { return nil }
        guard earlier.count == 3, earlier.allSatisfy({ $0 == frames }) else { throw WalnutProtocolError.invalidDate }
        return (frames, broken)
    }

    private static func sound(_ frame: ReceivedFrame) -> WalnutBolusRecord? {
        guard let row = try? WalnutBolusRecord.decode(frame),
              row.deliveredUnits + row.extendedDeliveredUnits > 0,
              row.deliveredUnits <= row.requestedUnits, row.extendedDeliveredUnits <= row.extendedRequestedUnits else { return nil }
        return row
    }
}

public struct WalnutTempBasalRecord: Equatable, Codable, Sendable {
    public let index: Int, pumpClock: WalnutPumpClock
    public let rate: Double?, percent: Int?, durationMinutes: Int, deliveredUnits: Double
    public static func decode(_ frame: ReceivedFrame) throws -> Self {
        let p = try payload(frame, object: 0x27, minimum: 16)
        let mode = u16(p,8)
        guard mode == 0 || mode == 1 else { throw WalnutProtocolError.invalidMode }
        let amount = u16(p,12)
        return Self(index: Int(p[1]), pumpClock: try WalnutPumpClock.decode(p, offset: 2),
                    rate: mode == 1 ? Double(amount) / 40 : nil, percent: mode == 0 ? amount : nil,
                    durationMinutes: u16(p,10) * 15, deliveredUnits: Double(u16(p,14)) / 40)
    }
}

/// Collects one request only. Index is an answer position, never an insulin-event identifier.
public struct WalnutReadCollector {
    public let request: WalnutReadRequest
    public private(set) var frames: [ReceivedFrame] = []
    public private(set) var declaredCount = 0
    public private(set) var ended = false
    public private(set) var receivedEndMarker = false
    public init(request: WalnutReadRequest) { self.request = request }
    @discardableResult public mutating func accept(_ frame: ReceivedFrame) -> Bool {
        guard frame.type == 0xAA, frame.commandID == 0xA3, frame.payload.first == request.rawValue, frame.payload.count >= 2 else { return false }
        declaredCount = max(declaredCount, Int(frame.recordCount))
        // Empty responses may contain only type/index, or the four-byte history marker
        // type/index/FF/FF. Neither is a dose record. In particular, a pump with no
        // temporary basal history must not be reported as having a partial record.
        let isShortEndMarker = frame.payload.count == 2
        let isHistoryEndMarker = frame.recordCount == 0 && frame.payload.count == 4 &&
            frame.payload[1] == 0 && frame.payload[2] == 0xFF && frame.payload[3] == 0xFF
        if request.isSeries && (isShortEndMarker || isHistoryEndMarker) {
            ended = true; receivedEndMarker = true; return true
        }
        if !request.isSeries { frames = [frame]; ended = true; return true }
        if let index = frame.payload.dropFirst().first {
            if let existing = frames.firstIndex(where: { request.isWholeHistory ? $0.payload == frame.payload : $0.payload.dropFirst().first == index }) {
                frames[existing] = frame
            } else if frames.count < request.maximumRecords {
                frames.append(frame)
            }
        }
        if frames.count >= request.maximumRecords ||
            (declaredCount > 0 && frames.count >= declaredCount &&
             !(request.isWholeHistory && declaredCount == Int(UInt8.max))) { ended = true }
        return true
    }
    public var quietInterval: TimeInterval { ended ? 0.2 : 0.5 }
    public func quietIntervalWhenReady(hasPendingBytes: Bool) -> TimeInterval? {
        guard request.isSeries, !hasPendingBytes, ended || !frames.isEmpty else { return nil }
        return quietInterval
    }
    public var isPartial: Bool {
        // The short reads announce the number of records on the pump, not the number
        // in this response. Both ATC3 windows contain at most ten records.
        guard request.isSeries else { return false }
        let wholeWrap = request.isWholeHistory && receivedEndMarker && frames.count > Int(UInt8.max)
        let count = wholeWrap ? frames.count : (declaredCount > 0 ? declaredCount : frames.count)
        let expected = request.usesLatestWindow ? min(count, request.maximumRecords) : count
        if request.isWholeHistory && expected > 256 {
            let sequential = frames.count == expected &&
                frames.enumerated().allSatisfy { ($0.offset & 0xFF) == Int($0.element.payload[1]) }
            return !ended || (declaredCount == 0 && !receivedEndMarker) || !sequential
        }
        let positions = Set(frames.map { Int($0.payload[1]) })
        return !ended || (declaredCount == 0 && !receivedEndMarker) ||
            frames.count != expected || positions != Set(0..<expected)
    }
}

/// atc3 Atc3Exchange recognizes an eight-byte A5 frame (declared length six).
/// The object byte is the configured period in minutes, not a fixed heartbeat opcode.
public struct WalnutHeartbeat: Equatable, Sendable {
    public let periodMinutes: UInt8
    public static func decode(_ frame: ReceivedFrame) -> Self? {
        guard frame.type == 0xAA, frame.commandID == 0xA5, frame.payload.count == 2 else { return nil }
        return Self(periodMinutes: frame.payload[0])
    }
}
