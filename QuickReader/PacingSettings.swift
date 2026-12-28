import Foundation
import RsvpEngine
import SwiftData

/// Persistence for the §4.3 Smart Pacing multipliers (SPEC §4.3, §11, fixes
/// #23). The global config lives in UserDefaults — the same store the rest
/// of Settings uses (`@AppStorage`) — under `pacing.*` keys, reusing the
/// pre-existing `smartPacing` / `rampIn` keys so SettingsView and ReaderView
/// keep observing the toggles. Every global save is also mirrored as JSON
/// onto the unique synced `GlobalSettings` record (§9) via
/// `mirrorToGlobalSettings(_:context:)`. Inbound CloudKit values are copied
/// back into these keys by `GlobalSettings.reconcileLiveSettings` (#99).
/// A per-book override is one JSON blob on `BookSettings.pacingConfigJSON`
/// (nil = global, §29).
///
/// `SessionPacer` itself stays in RsvpEngine; ReaderView rebuilds the
/// effective `PacingConfig` from here on every frame computation, so edits
/// take effect live with no restart (§11).
public enum PacingSettings {
    // Pre-existing Settings keys (do not rename: SettingsView/ReaderView bind them).
    public static let smartPacingKey = "smartPacing"
    public static let rampInKey = "rampIn"

    public static let length9To12Key = "pacing.length9To12Multiplier"
    public static let length13PlusKey = "pacing.length13PlusMultiplier"
    public static let commaKey = "pacing.commaMultiplier"
    public static let semicolonColonKey = "pacing.semicolonColonMultiplier"
    public static let sentenceEndKey = "pacing.sentenceEndMultiplier"
    public static let paragraphEndKey = "pacing.paragraphEndMultiplier"
    public static let numberKey = "pacing.numberMultiplier"
    public static let allCapsKey = "pacing.allCapsMultiplier"
    public static let paragraphFirstKey = "pacing.paragraphFirstMultiplier"
    public static let urlEmailKey = "pacing.urlEmailMultiplier"
    public static let paragraphBlankBeatKey = "pacing.paragraphBlankBeatMs"

    /// Hard bounds applied to any persisted value (sliders use 0...4 / 0...1000 ms;
    /// the wider clamp here also guards hand-edited defaults).
    public static let maxMultiplier = 5.0
    public static let maxBlankBeatMs = 2_000.0

    // MARK: - Global config (UserDefaults)

    /// The persisted global config, or the exact §4.3 spec defaults for any
    /// key that was never written.
    public static func globalConfig(defaults: UserDefaults = .standard) -> PacingConfig {
        let spec = PacingConfig()
        return sanitized(PacingConfig(
            smartPacing: storedBool(smartPacingKey, fallback: spec.smartPacing, defaults: defaults),
            rampInEnabled: storedBool(rampInKey, fallback: spec.rampInEnabled, defaults: defaults),
            length9To12Multiplier: storedDouble(length9To12Key, fallback: spec.length9To12Multiplier, defaults: defaults),
            length13PlusMultiplier: storedDouble(length13PlusKey, fallback: spec.length13PlusMultiplier, defaults: defaults),
            commaMultiplier: storedDouble(commaKey, fallback: spec.commaMultiplier, defaults: defaults),
            semicolonColonMultiplier: storedDouble(semicolonColonKey, fallback: spec.semicolonColonMultiplier, defaults: defaults),
            sentenceEndMultiplier: storedDouble(sentenceEndKey, fallback: spec.sentenceEndMultiplier, defaults: defaults),
            paragraphEndMultiplier: storedDouble(paragraphEndKey, fallback: spec.paragraphEndMultiplier, defaults: defaults),
            numberMultiplier: storedDouble(numberKey, fallback: spec.numberMultiplier, defaults: defaults),
            allCapsMultiplier: storedDouble(allCapsKey, fallback: spec.allCapsMultiplier, defaults: defaults),
            paragraphFirstMultiplier: storedDouble(paragraphFirstKey, fallback: spec.paragraphFirstMultiplier, defaults: defaults),
            urlEmailMultiplier: storedDouble(urlEmailKey, fallback: spec.urlEmailMultiplier, defaults: defaults),
            paragraphBlankBeatMs: storedDouble(paragraphBlankBeatKey, fallback: spec.paragraphBlankBeatMs, defaults: defaults)
        ))
    }

