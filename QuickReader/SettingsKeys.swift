import Foundation

/// Single registry for every `@AppStorage` (UserDefaults) key and default
/// value in the app target (#149). Views bind to these constants instead of
/// re-declaring raw string literals, so a key or default can only drift in
/// one place. INVARIANT: every string and default below is byte-for-byte
/// identical to the literals it replaced — changing one resets that
/// setting for existing users.
///
/// Exceptions that keep their existing owner (same strings, no churn):
/// - `pushToRead` stays owned by `PushToReadSetting` (`PushToRead.swift`);
///   the constants below alias it so this registry remains the complete
///   inventory.
/// - The `pacing.*` multiplier keys stay owned by `PacingSettings`
///   (`smartPacing` / `rampIn` appear in both places, identical strings).
///
/// @AppStorage remains the live per-device source (SYNC.md); the matching
/// `GlobalSettings` fields are the CloudKit mirror. Settings writes the
/// unique record on change, and inbound record values are copied back
/// into these keys (#99).
public enum SettingsKeys {
    // RSVP (§11)
    public static let defaultWPM = "defaultWPM"
    public static let perBookSpeedMemory = "perBookSpeedMemory"
    public static let chunkSize = "chunkSize"
    public static let previewTrailLength = "previewTrailLength"
    public static let orpColorHex = "orpColorHex"
    public static let orpBold = "orpBold"
    public static let orpUnderline = "orpUnderline"
    public static let smartPacing = "smartPacing"
    public static let rampIn = "rampIn"
    public static let pauseAtChapterEnd = "pauseAtChapterEnd"
    public static let titleCardDuration = "titleCardDuration"

    // Reading (§11)
    public static let defaultReadingMode = "defaultReadingMode"
    public static let paginationMode = "paginationMode"
    public static let keepScreenAwake = "keepScreenAwake"
    public static let sessionRecap = "sessionRecap"
    /// Alias of `PushToReadSetting.key` — see the note above.
    public static let pushToRead = PushToReadSetting.key

    // Appearance (§11)
    public static let pageFont = "pageFont"
    public static let stripFont = "stripFont"
    public static let pageFontSize = "pageFontSize"
    public static let stripFontSize = "stripFontSize"
    public static let pageTheme = "pageTheme"
    public static let stripTheme = "stripTheme"
    public static let autoSwitchDark = "autoSwitchDark"

    // Library (§11)
    public static let iCloudEnabled = "iCloudEnabled"
    public static let finishedThreshold = "finishedThreshold"
    public static let duplicateBehavior = "duplicateBehavior"

    // Session state (local resume bookkeeping, §3/§4.6)
    public static let lastReaderMode = "lastReaderMode"
    public static let lastBookID = "lastBookID"
    public static let returnedToLibrary = "returnedToLibrary"

    // Full Page (§10, device-specific — never synced)
    public static let fullPageBrightness = "fullPageBrightness"
}

/// Default value for every key in `SettingsKeys` — the value `@AppStorage`
/// reports until the user changes the setting. Types match each binding.
public enum SettingsDefaults {
    // RSVP (§11)
    public static let defaultWPM: Int = 450
    public static let perBookSpeedMemory: Bool = true
    public static let chunkSize: Int = 1
    public static let previewTrailLength: Int = 4
    /// 2026-12 readability revision: lifted, desaturated red — pure
    /// saturated #FF3B30 glares on black (halation); #FF6B60 stays clearly
    /// distinct from the off-white word while reading calmly.
    public static let orpColorHex: String = "#FF6B60"
    public static let orpBold: Bool = false
    public static let orpUnderline: Bool = false
    public static let smartPacing: Bool = true
    public static let rampIn: Bool = true
    public static let pauseAtChapterEnd: Bool = false
    public static let titleCardDuration: Double = 1.2

    // Reading (§11)
    public static let defaultReadingMode: String = "rsvp"
    public static let paginationMode: String = "paginated"
    public static let keepScreenAwake: Bool = true
    public static let sessionRecap: Bool = true
    /// Alias of `PushToReadSetting.defaultEnabled` — see `SettingsKeys`.
    public static let pushToRead = PushToReadSetting.defaultEnabled

    // Appearance (§11)
    public static let pageFont: String = "New York"
    public static let stripFont: String = "SF Pro"
    public static let pageFontSize: Double = 17.0
    /// 2026-12 readability revision: larger type is easier to identify at
    /// flash speeds; 40 pt still fits a 14-character word on a 440 pt-wide
    /// iPhone window (longer words fit-scale as before).
    public static let stripFontSize: Double = 40.0
    public static let pageTheme: String = "paper"
    public static let stripTheme: String = "oledBlack"
    public static let autoSwitchDark: Bool = false

    // Library (§11)
    public static let iCloudEnabled: Bool = false
    public static let finishedThreshold: Double = 0.98
    public static let duplicateBehavior: String = "ask"

    // Session state (§3/§4.6)
    public static let lastReaderMode: String = "rsvp"
    public static let lastBookID: String = ""
    public static let returnedToLibrary: Bool = true

    // Full Page (§10): owned by `InAppBrightness` (ReaderHelpers).
    public static let fullPageBrightness: Double = InAppBrightness.default
}

/// Window-shape cutoff (§2): below this height the window is a strip —
/// RSVP only, no nav bar. One definition shared by `QuickReaderApp`
/// (launch routing) and `ReaderView` (chrome visibility). Unrelated to
/// `BookSheetView`'s 260pt sheet-image frame height.
public enum StripLayout {
    public static let maxHeight: CGFloat = 260
}
