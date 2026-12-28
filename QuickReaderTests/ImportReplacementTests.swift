import Foundation
import SwiftData
import Testing
import RsvpEngine
@testable import QuickReader

// MARK: - Duplicate-import replacement migration (#98)
//
// `BookInserter.insert(replacing:)` used to delete the existing Book
// and let the cascade rules take its highlights, bookmarks, reading
// sessions and per-book settings with it; the reading position only
// survived an exact word/chapter-count match. These tests pin the
// migration: annotations/settings are re-pointed at the new record
// (indices remapped when the stream shape changed) and the position
// maps sensibly instead of resetting to the start.

@Suite("Duplicate-import replacement migration (#98)")
struct ImportReplacementTests {

    // MARK: Builders

    private func tokens(chapter: Int, count: Int) -> [Token] {
        (0..<count).map { Token(text: "w\($0)", chapterIndex: chapter, tokenIndex: $0) }
    }

    private func prepared(title: String, chapters: [(String, Int)]) -> PreparedBook {
        PreparedBook(
            title: title, author: "Author", language: nil, seriesName: nil, seriesIndex: nil,
            format: .epub, isOCR: false, isPdfPageMode: false, pdfPageCount: 0,
            ingestionDescription: nil,
            chapters: chapters.enumerated().map {
                PreparedChapter(
                    title: $0.element.0,
                    tokens: tokens(chapter: $0.offset, count: $0.element.1)
                )
            },
            footnotes: [], tableRefs: [], coverData: nil,
            fileHash: "hash-\(title)", sourceFileName: "src-\(title).epub",
            tokenCacheFileName: "cache-\(title).tokens.json"
        )
    }

    /// An existing book as the reader leaves it: two 100-token chapters
    /// ("One"/"Two"), position (1, 50), progress 0.75, one of each
    /// annotation kind, per-book settings, and a collection membership.
    @MainActor
    private func makeExisting(in context: ModelContext) throws -> (
        book: Book, highlight: Highlight, bookmark: Bookmark,
        session: ReadingSession, settings: BookSettings, collection: Collection
    ) {
        let book = Book(title: "Old Title", author: "Author", format: .epub, shelf: .currentlyReading)
        book.wordCount = 200
        book.chapterCount = 2
        book.progressFraction = 0.75
        book.lastReadAt = Date(timeIntervalSince1970: 1_000)
        book.createdAt = Date(timeIntervalSince1970: 500)
        book.chapters = [
            ChapterInfoRecord(chapterIndex: 0, title: "One", tokenCount: 100),
            ChapterInfoRecord(chapterIndex: 1, title: "Two", tokenCount: 100),
        ]
        book.position = PositionRecord(chapterIndex: 1, tokenIndex: 50)

        let highlight = Highlight(
            chapterIndex: 1, tokenIndex: 10, endTokenIndex: 12,
            text: "quoted words", note: "a note"
        )
        highlight.book = book
        book.highlights = [highlight]

        let bookmark = Bookmark(chapterIndex: 1, tokenIndex: 10, label: "mark")
        bookmark.book = book
        book.bookmarks = [bookmark]

        let session = ReadingSession(
            startedAt: Date(timeIntervalSince1970: 2_000), endedAt: Date(timeIntervalSince1970: 2_060),
            wordsRead: 50, activeSeconds: 60, averageWPM: 50,
            startChapterIndex: 1, startTokenIndex: 0,
            endChapterIndex: 1, endTokenIndex: 50
        )
        session.book = book
        book.sessions = [session]

        let settings = BookSettings()
        settings.overrideWPM = 300
        settings.chunkSize = 2
        settings.book = book
        book.settings = settings

        let collection = Collection(name: "Favourites", sortOrder: 0)
        collection.books = [book]
        book.collections = [collection]

        context.insert(book)
        context.insert(highlight)
        context.insert(bookmark)
        context.insert(session)
        context.insert(settings)
        context.insert(collection)
        try context.save()
        return (book, highlight, bookmark, session, settings, collection)
    }

    // MARK: Exact-shape replacement

    @Test("Exact-match replacement migrates annotations, settings and position")
    @MainActor
    func exactMatchReplaceMigratesEverything() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        let existing = try makeExisting(in: context)
        let oldSettingsID = existing.settings.id

        let replacement = prepared(title: "New Title", chapters: [("One", 100), ("Two", 100)])
        let book = BookInserter.insert(replacement, into: context, replacing: existing.book)

        let books = try context.fetch(FetchDescriptor<Book>())
        #expect(books.count == 1)
        #expect(books.first?.id == book.id)

        let highlights = try context.fetch(FetchDescriptor<Highlight>())
        #expect(highlights.count == 1)
        #expect(highlights.first?.book?.id == book.id)
        #expect(highlights.first?.chapterIndex == 1)
        #expect(highlights.first?.tokenIndex == 10)
        #expect(highlights.first?.endTokenIndex == 12)
        #expect(highlights.first?.text == "quoted words")
        #expect(book.highlights?.count == 1)

