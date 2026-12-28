// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import WalnutProtocol
import WalnutState
import Foundation
import Security

/// Reported progress for the UI and local connection-stage guards.
/// Delivery certainty and restart recovery are tracked by persisted PumpOperation phases and evidence;
/// reaching complete here does not confirm a delivered dose.
public enum WalnutConnectionState: Equatable {
    case idle, scanning, connecting, discovering, authenticating, reading(WalnutReadRequest), sending(WalnutCommand), delivering(Double), complete
    /// Fixed labels for system diagnostics: never include associated values or localized descriptions.
    var traceCategory: String {
        switch self {
        case .idle: return "idle"
        case .scanning: return "scanning"
        case .connecting: return "connecting"
        case .discovering: return "discovering"
        case .authenticating: return "authenticating"
        case .reading: return "reading"
        case .sending: return "sending"
        case .delivering: return "delivering"
        case .complete: return "complete"
        }
    }
    public var title: String {
        switch self {
        case .idle: return WalnutLocalized("Не подключена")
        case .scanning: return WalnutLocalized("Поиск помпы")
        case .connecting: return WalnutLocalized("Подключение")
        case .discovering: return WalnutLocalized("Проверка Bluetooth")
        case .authenticating: return WalnutLocalized("Проверка B/P")
        case .reading(let request):
            switch request {
            case .version: return WalnutLocalized("Чтение версии")
            case .status: return WalnutLocalized("Чтение состояния")
            case .statusV2: return WalnutLocalized("Чтение батарейки")
            case .dailyStatistics: return WalnutLocalized("Чтение суточных счётчиков")
            case .profiles: return WalnutLocalized("Чтение профилей")
            case .boluses: return WalnutLocalized("Чтение болюсов")
            case .tempBasals: return WalnutLocalized("Чтение временного базала")
            case .fullBoluses: return WalnutLocalized("Чтение полной истории болюсов")
            case .activeTempBasal: return WalnutLocalized("Чтение текущего временного базала")
            case .finishedTempBasal: return WalnutLocalized("Чтение завершённого временного базала")
            case .alarms: return WalnutLocalized("Чтение тревог")
            case .refills: return WalnutLocalized("Чтение заполнений")
            }
        case .sending(let command): return command.title
        case .delivering: return WalnutLocalized("Подача болюса")
        case .complete: return WalnutLocalized("Данные обновлены")
        }
    }
}

public enum WalnutConnectionError: Error, LocalizedError {
    case busy, cancelled, bluetoothUnavailable, bluetoothDenied, notFound, disconnected, missingServices
    case passwordRequired, passwordRejected, timeout(String), unsupportedVersion(String), readFailed(String), keychain(OSStatus)
    case notRead, commandRejected, noActiveBolus, readbackMismatch, bolusCancelledBeforeWrite, cancellationAwaitingBolusReply
    public var errorDescription: String? {
        switch self {
        case .busy: return WalnutLocalized("Помпа выполняет другую команду.")
        case .cancelled: return WalnutLocalized("Соединение прервано.")
        case .bluetoothUnavailable: return WalnutLocalized("Включи Bluetooth на iPhone.")
        case .bluetoothDenied: return WalnutLocalized("Разреши Bluetooth для Trio в настройках iPhone.")
        case .notFound: return WalnutLocalized("Помпа не найдена. Проверь серийный номер, Bluetooth помпы и расстояние до iPhone.")
        case .disconnected: return WalnutLocalized("Соединение с помпой потеряно.")
        case .missingServices: return WalnutLocalized("Помпа не предоставила необходимые службы Bluetooth.")
        case .passwordRequired: return WalnutLocalized("Помпа запросила B/P. Введи её текущий шестизначный пароль.")
        case .passwordRejected: return WalnutLocalized("Помпа отклонила B/P. Проверь пароль в меню помпы.")
        case .timeout(let stage): return WalnutLocalized("Помпа не ответила: \(stage). Повтори подключение.")
        case .unsupportedVersion(let version): return WalnutLocalized("Формат протокола \(version) не поддерживается этим модулем.")
        case .readFailed(let detail): return WalnutLocalized("Не удалось прочитать помпу: \(detail)")
        case .keychain: return WalnutLocalized("Не удалось сохранить B/P в связке ключей iPhone.")
        case .commandRejected: return WalnutLocalized("Помпа отклонила команду.")
        case .noActiveBolus: return WalnutLocalized("Нет активной сессии болюса.")
        case .bolusCancelledBeforeWrite: return WalnutLocalized("Болюс отменён до отправки на помпу.")
        case .cancellationAwaitingBolusReply: return WalnutLocalized("Помпа не ответила на команду болюса. Остановка не отправлена. Повтори остановку или останови болюс на помпе.")
        case .readbackMismatch: return WalnutLocalized("Показания помпы не подтвердили изменение.")
        case .notRead: return WalnutLocalized("Сначала подключись и прочитай состояние помпы.")
        }
    }
}

