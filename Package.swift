// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Camp",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Camp", targets: ["Camp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.7.3"),
    ],
    targets: [
        // Stack layout, config rendering, services, projects and credentials.
        // No UI, so it can be unit tested with `swift test`.
        .target(
            name: "CampCore",
            path: "Sources/CampCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // The app and its command-line mode share one binary.
        .executableTarget(
            name: "Camp",
            dependencies: [
                "CampCore",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources",
            exclude: ["CampCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "CampCoreTests",
            dependencies: ["CampCore"],
            path: "Tests/CampCoreTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
