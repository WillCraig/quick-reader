import Foundation
import SwiftData
import os

private let syncLogger = Logger(subsystem: "com.willcraig.QuickReader", category: "sync")

// MARK: - Model container factory (SPEC §9)
//
// Executes a `SyncContainerPlan`:
//  - `.inMemory`              -> in-memory store (previews/tests path, unchanged)
//  - `.localOnly`             -> on-disk store, `cloudKitDatabase: .none`
//  - `.cloudKitWithLocalFallback` -> `cloudKitDatabase: .automatic` (container
//    identifier from `QuickReader.entitlements`); if CloudKit container
//    creation throws, fall back to the local-only configuration instead of
//    failing launch. Simulator / unsigned / not-yet-provisioned builds land
//    here and keep working locally.
//
// Note the limit of the fallback: it covers container *creation* failure.
// Schema incompatibilities that only surface during asynchronous mirroring
// (see the relationship note in SYNC.md) are logged by the system, not
// thrown here — which is why the schema was made CloudKit-compatible in
// Models.swift (workstream F) rather than relying on this catch alone.

public struct MadeModelContainer: Sendable {
    public var container: ModelContainer
    /// The kind actually built. `.cloudKitWithLocalFallback` that fell back
    /// reports `.localOnly`.
    public var effectiveKind: SyncContainerKind

    public init(container: ModelContainer, effectiveKind: SyncContainerKind) {
        self.container = container
        self.effectiveKind = effectiveKind
    }
}

public enum ModelContainerFactory {
    /// Core decision, with injectable builders so the fallback path is
    /// testable without a CloudKit account, entitlement, or signing identity.
    public static func make(
        plan: SyncContainerPlan,
        makeCloudContainer: () throws -> ModelContainer,
        makeLocalContainer: () throws -> ModelContainer,
        makeInMemoryContainer: () throws -> ModelContainer
    ) throws -> MadeModelContainer {
        switch plan.kind {
        case .inMemory:
            return MadeModelContainer(
                container: try makeInMemoryContainer(),
                effectiveKind: .inMemory
            )
        case .localOnly:
            return MadeModelContainer(
                container: try makeLocalContainer(),
                effectiveKind: .localOnly
            )
        case .cloudKitWithLocalFallback:
            do {
                return MadeModelContainer(
                    container: try makeCloudContainer(),
                    effectiveKind: .cloudKitWithLocalFallback
                )
            } catch {
                // #102: log the creation failure so a local-only fallback
                // is diagnosable after launch.
                syncLogger.error("CloudKit container creation failed; falling back to local-only: \(error.localizedDescription, privacy: .public)")
                return MadeModelContainer(
                    container: try makeLocalContainer(),
                    effectiveKind: .localOnly
                )
            }
        }
    }

    /// Real builders wired to the app schema.
    public static func make(plan: SyncContainerPlan) throws -> MadeModelContainer {
        let schema = QuickReaderModelContainer.schema
        return try make(
            plan: plan,
            makeCloudContainer: {
                let configuration = ModelConfiguration(
                    schema: schema,
                    cloudKitDatabase: .automatic
                )
                return try ModelContainer(for: schema, configurations: [configuration])
            },
            makeLocalContainer: {
                let configuration = ModelConfiguration(
                    schema: schema,
                    isStoredInMemoryOnly: false,
                    cloudKitDatabase: .none
                )
                return try ModelContainer(for: schema, configurations: [configuration])
            },
            makeInMemoryContainer: {
                try QuickReaderModelContainer.make(inMemoryOnly: true)
            }
        )
    }

    /// Launch path used by `QuickReaderApp`: plan from the §11 iCloud gate,
    /// then build. Throws only if even the chosen local/in-memory store
    /// cannot be created (the app's last-resort in-memory catch remains).
    public static func makeForLaunch(inMemoryOnly: Bool = false) throws -> MadeModelContainer {
        let plan = SyncContainerPlan.launchPlan(inMemoryOnly: inMemoryOnly)
        let made = try make(plan: plan)
        // Persist the *effective* kind so Settings can show local-only
        // after a CloudKit fallback (#102). The iCloud toggle itself is
        // unchanged.
        EffectiveSyncState.record(plan: plan, effectiveKind: made.effectiveKind)
        return made
    }
}
