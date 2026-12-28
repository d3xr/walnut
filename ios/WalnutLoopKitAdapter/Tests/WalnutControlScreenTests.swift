// SPDX-License-Identifier: MIT
import WalnutProtocol
import Foundation
import UIKit
import XCTest
@testable import WalnutLoopKitAdapter

final class WalnutControlScreenTests: XCTestCase {
    @MainActor func testConnectedScreenShowsPumpControls() async throws { try await captureControls(language: "ru") }
    @MainActor func testEnglishControlScreen() async throws { try await captureControls(language: "en") }

    @MainActor private func captureControls(language: String) async throws {
        let previous = UserDefaults.standard.object(forKey: "AppleLanguages")
        UserDefaults.standard.set([language], forKey: "AppleLanguages")
        defer { UserDefaults.standard.set(previous, forKey: "AppleLanguages") }
        let rig = try await makeWalnutUIRig(onboarding: true)
        defer { rig.cleanup() }
        let controller = WalnutPumpViewController(manager: rig.manager, onboarding: false)
        let (window, original) = try makeWalnutUIWindow(controller)
        defer { window.isHidden = true; original?.makeKeyAndVisible() }
        let overview = try XCTUnwrap(controller.topViewController as? WalnutOverviewViewController)
        let table = try XCTUnwrap(overview.tableView)
        overview.render()
        table.layoutIfNeeded()
        window.layoutIfNeeded()
        try await drainMain()
        for identifier in ["walnut.overview.temp-basal", "walnut.overview.delivery",
                           "walnut.overview.connection", "walnut.overview.settings",
                           "walnut.overview.history", "walnut.overview.diagnostics"] {
            XCTAssertNotNil(overview.row(withID: identifier), identifier)
        }
        XCTAssertNil(overview.row(withID: "walnut.overview.deliver-bolus"))
        let controls = try XCTUnwrap(overview.sections.firstIndex(where: {
            $0.rows.contains { $0.id == "walnut.overview.temp-basal" }
        }))
        for (name, appearance) in [("light", UIUserInterfaceStyle.light), ("dark", .dark)] {
            window.overrideUserInterfaceStyle = appearance
            window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            try await drainMain()
            let actions = [("walnut.overview.temp-basal", WalnutLocalized("Временный базал")),
                           ("walnut.overview.delivery", WalnutLocalized("Остановить подачу"))]
            for (identifier, title) in actions {
                let row = try XCTUnwrap(overview.sections[controls].rows.firstIndex(where: { $0.id == identifier }))
                let indexPath = IndexPath(row: row, section: controls)
                XCTAssertNotNil(overview.sections[controls].rows[row].action)
                let cell = overview.tableView(table, cellForRowAt: indexPath)
                let labels = self.labels(cell)
                XCTAssertTrue(labels.contains(title), title)
                for label in self.labels(cell as UIView) {
                    XCTAssertEqual(label.numberOfLines, 0)
                }
                table.scrollToRow(at: indexPath, at: .top, animated: false)
                table.layoutIfNeeded()
                window.layoutIfNeeded()
                try await drainMain()
            }
            let picture = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: picture)
            attachment.name = "Walnut-controls-\(language)-\(name)-accessibility"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @MainActor private func drainMain() async throws {
        let done = XCTestExpectation(description: "Layout settled")
        DispatchQueue.main.async { done.fulfill() }
        await fulfillment(of: [done], timeout: 2)
    }

    @MainActor private func labels(_ view: UIView) -> [UILabel] {
        if let label = view as? UILabel { return [label] }
        return view.subviews.flatMap(labels)
    }

    @MainActor private func labels(_ cell: UITableViewCell) -> [String] {
        labels(cell as UIView).compactMap(\.text)
    }
}