// A failed status cross-check can still carry independently completed bolus history.
struct WalnutReadWithUnverifiedStatus: LocalizedError {
    let observation: WalnutReadResult
    let reason: Error

    var errorDescription: String? { reason.localizedDescription }
}



struct WalnutReadInterruption: Equatable, Codable {
    let request: UInt8?
    let stage: String
    let reason: String
    let frames: Int?
    let declared: Int?
    let hasIncompleteFrame: Bool
}

public struct WalnutReadResult: Equatable, Codable {
    public let version: WalnutVersion
    public let status: WalnutStatus
    public let statusV2: WalnutStatusV2?
    public let profiles: [WalnutBasalProfile]
    public let boluses: [WalnutBolusRecord]
    public let tempBasals: [WalnutTempBasalRecord]
    public let issues: [String]
    public let readAt: Date
    public let bolusRecordCount: Int
    public let tempBasalRecordCount: Int
    public let fullBoluses: [WalnutBolusRecord]?
    public let fullBolusRecordCount: Int?
    public let fullBolusHistoryComplete: Bool
    public let activeTempBasal: WalnutActiveTempBasal?
    public let finishedTempBasal: WalnutFinishedTempBasal?
    public let alarms: [WalnutAlarmRecord]
    public let refills: [WalnutRefillRecord]
    public let readRequestsCompleted: [UInt8]
    /// Requests this session planned to read: the full set for the pump's
    /// protocol version on a refresh, or the targeted preflight/postflight
    /// set after a command. Nil in snapshots written before this field existed.
    public let readRequestsPlanned: [UInt8]?
    /// A separate status read after the TBR history confirmed that no TBR is active.
    let inactiveTempBasalStatusConfirmedAt: Date?
    var quietBolusStatus = false
    var dailyCounterAnchor: PumpDailyCounterAnchor? = nil
    var interruptedRead: WalnutReadInterruption? = nil
    public init(version: WalnutVersion, status: WalnutStatus, statusV2: WalnutStatusV2? = nil,
                profiles: [WalnutBasalProfile] = [], boluses: [WalnutBolusRecord] = [],
                tempBasals: [WalnutTempBasalRecord] = [], issues: [String] = [], readAt: Date = Date(),
                bolusRecordCount: Int = 0, tempBasalRecordCount: Int = 0,
                fullBoluses: [WalnutBolusRecord]? = nil, fullBolusRecordCount: Int? = nil,
                fullBolusHistoryComplete: Bool = false, activeTempBasal: WalnutActiveTempBasal? = nil,
                finishedTempBasal: WalnutFinishedTempBasal? = nil, alarms: [WalnutAlarmRecord] = [],
                refills: [WalnutRefillRecord] = [], readRequestsCompleted: [UInt8] = [],
                readRequestsPlanned: [UInt8]? = nil,
                inactiveTempBasalStatusConfirmedAt: Date? = nil, dailyCounterAnchor: PumpDailyCounterAnchor? = nil) {
        self.dailyCounterAnchor = dailyCounterAnchor
        self.version = version; self.status = status; self.statusV2 = statusV2
        self.profiles = profiles; self.boluses = boluses; self.tempBasals = tempBasals
        self.issues = issues; self.readAt = readAt
        self.bolusRecordCount = bolusRecordCount; self.tempBasalRecordCount = tempBasalRecordCount
        self.fullBoluses = fullBoluses; self.fullBolusRecordCount = fullBolusRecordCount
        self.fullBolusHistoryComplete = fullBolusHistoryComplete
        self.activeTempBasal = activeTempBasal; self.finishedTempBasal = finishedTempBasal
        self.alarms = alarms; self.refills = refills; self.readRequestsCompleted = readRequestsCompleted
        self.readRequestsPlanned = readRequestsPlanned
        self.inactiveTempBasalStatusConfirmedAt = inactiveTempBasalStatusConfirmedAt
    }

