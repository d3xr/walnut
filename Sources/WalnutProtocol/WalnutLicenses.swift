// SPDX-License-Identifier: MIT
import Foundation

public enum WalnutLicenses {
    public static var documents: [(name: String, text: String)] {
        // SwiftPM processes the directory contents into its resource bundle.
        let names = ["LICENSE", "Walnut-MIT.txt", "ApexKit-MIT.txt", "atc3-AGPL-3.0.txt",
                     "LoopKit-MIT.txt", "SwiftCharts-Apache-2.0.txt", "THIRD_PARTY_NOTICES.md", "LICENSES.md"]
        return names.compactMap { name in
            guard let url = Bundle.module.url(forResource: name, withExtension: nil),
                  let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return (name, text)
        }
    }
}
