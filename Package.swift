// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "BattleBrothersForMacOS",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "battle-brothers-macos", targets: ["BattleBrothersCLI"])
    ],
    targets: [
        .target(
            name: "BattleBrothersBuilder",
            resources: [.copy("Resources")]
        ),
        .executableTarget(
            name: "BattleBrothersCLI",
            dependencies: ["BattleBrothersBuilder"]
        ),
        .testTarget(
            name: "BattleBrothersBuilderTests",
            dependencies: ["BattleBrothersBuilder"]
        )
    ]
)
