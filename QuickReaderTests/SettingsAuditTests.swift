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
    private func freshDefaults() throws -> UserDefaults {
        let suite = "qr-pacing-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test("Unset keys fall back to the exact spec defaults")
    func unsetKeysUseSpecDefaults() throws {
        let defaults = try freshDefaults()
        #expect(PacingSettings.globalConfig(defaults: defaults) == PacingConfig())
    }

    @Test("Save then load round-trips a custom config")
    func saveLoadRoundTrip() throws {
        let defaults = try freshDefaults()
        var custom = PacingConfig(smartPacing: false, rampInEnabled: false)
        custom.sentenceEndMultiplier = 3.25
        custom.paragraphBlankBeatMs = 400
        custom.length13PlusMultiplier = 1.9
        PacingSettings.saveGlobal(custom, defaults: defaults)
        #expect(PacingSettings.globalConfig(defaults: defaults) == custom)
        #expect(defaults.object(forKey: PacingSettings.smartPacingKey) as? NSNumber == NSNumber(value: false))
    }

    @Test("Reset restores spec defaults")
    func resetRestoresDefaults() throws {
        let defaults = try freshDefaults()
        var custom = PacingConfig(smartPacing: false)
        custom.commaMultiplier = 0.5
        PacingSettings.saveGlobal(custom, defaults: defaults)
        PacingSettings.resetGlobal(defaults: defaults)
        #expect(PacingSettings.globalConfig(defaults: defaults) == PacingConfig())
    }

    @Test("A stored 0 multiplier is respected, not treated as unset")
    func zeroIsStoredValue() throws {
        let defaults = try freshDefaults()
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
        // File-backed store via the shared helper (issue #150): parallel
        // in-memory stores crash in SwiftData's destructor; a unique
        // file store coexists safely.
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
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

    @Test("All five §10 themes exist with distinct backgrounds (#31)")
    func allThemesComplete() {
        #expect(ThemePalette.allThemes == ["paper", "pureWhite", "sepia", "dim", "oledBlack"])
        let backgrounds = ThemePalette.allThemes.map { ThemePalette.palette(for: $0).backgroundHex }
        #expect(Set(backgrounds).count == 5)
        #expect(ThemePalette.effectiveTheme("pureWhite", autoSwitchDark: true, systemDark: true) == "dim")
        #expect(ThemePalette.effectiveTheme("dim", autoSwitchDark: true, systemDark: true) == "dim")
        #expect(ThemePalette.effectiveTheme("dim", autoSwitchDark: true, systemDark: false) == "dim")
    }
}

@Suite("In-app brightness clamp (§10, #31)")
struct InAppBrightnessTests {
    @Test("Values clamp to 0.2...1.0 and non-finite falls back to full")
    func clamping() {
        #expect(InAppBrightness.clamped(-1) == InAppBrightness.minimum)
        #expect(InAppBrightness.clamped(0) == InAppBrightness.minimum)
        #expect(InAppBrightness.clamped(0.5) == 0.5)
        #expect(InAppBrightness.clamped(1) == 1)
        #expect(InAppBrightness.clamped(2.5) == 1)
        #expect(InAppBrightness.clamped(.nan) == InAppBrightness.default)
        #expect(InAppBrightness.clamped(.infinity) == InAppBrightness.default)
    }

    @Test("Overlay opacity is 0 at full brightness, max at the floor")
    func overlayOpacity() {
        #expect(InAppBrightness.overlayOpacity(forBrightness: 1) == 0)
        #expect(InAppBrightness.overlayOpacity(forBrightness: 0.5) == 0.5)
        #expect(InAppBrightness.overlayOpacity(forBrightness: 0) == 1 - InAppBrightness.minimum)
    }
}

@Suite("Imported font store pure logic (§10, #30)")
struct ImportedFontStoreTests {
    @Test("Only .ttf/.otf (any case) are supported font files")
    func supportedExtensions() {
        #expect(ImportedFontStore.isSupportedFontFile(URL(fileURLWithPath: "/x/MyFont.ttf")))
        #expect(ImportedFontStore.isSupportedFontFile(URL(fileURLWithPath: "/x/MyFont.OTF")))
        #expect(!ImportedFontStore.isSupportedFontFile(URL(fileURLWithPath: "/x/MyFont.woff2")))
        #expect(!ImportedFontStore.isSupportedFontFile(URL(fileURLWithPath: "/x/readme.txt")))
    }

    @Test("Filename collisions get -2, -3, ... suffixes")
    func uniqueFileName() {
        #expect(ImportedFontStore.uniqueFileName("A.ttf", existing: []) == "A.ttf")
        #expect(ImportedFontStore.uniqueFileName("A.ttf", existing: ["A.ttf"]) == "A-2.ttf")
        #expect(ImportedFontStore.uniqueFileName("A.ttf", existing: ["A.ttf", "A-2.ttf"]) == "A-3.ttf")
    }

    @Test("Picker tag falls back to the filename stem for unreadable files")
    func pickerTagFallback() {
        let url = URL(fileURLWithPath: "/nonexistent-dir/MyFont.ttf")
        #expect(ImportedFontStore.pickerTag(for: url) == "MyFont")
    }

    // #90: an existing but invalid font file must not crash
    // postScriptName (nil/empty CoreText descriptors); it simply has
    // no PostScript name and the picker tag falls back to the stem.
    @Test("Invalid font file yields no PostScript name, no crash (#90)")
    func invalidFontFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("qr-not-a-font-\(UUID().uuidString).ttf")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("this is not a font file".utf8).write(to: url)
        #expect(ImportedFontStore.postScriptName(for: url) == nil)
        #expect(ImportedFontStore.pickerTag(for: url) == url.deletingPathExtension().lastPathComponent)
    }
}
