// SPDX-License-Identifier: MIT
import Foundation
import SwiftUI
import UIKit
import WalnutProtocol

public final class WalnutLegalViewController: UIViewController {
    public override func loadView() {
        title = WalnutLocalized("Лицензии")
        let text = UITextView()
        text.isEditable = false
        text.font = .preferredFont(forTextStyle: .body)
        text.adjustsFontForContentSizeCategory = true
        text.backgroundColor = .systemBackground
        text.textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        text.accessibilityIdentifier = "walnut.licenses"
        text.text = Self.documents.map { $0.name + "\n\n" + $0.text }.joined(separator: "\n\n────────\n\n")
        view = text
    }
    public static var documents: [(name: String, text: String)] {
        WalnutLicenses.documents.sorted { $0.name < $1.name }
    }
}

public struct WalnutLicensesView: UIViewControllerRepresentable {
    public init() {}
    public func makeUIViewController(context: Context) -> WalnutLegalViewController { WalnutLegalViewController() }
    public func updateUIViewController(_ controller: WalnutLegalViewController, context: Context) {}
}
