import Foundation
import OSLog
import SwiftData
import RsvpEngine

// Shared token contract (Token / PunctuationClass / FootnoteRef / BookPosition,
// SPEC §4.2) is canonical in RsvpEngine and imported here — one definition
// everywhere (workstream E unification). Token streams are cached files,
// deliberately NOT modeled in SwiftData (SPEC §9).

// MARK: - Enums stored as raw strings

public enum BookFormat: String, Codable, CaseIterable, Sendable {
    case epub = "EPUB"
    case pdf = "PDF"
    // ADDITIVE (issue #48, SPEC §7.3): TXT/Markdown/HTML imports.
    // `Book.formatRaw` stores the raw value as a plain String, so new
    // cases are CloudKit-safe (no schema change); older builds reading
    // an unknown raw value fall back to `.epub` in `Book.format`.
    case txt = "TXT"
    case markdown = "MD"
    case html = "HTML"

    /// Badge shown in Library (SPEC §8).
    public var badgeText: String { rawValue }
}

public enum BookShelf: String, Codable, CaseIterable, Sendable {
    case currentlyReading
    case wantToRead
    case finished

    public var displayName: String {
        switch self {
        case .currentlyReading: "Currently Reading"
        case .wantToRead: "Want to Read"
        case .finished: "Finished"
        }
    }
}

// MARK: - SwiftData models (SPEC §9)
//
// CloudKit mirroring is wired by workstream F (see QuickReaderApp /
// ModelContainerFactory / SYNC.md). Two CloudKit schema rules forced changes
// here (Apple: mirroring does not support unique constraints or nonoptional
// relationships): `@Attribute(.unique)` was removed from every `id`, and
// to-many relationships are optional (`[T]?`, default `[]` — callers use
// `?? []`). `@Attribute(.externalStorage)` on `Book.coverData` stays: large
// binaries are exactly what it is for. Token streams are cached files, not
// models.

@Model
public final class Book {
    public var id: UUID = UUID()
    public var title: String = ""
    public var author: String = ""
    public var seriesName: String?
    public var seriesIndex: Double?
    public var language: String?
    public var formatRaw: String = BookFormat.epub.rawValue
    /// Set for scanned PDFs whose Path A stream came from on-device OCR (SPEC §7.2).
    public var isOCR: Bool = false
    public var shelfRaw: String = BookShelf.wantToRead.rawValue
    /// 0...1 fraction read; position (chapterIndex, tokenIndex) remains the truth (§4.2).
    public var progressFraction: Double = 0
    public var wordCount: Int = 0
    public var chapterCount: Int = 0
    /// File name of the original EPUB/PDF inside the app container (SPEC §9 storage).
    public var sourceFileName: String?
    /// Regenerable token-cache file name, rebuilt per device if missing (SPEC §9).
    public var tokenCacheFileName: String?
    @Attribute(.externalStorage) public var coverData: Data?
    /// SHA-256 hex of the source file, for duplicate detection (SPEC §7.4).
    public var fileHash: String?
    /// True for scanned PDFs in Path B page view until OCR is run (SPEC §7.2).
    public var isPdfPageMode: Bool = false
    public var pdfPageCount: Int = 0
    /// Plain-language ingestion line shown on the Book Sheet (SPEC §7.2).
    public var ingestionDescription: String?
    public var createdAt: Date = Date()
    public var lastReadAt: Date?

    // To-many relationships are optional for CloudKit mirroring (§9, workstream F).
    @Relationship(deleteRule: .cascade, inverse: \ChapterInfoRecord.book)
    public var chapters: [ChapterInfoRecord]? = []
    @Relationship(deleteRule: .cascade, inverse: \PositionRecord.book)
    public var position: PositionRecord?
    @Relationship(deleteRule: .cascade, inverse: \Highlight.book)
    public var highlights: [Highlight]? = []
    @Relationship(deleteRule: .cascade, inverse: \Bookmark.book)
    public var bookmarks: [Bookmark]? = []
    @Relationship(deleteRule: .cascade, inverse: \ReadingSession.book)
    public var sessions: [ReadingSession]? = []
    @Relationship(deleteRule: .cascade, inverse: \BookSettings.book)
    public var settings: BookSettings?
    @Relationship(inverse: \Collection.books)
    public var collections: [Collection]? = []

