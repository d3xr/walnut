// SPDX-License-Identifier: AGPL-3.0-only
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
// Swift adaptation (2026-11-10) of atc3 a09dc607db210e8745e7f6f331b4a8793236691a.
// Includes MIT-derived material: Copyright (c) 2026 Yang Li; see Licenses/ApexKit-MIT.txt.
import Foundation

// Control formats: ApexKit 80fc0171 (MIT) and atc3 a09dc607 (AGPL-3.0).
// Numeric validation is applied before conversion; no dose rounding or implicit settings writes.
public enum WalnutCommandError: Error, Equatable, LocalizedError {
    case invalidAmount, unsupportedStep, invalidDuration, invalidProfile, invalidClock, invalidHeartbeat, invalidSettings
    public var errorDescription: String? {
        switch self {
        case .invalidAmount: return WalnutLocalized("Количество выходит за диапазон команды помпы.")
        case .unsupportedStep: return WalnutLocalized("Помпа принимает значения с шагом 0,025 ЕД.")
        case .invalidDuration: return WalnutLocalized("Длительность должна быть кратна 15 минутам: от 15 до 3825 минут.")
        case .invalidProfile: return WalnutLocalized("Нужны 48 получасовых значений и номер профиля от 1 до 8.")
        case .invalidClock: return WalnutLocalized("Не удалось передать дату и время помпе.")
        case .invalidHeartbeat: return WalnutLocalized("Интервал Bluetooth должен быть от 0 до 255 минут.")
        case .invalidSettings: return WalnutLocalized("Блок настроек помпы должен содержать 16 байт.")
        }
    }
}

public enum WalnutCommand: Equatable, Sendable {
    case bolus(units: Double)
    case cancelBolus
    case tempBasal(unitsPerHour: Double, duration: TimeInterval)
    case cancelTempBasal
    case suspend, resume
    case writeProfile(rates: [Double])
    case selectProfile(index: Int)
    case clock(date: Date, timeZone: TimeZone)
    case heartbeat(minutes: Int)
    case settings(payload: [UInt8])

