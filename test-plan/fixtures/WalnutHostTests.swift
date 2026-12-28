// SPDX-License-Identifier: MIT
// Modified for Walnut on 2026-11-11; original provenance is in THIRD_PARTY_NOTICES.md.
import XCTest
import Combine
import CoreData
import HealthKit
import Swinject
import UIKit
import WalnutLoopKitAdapter
import WalnutProtocol
import WalnutState
import LoopKit
import LoopKitUI
import TrioPlusCGMCore
import XDripDrivers
@testable import Trio

final class WalnutHostTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        // The isolated app skips normal launch. Some Trio services also use the shared in-memory store.
        try await CoreDataStack.shared.initializeStack()
    }

    func testCatalogRestoresNativeManagerAndKeepsExistingAliases() throws {
        let entry = try XCTUnwrap(DeviceCatalog.pumpEntry(forPersistedIdentifier: WalnutPumpManager.pluginIdentifier))
        XCTAssertTrue(entry.manager == WalnutPumpManager.self)
        XCTAssertEqual(entry.manufacturer, .walnut)
        // WalnutPumpHistory maps a reservoir refill to a LoopKit rewind.
        XCTAssertTrue(entry.reportsRewindEvents)
        XCTAssertEqual(entry.id, WalnutPumpManager.pluginIdentifier)
        XCTAssertNil(DeviceCatalog.pumpEntry(forPersistedIdentifier: ["org", "d3xr", "apex.lab.v1"].joined(separator: ".")))
        XCTAssertEqual(DeviceCatalog.pumpEntry(forPersistedIdentifier: "Omnipod-DASH")?.name, "Omnipod")
        XCTAssertEqual(DeviceCatalog.pumpEntry(forPersistedIdentifier: "Minimed500")?.name, "MiniMed")
        let manager = WalnutPumpManager()
        try manager.configure(serialNumber: "00000000", password: nil)
        let restored = try XCTUnwrap(entry.manager.init(rawState: manager.rawState))
        XCTAssertTrue(restored is WalnutPumpManager)
        XCTAssertNil(restored.lastSync)
        let oldEntry = try XCTUnwrap(DeviceCatalog.pumpEntry(forPersistedIdentifier: ["org", "d3xr", "apex.native.v1"].joined(separator: ".")))
        XCTAssertTrue(oldEntry.manager == WalnutPumpManager.self)
        var oldState = manager.rawState
        oldState["managerIdentifier"] = ["org", "d3xr", "apex.native.v1"].joined(separator: ".")
        let migrated = try XCTUnwrap(oldEntry.manager.init(rawState: oldState))
        XCTAssertEqual(migrated.rawState["managerIdentifier"] as? String, ["org", "d3xr", "walnut.native.v1"].joined(separator: "."))
    }
}
