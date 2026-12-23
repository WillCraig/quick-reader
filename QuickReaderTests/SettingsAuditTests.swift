import Foundation
import SwiftData
import Testing
import RsvpEngine
@testable import QuickReader

// RUN 2 (#23/#29/#35): pacing persistence, per-book resolution, §10 themes.
// These pin the wiring the §11 audit table claims: every persisted value
// round-trips, nil means global, and the GlobalSettings mirror lands.

@Suite("PacingSettings persistence (§4.3/#23)")
struct PacingSettingsTests {
    private func freshDefaults() -> UserDefaults {
        let suite = "qr-pacing-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test("Unset keys fall back to the exact spec defaults")
    func unsetKeysUseSpecDefaults() {
        let defaults = freshDefaults()
        #expect(PacingSettings.globalConfig(defaults: defaults) == PacingConfig())
    }

    @Test("Save then load round-trips a custom config")
    func saveLoadRoundTrip() {
        let defaults = freshDefaults()
        var custom = PacingConfig(smartPacing: false, rampInEnabled: false)
        custom.sentenceEndMultiplier = 3.25
        custom.paragraphBlankBeatMs = 400
        custom.length13PlusMultiplier = 1.9
        PacingSettings.saveGlobal(custom, defaults: defaults)
        #expect(PacingSettings.globalConfig(defaults: defaults) == custom)
        #expect(defaults.object(forKey: PacingSettings.smartPacingKey) as? NSNumber == NSNumber(value: false))
    }

    @Test("Reset restores spec defaults")
    func resetRestoresDefaults() {
        let defaults = freshDefaults()
        var custom = PacingConfig(smartPacing: false)
        custom.commaMultiplier = 0.5
        PacingSettings.saveGlobal(custom, defaults: defaults)
        PacingSettings.resetGlobal(defaults: defaults)
        #expect(PacingSettings.globalConfig(defaults: defaults) == PacingConfig())
    }

    @Test("A stored 0 multiplier is respected, not treated as unset")
    func zeroIsStoredValue() {
        let defaults = freshDefaults()
        var custom = PacingConfig()
        custom.commaMultiplier = 0
        PacingSettings.saveGlobal(custom, defaults: defaults)
        #expect(PacingSettings.globalConfig(defaults: defaults).commaMultiplier == 0)
    }

    @Test("Sanitizing clamps negative and absurd values")
    func sanitizedClamps() {
        var custom = PacingConfig()
        custom.sentenceEndMultiplier = -2
        custom.length13PlusMultiplier = 99
        custom.paragraphBlankBeatMs = 99_999
        let sanitized = PacingSettings.sanitized(custom)
        #expect(sanitized.sentenceEndMultiplier == 0)
        #expect(sanitized.length13PlusMultiplier == PacingSettings.maxMultiplier)
        #expect(sanitized.paragraphBlankBeatMs == PacingSettings.maxBlankBeatMs)
    }

    @Test("Per-book JSON round-trips; nil/garbage JSON falls back to global")
    func perBookJSONResolution() {
        var custom = PacingConfig(smartPacing: false, rampInEnabled: false)
        custom.numberMultiplier = 2.2
        custom.urlEmailMultiplier = 2.5
        let json = PacingSettings.encode(custom)
        #expect(PacingSettings.decode(json) == custom)
        let global = PacingConfig()
        #expect(PacingSettings.effectiveConfig(global: global, perBookJSON: json) == custom)
        #expect(PacingSettings.effectiveConfig(global: global, perBookJSON: nil) == global)
        #expect(PacingSettings.effectiveConfig(global: global, perBookJSON: "not json") == global)
    }

    @Test("Mirroring writes one GlobalSettings record and updates it")
    @MainActor
    func globalSettingsMirror() throws {
        // File-backed store at a unique URL, not in-memory: parallel suites
        // (ModelTests) also create in-memory containers, and two in-memory
        // SwiftData stores deallocating concurrently crash in SwiftData's
        // destructor. A unique file store coexists safely.
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("qr-mirror-\(UUID().uuidString).store")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(
                    at: URL(string: storeURL.absoluteString + suffix) ?? storeURL
                )
            }
        }
        let configuration = ModelConfiguration(
            schema: QuickReaderModelContainer.schema, url: storeURL, cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: QuickReaderModelContainer.schema, configurations: [configuration])
        let context = container.mainContext
        var custom = PacingConfig()
        custom.sentenceEndMultiplier = 3.0
        PacingSettings.mirrorToGlobalSettings(custom, context: context)
        var records = try context.fetch(FetchDescriptor<GlobalSettings>())
        #expect(records.count == 1)
        #expect(records.first?.mirroredPacingConfig == custom)

        custom.sentenceEndMultiplier = 1.5
        PacingSettings.mirrorToGlobalSettings(custom, context: context)
        records = try context.fetch(FetchDescriptor<GlobalSettings>())
        #expect(records.count == 1)
        #expect(records.first?.mirroredPacingConfig == custom)
    }
}

@Suite("Per-book override resolution + themes (§10/§11, #29/#35)")
struct OverrideResolutionTests {
    @Test("Speed memory on uses the override, off ignores it, nil falls back")
    func speedMemoryResolution() {
        #expect(SettingsResolver.speed(memoryEnabled: true, overrideWPM: 600, globalWPM: 450) == 600)
        #expect(SettingsResolver.speed(memoryEnabled: false, overrideWPM: 600, globalWPM: 450) == 450)
        #expect(SettingsResolver.speed(memoryEnabled: true, overrideWPM: nil, globalWPM: 450) == 450)
    }

    @Test("Nil override resolves to global for every type")
    func nilFallsBackToGlobal() {
        #expect(SettingsResolver.resolve(nil as Int?, 3) == 3)
        #expect(SettingsResolver.resolve(2 as Int?, 3) == 2)
        #expect(SettingsResolver.resolve(nil as Double?, 17.0) == 17.0)
        #expect(SettingsResolver.resolve("sepia" as String?, "paper") == "sepia")
    }

    @Test("Theme palettes cover every §10 theme with distinct light/dark")
    func themePalettes() {
        for theme in ["paper", "pureWhite", "sepia", "dim", "oledBlack"] {
            let palette = ThemePalette.palette(for: theme)
            #expect(!palette.backgroundHex.isEmpty)
            #expect(!palette.textHex.isEmpty)
        }
        #expect(ThemePalette.palette(for: "paper") != ThemePalette.palette(for: "oledBlack"))
        #expect(ThemePalette.palette(for: "unknown") == ThemePalette.palette(for: "paper"))
    }

    @Test("Auto-dark pairs light themes to dim only in system dark mode")
    func autoDarkPairing() {
        #expect(ThemePalette.effectiveTheme("paper", autoSwitchDark: true, systemDark: true) == "dim")
        #expect(ThemePalette.effectiveTheme("sepia", autoSwitchDark: true, systemDark: true) == "dim")
        #expect(ThemePalette.effectiveTheme("oledBlack", autoSwitchDark: true, systemDark: true) == "oledBlack")
        #expect(ThemePalette.effectiveTheme("paper", autoSwitchDark: false, systemDark: true) == "paper")
        #expect(ThemePalette.effectiveTheme("paper", autoSwitchDark: true, systemDark: false) == "paper")
    }
}