    public init(
        title: String,
        author: String,
        format: BookFormat = .epub,
        shelf: BookShelf = .wantToRead
    ) {
        self.title = title
        self.author = author
        self.formatRaw = format.rawValue
        self.shelfRaw = shelf.rawValue
    }

    public var format: BookFormat {
        get { BookFormat(rawValue: formatRaw) ?? .epub }
        set { formatRaw = newValue.rawValue }
    }

    public var shelf: BookShelf {
        get { BookShelf(rawValue: shelfRaw) ?? .wantToRead }
        set { shelfRaw = newValue.rawValue }
    }

    public var progressPercent: Int {
        // #148: clamp first — a synced/corrupt fraction outside 0...1
        // must never display as e.g. 101% or a negative. min/max also
        // tame non-finite values (inf -> 100, -inf/NaN -> 0) instead of
        // trapping in `Int(...)`.
        let clamped = min(1, max(0, progressFraction))
        return Int((clamped * 100).rounded())
    }

    /// Current position as the shared value type, or the start of the book.
    public var bookPosition: BookPosition {
        guard let position else { return BookPosition(chapterIndex: 0, tokenIndex: 0) }
        return BookPosition(
            chapterIndex: position.chapterIndex,
            tokenIndex: position.tokenIndex
        )
    }
}

@Model
public final class ChapterInfoRecord {
    public var id: UUID = UUID()
    public var book: Book?
    public var chapterIndex: Int = 0
    public var title: String = ""
    public var tokenCount: Int = 0

    public init(chapterIndex: Int, title: String, tokenCount: Int = 0) {
        self.chapterIndex = chapterIndex
        self.title = title
        self.tokenCount = tokenCount
    }
}

@Model
public final class PositionRecord {
    public var id: UUID = UUID()
    public var book: Book?
    public var chapterIndex: Int = 0
    public var tokenIndex: Int = 0
    /// Path B scanned-PDF page (#237). Additive default 0 so existing
    /// stores lightweight-migrate; `(chapterIndex, tokenIndex)` stays the
    /// OCR/text resume cursor and is not overloaded with a page number.
    public var pdfPageIndex: Int = 0
    public var updatedAt: Date = Date()
    /// Seconds played in the session that wrote this position. The §9 sync
    /// conflict rule ("further wins only if newer and played ≥ 30 s") needs it.
    public var lastSessionSeconds: Double = 0

    public init(chapterIndex: Int = 0, tokenIndex: Int = 0, pdfPageIndex: Int = 0) {
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
        self.pdfPageIndex = pdfPageIndex
    }

    public var bookPosition: BookPosition {
        BookPosition(chapterIndex: chapterIndex, tokenIndex: tokenIndex)
    }
}

@Model
public final class Highlight {
    public var id: UUID = UUID()
    public var book: Book?
    public var chapterIndex: Int = 0
    public var tokenIndex: Int = 0
    public var endTokenIndex: Int?
    public var text: String = ""
    public var note: String?
    public var createdAt: Date = Date()

    public init(
        chapterIndex: Int,
        tokenIndex: Int,
        endTokenIndex: Int? = nil,
        text: String,
        note: String? = nil
    ) {
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
        self.endTokenIndex = endTokenIndex
        self.text = text
        self.note = note
    }
}

@Model
public final class Bookmark {
    public var id: UUID = UUID()
    public var book: Book?
    public var chapterIndex: Int = 0
    public var tokenIndex: Int = 0
    public var label: String?
    public var createdAt: Date = Date()

    public init(chapterIndex: Int, tokenIndex: Int, label: String? = nil) {
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
        self.label = label
    }
}

@Model
public final class Collection {
    public var id: UUID = UUID()
    public var name: String = ""
    public var sortOrder: Int = 0
    public var createdAt: Date = Date()
    // Inverse side of Book.collections — no @Relationship here: declaring the
    // macro on both sides is a circular-reference error in SwiftData.
    // Optional to-many for CloudKit mirroring (§9, workstream F).
    public var books: [Book]? = []

