import EpubKit
import Foundation
import RsvpEngine
import Testing
@testable import QuickReader

// Issue #24 tests (SPEC §5, §7.1 step 6, §9): persisted index beside the
// token cache (tmp-dir round-trip through the importer seam), ranked
// hits with snippets, and the honest page-mode unavailable state.
// All fixtures are synthetic tokens built in code — no real book bytes.

private func searchToken(_ text: String, chapter: Int, index: Int) -> Token {
    Token(text: text, chapterIndex: chapter, tokenIndex: index, characterOffset: index * 7)
}

private var sampleChapters: [[Token]] {
    [
        [
            searchToken("The", chapter: 0, index: 0),
            searchToken("quick", chapter: 0, index: 1),
            searchToken("brown", chapter: 0, index: 2),
            searchToken("fox.", chapter: 0, index: 3),
            searchToken("quick", chapter: 0, index: 4),
            searchToken("slow", chapter: 0, index: 5),
            searchToken("brown", chapter: 0, index: 6),
        ],
        [
            searchToken("A", chapter: 1, index: 0),
            searchToken("quick", chapter: 1, index: 1),
            searchToken("finale.", chapter: 1, index: 2),
        ],
    ]
}

private func makePreparedBook(isPdfPageMode: Bool = false, chapters: [[Token]]? = nil) -> PreparedBook {
    PreparedBook(
        title: "Synthetic", author: "Test", language: "en", seriesName: nil, seriesIndex: nil,
        format: .epub, isOCR: false, isPdfPageMode: isPdfPageMode, pdfPageCount: 0,
        ingestionDescription: nil,
        chapters: (chapters ?? sampleChapters).enumerated().map {
            PreparedChapter(title: "Chapter \($0.offset + 1)", tokens: $0.element)
        },
        footnotes: [], tableRefs: [], coverData: nil,
        fileHash: "deadbeef", sourceFileName: "synthetic.epub",
        tokenCacheFileName: "synthetic.tokens.json"
    )
}

@Suite("Persisted search index beside token cache (#24, §9)")
struct SearchIndexPersistenceTests {
    @Test("Importer persists index; it reloads with exact positions")
    func roundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SearchIndexTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let prepared = makePreparedBook()
        #expect(prepared.searchIndexFileName == "synthetic.searchindex.json")

        try await BookImporter().persistSearchIndex(for: prepared, directory: dir)

        let indexURL = dir.appendingPathComponent(prepared.searchIndexFileName)
        #expect(FileManager.default.fileExists(atPath: indexURL.path))

        let loaded = try #require(BookImporter.loadSearchIndex(
            tokenCacheFileName: prepared.tokenCacheFileName, directory: dir))
        #expect(loaded.search("quick") == [
            BookPosition(chapterIndex: 0, tokenIndex: 1),
            BookPosition(chapterIndex: 0, tokenIndex: 4),
            BookPosition(chapterIndex: 1, tokenIndex: 1),
        ])
        #expect(loaded.search("quick brown") == [BookPosition(chapterIndex: 0, tokenIndex: 1)])
    }

    @Test("Missing index loads as nil (pre-#24 imports rebuild lazily)")
    func missingIndexIsNil() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SearchIndexTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(BookImporter.loadSearchIndex(tokenCacheFileName: "synthetic.tokens.json", directory: dir) == nil)
        #expect(BookImporter.loadSearchIndex(tokenCacheFileName: nil, directory: dir) == nil)
    }

    @Test("Page-mode books persist no index (nothing searchable until OCR)")
    func pageModePersistsNothing() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SearchIndexTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let importer = BookImporter()
        try await importer.persistSearchIndex(for: makePreparedBook(isPdfPageMode: true, chapters: []), directory: dir)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("synthetic.searchindex.json").path))
    }
}

@Suite("Search-in-book hits: ranking + snippets (#24, §5)")
struct SearchInBookHitTests {
    @Test("Phrase hits rank first; scattered hits follow; snippets carry context")
    func rankedHitsWithSnippets() {
        let index = FullTextIndex(tokenChapters: sampleChapters)
        let hits = SearchInBookHit.make(index: index, chapters: sampleChapters,
                                        chapterTitles: ["Opening", "Finale"], query: "quick brown")
        #expect(hits.map(\.position) == [
            BookPosition(chapterIndex: 0, tokenIndex: 1),
            BookPosition(chapterIndex: 0, tokenIndex: 4),
        ])
        #expect(hits.map(\.isPhraseMatch) == [true, false])
        #expect(hits.allSatisfy { $0.chapterTitle == "Opening" })
        #expect(hits[0].snippet.contains("quick brown fox"))
    }

    @Test("Snippet edges, chapter fallback title, and empty inputs")
    func snippetEdges() {
        let first = SearchInBookSnippet.snippet(
            chapters: sampleChapters,
            position: BookPosition(chapterIndex: 0, tokenIndex: 0), radius: 1)
        #expect(first == "The quick…")

        let last = SearchInBookSnippet.snippet(
            chapters: sampleChapters,
            position: BookPosition(chapterIndex: 0, tokenIndex: 6), radius: 1)
        #expect(last == "…slow brown")

        let outOfRange = SearchInBookSnippet.snippet(
            chapters: sampleChapters,
            position: BookPosition(chapterIndex: 9, tokenIndex: 0))
        #expect(outOfRange.isEmpty)

        // No titles array -> "Chapter N" fallback; nil index / empty query -> no hits.
        let index = FullTextIndex(tokenChapters: sampleChapters)
        let hits = SearchInBookHit.make(index: index, chapters: sampleChapters,
                                        chapterTitles: [], query: "finale")
        #expect(hits.first?.chapterTitle == "Chapter 2")
        #expect(SearchInBookHit.make(index: nil, chapters: sampleChapters, chapterTitles: [], query: "quick").isEmpty)
        #expect(SearchInBookHit.make(index: index, chapters: sampleChapters, chapterTitles: [], query: "").isEmpty)
    }

    @Test("Unavailable states are honest: page-mode names OCR, empty book names no text")
    func unavailableStates() {
        #expect(SearchInBookView.unavailableMessage(isPdfPageMode: true, hasSearchableText: false)?.contains("OCR") == true)
        #expect(SearchInBookView.unavailableMessage(isPdfPageMode: true, hasSearchableText: true)?.contains("page-mode") == true)
        #expect(SearchInBookView.unavailableMessage(isPdfPageMode: false, hasSearchableText: false)?.contains("no searchable text") == true)
        #expect(SearchInBookView.unavailableMessage(isPdfPageMode: false, hasSearchableText: true) == nil)
    }
}
