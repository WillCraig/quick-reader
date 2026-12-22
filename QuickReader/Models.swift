import Foundation
import SwiftData

// MARK: - Shared token contract (SPEC §4.2)
//
// These types are the cross-workstream contract. The canonical token stream
// for a book is a cached, regenerable file per book (SPEC §9) — tokens are
// deliberately NOT modeled in SwiftData.

public enum PunctuationClass: String, Codable, Sendable {
    case none
    case comma
    case semicolonColon
    case sentenceEnd
    case paragraphEnd
    case other
}

public struct Token: Codable, Equatable, Sendable {
    public var text: String
    public var chapterIndex: Int
    public var tokenIndex: Int
    public var characterOffset: Int
    public var isParagraphStart: Bool
    public var isHeading: Bool
    public var isItalic: Bool
    public var isBold: Bool
    public var punctuationClass: PunctuationClass

    public init(
        text: String,
        chapterIndex: Int,
        tokenIndex: Int,
        characterOffset: Int,
        isParagraphStart: Bool,
        isHeading: Bool,
        isItalic: Bool,
        isBold: Bool,
        punctuationClass: PunctuationClass
    ) {
        self.text = text
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
        self.characterOffset = characterOffset
        self.isParagraphStart = isParagraphStart
        self.isHeading = isHeading
        self.isItalic = isItalic
        self.isBold = isBold
        self.punctuationClass = punctuationClass
    }
}

public struct FootnoteRef: Codable, Equatable, Sendable {
    public var id: String
    public var chapterIndex: Int
    public var text: String

    public init(id: String, chapterIndex: Int, text: String) {
        self.id = id
        self.chapterIndex = chapterIndex
        self.text = text
    }
}

/// Single source of truth for position (SPEC §4.2): page numbers are derived,
/// never stored.
public struct BookPosition: Codable, Equatable, Sendable, Comparable {
    public var chapterIndex: Int
    public var tokenIndex: Int

    public init(chapterIndex: Int, tokenIndex: Int) {
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
    }

    public static func < (lhs: BookPosition, rhs: BookPosition) -> Bool {
        if lhs.chapterIndex != rhs.chapterIndex {
            return lhs.chapterIndex < rhs.chapterIndex
        }
        return lhs.tokenIndex < rhs.tokenIndex
    }
}

// MARK: - Enums stored as raw strings

public enum BookFormat: String, Codable, CaseIterable, Sendable {
    case epub = "EPUB"
    case pdf = "PDF"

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
        Int((progressFraction * 100).rounded())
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
    public var updatedAt: Date = Date()
    /// Seconds played in the session that wrote this position. The §9 sync
    /// conflict rule ("further wins only if newer and played ≥ 30 s") needs it.
    public var lastSessionSeconds: Double = 0

    public init(chapterIndex: Int = 0, tokenIndex: Int = 0) {
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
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

    public init() {}
}

/// Global library/settings record (SPEC §9, §11). Syncs via CloudKit when the
/// `iCloudEnabled` gate is on (workstream F, see SYNC.md); the Settings UI
/// skeleton still binds trivial controls to @AppStorage for now.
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
    public var defaultModeRaw: String = "rsvp"
    public var paginationRaw: String = "paginated"
    public var keepScreenAwake: Bool = true
    public var sessionRecap: Bool = true
    // Library (§11)
    public var finishedThreshold: Double = 0.98
    public var duplicateBehaviorRaw: String = "ask"
    public var iCloudEnabled: Bool = false

    public init() {}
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

    public init(startedAt: Date = Date()) {
        self.startedAt = startedAt
    }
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

        try? context.save()
        return container
    }
}
#endif