    public init(name: String, sortOrder: Int = 0) {
        self.name = name
        self.sortOrder = sortOrder
    }
}

/// Per-book overrides; nil fields fall back to GlobalSettings / @AppStorage (SPEC §10–§11).
@Model
public final class BookSettings {
    public var id: UUID = UUID()
    public var book: Book?
    public var overrideWPM: Int?
    public var chunkSize: Int?
    public var previewTrailLength: Int?
    public var pageThemeRaw: String?
    public var stripThemeRaw: String?
    public var pageFontSize: Double?
    // ADDITIVE RUN 2 (§29, settings-pacing branch): strip font size and the
    // per-book pacing override. Both optional and nil = global default,
    // so the SwiftData migration is additive-only on existing stores.
    // `pacingConfigJSON` is a JSON-encoded `PacingConfig` (RsvpEngine).
    public var stripFontSize: Double?
    public var pacingConfigJSON: String?

    public init() {}
}

/// Global library/settings record (SPEC §9, §11). Syncs via CloudKit when the
/// `iCloudEnabled` gate is on (workstream F, see SYNC.md). Live per-device
/// reads stay on `@AppStorage` / UserDefaults so launch can read the iCloud
/// gate before a container exists, and so ReaderView keeps observing the
/// same keys. This record is the CloudKit mirror: Settings writes it on
/// every live change, and inbound CloudKit values are copied back into
/// UserDefaults (#99). CloudKit cannot enforce uniqueness, so `unique(in:)`
/// collapses extras onto one record.
@Model
public final class GlobalSettings {
    public var id: UUID = UUID()
    // RSVP (§11)
    public var defaultWPM: Int = 450
    public var perBookSpeedMemory: Bool = true
    public var chunkSize: Int = 1
    public var previewTrailLength: Int = 4
    public var orpColorHex: String = "#FF3B30"
    public var smartPacing: Bool = true
    public var rampIn: Bool = true
    public var pauseAtChapterEnd: Bool = false
    public var titleCardDuration: Double = 1.2
    // Reading (§11)
    // Mirror of @AppStorage defaultReadingMode — live source is @AppStorage.
    public var defaultModeRaw: String = "rsvp"
    // Mirror of @AppStorage paginationMode — live source is @AppStorage.
    public var paginationRaw: String = "paginated"
    public var keepScreenAwake: Bool = true
    public var sessionRecap: Bool = true
    // Library (§11)
    public var finishedThreshold: Double = 0.98
    // Mirror of @AppStorage duplicateBehavior — live source is @AppStorage.
    public var duplicateBehaviorRaw: String = "ask"
    public var iCloudEnabled: Bool = false
    // ADDITIVE RUN 2 (§23, settings-pacing branch): JSON mirror of the
    // §4.3 `PacingConfig` so the advanced pacing values ride the synced
    // GlobalSettings record (SPEC §9/§11). Optional = never mirrored yet.
    // @AppStorage (PacingSettings) remains this device's live source.
    public var pacingConfigJSON: String?

    public init() {}
}

// MARK: - Unique GlobalSettings mirror (#99)
//
// `@AppStorage` remains the live per-device source. This record is the
// CloudKit copy. CloudKit cannot use unique constraints, so every read
// and write goes through `unique(in:)`.

