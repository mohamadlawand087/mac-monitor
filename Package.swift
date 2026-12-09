// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacMonitorCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "MacMonitorCore", targets: ["MacMonitorCore"]),
    ],
    targets: [
        .target(
            name: "MacMonitorCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .testTarget(
            name: "MacMonitorCoreTests",
            dependencies: ["MacMonitorCore"]
        ),
    ]
)
