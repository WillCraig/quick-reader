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
    private func freshDefaults() throws -> (defaults: UserDefaults, suite: String) {
        let suite = "qr-pacing-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    @Test("Unset keys fall back to the exact spec defaults")
    func unsetKeysUseSpecDefaults() throws {
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(PacingSettings.globalConfig(defaults: defaults) == PacingConfig())
    }

    @Test("Save then load round-trips a custom config")
    func saveLoadRoundTrip() throws {
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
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
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var custom = PacingConfig(smartPacing: false)
        custom.commaMultiplier = 0.5
        PacingSettings.saveGlobal(custom, defaults: defaults)
        PacingSettings.resetGlobal(defaults: defaults)
        #expect(PacingSettings.globalConfig(defaults: defaults) == PacingConfig())
    }

    @Test("A stored 0 multiplier is respected, not treated as unset")
    func zeroIsStoredValue() throws {
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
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

    @Test("Mirroring collapses duplicate GlobalSettings records to one (#99)")
    @MainActor
    func mirrorCollapsesDuplicateGlobalSettings() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        context.insert(GlobalSettings())
        context.insert(GlobalSettings())
        try context.save()
        #expect(try context.fetch(FetchDescriptor<GlobalSettings>()).count == 2)

        var custom = PacingConfig()
        custom.commaMultiplier = 2.0
        PacingSettings.mirrorToGlobalSettings(custom, context: context)

        let records = try context.fetch(FetchDescriptor<GlobalSettings>())
        #expect(records.count == 1)
        #expect(records.first?.mirroredPacingConfig == custom)
    }
}

@Suite("GlobalSettings uniqueness and live-settings reconciliation (#99)")
struct GlobalSettingsReconciliationTests {
    private func freshDefaults() throws -> (defaults: UserDefaults, suite: String) {
        let suite = "qr-global-settings-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    @Test("unique(in:) creates one record and deletes extras")
    @MainActor
    func uniqueEnforcesSingleRecord() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext

        _ = GlobalSettings.unique(in: context)
        #expect(try context.fetch(FetchDescriptor<GlobalSettings>()).count == 1)

        let duplicate = GlobalSettings()
        duplicate.defaultWPM = 620
        context.insert(duplicate)
        try context.save()
        #expect(try context.fetch(FetchDescriptor<GlobalSettings>()).count == 2)

        let winner = GlobalSettings.unique(in: context)
        let records = try context.fetch(FetchDescriptor<GlobalSettings>())
        #expect(records.count == 1)
        #expect(records.first?.id == winner.id)
        // The customized duplicate must not be dropped on collapse.
        #expect(winner.defaultWPM == 620)
    }

    @Test("Inbound GlobalSettings values land in live UserDefaults")
    @MainActor
    func inboundRecordLandsInLiveSettings() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var pacing = PacingConfig()
        pacing.sentenceEndMultiplier = 3.25
        pacing.paragraphBlankBeatMs = 400

        let record = GlobalSettings()
        record.defaultWPM = 620
        record.perBookSpeedMemory = false
        record.chunkSize = 3
        record.previewTrailLength = 2
        record.orpColorHex = "#0A84FF"
        record.smartPacing = false
        record.rampIn = false
        record.pauseAtChapterEnd = true
        record.titleCardDuration = 2.0
        record.defaultModeRaw = "teleprompter"
        record.paginationRaw = "scroll"
        record.keepScreenAwake = false
        record.sessionRecap = false
        record.finishedThreshold = 0.95
        record.duplicateBehaviorRaw = "replace"
        record.iCloudEnabled = true
        record.pacingConfigJSON = PacingSettings.encode(pacing)
        context.insert(record)
        try context.save()

        GlobalSettings.reconcileLiveSettings(in: context, defaults: defaults)