extension GlobalSettings {
    /// The keys whose live `@AppStorage` values ride this record.
    /// Appearance, ORP bold/underline, Push-to-Read, and session resume
    /// keys stay device-local.
    public static let mirroredDefaultsKeys: [String] = [
        SettingsKeys.defaultWPM,
        SettingsKeys.perBookSpeedMemory,
        SettingsKeys.chunkSize,
        SettingsKeys.previewTrailLength,
        SettingsKeys.orpColorHex,
        SettingsKeys.smartPacing,
        SettingsKeys.rampIn,
        SettingsKeys.pauseAtChapterEnd,
        SettingsKeys.titleCardDuration,
        SettingsKeys.defaultReadingMode,
        SettingsKeys.paginationMode,
        SettingsKeys.keepScreenAwake,
        SettingsKeys.sessionRecap,
        SettingsKeys.finishedThreshold,
        SettingsKeys.duplicateBehavior,
        SettingsKeys.iCloudEnabled,
        PacingSettings.length9To12Key,
        PacingSettings.length13PlusKey,
        PacingSettings.commaKey,
        PacingSettings.semicolonColonKey,
        PacingSettings.sentenceEndKey,
        PacingSettings.paragraphEndKey,
        PacingSettings.numberKey,
        PacingSettings.allCapsKey,
        PacingSettings.paragraphFirstKey,
        PacingSettings.urlEmailKey,
        PacingSettings.paragraphBlankBeatKey,
    ]

    /// Returns the single `GlobalSettings` record, creating one if needed
    /// and deleting extras. Winner is the lowest `id.uuidString`; non-default
    /// fields from extras are merged onto a still-default winner so a
    /// customized duplicate is not dropped.
    @MainActor
    @discardableResult
    public static func unique(in context: ModelContext) -> GlobalSettings {
        let records = ((try? context.fetch(FetchDescriptor<GlobalSettings>())) ?? [])
            .sorted { $0.id.uuidString < $1.id.uuidString }
        guard let winner = records.first else {
            let created = GlobalSettings()
            context.insert(created)
            context.saveOrLog("create unique GlobalSettings")
            return created
        }
        guard records.count > 1 else { return winner }
        for extra in records.dropFirst() {
            mergeNonDefault(from: extra, onto: winner)
            context.delete(extra)
        }
        context.saveOrLog("collapse duplicate GlobalSettings records")
        return winner
    }

    /// Two-way reconcile between the unique record and live UserDefaults.
    /// A never-mirrored default record plus already-stored live keys seeds
    /// the record from UserDefaults (upgrade / first mirror). Otherwise the
    /// populated record is copied into UserDefaults so inbound CloudKit
    /// values become the live settings.
    @MainActor
    public static func reconcileLiveSettings(
        in context: ModelContext,
        defaults: UserDefaults = .standard
    ) {
        let record = unique(in: context)
        if recordLooksUnpopulated(record) && liveSettingsAreStored(in: defaults) {
            writeLiveSettings(from: defaults, onto: record)
            context.saveOrLog("seed GlobalSettings from live settings")
            return
        }
        apply(record, to: defaults)
    }

    /// Writes the current live UserDefaults values onto the unique record.
    @MainActor
    public static func mirrorLiveSettings(
        from defaults: UserDefaults = .standard,
        in context: ModelContext
    ) {
        let record = unique(in: context)
        writeLiveSettings(from: defaults, onto: record)
        context.saveOrLog("mirror live settings to GlobalSettings")
    }

    /// Copies this record's mirrored fields into UserDefaults.
    public func applyToLiveSettings(defaults: UserDefaults = .standard) {
        Self.apply(self, to: defaults)
    }

    private static func apply(_ record: GlobalSettings, to defaults: UserDefaults) {
        defaults.set(record.defaultWPM, forKey: SettingsKeys.defaultWPM)
        defaults.set(record.perBookSpeedMemory, forKey: SettingsKeys.perBookSpeedMemory)
        defaults.set(record.chunkSize, forKey: SettingsKeys.chunkSize)
        defaults.set(record.previewTrailLength, forKey: SettingsKeys.previewTrailLength)
        defaults.set(record.orpColorHex, forKey: SettingsKeys.orpColorHex)
        defaults.set(record.pauseAtChapterEnd, forKey: SettingsKeys.pauseAtChapterEnd)
        defaults.set(record.titleCardDuration, forKey: SettingsKeys.titleCardDuration)
        defaults.set(record.defaultModeRaw, forKey: SettingsKeys.defaultReadingMode)
        defaults.set(record.paginationRaw, forKey: SettingsKeys.paginationMode)
        defaults.set(record.keepScreenAwake, forKey: SettingsKeys.keepScreenAwake)
        defaults.set(record.sessionRecap, forKey: SettingsKeys.sessionRecap)
        defaults.set(record.finishedThreshold, forKey: SettingsKeys.finishedThreshold)
        defaults.set(record.duplicateBehaviorRaw, forKey: SettingsKeys.duplicateBehavior)
        defaults.set(record.iCloudEnabled, forKey: SettingsKeys.iCloudEnabled)
        if let config = record.mirroredPacingConfig {
            PacingSettings.saveGlobal(config, defaults: defaults)
        } else {
            defaults.set(record.smartPacing, forKey: SettingsKeys.smartPacing)
            defaults.set(record.rampIn, forKey: SettingsKeys.rampIn)
        }
    }

