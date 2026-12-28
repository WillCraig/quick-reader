import Foundation
import SwiftData
@testable import QuickReader

// Shared file-backed SwiftData container for app tests (issue #150).
//
// Two in-memory SwiftData stores deallocating concurrently crash in
// SwiftData's destructor, so parallel suites must not each create
// in-memory containers. Every app test that needs a store uses this
// helper instead: a unique file-backed store per container coexists
// safely under parallel test execution. Callers keep their existing
// `.serialized` suite traits where they had them; cleanup is via
// `removeStore(at:)` in a defer.
enum TestStore {
    /// A fresh file-backed container at a unique temporary URL.
    /// The caller owns `storeURL` cleanup (`removeStore(at:)`).
    static func makeContainer() throws -> (container: ModelContainer, storeURL: URL) {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("qr-test-\(UUID().uuidString).store")
        let schema = QuickReaderModelContainer.schema
        let configuration = ModelConfiguration(
            schema: schema, url: storeURL, cloudKitDatabase: .none
        )
        return (try ModelContainer(for: schema, configurations: [configuration]), storeURL)
    }

    /// Removes the store files (main + WAL/SHM sidecars) for `storeURL`.
    static func removeStore(at storeURL: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(
                at: URL(fileURLWithPath: storeURL.path + suffix)
            )
        }
    }
}