    public var preflightRequests: [WalnutReadRequest] {
        switch self {
        case .bolus, .resume:
            return [.version, .status, .profiles, .boluses, .activeTempBasal, .finishedTempBasal, .tempBasals]
        case .tempBasal(_, let duration) where duration > 0:
            return [.version, .status, .profiles, .boluses, .activeTempBasal, .finishedTempBasal, .tempBasals]
        case .cancelTempBasal, .tempBasal:
            return [.version, .status, .activeTempBasal]
        case .clock:
            return [.version, .status, .boluses, .activeTempBasal]
        default:
            return [.version, .status]
        }
    }
    public var isBolus: Bool { if case .bolus = self { return true }; return false }
    public var isCancelBolus: Bool { if case .cancelBolus = self { return true }; return false }
    public var title: String {
        switch self {
        case .bolus: return WalnutLocalized("Болюс")
        case .cancelBolus: return WalnutLocalized("Остановка болюса")
        case .tempBasal: return WalnutLocalized("Временный базал")
        case .cancelTempBasal: return WalnutLocalized("Отмена временного базала")
        case .suspend: return WalnutLocalized("Остановка подачи")
        case .resume: return WalnutLocalized("Возобновление подачи")
        case .writeProfile: return WalnutLocalized("Запись профиля")
        case .selectProfile: return WalnutLocalized("Выбор профиля")
        case .clock: return WalnutLocalized("Синхронизация часов")
        case .heartbeat: return WalnutLocalized("Интервал Bluetooth")
        case .settings: return WalnutLocalized("Запись настроек")
        }
    }
    public static func rawAmount(_ amount: Double, allowZero: Bool = true) throws -> UInt16 {
        guard amount.isFinite, amount >= 0, (allowZero || amount > 0), amount <= Double(UInt16.max) / 40 else {
            throw WalnutCommandError.invalidAmount
        }
        let raw = amount * 40
        guard abs(raw - raw.rounded()) < 0.000001 else { throw WalnutCommandError.unsupportedStep }
        return UInt16(raw.rounded())
    }
    public func packet(serialNumber: String) throws -> Data {
        guard WalnutReadRequest.validSerial(serialNumber) else { throw WalnutProtocolError.invalidSerial }
        var group: UInt8 = 0x35, opcode: UInt8, payload: [UInt8]
        switch self {
        case .bolus(let units):
            opcode = 0x12; payload = Self.bytes(try Self.rawAmount(units, allowZero: false)) + [0]
        case .cancelBolus:
            group = 0x55; opcode = 0x02; payload = [0, 0]
        case .tempBasal(let rate, let duration):
            let raw = try Self.rawAmount(rate)
            guard duration.isFinite, duration >= 0 else { throw WalnutCommandError.invalidDuration }
            if duration == 0 { opcode = 0x05; payload = [] }
            else {
                let quarters = duration / 900
                guard quarters >= 1, quarters <= 255, quarters == quarters.rounded() else { throw WalnutCommandError.invalidDuration }
                opcode = 0x02; payload = [1, UInt8(quarters)] + Self.bytes(raw)
            }
        case .cancelTempBasal: opcode = 0x05; payload = []
        case .suspend: opcode = 0x21; payload = [1]
        case .resume: opcode = 0x21; payload = [0]
        case .writeProfile(let rates):
            guard rates.count == 48 else { throw WalnutCommandError.invalidProfile }
            opcode = 0x00; payload = try rates.flatMap { Self.bytes(try Self.rawAmount($0)) }
        case .selectProfile(let index):
            guard (0...7).contains(index) else { throw WalnutCommandError.invalidProfile }
            opcode = 0x04; payload = [UInt8(index)]
        case .clock(let date, let timeZone):
            guard date.timeIntervalSince1970.isFinite else { throw WalnutCommandError.invalidClock }
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
            let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            guard let year = c.year, (2000...2255).contains(year), let month = c.month, let day = c.day,
                  let hour = c.hour, let minute = c.minute, let second = c.second else { throw WalnutCommandError.invalidClock }
            opcode = 0x31; payload = [UInt8(year - 2000), UInt8(month), UInt8(day), UInt8(hour), UInt8(minute), UInt8(second)]
        case .heartbeat(let minutes):
            guard (0...255).contains(minutes) else { throw WalnutCommandError.invalidHeartbeat }
            opcode = 0x33; payload = [UInt8(minutes), 0]
        case .settings(let bytes):
            guard bytes.count == 16 else { throw WalnutCommandError.invalidSettings }
            opcode = 0x32; payload = bytes
        }
        let length = 20 + payload.count
        var bytes = [group, UInt8(length & 0xFF), UInt8(length >> 8), 0xA1, opcode, 0xAA]
            + Array(("APEX" + serialNumber).utf8) + payload
        bytes += Self.bytes(ModbusCRC.checksum(bytes))
        return Data(bytes)
    }
    private static func bytes(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8)] }
}

public enum WalnutControlReply: Equatable, Sendable {
    case accepted, rejected
    case progress(deliveredUnits: Double, extended: Bool)
    case completed(deliveredUnits: Double)
    public static func decode(_ frame: ReceivedFrame) throws -> Self {
        guard frame.type == 0xAA, frame.commandID == 0xA1 else { throw WalnutProtocolError.invalidMarker }
        guard let object = frame.payload.first else { throw WalnutProtocolError.truncated }
        switch object {
        case 0x55: return .accepted
        case 0xA5: return .rejected
        case 0xA0, 0xA1, 0xAA:
            guard frame.payload.count >= 4 else { throw WalnutProtocolError.truncated }
            let units = Double(Int(frame.payload[2]) | Int(frame.payload[3]) << 8) / 40
            return object == 0xAA ? .completed(deliveredUnits: units) : .progress(deliveredUnits: units, extended: object == 0xA1)
        default: throw WalnutProtocolError.wrongObject
        }
    }
}

/// The exact before-write boundary shared with the live GATT writer. A failed journal callback prevents
/// every transport write; an error after it returns is conservatively an uncertain transmission.
public final class WalnutTransmissionBoundary {
    public private(set) var wasSent = false
    public init() {}
    public func perform(beforeWrite: () throws -> Void, write: () throws -> Void) throws {
        guard !wasSent else { throw WalnutProtocolError.handshakeOrder }
        try beforeWrite()
        wasSent = true
        try write()
    }
}
