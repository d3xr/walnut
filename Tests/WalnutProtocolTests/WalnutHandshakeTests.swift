// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import XCTest
@testable import WalnutProtocol

final class WalnutHandshakeTests: XCTestCase {
    func testProtectedPumpEnablesAuthBeforePasswordAndDataBeforeReads() throws {
        var handshake = WalnutHandshake()
        XCTAssertEqual(try handshake.begin(authenticationRequired: true, passwordAvailable: true), .subscribeAuthentication)
        XCTAssertEqual(handshake.state, .waitingAuthenticationNotification)
        XCTAssertEqual(try handshake.authenticationNotificationEnabled(), .sendPassword)
        XCTAssertEqual(handshake.state, .waitingPasswordReply)
        XCTAssertEqual(try handshake.authenticationReply([0]), .subscribeData)
        XCTAssertEqual(handshake.state, .waitingDataNotification)
        XCTAssertEqual(try handshake.dataNotificationEnabled(), .read)
        XCTAssertEqual(handshake.state, .ready)
    }

    func testLegacyPumpDoesNotSendPasswordEvenWhenOneWasSaved() throws {
        for passwordAvailable in [false, true] {
            var handshake = WalnutHandshake()
            XCTAssertEqual(try handshake.begin(authenticationRequired: false, passwordAvailable: passwordAvailable), .subscribeData)
            XCTAssertEqual(try handshake.dataNotificationEnabled(), .read)
        }
    }

    func testMissingPasswordStopsProtectedSessionBeforeAnyDataSubscription() {
        var handshake = WalnutHandshake()
        XCTAssertThrowsError(try handshake.begin(authenticationRequired: true, passwordAvailable: false)) { error in
            XCTAssertEqual(error as? WalnutProtocolError, .passwordRequired)
        }
        XCTAssertEqual(handshake.state, .failed)
        XCTAssertThrowsError(try handshake.dataNotificationEnabled())
    }

    func testEmptyAndRejectedAuthRepliesCannotEnableDataReads() throws {
        for reply: [UInt8] in [[], [1], [0xFF], [0xAA,0]] {
            var handshake = WalnutHandshake()
            _ = try handshake.begin(authenticationRequired: true, passwordAvailable: true)
            _ = try handshake.authenticationNotificationEnabled()
            XCTAssertThrowsError(try handshake.authenticationReply(reply)) { error in
                XCTAssertEqual(error as? WalnutProtocolError, .passwordRejected)
            }
            XCTAssertEqual(handshake.state, .failed)
            XCTAssertThrowsError(try handshake.dataNotificationEnabled())
        }
    }

    func testAuthAcceptanceBeforeSubscriptionIsNotTrusted() throws {
        var handshake = WalnutHandshake()
        _ = try handshake.begin(authenticationRequired: true, passwordAvailable: true)
        XCTAssertThrowsError(try handshake.authenticationReply([0])) { error in
            XCTAssertEqual(error as? WalnutProtocolError, .handshakeOrder)
        }
        XCTAssertEqual(handshake.state, .failed)
    }

    func testDataNotificationCannotSkipAuthAcceptance() throws {
        var handshake = WalnutHandshake()
        _ = try handshake.begin(authenticationRequired: true, passwordAvailable: true)
        _ = try handshake.authenticationNotificationEnabled()
        XCTAssertThrowsError(try handshake.dataNotificationEnabled())
        XCTAssertEqual(handshake.state, .failed)
    }

    func testDuplicateNotificationCannotResendPasswordOrStartSecondRead() throws {
        var protected = WalnutHandshake()
        _ = try protected.begin(authenticationRequired: true, passwordAvailable: true)
        _ = try protected.authenticationNotificationEnabled()
        XCTAssertThrowsError(try protected.authenticationNotificationEnabled())

        var legacy = WalnutHandshake()
        _ = try legacy.begin(authenticationRequired: false, passwordAvailable: false)
        _ = try legacy.dataNotificationEnabled()
        XCTAssertThrowsError(try legacy.dataNotificationEnabled())
    }

    func testASecondConnectionStartsAuthenticationAgain() throws {
        var first = WalnutHandshake()
        _ = try first.begin(authenticationRequired: true, passwordAvailable: true)
        _ = try first.authenticationNotificationEnabled()
        _ = try first.authenticationReply([0])
        _ = try first.dataNotificationEnabled()
        var reconnected = WalnutHandshake()
        XCTAssertEqual(try reconnected.begin(authenticationRequired: true, passwordAvailable: true), .subscribeAuthentication)
        XCTAssertEqual(reconnected.state, .waitingAuthenticationNotification)
    }
}
