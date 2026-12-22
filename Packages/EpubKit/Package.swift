// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EpubKit",
    platforms: [
        .iOS("26.0"),
        .macOS(.v15),
    ],
    products: [
        .library(name: "EpubKit", targets: ["EpubKit"])
    ],
    dependencies: [
        .package(path: "../RsvpEngine"),
    ],
    targets: [
        .target(name: "EpubKit", dependencies: ["RsvpEngine"]),
        .testTarget(name: "EpubKitTests", dependencies: ["EpubKit", "RsvpEngine"]),
    ],
    swiftLanguageModes: [.v6]
)
