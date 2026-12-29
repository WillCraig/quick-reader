import CoreGraphics
import Foundation
import SwiftData
import Testing
import UIKit
import RsvpEngine
import EpubKit
@testable import QuickReader

// #27 (SPEC §7.5 metadata editing) + #28 (SPEC §3/§5/§8 highlights & bookmarks):
// pure normalization/factory/grouping rules + SwiftData round-trips.
// View gestures are not driven here (same convention as ReaderCoreTests).

private func annotationToken(_ text: String, _ index: Int, _ cls: PunctuationClass = .none, chapter: Int = 0) -> Token {
    Token(text: text, chapterIndex: chapter, tokenIndex: index, characterOffset: index * 7,
          isParagraphStart: index == 0, punctuationClass: cls)
}

private var twoChapters: [[Token]] {
    [
        [
            annotationToken("Hello", 0), annotationToken("brave", 1), annotationToken("new", 2),
            annotationToken("world.", 3, .sentenceEnd),
            annotationToken("Second", 4), annotationToken("sentence!", 5, .sentenceEnd),
        ],
        [
            annotationToken("Later", 0, chapter: 1), annotationToken("chapter", 1, chapter: 1),
            annotationToken("words.", 2, .sentenceEnd, chapter: 1),
        ],
    ]
}

@Suite("Metadata draft normalization (§7.5)")
struct BookMetadataDraftTests {
    @Test("Trims fields; empty optionals become nil on apply")
    func normalization() {
        let book = Book(title: "Old", author: "Someone")
        book.seriesName = "Saga"
        book.seriesIndex = 1
        book.language = "en"

        let draft = BookMetadataDraft(
            title: "  New Title ", author: "  New Author ",
            seriesName: "   ", seriesIndexText: "", language: " de "
        )
        #expect(draft.canSave)
        #expect(draft.parsedSeriesIndex == nil)
        draft.apply(to: book)
        #expect(book.title == "New Title")
        #expect(book.author == "New Author")
        #expect(book.seriesName == nil)
        #expect(book.seriesIndex == nil)
        #expect(book.language == "de")
    }

    @Test("Series number parses decimals, rejects non-numbers, empty title never saves")
    func seriesNumberRules() {
        var draft = BookMetadataDraft(
            title: "T", author: "", seriesName: "S", seriesIndexText: "2.5", language: ""
        )
        #expect(draft.isSeriesIndexValid)
        #expect(draft.parsedSeriesIndex == 2.5)
        #expect(draft.canSave)

        draft.seriesIndexText = "two"
        #expect(!draft.isSeriesIndexValid)
        #expect(!draft.canSave)

        draft.seriesIndexText = " 3 "
        #expect(draft.parsedSeriesIndex == 3)

        draft.title = "   "
        #expect(!draft.isTitleValid)
        #expect(!draft.canSave)
    }

    @Test("Series index text round-trips whole and fractional numbers")
    func seriesIndexText() {
        #expect(BookMetadataDraft.seriesIndexText(nil) == "")
        #expect(BookMetadataDraft.seriesIndexText(2) == "2")
        #expect(BookMetadataDraft.seriesIndexText(2.5) == "2.5")
    }