        let bookmarks = try context.fetch(FetchDescriptor<Bookmark>())
        #expect(bookmarks.count == 1)
        #expect(bookmarks.first?.book?.id == book.id)
        #expect(bookmarks.first?.chapterIndex == 1)
        #expect(bookmarks.first?.tokenIndex == 10)
        #expect(bookmarks.first?.label == "mark")

        let sessions = try context.fetch(FetchDescriptor<ReadingSession>())
        #expect(sessions.count == 1)
        #expect(sessions.first?.book?.id == book.id)
        #expect(sessions.first?.wordsRead == 50)
        #expect(sessions.first?.endChapterIndex == 1)
        #expect(sessions.first?.endTokenIndex == 50)

        #expect(book.settings?.id == oldSettingsID)
        #expect(book.settings?.overrideWPM == 300)
        #expect(book.settings?.chunkSize == 2)

        #expect(book.bookPosition == BookPosition(chapterIndex: 1, tokenIndex: 50))
        #expect(abs(book.progressFraction - 0.75) < 0.001)
        #expect(book.shelf == .currentlyReading)
        #expect(book.lastReadAt == Date(timeIntervalSince1970: 1_000))
        #expect(book.createdAt == Date(timeIntervalSince1970: 500))

        let collections = try context.fetch(FetchDescriptor<Collection>())
        #expect(collections.count == 1)
        #expect(collections.first?.books?.map(\.id) == [book.id])
    }

    // MARK: Slightly different parse — same chapter titles

    @Test("Re-import with different word count keeps annotations and maps the position by chapter title")
    @MainActor
    func differentWordCountMapsByChapterTitle() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        let existing = try makeExisting(in: context)

        // Same titles, slightly different parse: 110 + 120 tokens.
        let replacement = prepared(title: "New Title", chapters: [("One", 110), ("Two", 120)])
        let book = BookInserter.insert(replacement, into: context, replacing: existing.book)

        // Position (1, 50 of 100) in "Two" scales to 60 of 120 — in the
        // same chapter near the old place, NOT reset to the start.
        #expect(book.bookPosition == BookPosition(chapterIndex: 1, tokenIndex: 60))
        #expect(book.bookPosition != BookPosition(chapterIndex: 0, tokenIndex: 0))
        #expect(abs(book.progressFraction - 170.0 / 230.0) < 0.001)

        let highlights = try context.fetch(FetchDescriptor<Highlight>())
        #expect(highlights.count == 1)
        #expect(highlights.first?.book?.id == book.id)
        // 10 * 120/100 = 12, end 12 * 120/100 = 14.4 -> 14.
        #expect(highlights.first?.chapterIndex == 1)
        #expect(highlights.first?.tokenIndex == 12)
        #expect(highlights.first?.endTokenIndex == 14)

        let bookmarks = try context.fetch(FetchDescriptor<Bookmark>())
        #expect(bookmarks.count == 1)
        #expect(bookmarks.first?.book?.id == book.id)
        #expect(bookmarks.first?.chapterIndex == 1)
        #expect(bookmarks.first?.tokenIndex == 12)

        let sessions = try context.fetch(FetchDescriptor<ReadingSession>())
        #expect(sessions.count == 1)
        #expect(sessions.first?.book?.id == book.id)
        #expect(sessions.first?.startChapterIndex == 1)
        #expect(sessions.first?.startTokenIndex == 0)
        #expect(sessions.first?.endChapterIndex == 1)
        #expect(sessions.first?.endTokenIndex == 60)

        #expect(book.settings?.overrideWPM == 300)
    }

    // MARK: Slightly different parse — titles changed too (ratio fallback)

    @Test("Re-import with different word count and titles maps the position by progress ratio")
    @MainActor
    func differentWordCountMapsByRatio() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        let existing = try makeExisting(in: context)

        // No shared titles: (1, 50) is 150/200 = 75% through the old
        // stream, so the mapped place must sit ~75% through the new
        // 230-token stream (chapter 1), never at the start.
        let replacement = prepared(title: "New Title", chapters: [("Gamma", 110), ("Delta", 120)])
        let book = BookInserter.insert(replacement, into: context, replacing: existing.book)

        #expect(book.bookPosition.chapterIndex == 1)
        #expect((60...66).contains(book.bookPosition.tokenIndex))
        #expect(book.bookPosition != BookPosition(chapterIndex: 0, tokenIndex: 0))
        #expect(book.progressFraction > 0.72 && book.progressFraction < 0.78)

        let highlights = try context.fetch(FetchDescriptor<Highlight>())
        #expect(highlights.count == 1)
        #expect(highlights.first?.book?.id == book.id)
        let bookmarks = try context.fetch(FetchDescriptor<Bookmark>())
        #expect(bookmarks.count == 1)
        #expect(bookmarks.first?.book?.id == book.id)
        let sessions = try context.fetch(FetchDescriptor<ReadingSession>())
        #expect(sessions.count == 1)
        #expect(sessions.first?.book?.id == book.id)
        #expect(book.settings?.overrideWPM == 300)
    }

    // MARK: Edge cases

    @Test("Replacing a book with no annotations still maps the position")
    @MainActor
    func replaceBareBook() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext

        let bare = Book(title: "Old", author: "Author", format: .epub, shelf: .currentlyReading)
        bare.wordCount = 200
        bare.chapterCount = 2
        bare.chapters = [
            ChapterInfoRecord(chapterIndex: 0, title: "One", tokenCount: 100),
            ChapterInfoRecord(chapterIndex: 1, title: "Two", tokenCount: 100),
        ]
        bare.position = PositionRecord(chapterIndex: 1, tokenIndex: 50)
        context.insert(bare)
        try context.save()

        let replacement = prepared(title: "New", chapters: [("One", 110), ("Two", 120)])
        let book = BookInserter.insert(replacement, into: context, replacing: bare)

        #expect(book.bookPosition == BookPosition(chapterIndex: 1, tokenIndex: 60))
        #expect(try context.fetch(FetchDescriptor<Highlight>()).count == 0)
        #expect(try context.fetch(FetchDescriptor<Book>()).count == 1)
    }

    @Test("Fresh insert (no replacement) starts at the beginning with no annotations")
    @MainActor
    func freshInsertUnchanged() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext

        let book = BookInserter.insert(
            prepared(title: "Fresh", chapters: [("One", 10), ("Two", 10)]),
            into: context
        )

        #expect(book.bookPosition == BookPosition(chapterIndex: 0, tokenIndex: 0))
        #expect(book.shelf == .wantToRead)
        #expect(book.progressFraction == 0)
        #expect((book.highlights ?? []).isEmpty)
        #expect(book.settings == nil)
    }
}

