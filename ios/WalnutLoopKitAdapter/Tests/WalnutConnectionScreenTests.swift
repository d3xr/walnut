// SPDX-License-Identifier: MIT
import UIKit
import XCTest
import WalnutProtocol
@testable import WalnutLoopKitAdapter

final class WalnutConnectionScreenTests: XCTestCase {
    @MainActor
    func testConnectionScreenRendersWithReadableFieldsInLightAndDark() throws { try captureConnection(language: "ru") }
    @MainActor func testEnglishConnectionScreen() throws { try captureConnection(language: "en") }
    @MainActor private func captureConnection(language: String) throws {
        let previous = UserDefaults.standard.object(forKey: "AppleLanguages")
        UserDefaults.standard.set([language], forKey: "AppleLanguages")
        defer { UserDefaults.standard.set(previous, forKey: "AppleLanguages") }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let original = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let controller = WalnutPumpManager.connectionViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; original?.makeKeyAndVisible() }

        func descendants(_ view: UIView) -> [UIView] {
            [view] + view.subviews.flatMap(descendants)
        }
        for (name, appearance) in [("light", UIUserInterfaceStyle.light), ("dark", .dark)] {
            window.overrideUserInterfaceStyle = appearance
            window.layoutIfNeeded()
            controller.view.layoutIfNeeded()
            let views = descendants(controller.view)
            let serial = try XCTUnwrap(views.first { $0.accessibilityIdentifier == "walnut.serial" } as? UITextField)
            let password = try XCTUnwrap(views.first { $0.accessibilityIdentifier == "walnut.password" } as? UITextField)
            XCTAssertTrue(password.isSecureTextEntry)
            for field in [serial, password] {
                let frame = field.convert(field.bounds, to: window)
                XCTAssertGreaterThan(frame.width, 80)
                XCTAssertGreaterThan(frame.height, 20)
                XCTAssertTrue(window.bounds.contains(frame))
            }
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "Walnut-connection-\(language)-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @MainActor
    func testConnectionFieldsFitSmallScreenWithAccessibilityText() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let original = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 568)
        window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        let controller = WalnutPumpManager.connectionViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; original?.makeKeyAndVisible() }
        controller.view.layoutIfNeeded()

        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
        let views = descendants(controller.view)
        let table = try XCTUnwrap(((controller as? UINavigationController)?.topViewController as? WalnutConnectionViewController)?.tableView)
        for (index, identifier) in ["walnut.serial", "walnut.password"].enumerated() {
            table.scrollToRow(at: IndexPath(row: index, section: 0), at: .middle, animated: false)
            table.layoutIfNeeded()
            controller.view.layoutIfNeeded()
            let field = try XCTUnwrap(views.first { $0.accessibilityIdentifier == identifier } as? UITextField)
            let frame = field.convert(field.bounds, to: window)
            XCTAssertGreaterThan(frame.width, 80)
            XCTAssertGreaterThan(frame.height, 20)
            XCTAssertTrue(window.bounds.contains(frame))
        }
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Walnut-connection-320px-accessibility"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