    @Test("Non-finite/out-of-range series numbers are invalid, never trap, never persist (#91)")
    func seriesIndexNonFiniteRejected() {
        var draft = BookMetadataDraft(
            title: "T", author: "", seriesName: "S", seriesIndexText: "2", language: ""
        )
        // "inf"/"nan" spellings and overflow-to-inf all parse as
        // Doubles; they must be invalid rather than reaching Int().
        for text in ["inf", "-inf", "infinity", "nan", "1e400"] {
            draft.seriesIndexText = text
            #expect(!draft.isSeriesIndexValid, "expected \(text) to be invalid")
            #expect(draft.parsedSeriesIndex == nil)
            #expect(!draft.canSave)
        }
        // Negative and beyond-the-sane-range values are invalid too.
        for text in ["-1", "-0.5", "10001", "1e19"] {
            draft.seriesIndexText = text
            #expect(!draft.isSeriesIndexValid, "expected \(text) to be invalid")
            #expect(draft.parsedSeriesIndex == nil)
        }
        // Boundaries inside the range stay valid, fractions included.
        draft.seriesIndexText = "0"
        #expect(draft.isSeriesIndexValid)
        #expect(draft.parsedSeriesIndex == 0)
        draft.seriesIndexText = "0.5"
        #expect(draft.isSeriesIndexValid)
        #expect(draft.parsedSeriesIndex == 0.5)
        draft.seriesIndexText = String(BookMetadataDraft.seriesIndexRange.upperBound)
        #expect(draft.isSeriesIndexValid)

        // The Double -> text direction must not trap on stored junk.
        #expect(BookMetadataDraft.seriesIndexText(.infinity) == "")
        #expect(BookMetadataDraft.seriesIndexText(-.infinity) == "")
        #expect(BookMetadataDraft.seriesIndexText(.nan) == "")
        #expect(BookMetadataDraft.seriesIndexText(1e19) == "")
        #expect(BookMetadataDraft.seriesIndexText(-3) == "")

        // A book already carrying a corrupt index opens with an empty,
        // valid (optional) field instead of crashing the editor.
        let corrupt = Book(title: "T", author: "A")
        corrupt.seriesIndex = .infinity
        let corruptDraft = BookMetadataDraft(book: corrupt)
        #expect(corruptDraft.seriesIndexText == "")
        #expect(corruptDraft.isSeriesIndexValid)
    }

    @Test("Draft initializes from models fields")
    func initFromBook() {
        let book = Book(title: "T", author: "A")
        book.seriesName = "Series"
        book.seriesIndex = 4
        book.language = "fr"
        let draft = BookMetadataDraft(book: book)
        #expect(draft.title == "T")
        #expect(draft.author == "A")
        #expect(draft.seriesName == "Series")
        #expect(draft.seriesIndexText == "4")
        #expect(draft.language == "fr")
    }

    @Test("Photo covers are downscaled under the dimension cap")
    func coverDownscale() {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 1200))
        let big = renderer.image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 2400, height: 1200))
        }
        let data = CoverImagePreparer.jpegData(from: big, maxDimension: 1200)
        #expect(data != nil)
        let decoded = data.flatMap { UIImage(data: $0) }
        #expect(decoded != nil)
        if let decoded {
            #expect(max(decoded.size.width, decoded.size.height) <= 1200)
        }
        #expect(CoverImagePreparer.jpegData(from: Data([0, 1, 2])) == nil)
    }
}

@Suite("Annotation factory (§5/§8 creation)")
struct AnnotationFactoryTests {
    @Test("Sentence highlight covers the sentence containing the position, inclusive end")
    func sentenceHighlight() {
        // Word 1 ("brave") is inside the first sentence 0...3.
        let highlight = AnnotationFactory.sentenceHighlight(
            in: twoChapters,
            at: BookPosition(chapterIndex: 0, tokenIndex: 1),
            note: "  keep this  "
        )
        #expect(highlight != nil)
        #expect(highlight?.chapterIndex == 0)
        #expect(highlight?.tokenIndex == 0)
        #expect(highlight?.endTokenIndex == 3)
        #expect(highlight?.text == "Hello brave new world.")
        #expect(highlight?.note == "keep this")
        #expect(highlight?.targetPosition == BookPosition(chapterIndex: 0, tokenIndex: 0))

        // Second sentence, second chapter.
        let later = AnnotationFactory.sentenceHighlight(
            in: twoChapters,
            at: BookPosition(chapterIndex: 1, tokenIndex: 2)
        )
        #expect(later?.text == "Later chapter words.")
        #expect(later?.endTokenIndex == 2)

        // Out-of-range positions clamp inside the chapter instead of failing.
        let clamped = AnnotationFactory.sentenceHighlight(
            in: twoChapters,
            at: BookPosition(chapterIndex: 0, tokenIndex: 999)
        )
        #expect(clamped?.text == "Second sentence!")
        #expect(clamped?.tokenIndex == 4)
        #expect(clamped?.endTokenIndex == 5)
    }