    private static func writeLiveSettings(from defaults: UserDefaults, onto record: GlobalSettings) {
        record.defaultWPM = storedInt(SettingsKeys.defaultWPM, fallback: SettingsDefaults.defaultWPM, defaults: defaults)
        record.perBookSpeedMemory = storedBool(SettingsKeys.perBookSpeedMemory, fallback: SettingsDefaults.perBookSpeedMemory, defaults: defaults)
        record.chunkSize = storedInt(SettingsKeys.chunkSize, fallback: SettingsDefaults.chunkSize, defaults: defaults)
        record.previewTrailLength = storedInt(SettingsKeys.previewTrailLength, fallback: SettingsDefaults.previewTrailLength, defaults: defaults)
        record.orpColorHex = defaults.string(forKey: SettingsKeys.orpColorHex) ?? SettingsDefaults.orpColorHex
        record.pauseAtChapterEnd = storedBool(SettingsKeys.pauseAtChapterEnd, fallback: SettingsDefaults.pauseAtChapterEnd, defaults: defaults)
        record.titleCardDuration = storedDouble(SettingsKeys.titleCardDuration, fallback: SettingsDefaults.titleCardDuration, defaults: defaults)
        record.defaultModeRaw = defaults.string(forKey: SettingsKeys.defaultReadingMode) ?? SettingsDefaults.defaultReadingMode
        record.paginationRaw = defaults.string(forKey: SettingsKeys.paginationMode) ?? SettingsDefaults.paginationMode
        record.keepScreenAwake = storedBool(SettingsKeys.keepScreenAwake, fallback: SettingsDefaults.keepScreenAwake, defaults: defaults)
        record.sessionRecap = storedBool(SettingsKeys.sessionRecap, fallback: SettingsDefaults.sessionRecap, defaults: defaults)
        record.finishedThreshold = storedDouble(SettingsKeys.finishedThreshold, fallback: SettingsDefaults.finishedThreshold, defaults: defaults)
        record.duplicateBehaviorRaw = defaults.string(forKey: SettingsKeys.duplicateBehavior) ?? SettingsDefaults.duplicateBehavior
        record.iCloudEnabled = storedBool(SettingsKeys.iCloudEnabled, fallback: SettingsDefaults.iCloudEnabled, defaults: defaults)
        let pacing = PacingSettings.globalConfig(defaults: defaults)
        record.smartPacing = pacing.smartPacing
        record.rampIn = pacing.rampInEnabled
        record.pacingConfigJSON = PacingSettings.encode(pacing)
    }

    private static func recordLooksUnpopulated(_ record: GlobalSettings) -> Bool {
        let blank = GlobalSettings()
        return record.defaultWPM == blank.defaultWPM
            && record.perBookSpeedMemory == blank.perBookSpeedMemory
            && record.chunkSize == blank.chunkSize
            && record.previewTrailLength == blank.previewTrailLength
            && record.orpColorHex == blank.orpColorHex
            && record.smartPacing == blank.smartPacing
            && record.rampIn == blank.rampIn
            && record.pauseAtChapterEnd == blank.pauseAtChapterEnd
            && record.titleCardDuration == blank.titleCardDuration
            && record.defaultModeRaw == blank.defaultModeRaw
            && record.paginationRaw == blank.paginationRaw
            && record.keepScreenAwake == blank.keepScreenAwake
            && record.sessionRecap == blank.sessionRecap
            && record.finishedThreshold == blank.finishedThreshold
            && record.duplicateBehaviorRaw == blank.duplicateBehaviorRaw
            && record.iCloudEnabled == blank.iCloudEnabled
            && record.pacingConfigJSON == nil
    }

