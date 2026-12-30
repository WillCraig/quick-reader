import CoreText
import Foundation
import RsvpEngine
import SwiftData

// Pure, testable reader helpers (SPEC §4.1 ORP anchor, §4.5 sentence peek,
// §5 two-way token sync, §7.4 duplicate detection). No UIKit here so the
// logic is unit-testable without a run loop.

// MARK: - ORP geometry (§4.1)

/// ORP anchor geometry. The current word is positioned so the center of its
/// ORP letter sits exactly on the anchor — invariance is what §17 checks
/// ("ORP anchor does not move by a single pixel across a 10,000-word run").
public enum ORPGeometry {
    /// Anchor x as a fraction of strip width (§4.1: ~40% from left edge of word zone).
    public static let anchorFraction: CGFloat = 0.40

    public static func anchorX(width: CGFloat) -> CGFloat {
        width * anchorFraction
    }

    /// Snaps a coordinate to the screen's pixel grid. Layer positions
    /// off the grid make the compositor resample the rendered glyph
    /// bitmap at a fractional offset — visible as blur that swims from
    /// word to word. Snapped positions rasterize identically every
    /// frame (and keep the ORP anchor within half a pixel, always).
    public static func pixelSnapped(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        guard scale > 0 else { return value }
        return (value * scale).rounded() / scale
    }

    /// X origin for a word whose ORP letter starts `preORPWidth` after the
    /// word start and is `orpWidth` wide.
    public static func wordOriginX(anchorX: CGFloat, preORPWidth: CGFloat, orpWidth: CGFloat) -> CGFloat {
        anchorX - preORPWidth - orpWidth / 2
    }

    /// ORP center x for a word placed at `originX` — must equal `anchorX`.
    public static func orpCenterX(originX: CGFloat, preORPWidth: CGFloat, orpWidth: CGFloat) -> CGFloat {
        originX + preORPWidth + orpWidth / 2
    }

    /// Scale-to-fit factor for long words (§4.1/§12): shrink the word (never
    /// the anchor) so it fits `availableWidth`. 1.0 when it already fits.
    public static func fitScale(wordWidth: CGFloat, availableWidth: CGFloat) -> CGFloat {
        guard wordWidth > 0, availableWidth > 0, wordWidth > availableWidth else { return 1 }
        return availableWidth / wordWidth
    }

    /// Effective next-word trail count: setting clamped 0...6, compressed
    /// to 2 in narrow windows (iPhone portrait / small Slide Over, §4.1).
    public static func effectiveTrailCount(setting: Int, width: CGFloat) -> Int {
        let clamped = min(max(setting, 0), 6)
        return width < 500 ? min(clamped, 2) : clamped
    }

    /// Trail opacities (§4.1, 2026-12 readability revision): next words
    /// 0.55 / 0.38 / 0.26 / 0.16 then fading. The first upcoming word no
    /// longer renders at full opacity — two full-brightness words compete
    /// for the fovea every frame; the trail must read as clearly
    /// subordinate context (.research/rsvp-readability-research.md).
    public static func nextTrailOpacity(index: Int) -> Double {
        switch index {
        case 0: return 0.55
        case 1: return 0.38
        case 2: return 0.26
        case 3: return 0.16
        case 4: return 0.10
        default: return 0.06
        }
    }

    public static func prevTrailOpacity(index: Int) -> Double {
        index == 0 ? 0.35 : 0.18
    }

    /// Scale factor for trail words (progressively smaller, §4.1). Gentler
    /// steps than the old 0.88/0.76/… curve so the trail stays legible as
    /// context while still receding.
    public static func trailScale(index: Int) -> CGFloat {
        max(0.6, 1.0 - CGFloat(index) * 0.08)
    }

    // MARK: Reduce Motion (§12, #36)

    /// Trail opacity under Reduce Motion: the trail is static — no fading
    /// gradient — so every trail word renders at full opacity.
    public static func nextTrailOpacity(index: Int, reduceMotion: Bool) -> Double {
        reduceMotion ? 1.0 : nextTrailOpacity(index: index)
    }