    @Test("No token stream yields no sentence highlight")
    func sentenceHighlightEmpty() {
        #expect(AnnotationFactory.sentenceHighlight(in: [], at: BookPosition(chapterIndex: 0, tokenIndex: 0)) == nil)
        #expect(AnnotationFactory.sentenceHighlight(in: [[]], at: BookPosition(chapterIndex: 0, tokenIndex: 0)) == nil)
        #expect(AnnotationFactory.sentenceHighlight(in: twoChapters, at: BookPosition(chapterIndex: 9, tokenIndex: 0)) == nil)
    }

    @Test("Explicit range highlight clamps end to start and trims empty notes to nil")
    func explicitRange() {
        let highlight = AnnotationFactory.makeHighlight(
            chapterIndex: 1, tokenIndex: 5, endTokenIndex: 2, text: "x", note: "   "
        )
        #expect(highlight.tokenIndex == 5)
        #expect(highlight.endTokenIndex == 5)
        #expect(highlight.note == nil)
    }

    @Test("Quote text joins a clamped token range")
    func quoteText() {
        #expect(AnnotationFactory.quoteText(chapters: twoChapters, chapterIndex: 0, tokenRange: 1..<3) == "brave new")
        #expect(AnnotationFactory.quoteText(chapters: twoChapters, chapterIndex: 0, tokenRange: 4..<99) == "Second sentence!")
        #expect(AnnotationFactory.quoteText(chapters: twoChapters, chapterIndex: 7, tokenRange: 0..<1) == nil)
        #expect(AnnotationFactory.quoteText(chapters: twoChapters, chapterIndex: 0, tokenRange: 2..<2) == nil)
    }

    @Test("Duplicate detection matches chapter + start + inclusive end")
    func duplicates() {
        let existing = AnnotationFactory.makeHighlight(chapterIndex: 0, tokenIndex: 0, endTokenIndex: 3, text: "s")
        #expect(AnnotationFactory.containsHighlight([existing], chapterIndex: 0, tokenIndex: 0, endTokenIndex: 3))
        #expect(!AnnotationFactory.containsHighlight([existing], chapterIndex: 0, tokenIndex: 0, endTokenIndex: 2))
        #expect(!AnnotationFactory.containsHighlight([existing], chapterIndex: 1, tokenIndex: 0, endTokenIndex: 3))
        #expect(!AnnotationFactory.containsHighlight([], chapterIndex: 0, tokenIndex: 0, endTokenIndex: 3))
    }

    @Test("Bookmarks carry the exact §4.2 target and a trimmed label")
    func bookmarkFactory() {
        let bookmark = AnnotationFactory.makeBookmark(
            at: BookPosition(chapterIndex: 2, tokenIndex: 41), label: "  payoff "
        )
        #expect(bookmark.targetPosition == BookPosition(chapterIndex: 2, tokenIndex: 41))
        #expect(bookmark.label == "payoff")
        #expect(AnnotationFactory.makeBookmark(at: BookPosition(chapterIndex: 0, tokenIndex: 0), label: " ").label == nil)
    }
}

@Suite("Annotation grouping (§8 Book Sheet lists)")
struct AnnotationGroupingTests {
    @Test("Groups sort by chapter then token, with chapter titles")
    func grouping() {
        let late = AnnotationFactory.makeHighlight(chapterIndex: 1, tokenIndex: 2, endTokenIndex: 2, text: "later")
        let earlyWord = AnnotationFactory.makeHighlight(chapterIndex: 0, tokenIndex: 4, endTokenIndex: 5, text: "second")
        let firstWord = AnnotationFactory.makeHighlight(chapterIndex: 0, tokenIndex: 0, endTokenIndex: 3, text: "first")

        let groups = AnnotationGrouping.groupHighlights([late, earlyWord, firstWord]) { "Chapter \($0 + 1)" }
        #expect(groups.count == 2)
        #expect(groups[0].chapterIndex == 0)
        #expect(groups[0].chapterTitle == "Chapter 1")
        #expect(groups[0].items.map(\.text) == ["first", "second"])
        #expect(groups[1].chapterIndex == 1)
        #expect(groups[1].items.map(\.text) == ["later"])
    }