    private static func liveSettingsAreStored(in defaults: UserDefaults) -> Bool {
        mirroredDefaultsKeys.contains { defaults.object(forKey: $0) != nil }
    }

    private static func mergeNonDefault(from extra: GlobalSettings, onto winner: GlobalSettings) {
        let blank = GlobalSettings()
        if winner.defaultWPM == blank.defaultWPM { winner.defaultWPM = extra.defaultWPM }
        if winner.perBookSpeedMemory == blank.perBookSpeedMemory { winner.perBookSpeedMemory = extra.perBookSpeedMemory }
        if winner.chunkSize == blank.chunkSize { winner.chunkSize = extra.chunkSize }
        if winner.previewTrailLength == blank.previewTrailLength { winner.previewTrailLength = extra.previewTrailLength }
        if winner.orpColorHex == blank.orpColorHex { winner.orpColorHex = extra.orpColorHex }
        if winner.smartPacing == blank.smartPacing { winner.smartPacing = extra.smartPacing }
        if winner.rampIn == blank.rampIn { winner.rampIn = extra.rampIn }
        if winner.pauseAtChapterEnd == blank.pauseAtChapterEnd { winner.pauseAtChapterEnd = extra.pauseAtChapterEnd }
        if winner.titleCardDuration == blank.titleCardDuration { winner.titleCardDuration = extra.titleCardDuration }
        if winner.defaultModeRaw == blank.defaultModeRaw { winner.defaultModeRaw = extra.defaultModeRaw }
        if winner.paginationRaw == blank.paginationRaw { winner.paginationRaw = extra.paginationRaw }
        if winner.keepScreenAwake == blank.keepScreenAwake { winner.keepScreenAwake = extra.keepScreenAwake }
        if winner.sessionRecap == blank.sessionRecap { winner.sessionRecap = extra.sessionRecap }
        if winner.finishedThreshold == blank.finishedThreshold { winner.finishedThreshold = extra.finishedThreshold }
        if winner.duplicateBehaviorRaw == blank.duplicateBehaviorRaw { winner.duplicateBehaviorRaw = extra.duplicateBehaviorRaw }
        if winner.iCloudEnabled == blank.iCloudEnabled { winner.iCloudEnabled = extra.iCloudEnabled }
        if winner.pacingConfigJSON == nil { winner.pacingConfigJSON = extra.pacingConfigJSON }
    }

    private static func storedBool(_ key: String, fallback: Bool, defaults: UserDefaults) -> Bool {
        guard let number = defaults.object(forKey: key) as? NSNumber else { return fallback }
        return number.boolValue
    }

    private static func storedInt(_ key: String, fallback: Int, defaults: UserDefaults) -> Int {
        guard let number = defaults.object(forKey: key) as? NSNumber else { return fallback }
        return number.intValue
    }

    private static func storedDouble(_ key: String, fallback: Double, defaults: UserDefaults) -> Double {
        guard let number = defaults.object(forKey: key) as? NSNumber else { return fallback }
        return number.doubleValue
    }
}

@Model
public final class ReadingSession {
    public var id: UUID = UUID()
    public var book: Book?
    public var startedAt: Date = Date()
    public var endedAt: Date?
    public var wordsRead: Int = 0
    public var activeSeconds: Double = 0
    public var averageWPM: Double = 0
    // [stats #32] Segment positions (SPEC §4.6 session recap / §8 stats):
    // where playback started and ended during this recorded burst.
    public var startChapterIndex: Int = 0
    public var startTokenIndex: Int = 0
    public var endChapterIndex: Int = 0
    public var endTokenIndex: Int = 0

    public init(startedAt: Date = Date()) {
        self.startedAt = startedAt
    }

