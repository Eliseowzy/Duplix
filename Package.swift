// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Duplix",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "DuplixCore"),
        .executableTarget(name: "Duplix", dependencies: ["DuplixCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "DuplixTests", dependencies: ["Duplix", "DuplixCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "DuplixCoreTests", dependencies: ["DuplixCore"]),
    ]
)
