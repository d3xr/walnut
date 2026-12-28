// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Walnut",
    defaultLocalization: "en",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [
        .library(name: "WalnutProtocol", targets: ["WalnutProtocol"]),
        .library(name: "WalnutState", targets: ["WalnutState"])
    ],
    targets: [
        .target(name: "WalnutProtocol", resources: [.process("Resources")]),
        .target(name: "WalnutState", dependencies: ["WalnutProtocol"]),
        .testTarget(name: "WalnutProtocolTests", dependencies: ["WalnutProtocol"]),
        .testTarget(name: "WalnutStateTests", dependencies: ["WalnutState"])
    ]
)
