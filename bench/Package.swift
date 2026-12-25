// swift-tools-version: 6.0
import PackageDescription

/// The Swift side of `run.py`, apart from the app so that releases do not build it.
let package = Package(
    name: "Race",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/swiftlang/swift-markdown.git", from: "0.6.0"),
    ],
    targets: [
        .target(
            name: "PoscarCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift"), .product(name: "Markdown", package: "swift-markdown")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(name: "Race", dependencies: ["PoscarCore", .product(name: "GRDB", package: "GRDB.swift")], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
