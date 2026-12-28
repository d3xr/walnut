// SPDX-License-Identifier: AGPL-3.0-only
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
// Swift adaptation (2026-11-10) of atc3 a09dc607db210e8745e7f6f331b4a8793236691a.
import Foundation

/// Ordering shared by the live Bluetooth connection and its tests. Authentication bytes are never framed.
public struct WalnutHandshake {
    public enum Action: Equatable { case subscribeAuthentication, sendPassword, subscribeData, read }
    public enum State: Equatable { case idle, waitingAuthenticationNotification, waitingPasswordReply, waitingDataNotification, ready, failed }
    public private(set) var state: State = .idle
    public init() {}
    public mutating func begin(authenticationRequired: Bool, passwordAvailable: Bool) throws -> Action {
        guard state == .idle else { state = .failed; throw WalnutProtocolError.handshakeOrder }
        if authenticationRequired {
            guard passwordAvailable else { state = .failed; throw WalnutProtocolError.passwordRequired }
            state = .waitingAuthenticationNotification
            return .subscribeAuthentication
        }
        state = .waitingDataNotification
        return .subscribeData
    }
    public mutating func authenticationNotificationEnabled() throws -> Action {
        guard state == .waitingAuthenticationNotification else { state = .failed; throw WalnutProtocolError.handshakeOrder }
        state = .waitingPasswordReply
        return .sendPassword
    }
    public mutating func authenticationReply(_ bytes: [UInt8]) throws -> Action {
        guard state == .waitingPasswordReply else { state = .failed; throw WalnutProtocolError.handshakeOrder }
        guard bytes.first == 0 else { state = .failed; throw WalnutProtocolError.passwordRejected }
        state = .waitingDataNotification
        return .subscribeData
    }
    public mutating func dataNotificationEnabled() throws -> Action {
        guard state == .waitingDataNotification else { state = .failed; throw WalnutProtocolError.handshakeOrder }
        state = .ready
        return .read
    }
}
