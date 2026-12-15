// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FiresioSupport",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "FiresioSupport", targets: ["FiresioSupport"]),
        .library(name: "FiresioNotifications", targets: ["FiresioNotifications"]),
    ],
    targets: [
        .target(
            name: "FiresioNotifications",
            resources: [
                .process("Resources"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .target(
            name: "FiresioSupport",
            dependencies: ["FiresioNotifications"],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "FiresioSupportTests",
            dependencies: ["FiresioSupport", "FiresioNotifications"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