    @Test("Bookmarks group the same way; empty input yields no groups")
    func bookmarkGrouping() {
        let a = AnnotationFactory.makeBookmark(at: BookPosition(chapterIndex: 0, tokenIndex: 9))
        let b = AnnotationFactory.makeBookmark(at: BookPosition(chapterIndex: 0, tokenIndex: 1))
        let groups = AnnotationGrouping.groupBookmarks([a, b]) { _ in "Only chapter" }
        #expect(groups.count == 1)
        #expect(groups[0].items.map(\.tokenIndex) == [1, 9])
        #expect(AnnotationGrouping.groupBookmarks([]) { _ in "x" }.isEmpty)
        #expect(AnnotationGrouping.groupHighlights([]) { _ in "x" }.isEmpty)
    }
}

// Serialized + temp-file store via the shared helper (issue #150):
// parallel in-memory SwiftData stores intermittently fail saves with
// "No eligible connection available" (SQLite memory-store connection
// pool, iOS 27 simulator under load). A file-backed store per test
// avoids that pool and is cleaned up after.
@Suite("Metadata + annotation persistence (§7.5/§9)", .serialized)
struct MetadataAnnotationPersistenceTests {

    @MainActor
    @Test("Edited metadata and annotations round-trip through SwiftData")
    func roundTrip() throws {
        let (container, url) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: url) }
        let context = container.mainContext

        let book = Book(title: "Draft Title", author: "Draft Author", format: .epub)
        book.seriesName = "Old Series"
        book.seriesIndex = 1
        context.insert(book)

        // Apply a §7.5 edit exactly as the editor sheet does.
        BookMetadataDraft(
            title: "Edited Title", author: "Edited Author",
            seriesName: "New Series", seriesIndexText: "2.5", language: "en"
        ).apply(to: book)

        let highlight = AnnotationFactory.makeHighlight(
            chapterIndex: 0, tokenIndex: 0, endTokenIndex: 3,
            text: "Hello brave new world.", note: "opening"
        )
        highlight.book = book
        context.insert(highlight)

        let bookmark = AnnotationFactory.makeBookmark(
            at: BookPosition(chapterIndex: 0, tokenIndex: 4), label: "second half"
        )
        bookmark.book = book
        context.insert(bookmark)
        try context.save()

        // Fresh context: reads must come back from the store, not memory.
        let verify = ModelContext(container)
        let books = try verify.fetch(FetchDescriptor<Book>())
        #expect(books.count == 1)
        #expect(books.first?.title == "Edited Title")
        #expect(books.first?.author == "Edited Author")
        #expect(books.first?.seriesName == "New Series")
        #expect(books.first?.seriesIndex == 2.5)
        #expect(books.first?.language == "en")

        let highlights = try verify.fetch(FetchDescriptor<Highlight>())
        #expect(highlights.count == 1)
        #expect(highlights.first?.text == "Hello brave new world.")
        #expect(highlights.first?.endTokenIndex == 3)
        #expect(highlights.first?.note == "opening")
        #expect(highlights.first?.targetPosition == BookPosition(chapterIndex: 0, tokenIndex: 0))
        #expect(highlights.first?.book?.title == "Edited Title")

        let bookmarks = try verify.fetch(FetchDescriptor<Bookmark>())
        #expect(bookmarks.count == 1)
        #expect(bookmarks.first?.label == "second half")
        #expect(bookmarks.first?.targetPosition == BookPosition(chapterIndex: 0, tokenIndex: 4))

        // Delete persists too (Book Sheet swipe-to-delete path).
        if let stored = highlights.first { verify.delete(stored) }
        try verify.save()
        let afterDelete = ModelContext(container)
        #expect(try afterDelete.fetch(FetchDescriptor<Highlight>()).isEmpty)
        #expect(try afterDelete.fetch(FetchDescriptor<Bookmark>()).count == 1)
    }

    @MainActor
    @Test("Navigation target written to the book position is what the reader opens")
    func navigationTarget() throws {
        let (container, url) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: url) }
        let context = container.mainContext
        let book = Book(title: "T", author: "A")
        book.position = PositionRecord(chapterIndex: 0, tokenIndex: 0)
        context.insert(book)
        try context.save()

        let highlight = AnnotationFactory.makeHighlight(
            chapterIndex: 2, tokenIndex: 41, endTokenIndex: 45, text: "passage"
        )
        let positionsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("qr-book-sheet-jump-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: positionsDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: positionsDirectory) }
        // Same write BookSheetView.navigate(to:) performs before presenting.
        #expect(BookSheetJump.persist(
            to: highlight.targetPosition,
            book: book,
            context: context,
            fileStore: PositionFileStore(directory: positionsDirectory)
        ))

        let verify = ModelContext(container)
        let fetched = try verify.fetch(FetchDescriptor<Book>()).first
        #expect(fetched?.bookPosition == BookPosition(chapterIndex: 2, tokenIndex: 41))
    }

    /// Issue #235: a Book Sheet jump must be the position the reader
    /// opens to, even when a nearer older crash-safe file exists and
    /// the previous session played under 30 s (SPEC §9 case (c′)).
    @MainActor
    @Test("Book Sheet jump survives restore against a nearer older short-session file")
    func bookSheetJumpSurvivesShortSessionRestore() throws {
        try assertJumpSurvivesRestore(
            jump: BookPosition(chapterIndex: 2, tokenIndex: 0),
            label: "chapter"
        )
    }

    @MainActor
    @Test("Highlight jump survives restore against a nearer older short-session file")
    func highlightJumpSurvivesShortSessionRestore() throws {
        let highlight = AnnotationFactory.makeHighlight(
            chapterIndex: 2, tokenIndex: 41, endTokenIndex: 45, text: "passage"
        )
        try assertJumpSurvivesRestore(jump: highlight.targetPosition, label: "highlight")
    }

    @MainActor
    @Test("Bookmark jump survives restore against a nearer older short-session file")
    func bookmarkJumpSurvivesShortSessionRestore() throws {
        let bookmark = AnnotationFactory.makeBookmark(
            at: BookPosition(chapterIndex: 1, tokenIndex: 12), label: "payoff"
        )
        try assertJumpSurvivesRestore(jump: bookmark.targetPosition, label: "bookmark")
    }

    /// Same stores `ReaderView.apply(cache:)` feeds `PositionRestorePolicy`.
    /// Before the jump the file is nearer and older and the previous
    /// session is under 30 s, so a store-only write would lose to case (c′).
    @MainActor
    private func assertJumpSurvivesRestore(jump: BookPosition, label: String) throws {
        let (container, url) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: url) }
        let context = container.mainContext

        let nearer = BookPosition(chapterIndex: 0, tokenIndex: 5)
        let previousUpdatedAt = Date().addingTimeInterval(-60)
        let shortSessionSeconds = 10.0
        let book = Book(title: "T", author: "A")
        let record = PositionRecord(chapterIndex: nearer.chapterIndex, tokenIndex: nearer.tokenIndex)
        record.updatedAt = previousUpdatedAt
        record.lastSessionSeconds = shortSessionSeconds
        book.position = record
        context.insert(book)
        try context.save()

        let positionsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("qr-book-sheet-jump-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: positionsDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: positionsDirectory) }
        let fileStore = PositionFileStore(directory: positionsDirectory)
        try fileStore.save(PersistedPosition(
            bookID: book.id,
            position: nearer,
            updatedAt: previousUpdatedAt,
            sessionSeconds: shortSessionSeconds
        ))

        // Same write BookSheetView.navigate(to:) performs before presenting.
        #expect(BookSheetJump.persist(
            to: jump,
            book: book,
            context: context,
            fileStore: fileStore
        ))

        let stored = book.position.map {
            PositionSnapshot(
                position: $0.bookPosition,
                updatedAt: $0.updatedAt,
                lastSessionSeconds: $0.lastSessionSeconds
            )
        }
        let file = fileStore.load(bookID: book.id)
        #expect(file?.position == jump, "\(label) jump should also land in the crash-safe file")
        let restored = PositionRestorePolicy.resolvedPosition(
            stored: stored,
            file: file,
            chapterTokenCounts: [100, 100, 100]
        )
        #expect(restored == jump, "\(label) jump should be the restored open position")
        #expect(shortSessionSeconds < PositionConflictResolver.minimumSessionSecondsForFurtherPosition)
        #expect(jump > nearer)
        #expect(book.position?.lastSessionSeconds == shortSessionSeconds)
    }
}

