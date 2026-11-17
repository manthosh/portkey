// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PortkeyKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "PortkeyProtocol", targets: ["PortkeyProtocol"]),
        .library(name: "PortkeyTransport", targets: ["PortkeyTransport"]),
    ],
    targets: [
        .target(name: "PortkeyProtocol", swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "PortkeyTransport", dependencies: ["PortkeyProtocol"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "portkey-bench", dependencies: ["PortkeyProtocol", "PortkeyTransport"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "quic-spike", dependencies: ["PortkeyTransport"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "PortkeyKitTests", dependencies: ["PortkeyProtocol", "PortkeyTransport"],
                    swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
