import Acceptance
import Foundation

/// Shared test-target helpers: locating and decoding the §13 fixture
/// manifest. The manifest lives at the package root (`fixtures/`), not in
/// the test target, so it stays the single source of truth shared with
/// human readers of ACCEPTANCE.md; `#filePath` resolves it in `swift test`
/// on macOS and in the iOS simulator on the same Mac.
enum AcceptanceSupport {
    static var manifestURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AcceptanceTests/
            .deletingLastPathComponent() // Tests/
            .deletingLastPathComponent() // Packages/Acceptance/
            .appendingPathComponent("fixtures/manifest.json")
    }

    static func loadManifest() throws -> FixtureManifest {
        let data = try Data(contentsOf: manifestURL)
        return try JSONDecoder().decode(FixtureManifest.self, from: data)
    }
}
