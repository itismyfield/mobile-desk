// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BotAvatarsKit",
    platforms: [
        .iOS("27.0"),
    ],
    products: [
        .library(name: "BotAvatarsKit", targets: ["BotAvatarsKit"])
    ],
    targets: [
        .target(
            name: "BotAvatarsKit",
            swiftSettings: [
                .unsafeFlags(["-Ounchecked"], .when(configuration: .release)),
            ]
        ),
    ]
)