    public static func prevTrailOpacity(index: Int, reduceMotion: Bool) -> Double {
        reduceMotion ? 1.0 : prevTrailOpacity(index: index)
    }

    /// Trail scale under Reduce Motion: static (uniform size, no shrink).
    public static func trailScale(index: Int, reduceMotion: Bool) -> CGFloat {
        reduceMotion ? 1.0 : trailScale(index: index)
    }

    /// Title-card duration under Reduce Motion (§12: title cards shorten).
    /// Capped at 0.6 s; a shorter user setting is kept as-is.
    public static func effectiveTitleCardDuration(_ seconds: Double, reduceMotion: Bool) -> Double {
        guard reduceMotion else { return max(0, seconds) }
        return min(max(0, seconds), 0.6)
    }
}

// MARK: - RTL language detection (§12, #36)

/// Pure right-to-left language detection from EPUB `dc:language`
/// metadata (BCP-47-ish tags like `ar-EG`, `fa-Arab`, or plain names
/// like `Arabic`). RTL books import normally and open in Full Page;
/// RSVP for RTL is v2 and the app says so (Book Sheet + import notice).
public enum BookLanguagePolicy {
    /// Primary language subtags whose default script is RTL.
    private static let rtlPrimarySubtags: Set<String> = [
        "ar", // Arabic
        "he", "iw", // Hebrew (iw = legacy code)
        "fa", // Persian
        "ur", // Urdu
        "ps", // Pashto
        "sd", // Sindhi
        "ug", // Uyghur
        "dv", // Divehi
        "yi", // Yiddish
        "ckb", // Central Kurdish
    ]
    /// Script subtags that imply RTL regardless of language subtag.
    private static let rtlScriptSubtags: Set<String> = ["arab", "hebr", "thaa", "nkoo", "adlm"]
    /// Plain-language names some EPUBs carry instead of codes.
    private static let rtlNames: Set<String> = [
        "arabic", "hebrew", "persian", "farsi", "urdu", "pashto",
        "sindhi", "uyghur", "divehi", "yiddish", "kurdish",
    ]

    public static func isRTLLanguage(_ language: String?) -> Bool {
        guard let language else { return false }
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }
        if rtlNames.contains(trimmed) { return true }
        let subtags = trimmed
            .components(separatedBy: CharacterSet(charactersIn: "-_"))
            .filter { !$0.isEmpty }
        guard let primary = subtags.first else { return false }
        // Explicit non-RTL script (e.g. ar-Latn) wins over the language.
        if subtags.contains("latn") { return false }
        if subtags.contains(where: { rtlScriptSubtags.contains($0) }) { return true }
        return rtlPrimarySubtags.contains(primary)
    }

    /// Plain-language sentence shown at import / on the Book Sheet (§12).
    /// #144: resolved through String Catalog (Localizable.xcstrings).
    public static var rtlNotice: String {
        String(localized: "This book is in a right-to-left language. It opens in Full Page; RSVP for right-to-left books is planned for a later version.")
    }
}

// MARK: - Chapter text / character-offset sync (§5)

/// Builds the plain chapter text the way the token stream defines it
/// (tokens joined by single spaces, "\n\n" before paragraph starts,
/// headings on their own line) plus the Character range of every token.
/// Full Page renders from this; position sync goes through these ranges.
public enum ChapterTextBuilder {
    public struct Built: Sendable {
        public var text: String
        /// Character offset/length per token, parallel to the input tokens.
        public var ranges: [Range<Int>]
    }