    public init(startedAt: Date, endedAt: Date?, wordsRead: Int, activeSeconds: Double,
                averageWPM: Double, startChapterIndex: Int = 0, startTokenIndex: Int = 0,
                endChapterIndex: Int = 0, endTokenIndex: Int = 0) {
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.wordsRead = wordsRead
        self.activeSeconds = activeSeconds
        self.averageWPM = averageWPM
        self.startChapterIndex = startChapterIndex
        self.startTokenIndex = startTokenIndex
        self.endChapterIndex = endChapterIndex
        self.endTokenIndex = endTokenIndex
    }
}

// MARK: - Centralized save (#93)

extension ModelContext {
    /// Saves the context, logging any failure instead of swallowing it
    /// with `try?`. Returns whether the save succeeded so user-initiated
    /// paths can surface the failure (keep the editor open, show an
    /// alert) instead of dismissing as if the change had persisted.
    /// Periodic/background saves (position writes) rely on the log: there
    /// is no useful UI to present while the reader is pausing or leaving.
    @discardableResult
    public func saveOrLog(_ operation: String) -> Bool {
        do {
            try save()
            return true
        } catch {
            Logger.persistence.error(
                "SwiftData save failed (\(operation, privacy: .public)): \(error.localizedDescription, privacy: .public)"
            )
            return false
        }
    }
}

private extension Logger {
    static let persistence = Logger(subsystem: "com.willcraig.QuickReader", category: "persistence")
}

// MARK: - Container

public enum QuickReaderModelContainer {
    public static var schema: Schema {
        Schema([
            Book.self,
            ChapterInfoRecord.self,
            PositionRecord.self,
            Highlight.self,
            Bookmark.self,
            Collection.self,
            BookSettings.self,
            GlobalSettings.self,
            ReadingSession.self,
        ])
    }

    /// Local/in-memory container used by previews and tests. The launch
    /// container (with CloudKit per SPEC §9) is built by
    /// `ModelContainerFactory` in QuickReader/Sync/.
    public static func make(inMemoryOnly: Bool = false) throws -> ModelContainer {
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: inMemoryOnly
        )
        return try ModelContainer(for: schema, configurations: [configuration])
    }
}

#if DEBUG
/// Sample data for previews only — never inserted into the on-disk store.
enum PreviewSample {
    @MainActor
    static func makeContainer() -> ModelContainer {
        let container = try! QuickReaderModelContainer.make(inMemoryOnly: true)
        let context = container.mainContext

        let current = Book(
            title: "The Design of Everyday Things",
            author: "Don Norman",
            format: .epub,
            shelf: .currentlyReading
        )
        current.progressFraction = 0.42
        current.wordCount = 78_400
        current.chapterCount = 9
        current.lastReadAt = Date().addingTimeInterval(-3_600)
        current.position = PositionRecord(chapterIndex: 3, tokenIndex: 1_240)
        current.chapters = [
            ChapterInfoRecord(chapterIndex: 0, title: "Preface", tokenCount: 3_100),
            ChapterInfoRecord(chapterIndex: 1, title: "The Psychopathology of Everyday Things", tokenCount: 9_800),
            ChapterInfoRecord(chapterIndex: 2, title: "The Psychology of Everyday Actions", tokenCount: 8_900),
            ChapterInfoRecord(chapterIndex: 3, title: "Knowledge in the Head and in the World", tokenCount: 9_400),
        ]
        context.insert(current)

        let finished = Book(title: "Utilitarianism", author: "John Stuart Mill", format: .epub, shelf: .finished)
        finished.progressFraction = 1
        finished.wordCount = 41_200
        finished.chapterCount = 5
        finished.lastReadAt = Date().addingTimeInterval(-86_400 * 6)
        context.insert(finished)

        let wanted = Book(title: "Computing Machinery and Intelligence", author: "A. M. Turing", format: .pdf, shelf: .wantToRead)
        wanted.wordCount = 12_300
        wanted.chapterCount = 1
        context.insert(wanted)

        context.saveOrLog("preview sample data")
        return container
    }
}
#endif
