// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PdfIngestion",
    platforms: [
        .iOS("26"), // PackageDescription 6.0 has no .v26 enum case
        .macOS(.v15),
    ],
    products: [
        .library(name: "PdfIngestion", targets: ["PdfIngestion"]),
    ],
    targets: [
        .target(name: "PdfIngestion"),
        .testTarget(
            name: "PdfIngestionTests",
            dependencies: ["PdfIngestion"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
