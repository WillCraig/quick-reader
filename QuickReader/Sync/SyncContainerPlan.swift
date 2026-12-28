import Foundation

// MARK: - Container plan (pure decision, SPEC §9/§11)
//
// Which SwiftData container to build at launch. Pure and Foundation-only so
// the decision is unit-tested without touching CloudKit, the simulator
// account state, or a signing identity. `ModelContainerFactory` executes it.
//
//  - Previews/tests (in-memory path) always win: never touch disk or CloudKit.
//  - iCloud off (SPEC §11 Library "iCloud on/off", the `iCloudEnabled`
//    @AppStorage/`GlobalSettings` gate): local-only container.
//  - iCloud on: attempt the CloudKit container, falling back to local-only
//    if container creation throws (simulator without entitlement/account,
//    provisioning not yet applied, etc.). See SYNC.md.

public enum SyncContainerKind: String, Codable, Sendable {
    case inMemory
    case localOnly
    /// Attempt `.automatic` CloudKit mirroring; on creation failure the
    /// factory falls back to `.localOnly` (reported as the effective kind).
    case cloudKitWithLocalFallback
}

public struct SyncContainerPlan: Equatable, Sendable {
    public var kind: SyncContainerKind

    public init(kind: SyncContainerKind) {
        self.kind = kind
    }

    /// CloudKit container identifier (SPEC §9). Carried by
    /// `QuickReader.entitlements` (`icloud-container-identifiers`), which
    /// `.automatic` resolves; also the explicit identifier to provision in
    /// the Apple Developer portal before a signed build can sync.
    public static let cloudKitContainerIdentifier = "iCloud.com.willcraig.QuickReader"

    /// UserDefaults/@AppStorage key for the §11 iCloud on/off gate. Matches
    /// `SettingsView`'s `@AppStorage(SettingsKeys.iCloudEnabled)` and mirrors
    /// `GlobalSettings.iCloudEnabled`; read at launch before any container
    /// exists (the synced record itself can only be read afterwards).
    public static let iCloudEnabledDefaultsKey = SettingsKeys.iCloudEnabled

    public static func decide(inMemoryOnly: Bool, iCloudEnabled: Bool) -> SyncContainerPlan {
        if inMemoryOnly {
            return SyncContainerPlan(kind: .inMemory)
        }
        if iCloudEnabled {
            return SyncContainerPlan(kind: .cloudKitWithLocalFallback)
        }
        return SyncContainerPlan(kind: .localOnly)
    }

    /// Launch-time plan from the persisted §11 gate.
    public static func launchPlan(inMemoryOnly: Bool = false) -> SyncContainerPlan {
        decide(
            inMemoryOnly: inMemoryOnly,
            iCloudEnabled: UserDefaults.standard.bool(forKey: iCloudEnabledDefaultsKey)
        )
    }
}

// MARK: - Effective sync state (#102)
//
// The §11 toggle is the *requested* gate. After launch, Settings must show
// what the factory actually built: a CloudKit creation failure falls back
// to local-only, and the user should not believe they are syncing.

/// What this launch is actually doing, distinct from the iCloud toggle.
public enum EffectiveSyncDisplay: String, Sendable {
    case syncingWithICloud
    case localOnly
    case localOnlyAfterCloudKitFallback
    case inMemory
}

public enum EffectiveSyncState {
    /// Device-local record of the container kind built at last launch.
    /// Not a user preference and not mirrored to `GlobalSettings`.
    public static let defaultsKey = "effectiveSyncDisplay"

    /// Maps the requested plan plus the factory's effective kind onto the
    /// state Settings should show. A CloudKit plan that fell back is
    /// local-only-after-fallback, never "syncing".
    public static func display(
        plan: SyncContainerPlan,
        effectiveKind: SyncContainerKind
    ) -> EffectiveSyncDisplay {
        switch effectiveKind {
        case .inMemory:
            return .inMemory
        case .cloudKitWithLocalFallback:
            return .syncingWithICloud
        case .localOnly:
            if plan.kind == .cloudKitWithLocalFallback {
                return .localOnlyAfterCloudKitFallback
            }
            return .localOnly
        }
    }

    /// Plain-language Settings caption for the recorded launch outcome.
    public static func settingsCaption(for display: EffectiveSyncDisplay?) -> String {
        guard let display else {
            return "This launch: sync state will appear after the next launch."
        }
        switch display {
        case .syncingWithICloud:
            return "This launch: syncing with iCloud."
        case .localOnly:
            return "This launch: local only. iCloud sync is off."
        case .localOnlyAfterCloudKitFallback:
            return "This launch: local only. iCloud sync could not start, so the library is not syncing."
        case .inMemory:
            return "This launch: in-memory store. The library is not syncing."
        }
    }

    public static func record(
        plan: SyncContainerPlan,
        effectiveKind: SyncContainerKind,
        defaults: UserDefaults = .standard
    ) {
        defaults.set(
            display(plan: plan, effectiveKind: effectiveKind).rawValue,
            forKey: defaultsKey
        )
    }

    public static func current(defaults: UserDefaults = .standard) -> EffectiveSyncDisplay? {
        guard let raw = defaults.string(forKey: defaultsKey) else { return nil }
        return EffectiveSyncDisplay(rawValue: raw)
    }
}
