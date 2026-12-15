// swift-tools-version: 6.0
import PackageDescription

let swift6: [SwiftSetting] = [.swiftLanguageMode(.v6)]

let package = Package(
    name: "FiresioKit",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "FiresioCore", targets: ["FiresioCore"]),
        .library(name: "FiresioSupport", targets: ["FiresioSupport"]),
        .library(name: "FiresioNotifications", targets: ["FiresioNotifications"]),
        .library(name: "FiresioAuth", targets: ["FiresioAuth"]),
        .library(name: "FiresioBilling", targets: ["FiresioBilling"]),
        .library(name: "FiresioDiagnostics", targets: ["FiresioDiagnostics"]),
        .library(name: "FiresioNews", targets: ["FiresioNews"]),
    ],
    targets: [
        .target(
            name: "FiresioCore",
            swiftSettings: swift6
        ),
        .target(
            name: "FiresioAuth",
            dependencies: ["FiresioCore"],
            swiftSettings: swift6
        ),
        .target(
            name: "FiresioNotifications",
            dependencies: ["FiresioCore"],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: swift6
        ),
        .target(
            name: "FiresioSupport",
            dependencies: ["FiresioCore", "FiresioNotifications"],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: swift6
        ),
        .target(
            name: "FiresioBilling",
            dependencies: ["FiresioCore"],
            swiftSettings: swift6
        ),
        .target(
            name: "FiresioDiagnostics",
            dependencies: ["FiresioCore"],
            swiftSettings: swift6
        ),
        .target(
            name: "FiresioNews",
            dependencies: ["FiresioCore"],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: swift6
        ),
        // Test-only helpers (a URLProtocol fake server); no product exposes it.
        .target(
            name: "FiresioTestSupport",
            dependencies: ["FiresioCore"],
            path: "Tests/FiresioTestSupport",
            swiftSettings: swift6
        ),
        .testTarget(
            name: "FiresioCoreTests",
            dependencies: ["FiresioCore", "FiresioTestSupport"],
            swiftSettings: swift6
        ),
        .testTarget(
            name: "FiresioAuthTests",
            dependencies: ["FiresioAuth", "FiresioCore", "FiresioTestSupport"],
            swiftSettings: swift6
        ),
        .testTarget(
            name: "FiresioNotificationsTests",
            dependencies: ["FiresioNotifications", "FiresioCore", "FiresioTestSupport"],
            swiftSettings: swift6
        ),
        .testTarget(
            name: "FiresioSupportTests",
            dependencies: ["FiresioSupport", "FiresioCore", "FiresioTestSupport"],
            swiftSettings: swift6
        ),
        .testTarget(
            name: "FiresioBillingTests",
            dependencies: ["FiresioBilling", "FiresioCore", "FiresioTestSupport"],
            swiftSettings: swift6
        ),
        .testTarget(
            name: "FiresioDiagnosticsTests",
            dependencies: ["FiresioDiagnostics", "FiresioCore", "FiresioTestSupport"],
            swiftSettings: swift6
        ),
        .testTarget(
            name: "FiresioNewsTests",
            dependencies: ["FiresioNews", "FiresioCore", "FiresioTestSupport"],
            swiftSettings: swift6
        ),
        // Every JSON sample of the server's phone API (Tests/Fixtures, scripts/sync-fixtures.sh)
        // read by the client that owns its endpoint.
        .testTarget(
            name: "FiresioContractTests",
            dependencies: [
                "FiresioCore", "FiresioAuth", "FiresioBilling", "FiresioDiagnostics", "FiresioNews",
                "FiresioNotifications", "FiresioTestSupport",
            ],
            swiftSettings: swift6
        ),
    ]
)