        #expect(defaults.object(forKey: SettingsKeys.defaultWPM) as? NSNumber == NSNumber(value: 620))
        #expect(defaults.object(forKey: SettingsKeys.perBookSpeedMemory) as? NSNumber == NSNumber(value: false))
        #expect(defaults.object(forKey: SettingsKeys.chunkSize) as? NSNumber == NSNumber(value: 3))
        #expect(defaults.object(forKey: SettingsKeys.previewTrailLength) as? NSNumber == NSNumber(value: 2))
        #expect(defaults.string(forKey: SettingsKeys.orpColorHex) == "#0A84FF")
        #expect(defaults.object(forKey: SettingsKeys.pauseAtChapterEnd) as? NSNumber == NSNumber(value: true))
        #expect(defaults.object(forKey: SettingsKeys.titleCardDuration) as? NSNumber == NSNumber(value: 2.0))
        #expect(defaults.string(forKey: SettingsKeys.defaultReadingMode) == "teleprompter")
        #expect(defaults.string(forKey: SettingsKeys.paginationMode) == "scroll")
        #expect(defaults.object(forKey: SettingsKeys.keepScreenAwake) as? NSNumber == NSNumber(value: false))
        #expect(defaults.object(forKey: SettingsKeys.sessionRecap) as? NSNumber == NSNumber(value: false))
        #expect(defaults.object(forKey: SettingsKeys.finishedThreshold) as? NSNumber == NSNumber(value: 0.95))
        #expect(defaults.string(forKey: SettingsKeys.duplicateBehavior) == "replace")
        #expect(defaults.object(forKey: SettingsKeys.iCloudEnabled) as? NSNumber == NSNumber(value: true))
        #expect(PacingSettings.globalConfig(defaults: defaults) == PacingSettings.sanitized(pacing))
        #expect(try context.fetch(FetchDescriptor<GlobalSettings>()).count == 1)
    }

    @Test("A populated remote record wins over empty live defaults")
    @MainActor
    func populatedRecordWinsOverUnsetDefaults() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let record = GlobalSettings()
        record.defaultWPM = 510
        record.defaultModeRaw = "fullPage"
        context.insert(record)
        try context.save()

        GlobalSettings.reconcileLiveSettings(in: context, defaults: defaults)

        #expect(defaults.object(forKey: SettingsKeys.defaultWPM) as? NSNumber == NSNumber(value: 510))
        #expect(defaults.string(forKey: SettingsKeys.defaultReadingMode) == "fullPage")
        // iCloud default stays off (#100); inbound copies the record, it does not flip the default.
        #expect(defaults.bool(forKey: SettingsKeys.iCloudEnabled) == false)
    }

    @Test("Upgrade seeds a never-mirrored record from live UserDefaults")
    @MainActor
    func upgradeSeedsUnmirroredRecordFromLiveSettings() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(600, forKey: SettingsKeys.defaultWPM)
        defaults.set("replace", forKey: SettingsKeys.duplicateBehavior)
        context.insert(GlobalSettings())
        try context.save()

        GlobalSettings.reconcileLiveSettings(in: context, defaults: defaults)

        #expect(defaults.object(forKey: SettingsKeys.defaultWPM) as? NSNumber == NSNumber(value: 600))
        #expect(defaults.string(forKey: SettingsKeys.duplicateBehavior) == "replace")
        let records = try context.fetch(FetchDescriptor<GlobalSettings>())
        #expect(records.count == 1)
        #expect(records.first?.defaultWPM == 600)
        #expect(records.first?.duplicateBehaviorRaw == "replace")
    }

    @Test("Outbound mirror writes live settings onto the unique record")
    @MainActor
    func outboundMirrorWritesLiveSettings() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(580, forKey: SettingsKeys.defaultWPM)
        defaults.set(2, forKey: SettingsKeys.chunkSize)
        defaults.set("fullPage", forKey: SettingsKeys.defaultReadingMode)
        defaults.set(true, forKey: SettingsKeys.iCloudEnabled)
        var pacing = PacingConfig()
        pacing.commaMultiplier = 1.75
        PacingSettings.saveGlobal(pacing, defaults: defaults)

        GlobalSettings.mirrorLiveSettings(from: defaults, in: context)

        let records = try context.fetch(FetchDescriptor<GlobalSettings>())
        #expect(records.count == 1)
        #expect(records.first?.defaultWPM == 580)
        #expect(records.first?.chunkSize == 2)
        #expect(records.first?.defaultModeRaw == "fullPage")
        #expect(records.first?.iCloudEnabled == true)
        #expect(records.first?.mirroredPacingConfig == PacingSettings.sanitized(pacing))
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