// #27 remainder (SPEC §7.5): the book-images cover picker shows only
// for EPUB, labels cells from alt/file name, puts the declared cover
// first, and preps the pick through the same downscale as photos.
@Suite("Cover-from-book-images picker logic (§7.5, #27 remainder)")
struct CoverImagePickerLogicTests {

    private func ref(_ href: String, alt: String? = nil, cover: Bool = false, mediaType: String = "image/png") -> EpubImageRef {
        EpubImageRef(id: href, href: href, mediaType: mediaType, altText: alt, isDeclaredCover: cover)
    }

    @Test("Picker entry point is EPUB-only; PDFs keep the photo path")
    func epubOnly() {
        #expect(CoverImagePickerLogic.showsBookImagePicker(format: .epub))
        #expect(!CoverImagePickerLogic.showsBookImagePicker(format: .pdf))
    }

    @Test("Cell label prefers trimmed alt text, then file name, then href")
    func displayLabels() {
        #expect(CoverImagePickerLogic.displayLabel(for: ref("OEBPS/images/diagram.png", alt: "  A diagram ")) == "A diagram")
        #expect(CoverImagePickerLogic.displayLabel(for: ref("OEBPS/images/diagram.png", alt: "   ")) == "diagram.png")
        #expect(CoverImagePickerLogic.displayLabel(for: ref("OEBPS/images/diagram.png")) == "diagram.png")
        #expect(CoverImagePickerLogic.displayLabel(for: ref("diagram.png")) == "diagram.png")
    }