// MARK: - Position mapper (pure)

@Suite("BookInserter.mappedPosition (#98)")
struct MappedPositionTests {

    private typealias ChapterShape = (title: String, tokenCount: Int)

    private func map(
        chapter: Int, token: Int,
        old: [ChapterShape], oldWords: Int, oldChapterCount: Int,
        new: [ChapterShape], newWords: Int
    ) -> BookPosition {
        BookInserter.mappedPosition(
            from: BookPosition(chapterIndex: chapter, tokenIndex: token),
            oldChapters: old, oldWordCount: oldWords, oldChapterCount: oldChapterCount,
            newChapters: new, newWordCount: newWords
        )
    }

    @Test("Exact shape match keeps the position verbatim (even with new titles)")
    func exactMatchVerbatim() {
        let result = map(
            chapter: 1, token: 50,
            old: [("One", 100), ("Two", 100)], oldWords: 200, oldChapterCount: 2,
            new: [("Alpha", 100), ("Beta", 100)], newWords: 200
        )
        #expect(result == BookPosition(chapterIndex: 1, tokenIndex: 50))
    }

    @Test("Title match scales the token within the matched chapter")
    func titleMatchScales() {
        let result = map(
            chapter: 1, token: 50,
            old: [("One", 100), ("Two", 100)], oldWords: 200, oldChapterCount: 2,
            new: [("One", 110), ("Two", 120)], newWords: 230
        )
        #expect(result == BookPosition(chapterIndex: 1, tokenIndex: 60))
    }

    @Test("Title match tolerates punctuation/case differences")
    func titleMatchNormalized() {
        let result = map(
            chapter: 0, token: 25,
            old: [("Chapter 2: The End", 100)], oldWords: 100, oldChapterCount: 1,
            new: [("chapter 2 — the end", 200), ("Afterword", 50)], newWords: 250
        )
        #expect(result == BookPosition(chapterIndex: 0, tokenIndex: 50))
    }

    @Test("No title match falls back to the global progress ratio")
    func ratioFallback() {
        let result = map(
            chapter: 1, token: 50,
            old: [("One", 100), ("Two", 100)], oldWords: 200, oldChapterCount: 2,
            new: [("Gamma", 110), ("Delta", 120)], newWords: 230
        )
        // 150/200 = 0.75 -> offset 173 of 230 -> chapter 1, token 63.
        #expect(result == BookPosition(chapterIndex: 1, tokenIndex: 63))
    }

    @Test("Ratio mapping clamps into the new stream's bounds")
    func ratioClamps() {
        let result = map(
            chapter: 0, token: 99,
            old: [("One", 100)], oldWords: 100, oldChapterCount: 1,
            new: [("Gamma", 10), ("Delta", 10)], newWords: 20
        )
        #expect(result == BookPosition(chapterIndex: 1, tokenIndex: 9))
    }

    @Test("Empty new stream maps to the start")
    func emptyNewStream() {
        let result = map(
            chapter: 1, token: 50,
            old: [("One", 100), ("Two", 100)], oldWords: 200, oldChapterCount: 2,
            new: [], newWords: 0
        )
        #expect(result == BookPosition(chapterIndex: 0, tokenIndex: 0))
    }
}
