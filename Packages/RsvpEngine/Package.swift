// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RsvpEngine",
    platforms: [
        .iOS("26.0"),
        .macOS(.v15),
    ],
    products: [
        .library(name: "RsvpEngine", targets: ["RsvpEngine"])
    ],
    targets: [
        .target(name: "RsvpEngine", path: "Sources/RsvpEngine"),
        .testTarget(
            name: "RsvpEngineTests",
            dependencies: ["RsvpEngine"],
            path: "Tests/RsvpEngineTests"
        ),
    ]
)