    @Test("Declared cover sorts first; the rest keep manifest order")
    func ordering() {
        let refs = [
            ref("OEBPS/images/frontispiece.png"),
            ref("OEBPS/images/cover.png", cover: true),
            ref("OEBPS/images/map.png"),
        ]
        #expect(CoverImagePickerLogic.sortedForDisplay(refs).map(\.href) == [
            "OEBPS/images/cover.png",
            "OEBPS/images/frontispiece.png",
            "OEBPS/images/map.png",
        ])
        #expect(CoverImagePickerLogic.sortedForDisplay([]).isEmpty)
    }

    @Test("Picked image bytes are downscaled like photo covers; garbage yields nil")
    func preparedCoverData() {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 1200))
        let big = renderer.image { ctx in
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 2400, height: 1200))
        }
        guard let raw = big.jpegData(compressionQuality: 0.9) else {
            Issue.record("fixture JPEG encode failed")
            return
        }
        let prepared = CoverImagePickerLogic.preparedCoverData(from: raw)
        #expect(prepared != nil)
        let decoded = prepared.flatMap { UIImage(data: $0) }
        #expect(decoded != nil)
        if let decoded {
            #expect(max(decoded.size.width, decoded.size.height) <= 1200)
        }
        #expect(CoverImagePickerLogic.preparedCoverData(from: Data([0, 1, 2])) == nil)
    }

    @Test("Parsed-book accessor serves placed bytes and the declared cover by href")
    func parsedBookAccessor() {
        let coverBytes = Data([0x89, 0x50, 0x4E, 0x47, 1])
        let diagramBytes = Data([0x89, 0x50, 0x4E, 0x47, 2])
        let book = EpubBook(
            metadata: EpubMetadata(title: "T", authors: ["A"]),
            chapters: [],
            images: [
                ref("OEBPS/images/cover.png", cover: true),
                ref("OEBPS/images/diagram.png", alt: "A diagram"),
                ref("OEBPS/images/unplaced.png"),
            ],
            coverData: coverBytes,
            imageDataByHref: ["OEBPS/images/diagram.png": diagramBytes]
        )
        #expect(book.declaredCoverHref == "OEBPS/images/cover.png")
        #expect(book.imageData(forHref: "OEBPS/images/diagram.png") == diagramBytes)
        #expect(book.imageData(forHref: "OEBPS/images/cover.png") == coverBytes)
        // Unplaced manifest images stay in the source file (§7.1 step
        // 5); the lightweight EpubImageArchive API serves those.
        #expect(book.imageData(forHref: "OEBPS/images/unplaced.png") == nil)
        #expect(book.imageData(forHref: "OEBPS/images/absent.png") == nil)
    }
}
