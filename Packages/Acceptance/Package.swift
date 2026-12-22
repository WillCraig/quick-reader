// swift-tools-version: 6.0
import PackageDescription

// Workstream G (SPEC §13/§14/§17): acceptance corpus + harness.
// Library target is Foundation + RsvpEngine only (no UI); the test target
// additionally exercises EpubKit and PdfIngestion. Each ingestion package
// carries its own copy of the §4.2 contract types (Token/BookPosition/…),
// so test files import exactly one ingestion module and qualify where needed.
let package = Package(
    name: "Acceptance",
    platforms: [
        .iOS("26.0"),
        .macOS(.v15),
    ],
    products: [
        .library(name: "Acceptance", targets: ["Acceptance"])
    ],
    dependencies: [
        .package(path: "../RsvpEngine"),
        .package(path: "../EpubKit"),
        .package(path: "../PdfIngestion"),
    ],
    targets: [
        .target(
            name: "Acceptance",
            dependencies: ["RsvpEngine"],
            path: "Sources/Acceptance"
        ),
        .testTarget(
            name: "AcceptanceTests",
            dependencies: ["Acceptance", "RsvpEngine", "EpubKit", "PdfIngestion"],
            path: "Tests/AcceptanceTests"
        ),
    ],
    swiftLanguageModes: [.v6]
)
