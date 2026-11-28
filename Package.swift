// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "OpenListMac",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "OpenListMac", targets: ["OpenListMac"]),
        .executable(name: "OpenListAgent", targets: ["OpenListAgent"])
    ],
    targets: [
        .target(name: "DesktopCore"),
        .executableTarget(name: "OpenListMac", dependencies: ["DesktopCore"]),
        .executableTarget(name: "OpenListAgent", dependencies: ["DesktopCore"])
    ]
)