    public static func build(tokens: [Token]) -> Built {
        var text = ""
        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(tokens.count)
        // Track the running offset instead of `text.count` per token:
        // String.count is O(text length), which made this O(chapter²)
        // on long chapters (a 18k-token chunk rebuilt on every Full
        // Page render stalled for seconds).
        var offset = 0
        var previousWasHeading = false
        for (index, token) in tokens.enumerated() {
            if index > 0 {
                // Every word of a multi-word heading carries `isHeading`
                // (#252). Break paragraphs only at paragraph starts or the
                // transition into a heading, not between heading words.
                let startsBlock = token.isParagraphStart
                    || (token.isHeading && !previousWasHeading)
                let separator = startsBlock ? "\n\n" : " "
                text += separator
                offset += separator.count
            }
            let start = offset
            text += token.text
            offset += token.text.count
            ranges.append(start..<offset)
            previousWasHeading = token.isHeading
        }
        return Built(text: text, ranges: ranges)
    }

    /// Character offset of a token (`token.characterOffset` from ingestion is
    /// into the source text; this maps our built text instead).
    public static func characterOffset(ofToken tokenIndex: Int, in built: Built) -> Int? {
        guard built.ranges.indices.contains(tokenIndex) else { return nil }
        return built.ranges[tokenIndex].lowerBound
    }