    private enum CodingKeys: String, CodingKey {
        case version, status, statusV2, profiles, boluses, tempBasals, issues, readAt
        case bolusRecordCount, tempBasalRecordCount, fullBoluses, fullBolusRecordCount
        case fullBolusHistoryComplete, activeTempBasal, finishedTempBasal, alarms, refills, readRequestsCompleted
        case readRequestsPlanned, inactiveTempBasalStatusConfirmedAt, quietBolusStatus, dailyCounterAnchor, interruptedRead
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(WalnutVersion.self, forKey: .version)
        status = try values.decode(WalnutStatus.self, forKey: .status)
        statusV2 = try values.decodeIfPresent(WalnutStatusV2.self, forKey: .statusV2)
        profiles = try values.decode([WalnutBasalProfile].self, forKey: .profiles)
        boluses = try values.decode([WalnutBolusRecord].self, forKey: .boluses)
        tempBasals = try values.decode([WalnutTempBasalRecord].self, forKey: .tempBasals)
        issues = try values.decode([String].self, forKey: .issues)
        readAt = try values.decode(Date.self, forKey: .readAt)
        bolusRecordCount = try values.decode(Int.self, forKey: .bolusRecordCount)
        tempBasalRecordCount = try values.decode(Int.self, forKey: .tempBasalRecordCount)
        fullBoluses = try values.decodeIfPresent([WalnutBolusRecord].self, forKey: .fullBoluses)
        fullBolusRecordCount = try values.decodeIfPresent(Int.self, forKey: .fullBolusRecordCount)
        fullBolusHistoryComplete = try values.decodeIfPresent(Bool.self, forKey: .fullBolusHistoryComplete) ?? false
        activeTempBasal = try values.decodeIfPresent(WalnutActiveTempBasal.self, forKey: .activeTempBasal)
        finishedTempBasal = try values.decodeIfPresent(WalnutFinishedTempBasal.self, forKey: .finishedTempBasal)
        alarms = try values.decodeIfPresent([WalnutAlarmRecord].self, forKey: .alarms) ?? []
        refills = try values.decodeIfPresent([WalnutRefillRecord].self, forKey: .refills) ?? []
        readRequestsCompleted = try values.decodeIfPresent([UInt8].self, forKey: .readRequestsCompleted) ?? []
        readRequestsPlanned = try values.decodeIfPresent([UInt8].self, forKey: .readRequestsPlanned)
        quietBolusStatus = try values.decodeIfPresent(Bool.self, forKey: .quietBolusStatus) ?? false
        dailyCounterAnchor = try values.decodeIfPresent(PumpDailyCounterAnchor.self, forKey: .dailyCounterAnchor)
        interruptedRead = try values.decodeIfPresent(WalnutReadInterruption.self, forKey: .interruptedRead)
        inactiveTempBasalStatusConfirmedAt = try values.decodeIfPresent(Date.self, forKey: .inactiveTempBasalStatusConfirmedAt)
    }

    var confirmsInactiveTempBasal: Bool {
        guard !status.tempBasalActive, activeTempBasal == nil else { return false }
        if quietBolusStatus && interruptedRead == nil { return true }
        guard let confirmedAt = inactiveTempBasalStatusConfirmedAt else { return false }
        if let finishedTempBasal, ![1, 2, 3].contains(finishedTempBasal.resultCode) || finishedTempBasal.durationMinutes == 0 {
            return false
        }
        let duration = confirmedAt.timeIntervalSince(readAt)
        let completed = Set(readRequestsCompleted)
        return duration >= 0 && duration < 120 &&
            [WalnutReadRequest.status, .tempBasals, .finishedTempBasal].allSatisfy { completed.contains($0.rawValue) }
    }

    var missingDeliveryStateRequests: [WalnutReadRequest] {
        WalnutReadRequest.deliveryStateRequests.filter { request in
            if quietBolusStatus, let planned = readRequestsPlanned, !planned.contains(request.rawValue),
               [.profiles, .activeTempBasal, .boluses, .finishedTempBasal, .tempBasals].contains(request) { return false }
            return !(confirmsInactiveTempBasal && request == .activeTempBasal) && !readRequestsCompleted.contains(request.rawValue)
        }
    }
}

/// Read observations use main-queue callbacks; commands are exposed by WalnutPumpTransport.
public protocol WalnutReadTransport: AnyObject {
    func read(serialNumber: String, password: String?, progress: @escaping (WalnutConnectionState) -> Void,
              completion: @escaping (Result<WalnutReadResult, Error>) -> Void)
    func cancel()
}
public protocol WalnutCredentialStore: AnyObject {
    func password(for serialNumber: String) throws -> String?
    func save(password: String, for serialNumber: String) throws
    func deletePassword(for serialNumber: String) throws
}
public final class WalnutKeychainStore: WalnutCredentialStore {
    private let service: String
    public init(service: String = (Bundle.main.bundleIdentifier ?? WalnutPumpManager.legacyService) + ".apex-bp") { self.service = service }
    private func query(_ serial: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: serial, kSecAttrSynchronizable as String: false]
    }
    public func password(for serialNumber: String) throws -> String? {
        var q = query(serialNumber)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var data: CFTypeRef?
        let result = SecItemCopyMatching(q as CFDictionary, &data)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let bytes = data as? Data, let password = String(data: bytes, encoding: .utf8) else {
            throw WalnutConnectionError.keychain(result)
        }
        return password
    }
    public func save(password: String, for serialNumber: String) throws {
        _ = try WalnutAuthentication.payload(password: password)
        let fields: [String: Any] = [kSecValueData as String: Data(password.utf8),
                                   kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let result = SecItemUpdate(query(serialNumber) as CFDictionary, fields as CFDictionary)
        if result == errSecItemNotFound {
            let added = SecItemAdd(query(serialNumber).merging(fields) { _, new in new } as CFDictionary, nil)
            guard added == errSecSuccess else { throw WalnutConnectionError.keychain(added) }
        } else if result != errSecSuccess { throw WalnutConnectionError.keychain(result) }
    }
    public func deletePassword(for serialNumber: String) throws {
        let result = SecItemDelete(query(serialNumber) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw WalnutConnectionError.keychain(result) }
    }
}
