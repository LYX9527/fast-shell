// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WorkbenchKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "WorkbenchCore", targets: ["WorkbenchCore"]),
        .library(name: "WorkbenchConnectors", targets: ["WorkbenchConnectors"]),
        .library(name: "WorkbenchUI", targets: ["WorkbenchUI"])
    ],
    targets: [
        .target(name: "WorkbenchCore"),
        .target(name: "WorkbenchConnectors", dependencies: ["WorkbenchCore"]),
        .target(name: "WorkbenchUI")
    ]
)