    /// Token whose range contains `characterOffset` (clamped to ends).
    /// This is the §5 "first visible token via character offset" lookup,
    /// inverted: offset -> token.
    public static func tokenIndex(forCharacterOffset offset: Int, in built: Built) -> Int? {
        guard !built.ranges.isEmpty else { return nil }
        if offset <= built.ranges[0].lowerBound { return 0 }
        // Binary search: last range whose lowerBound <= offset.
        var low = 0, high = built.ranges.count - 1, answer = 0
        while low <= high {
            let mid = (low + high) / 2
            if built.ranges[mid].lowerBound <= offset {
                answer = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return answer
    }
}

// MARK: - Sentence splitting for Peek (§4.5)

/// A sentence (or closing fragment) as a token range within one chapter.
public struct SentenceRange: Equatable, Sendable {
    public var tokenRange: Range<Int>
    public var tokens: [Token]
    public var text: String { tokens.map(\.text).joined(separator: " ") }
}

public struct SentencePeekModel: Equatable, Sendable {
    public var previous: SentenceRange?
    public var current: SentenceRange
    public var next: SentenceRange?
    /// Index of the tapped/current word inside `current`.
    public var currentTokenIndex: Int

    /// Splits a chapter into body sentences (§4.5): heading tokens belong
    /// to no sentence, paragraph-start tokens begin a new sentence, and a
    /// sentence ends after a `sentenceEnd` or `paragraphEnd` token.
    public static func sentences(in chapter: [Token]) -> [SentenceRange] {
        var result: [SentenceRange] = []
        var currentTokens: [Token] = []
        var currentIndices: [Int] = []

        func flush() {
            guard let first = currentIndices.first, let last = currentIndices.last else {
                currentTokens.removeAll(keepingCapacity: true)
                currentIndices.removeAll(keepingCapacity: true)
                return
            }
            result.append(SentenceRange(
                tokenRange: first..<(last + 1),
                tokens: currentTokens
            ))
            currentTokens.removeAll(keepingCapacity: true)
            currentIndices.removeAll(keepingCapacity: true)
        }

        for index in chapter.indices {
            let token = chapter[index]
            guard !token.isHeading else { continue }
            if token.isParagraphStart, !currentTokens.isEmpty { flush() }
            currentTokens.append(token)
            currentIndices.append(index)
            if token.punctuationClass == .sentenceEnd
                || token.punctuationClass == .paragraphEnd {
                flush()
            }
        }
        flush()
        return result
    }

    /// Peek model around `tokenIndex` in one chapter (clamped). A position
    /// on a heading resolves forward to the first body sentence (#253).
    public static func peek(in chapter: [Token], around tokenIndex: Int) -> SentencePeekModel? {
        guard !chapter.isEmpty else { return nil }
        let clamped = min(max(tokenIndex, 0), chapter.count - 1)
        let all = sentences(in: chapter)
        let index: Int
        let currentTokenIndex: Int
        if chapter[clamped].isHeading {
            guard let forward = all.firstIndex(where: { $0.tokenRange.upperBound > clamped }) else {
                return nil
            }
            index = forward
            currentTokenIndex = all[forward].tokenRange.lowerBound
        } else {
            guard let found = all.firstIndex(where: { $0.tokenRange.contains(clamped) }) else {
                return nil
            }
            index = found
            currentTokenIndex = clamped
        }
        return SentencePeekModel(
            previous: index > 0 ? all[index - 1] : nil,
            current: all[index],
            next: index + 1 < all.count ? all[index + 1] : nil,
            currentTokenIndex: currentTokenIndex
        )
    }
}

// MARK: - Duplicate detection (§7.4)

public struct ExistingBookIdentity: Equatable, Sendable {
    public var hash: String?
    public var title: String
    public var author: String
}

public enum DuplicateDecision: Equatable, Sendable {
    case none
    /// Same file hash OR same normalized title+author as this existing book.
    case duplicate(existingIndex: Int, sameHash: Bool)
}

/// Pure duplicate rule (§7.4): match on file hash first, fall back to
/// normalized title+author. The UI offers Replace / Keep both / Cancel.
public enum DuplicateDetector {
    public static func normalize(_ string: String) -> String {
        string.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    public static func decide(
        existing: [ExistingBookIdentity],
        candidateHash: String?,
        candidateTitle: String,
        candidateAuthor: String
    ) -> DuplicateDecision {
        if let candidateHash, !candidateHash.isEmpty {
            if let idx = existing.firstIndex(where: { $0.hash == candidateHash }) {
                return .duplicate(existingIndex: idx, sameHash: true)
            }
        }
        let title = normalize(candidateTitle)
        let author = normalize(candidateAuthor)
        guard !title.isEmpty else { return .none }
        if let idx = existing.firstIndex(where: {
            normalize($0.title) == title && normalize($0.author) == author && !author.isEmpty
        }) {
            return .duplicate(existingIndex: idx, sameHash: false)
        }
        if let idx = existing.firstIndex(where: { normalize($0.title) == title && author.isEmpty }) {
            return .duplicate(existingIndex: idx, sameHash: false)
        }
        return .none
    }
}

// MARK: - Theme palettes (§10) + per-book override resolution (§11, #29/#35)

/// Hex colors for the §10 themes. The strip defaults to OLED Black (§10);
/// Paper/Pure White/Sepia are light, Dim is dark gray. Consumed by the
/// strip (`RsvpStripStyle`) and Full Page so the Appearance pickers and
/// per-book theme overrides are live-effective, not just persisted (#35).
public enum ThemePalette {
    public struct Palette: Equatable, Sendable {
        public var backgroundHex: String
        public var textHex: String
        public init(backgroundHex: String, textHex: String) {
            self.backgroundHex = backgroundHex
            self.textHex = textHex
        }
    }

    public static func palette(for theme: String) -> Palette {
        switch theme {
        case "pureWhite": return Palette(backgroundHex: "#FFFFFF", textHex: "#111111")
        case "sepia": return Palette(backgroundHex: "#F4ECD8", textHex: "#3B2F1E")
        // 2026-12 readability revision: dark-theme text is off-white, not
        // pure #FFFFFF — pure white on black maximizes halation (glowing,
        // bleeding letterforms, markedly worse for the ~40–50% of readers
        // with astigmatism). #E8E8E8 keeps ~16:1 contrast without the glow.
        case "dim": return Palette(backgroundHex: "#2A2A2E", textHex: "#E6E6EA")
        case "oledBlack": return Palette(backgroundHex: "#000000", textHex: "#E8E8E8")
        default: return Palette(backgroundHex: "#FDFCF8", textHex: "#1A1A1A") // paper
        }
    }

    /// §10 auto-switch: in system dark mode, light themes pair to Dim;
    /// dark themes (dim/oledBlack) already suit dark mode and stay.
    public static func effectiveTheme(_ theme: String, autoSwitchDark: Bool, systemDark: Bool) -> String {
        guard autoSwitchDark, systemDark else { return theme }
        switch theme {
        case "paper", "pureWhite", "sepia": return "dim"
        default: return theme
        }
    }

    /// Every §10 theme tag, in Settings-picker order (#31: the strip
    /// picker must offer all five too, defaulting to OLED Black).
    public static let allThemes: [String] = ["paper", "pureWhite", "sepia", "dim", "oledBlack"]
}

// MARK: - In-app brightness (§10, #31)

/// Full Page in-app brightness: a dim overlay over the reading surface —
/// never the system brightness (§10) — and device-specific, not synced
/// (§11 names brightness alongside strip height as a local-only setting,
/// so callers persist it with plain @AppStorage, not the synced record).
public enum InAppBrightness {
    public static let minimum: Double = 0.2
    public static let maximum: Double = 1.0
    public static let `default`: Double = 1.0

    public static func clamped(_ value: Double) -> Double {
        guard value.isFinite else { return `default` }
        return min(max(value, minimum), maximum)
    }

    /// Black-overlay opacity that dims a fully-bright page to `value`.
    public static func overlayOpacity(forBrightness value: Double) -> Double {
        1 - clamped(value)
    }
}

// MARK: - Imported fonts (§10, #30)

public enum ImportedFontError: Error, LocalizedError {
    case unsupportedFileType
    public var errorDescription: String? {
        switch self {
        case .unsupportedFileType: return "That file isn't a TrueType (.ttf) or OpenType (.otf) font."
        }
    }
}

/// User-imported fonts (§10 "imported fonts (Files)"): .ttf/.otf files
/// copied into the app's Fonts directory and registered with CoreText
/// for the process only (`CTFontManager`, `.process` scope), so the
/// PostScript name becomes usable via `UIFont(name:)` in both readers
/// and survives relaunch by re-registering the directory at launch.
/// No font bytes ship with the app — OpenDyslexic can only appear here
/// if the user imports their own legally-obtained copy via the picker.
public enum ImportedFontStore {
    public static let supportedExtensions: [String] = ["ttf", "otf"]

    public static func isSupportedFontFile(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    /// Application Support/QuickReader/Fonts (created lazily on import).
    public static func fontsDirectory(fileManager: FileManager = .default) -> URL {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return support.appendingPathComponent("QuickReader/Fonts", isDirectory: true)
    }

    public static func availableFontFiles(fileManager: FileManager = .default) -> [URL] {
        let directory = fontsDirectory(fileManager: fileManager)
        let files = (try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return files.filter(isSupportedFontFile).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// PostScript name (what `UIFont(name:)` needs) from the font file's
    /// own descriptors; nil when CoreText can't read the file.
    public static func postScriptName(for url: URL) -> String? {
        // CoreText's FontParser crashes the simulator process on a missing
        // path instead of returning nil; unreadable/missing files simply
        // have no PostScript name so callers fall back to the file stem.
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        // #90: an invalid font file can yield a nil/empty descriptors
        // array; bridge-cast to [CTFontDescriptor] (fails soft to nil)
        // instead of CFArrayGetCount on a possibly-nil array plus an
        // unsafeBitCast of its element.
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let descriptor = descriptors.first else { return nil }
        guard let name = CTFontDescriptorCopyAttribute(descriptor, kCTFontPostScriptNameKey) as? String else { return nil }
        return name.isEmpty ? nil : name
    }

    /// Picker tag for a font file: its PostScript name, falling back to
    /// the filename stem for unreadable-but-copied files.
    public static func pickerTag(for url: URL) -> String {
        postScriptName(for: url) ?? url.deletingPathExtension().lastPathComponent
    }

    public static func availablePostScriptNames(fileManager: FileManager = .default) -> [String] {
        availableFontFiles(fileManager: fileManager).map(pickerTag(for:)).sorted()
    }

    /// Collision-free file name inside the Fonts directory.
    public static func uniqueFileName(_ preferred: String, existing: [String]) -> String {
        guard existing.contains(preferred) else { return preferred }
        let url = URL(fileURLWithPath: preferred)
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var counter = 2
        var candidate = "\(stem)-\(counter).\(ext)"
        while existing.contains(candidate) {
            counter += 1
            candidate = "\(stem)-\(counter).\(ext)"
        }
        return candidate
    }

    /// Registers every font already in the Fonts directory (launch hook,
    /// #30). Returns how many files registered successfully.
    @discardableResult
    public static func registerAllImportedFonts(fileManager: FileManager = .default) -> Int {
        var registered = 0
        for url in availableFontFiles(fileManager: fileManager) {
            var error: Unmanaged<CFError>?
            if CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
                registered += 1
            }
        }
        return registered
    }

    /// Copies a picked font file into the Fonts directory, registers it
    /// for this process, and returns its picker tag (PostScript name).
    /// Handles the security-scoped access a Files-picked URL needs.
    @discardableResult
    public static func importFont(from source: URL, fileManager: FileManager = .default) throws -> String {
        guard isSupportedFontFile(source) else { throw ImportedFontError.unsupportedFileType }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let directory = fontsDirectory(fileManager: fileManager)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let existing = ((try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [])
        let destination = directory.appendingPathComponent(uniqueFileName(source.lastPathComponent, existing: existing))
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.copyItem(at: source, to: destination)
        var error: Unmanaged<CFError>?
        _ = CTFontManagerRegisterFontsForURL(destination as CFURL, .process, &error)
        return pickerTag(for: destination)
    }

    /// Removes an imported font file (and unregisters it for this
    /// process). The file is matched by picker tag.
    public static func removeFont(pickerTag tag: String, fileManager: FileManager = .default) {
        guard let url = availableFontFiles(fileManager: fileManager).first(where: { pickerTag(for: $0) == tag }) else { return }
        var error: Unmanaged<CFError>?
        _ = CTFontManagerUnregisterFontsForURL(url as CFURL, .process, &error)
        try? fileManager.removeItem(at: url)
    }
}

/// Nil-override resolution shared by global + per-book settings (§11):
/// a nil BookSettings field means "use the global default" everywhere.
public enum SettingsResolver {
    public static func resolve<T>(_ overrideValue: T?, _ global: T) -> T {
        overrideValue ?? global
    }

    /// §11 per-book speed memory: the override only wins when memory is on.
    public static func speed(memoryEnabled: Bool, overrideWPM: Int?, globalWPM: Int) -> Int {
        memoryEnabled ? (overrideWPM ?? globalWPM) : globalWPM
    }
}

// MARK: - Linear full-text search (§5 fallback)

public enum LinearSearch {
    /// Case-insensitive substring search over joined token text per chapter.
    /// Returns start positions of phrase matches (token granularity).
    public static func search(query: String, chapters: [[Token]], limit: Int = 100) -> [BookPosition] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        var results: [BookPosition] = []
        for (chapterIndex, chapter) in chapters.enumerated() {
            // Sliding window in characters over token texts joined by spaces.
            // Offsets are tracked numerically in the lowercased haystack
            // being searched: `joined.count` per token was O(chapter²),
            // and original-space offsets mis-map when lowercasing changes
            // length (e.g. U+0130 -> i + combining dot above).
            var haystack = ""
            var starts: [Int] = [] // character offset of each token in haystack
            starts.reserveCapacity(chapter.count)
            var offset = 0
            for token in chapter {
                if !haystack.isEmpty {
                    haystack += " "
                    offset += 1
                }
                starts.append(offset)
                let lowered = token.text.lowercased()
                haystack += lowered
                offset += lowered.count
            }
            var searchRange = haystack.startIndex..<haystack.endIndex
            while results.count < limit,
                  let found = haystack.range(of: needle, range: searchRange) {
                let charOffset = haystack.distance(from: haystack.startIndex, to: found.lowerBound)
                // Map char offset -> token via binary search on starts.
                var lo = 0, hi = starts.count - 1, answer = 0
                while lo <= hi {
                    let mid = (lo + hi) / 2
                    if starts[mid] <= charOffset { answer = mid; lo = mid + 1 } else { hi = mid - 1 }
                }
                results.append(BookPosition(chapterIndex: chapterIndex, tokenIndex: answer))
                searchRange = found.upperBound..<haystack.endIndex
                if searchRange.isEmpty { break }
            }
            if results.count >= limit { break }
        }
        return results
    }
}

// MARK: - Missing source file vs demo stream (#116)

/// When the reader cannot load a token cache and the book has no stored
/// source file, decide whether to fabricate demo text or report the
/// missing file. Production must not hide data loss behind a readable
/// demo chapter; previews and tests may still synthesize a stream.
public enum ReaderMissingSourcePolicy {
    public enum Action: Equatable, Sendable {
        /// Preview/test books with no files on disk.
        case synthesizeDemo
        /// Real books whose source file name was never stored or was lost.
        case reportMissingFile
    }

    /// Shown when a book has no stored source file and demo text is off.
    public static let missingFileMessage =
        "This book has no stored file, so it can't be opened."

    /// Demo streams are allowed only in DEBUG (SwiftUI previews and tests).
    public static var allowsDemoStream: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// `sourceFileName` is the book's stored source name. A non-nil name
    /// is handled by the rebuild path; this policy only covers the
    /// no-source-file fallback, and never synthesizes demo text when a
    /// source name is present.
    public static func action(
        sourceFileName: String?,
        allowsDemoStream: Bool
    ) -> Action {
        guard sourceFileName == nil else { return .reportMissingFile }
        return allowsDemoStream ? .synthesizeDemo : .reportMissingFile
    }
}

// MARK: - PDF page pane load gating (#110)

/// Decides whether a finished PDF page render still belongs on screen,
/// and supplies the retryable error copy when a page cannot be shown.
public enum PdfPagePaneLoadPolicy {
    public enum Failure: Equatable, Sendable {
        /// `TokenCacheStore.sourceURL` returned nil (no stored file name).
        case missingSource
        /// The PDF bytes could not be read or the page could not be rasterized.
        case renderFailed
    }

    /// Apply a completed render only when it still matches the in-flight
    /// request. `.task(id:)` cancellation does not stop work that already
    /// hopped off the main actor, so a late result must be dropped after
    /// the user pages or retries.
    public static func shouldApplyResult(
        requestID: Int,
        currentRequestID: Int,
        isCancelled: Bool
    ) -> Bool {
        !isCancelled && requestID == currentRequestID
    }

    public static func message(for failure: Failure) -> String {
        switch failure {
        case .missingSource:
            return "This PDF's file isn't on this device yet — it may still be syncing from iCloud."
        case .renderFailed:
            return "This page couldn't be rendered."
        }
    }
}

// MARK: - Reader position sync (#244/#246/#247)

/// Resolve the position persisted on leave/background/mode change.
/// Full Page reports its visible token through `onPositionChange`, which
/// only updates `firstVisibleToken` until a mode switch; saving must
/// commit that token over the stale shared position (#246).
enum ReaderPositionCommitPolicy {
    static func positionToSave(
        position: BookPosition,
        mode: ReaderMode,
        fullPageVisibleToken: Int
    ) -> BookPosition {
        guard mode == .fullPage else { return position }
        return BookPosition(
            chapterIndex: position.chapterIndex,
            tokenIndex: max(0, fullPageVisibleToken)
        )
    }
}

/// Teleprompter view identity/start token across explicit navigation
/// (#247). Per-word reports update `position` without touching this, so
/// the mounted view stays alive; Contents/search/keyboard jumps bump
/// `viewID` and restart the new chapter at its target token.
public struct TeleprompterSessionState: Equatable, Sendable {
    public private(set) var startToken: Int = 0
    public private(set) var viewID: Int = 0

    public init() {}

    public mutating func open(at position: BookPosition) {
        startToken = max(0, position.tokenIndex)
        viewID &+= 1
    }

    public mutating func adoptRestoredToken(_ token: Int) {
        startToken = max(0, token)
    }

    public mutating func jumpExternally(to position: BookPosition) {
        startToken = max(0, position.tokenIndex)
        viewID &+= 1
    }
}

// MARK: - PDF Path B page position (#237)

/// Clamp and restore the last viewed scanned-PDF page. Page index is
/// 0-based; a never-opened scan restores page 1 (`0`). The text resume
/// cursor `(chapterIndex, tokenIndex)` is intentionally unused here.
public enum PdfPagePositionPolicy {
    public static let defaultPageIndex = 0

    public static func clamped(pageIndex: Int, pageCount: Int) -> Int {
        guard pageCount > 0 else { return defaultPageIndex }
        return min(max(pageIndex, 0), pageCount - 1)
    }

    /// Prefer the newer of the SwiftData page and the crash-safe file.
    /// A missing page on either side falls back to the other, then page 1.
    public static func restoredPageIndex(
        storedPageIndex: Int?,
        storedUpdatedAt: Date?,
        file: PersistedPosition?,
        pageCount: Int,
        now: Date = Date()
    ) -> Int {
        let validFile = file.flatMap { candidate -> PersistedPosition? in
            candidate.isValid(asOf: now) ? candidate : nil
        }
        let filePage = validFile?.pdfPageIndex
        let chosen: Int
        switch (validFile, storedUpdatedAt) {
        case (nil, nil), (nil, _?):
            chosen = storedPageIndex ?? defaultPageIndex
        case let (file?, nil):
            chosen = file.pdfPageIndex ?? storedPageIndex ?? defaultPageIndex
        case let (file?, storedAt?):
            if file.updatedAt > storedAt {
                chosen = filePage ?? storedPageIndex ?? defaultPageIndex
            } else if storedAt > file.updatedAt {
                chosen = storedPageIndex ?? filePage ?? defaultPageIndex
            } else {
                chosen = filePage ?? storedPageIndex ?? defaultPageIndex
            }
        }
        return clamped(pageIndex: chosen, pageCount: pageCount)
    }
}

/// Writes and reads the Path B page through the same SwiftData position
/// record and crash-safe file the reader already uses for word resume.
@MainActor
public enum PdfPagePositionStore {
    public static func save(
        book: Book,
        pageIndex: Int,
        context: ModelContext,
        fileStore: PositionFileStore,
        sessionSeconds: Double = 0,
        now: Date = Date()
    ) throws {
        let clamped = PdfPagePositionPolicy.clamped(
            pageIndex: pageIndex,
            pageCount: book.pdfPageCount
        )
        let record = book.position ?? PositionRecord(chapterIndex: 0, tokenIndex: 0)
        if book.position == nil { book.position = record }
        record.pdfPageIndex = clamped
        record.updatedAt = now
        record.lastSessionSeconds = sessionSeconds
        book.lastReadAt = now
        context.saveOrLog("save scanned PDF page")
        try fileStore.save(PersistedPosition(
            bookID: book.id,
            chapterIndex: record.chapterIndex,
            tokenIndex: record.tokenIndex,
            updatedAt: now,
            sessionSeconds: sessionSeconds,
            pdfPageIndex: clamped
        ))
    }

    public static func restoredPageIndex(
        book: Book,
        fileStore: PositionFileStore,
        now: Date = Date()
    ) -> Int {
        PdfPagePositionPolicy.restoredPageIndex(
            storedPageIndex: book.position?.pdfPageIndex,
            storedUpdatedAt: book.position?.updatedAt,
            file: fileStore.load(bookID: book.id, now: now),
            pageCount: book.pdfPageCount,
            now: now
        )
    }
}
