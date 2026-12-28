// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import WalnutProtocol
import Foundation

public enum WalnutCommandObservation: Equatable {
    case accepted
    case progress(deliveredUnits: Double, extended: Bool)
    case completed(deliveredUnits: Double)
}
public struct WalnutCommandResult {
    public let command: WalnutCommand
    public let snapshot: WalnutReadResult?
    public let wasSent: Bool
    public let accepted: Bool
    /// Last bolus amount observed in a control progress/completion reply, including cancellation.
    /// nil means no such observation, not zero delivery. Final delivery still requires history reconciliation.
    public let deliveredUnits: Double?
    public init(command: WalnutCommand, snapshot: WalnutReadResult?, wasSent: Bool, accepted: Bool, deliveredUnits: Double? = nil) {
        self.command = command; self.snapshot = snapshot; self.wasSent = wasSent
        self.accepted = accepted; self.deliveredUnits = deliveredUnits
    }
}
public struct WalnutCommandFailure: Error, LocalizedError {
    public enum Kind: Equatable { case notSent, rejected, unknown }
    public let kind: Kind
    public let underlyingError: Error
    public let wasSent: Bool
    public init(kind: Kind, underlyingError: Error, wasSent: Bool) {
        self.kind = kind; self.underlyingError = underlyingError; self.wasSent = wasSent
    }
    public var errorDescription: String? {
        switch kind {
        case .notSent: return underlyingError.localizedDescription
        case .rejected: return WalnutLocalized("Помпа отклонила команду. Проверь блокировку и состояние помпы.")
        case .unknown: return WalnutLocalized("Ответ на отправленную команду потерян. Проверяем журнал помпы.")
        }
    }
}
public protocol WalnutPumpTransport: WalnutReadTransport {
    /// beforeWrite runs synchronously before the first byte; writeCompleted runs after the last write.
    /// Both are durable-journal boundaries on the BLE queue. A mutation is never automatically retried.
    func execute(serialNumber: String, password: String?, command: WalnutCommand,
                 beforeWrite: @escaping () throws -> Void,
                 writeCompleted: @escaping () throws -> Void,
                 event: @escaping (WalnutCommandObservation) -> Void,
                 completion: @escaping (Result<WalnutCommandResult, Error>) -> Void)
}

/// Optional real BLE heartbeat support. Callbacks originate only from CRC-checked pump notifications.
/// nil disables the retained subscription. It does not change delivery or send a zero-period command.
public protocol WalnutHeartbeatTransport: AnyObject {
    func configureHeartbeat(serialNumber: String, minutes: Int?,
                            passwordProvider: @escaping () throws -> String?,
                            heartbeat: @escaping (Date) -> Void,
                            error: @escaping (Error) -> Void)
}

/// Fresh pump facts are validated synchronously before the durable transmission boundary.
/// The validator may reconcile external actions and refuse an obsolete dosing decision.
public protocol WalnutPreflightTransport: WalnutPumpTransport {
    func execute(serialNumber: String, password: String?, command: WalnutCommand,
                 validatePreflight: @escaping (WalnutReadResult) throws -> Void,
                 beforeWrite: @escaping () throws -> Void,
                 writeCompleted: @escaping () throws -> Void,
                 event: @escaping (WalnutCommandObservation) -> Void,
                 completion: @escaping (Result<WalnutCommandResult, Error>) -> Void)
}
