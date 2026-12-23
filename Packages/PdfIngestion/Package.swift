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
    dependencies: [
        .package(path: "../RsvpEngine"),
        // Test-only (#24): index tests build a FullTextIndex over reflow
        // tokens. The PdfIngestion library target stays RsvpEngine-only.
        .package(path: "../EpubKit"),
    ],
    targets: [
        .target(name: "PdfIngestion", dependencies: ["RsvpEngine"]),
        .testTarget(
            name: "PdfIngestionTests",
            dependencies: ["PdfIngestion", "RsvpEngine", "EpubKit"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