    public static func saveGlobal(_ config: PacingConfig, defaults: UserDefaults = .standard) {
        let c = sanitized(config)
        defaults.set(c.smartPacing, forKey: smartPacingKey)
        defaults.set(c.rampInEnabled, forKey: rampInKey)
        defaults.set(c.length9To12Multiplier, forKey: length9To12Key)
        defaults.set(c.length13PlusMultiplier, forKey: length13PlusKey)
        defaults.set(c.commaMultiplier, forKey: commaKey)
        defaults.set(c.semicolonColonMultiplier, forKey: semicolonColonKey)
        defaults.set(c.sentenceEndMultiplier, forKey: sentenceEndKey)
        defaults.set(c.paragraphEndMultiplier, forKey: paragraphEndKey)
        defaults.set(c.numberMultiplier, forKey: numberKey)
        defaults.set(c.allCapsMultiplier, forKey: allCapsKey)
        defaults.set(c.paragraphFirstMultiplier, forKey: paragraphFirstKey)
        defaults.set(c.urlEmailMultiplier, forKey: urlEmailKey)
        defaults.set(c.paragraphBlankBeatMs, forKey: paragraphBlankBeatKey)
    }

    /// Reset every §4.3 value (multipliers, blank beat, both toggles) to the
    /// exact SPEC §4.3 defaults — the Advanced Pacing sheet's Reset (§4.3).
    public static func resetGlobal(defaults: UserDefaults = .standard) {
        saveGlobal(PacingConfig(), defaults: defaults)
    }

    // MARK: - Sanitizing

    public static func sanitized(_ config: PacingConfig) -> PacingConfig {
        var c = config
        c.length9To12Multiplier = clampMultiplier(c.length9To12Multiplier)
        c.length13PlusMultiplier = clampMultiplier(c.length13PlusMultiplier)
        c.commaMultiplier = clampMultiplier(c.commaMultiplier)
        c.semicolonColonMultiplier = clampMultiplier(c.semicolonColonMultiplier)
        c.sentenceEndMultiplier = clampMultiplier(c.sentenceEndMultiplier)
        c.paragraphEndMultiplier = clampMultiplier(c.paragraphEndMultiplier)
        c.numberMultiplier = clampMultiplier(c.numberMultiplier)
        c.allCapsMultiplier = clampMultiplier(c.allCapsMultiplier)
        c.paragraphFirstMultiplier = clampMultiplier(c.paragraphFirstMultiplier)
        c.urlEmailMultiplier = clampMultiplier(c.urlEmailMultiplier)
        c.paragraphBlankBeatMs = min(max(0, c.paragraphBlankBeatMs), maxBlankBeatMs)
        return c
    }

    private static func clampMultiplier(_ value: Double) -> Double {
        min(max(0, value), maxMultiplier)
    }

    // MARK: - JSON (per-book override + GlobalSettings mirror)

    public static func encode(_ config: PacingConfig) -> String? {
        guard let data = try? JSONEncoder().encode(sanitized(config)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decode(_ json: String?) -> PacingConfig? {
        guard let json, let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(PacingConfig.self, from: data) else { return nil }
        return sanitized(decoded)
    }

    /// §29 resolution: a book's pacing JSON wins outright when present,
    /// otherwise the global config applies unchanged.
    public static func effectiveConfig(global: PacingConfig, perBookJSON: String?) -> PacingConfig {
        decode(perBookJSON) ?? global
    }

    // MARK: - GlobalSettings sync mirror (§9)

    /// Writes the config onto the unique `GlobalSettings` record (created
    /// on first mirror), which CloudKit syncs when iCloud is on.
    @MainActor
    public static func mirrorToGlobalSettings(_ config: PacingConfig, context: ModelContext) {
        let record = GlobalSettings.unique(in: context)
        let sanitizedConfig = sanitized(config)
        record.pacingConfigJSON = encode(sanitizedConfig)
        record.smartPacing = sanitizedConfig.smartPacing
        record.rampIn = sanitizedConfig.rampInEnabled
        context.saveOrLog("mirror pacing to GlobalSettings")
    }

    // MARK: - UserDefaults probing (unset ≠ stored 0/false)

    private static func storedBool(_ key: String, fallback: Bool, defaults: UserDefaults) -> Bool {
        guard let number = defaults.object(forKey: key) as? NSNumber else { return fallback }
        return number.boolValue
    }

    private static func storedDouble(_ key: String, fallback: Double, defaults: UserDefaults) -> Double {
        guard let number = defaults.object(forKey: key) as? NSNumber else { return fallback }
        return number.doubleValue
    }
}

extension GlobalSettings {
    /// Decoded §4.3 pacing mirror, or nil if never mirrored on this device.
    public var mirroredPacingConfig: PacingConfig? {
        PacingSettings.decode(pacingConfigJSON)
    }
}

extension BookSettings {
    /// Decoded per-book pacing override, or nil = use the global config (§29).
    public var pacingConfig: PacingConfig? {
        PacingSettings.decode(pacingConfigJSON)
    }
}
