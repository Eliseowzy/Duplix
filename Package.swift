// swift-tools-version: 6.0
import PackageDescription
import Foundation

let rust = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".build/rust").path

let package = Package(
    name: "Duplix",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CDuplix"),
        .target(name: "DuplixCore", dependencies: ["CDuplix"], linkerSettings: [
            .unsafeFlags(["-L", rust]),
        ]),
        .executableTarget(name: "Duplix", dependencies: ["DuplixCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "DuplixTests", dependencies: ["Duplix", "DuplixCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "DuplixCoreTests", dependencies: ["DuplixCore"]),
    ]
)
