// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EpubKit",
    platforms: [
        .iOS(.v26),
        .macOS(.v15),
    ],
    products: [
        .library(name: "EpubKit", targets: ["EpubKit"])
    ],
    targets: [
        .target(name: "EpubKit"),
        .testTarget(name: "EpubKitTests", dependencies: ["EpubKit"]),
    ],
    swiftLanguageModes: [.v6]
)
