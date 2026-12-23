import Foundation
import XCTest

@testable import EpubKit
import RsvpEngine

/// Issue #24: generic builders, ranked search, and the versioned
/// persisted index file (SPEC §5, §7.1 step 6, §9). Token fixtures are
/// built in code; no real book bytes involved.
final class FullTextIndexTests: XCTestCase {

    private func token(_ text: String, chapter: Int = 0, index: Int) -> Token {
        Token(text: text, chapterIndex: chapter, tokenIndex: index, characterOffset: index * 7)
    }

    /// Two chapters as a token cache would store them. Note the stamped
    /// `chapterIndex` on chapter 1's tokens is deliberately wrong (0) —
    /// `init(tokenChapters:)` must trust the array coordinates.
    private var tokenChapters: [[Token]] {
        [
            [
                token("The", index: 0), token("Harbor.", index: 1),
                token("lights", index: 2), token("the", index: 3),
                token("harbor", index: 4), token("again!", index: 5),
            ],
            [
                token("A", chapter: 0, index: 0), token("new", chapter: 0, index: 1),
                token("harbor", chapter: 0, index: 2), token("now.", chapter: 0, index: 3),
            ],
        ]
    }

    // MARK: - Builders (exact §4.2 positions)

    func testTokenChaptersBuilderUsesArrayCoordinates() {
        let index = FullTextIndex(tokenChapters: tokenChapters)
        XCTAssertEqual(index.positions(ofTerm: "harbor"), [
            BookPosition(chapterIndex: 0, tokenIndex: 1),
            BookPosition(chapterIndex: 0, tokenIndex: 4),
            BookPosition(chapterIndex: 1, tokenIndex: 2),
        ])
        XCTAssertEqual(index.search("harbor"), index.positions(ofTerm: "HARBOR."))
        XCTAssertEqual(index.search("the harbor"), [
            BookPosition(chapterIndex: 0, tokenIndex: 0),
            BookPosition(chapterIndex: 0, tokenIndex: 3),
        ])
        XCTAssertEqual(index.search(""), [])
        XCTAssertEqual(index.search("   "), [])
        XCTAssertEqual(index.search("missing"), [])
        XCTAssertGreaterThan(index.postingCount, 0)
        XCTAssertEqual(index.postingCount, 10) // every fixture token is alphanumeric-bearing
    }

    func testFlatTokensBuilderUsesStampedPositions() {
        // PDF reflow shape: one flat stream, each token stamped (§7.2).
        let flat = [
            token("alpha", chapter: 0, index: 0), token("beta", chapter: 0, index: 1),
            token("alpha", chapter: 1, index: 0), token("gamma.", chapter: 1, index: 1),
        ]
        let index = FullTextIndex(tokens: flat)
        XCTAssertEqual(index.search("alpha"), [
            BookPosition(chapterIndex: 0, tokenIndex: 0),
            BookPosition(chapterIndex: 1, tokenIndex: 0),
        ])
        // Phrase search must not cross the chapter boundary.
        XCTAssertEqual(index.search("beta alpha"), [])
        XCTAssertEqual(index.search("alpha gamma"), [BookPosition(chapterIndex: 1, tokenIndex: 0)])
    }

    func testPunctuationOnlyTokensAreNotIndexed() {
        let index = FullTextIndex(tokenChapters: [[
            token("—", index: 0), token("word", index: 1), token("...", index: 2),
        ]])
        XCTAssertEqual(index.termCount, 1)
        XCTAssertEqual(index.postingCount, 1)
        XCTAssertEqual(index.search("word"), [BookPosition(chapterIndex: 0, tokenIndex: 1)])
    }

    // MARK: - Ranked search

    func testRankedSearchPutsPhraseHitsBeforeScatteredHits() {
        let chapters: [[Token]] = [[
            token("the", index: 0), token("quick", index: 1), token("brown", index: 2),
            token("fox", index: 3), token("quick", index: 4), token("slow", index: 5),
            token("brown", index: 6),
        ]]
        let index = FullTextIndex(tokenChapters: chapters)
        let hits = index.rankedSearch("quick brown")
        // Phrase at token 1 ranks first; the scattered pair anchored at
        // token 4 (both terms in the chapter, not consecutive) follows.
        XCTAssertEqual(hits.map(\.position), [
            BookPosition(chapterIndex: 0, tokenIndex: 1),
            BookPosition(chapterIndex: 0, tokenIndex: 4),
        ])
        XCTAssertEqual(hits.map(\.isPhraseMatch), [true, false])
        XCTAssertEqual(hits.map(\.matchedTermCount), [2, 2])
    }

    func testRankedSearchSingleTermIsReadingOrderAndLimitAppliesAfterRanking() {
        let index = FullTextIndex(tokenChapters: tokenChapters)
        let hits = index.rankedSearch("the")
        XCTAssertEqual(hits.map(\.position), [
            BookPosition(chapterIndex: 0, tokenIndex: 0),
            BookPosition(chapterIndex: 0, tokenIndex: 3),
        ])
        XCTAssertTrue(hits.allSatisfy(\.isPhraseMatch))

        // With a limit of 1 the phrase hit still wins over scattered hits.
        let phraseFirst = FullTextIndex(tokenChapters: [[
            token("quick", index: 0), token("slow", index: 1),
            token("brown", index: 2), token("quick", index: 3), token("brown", index: 4),
        ]]).rankedSearch("quick brown", limit: 1)
        XCTAssertEqual(phraseFirst.map(\.position), [BookPosition(chapterIndex: 0, tokenIndex: 3)])
        XCTAssertEqual(phraseFirst.first?.isPhraseMatch, true)
    }

    func testRankedSearchEmptyAndAbsentQueries() {
        let index = FullTextIndex(tokenChapters: tokenChapters)
        XCTAssertEqual(index.rankedSearch(""), [])
        XCTAssertEqual(index.rankedSearch("zzz"), [])
        XCTAssertEqual(index.rankedSearch("harbor zzz"), [])
    }

    // MARK: - Persistence (§9 beside the token cache, versioned)

    func testPersistenceRoundTripThroughFile() throws {
        let index = FullTextIndex(tokenChapters: tokenChapters)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FullTextIndexTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertEqual(
            FullTextIndexStore.fileName(forTokenCacheFileName: "abc-123.tokens.json"),
            "abc-123.searchindex.json")
        XCTAssertEqual(
            FullTextIndexStore.fileName(forTokenCacheFileName: "abc-123.tokens"),
            "abc-123.searchindex.json")

        try FullTextIndexStore.save(index, tokenCount: 10, chapterCount: 2,
                                    tokenCacheFileName: "abc-123.tokens.json", in: dir)
        let url = FullTextIndexStore.url(forTokenCacheFileName: "abc-123.tokens.json", in: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let file = try XCTUnwrap(FullTextIndexStore.load(from: url))
        XCTAssertEqual(file.version, FullTextIndexFile.currentVersion)
        XCTAssertEqual(file.tokenCount, 10)
        XCTAssertEqual(file.chapterCount, 2)
        XCTAssertEqual(file.index, index)
        XCTAssertEqual(FullTextIndexStore.loadIndex(tokenCacheFileName: "abc-123.tokens.json", in: dir), index)

        // Missing file loads as nil (caller rebuilds — §9).
        XCTAssertNil(FullTextIndexStore.loadIndex(tokenCacheFileName: "absent.tokens.json", in: dir))
    }

    func testUnsupportedVersionAndCorruptDataLoadAsNil() throws {
        let future = FullTextIndexFile(version: 999, tokenCount: 1, chapterCount: 1, entries: [
            "harbor": [BookPosition(chapterIndex: 0, tokenIndex: 1)],
        ])
        let futureData = try FullTextIndexStore.encode(future)
        XCTAssertNil(FullTextIndexStore.decode(futureData),
                     "a future-version file must not be served as a current index")

        XCTAssertNil(FullTextIndexStore.decode(Data("not json".utf8)))
        XCTAssertNil(FullTextIndexStore.decode(Data()))

        // Legacy bare FullTextIndex JSON (pre-#24 in-memory shape) still decodes.
        let legacy = try JSONEncoder().encode(FullTextIndex(tokenChapters: tokenChapters))
        let decoded = try XCTUnwrap(FullTextIndexStore.decode(legacy))
        XCTAssertEqual(decoded.version, FullTextIndexFile.currentVersion)
        XCTAssertEqual(decoded.index.search("harbor").count, 3)
    }

    func testParsedBookIndexSurvivesPersistenceRoundTrip() throws {
        // The in-memory index EpubParser builds (§7.1 step 6) must be the
        // same index that comes back from disk.
        let index = FullTextIndex(tokenChapters: tokenChapters)
        let data = try FullTextIndexStore.encode(FullTextIndexFile(index: index, tokenCount: 10, chapterCount: 2))
        let back = try XCTUnwrap(FullTextIndexStore.decode(data))
        XCTAssertEqual(back.index.rankedSearch("the harbor").map(\.position).first,
                       BookPosition(chapterIndex: 0, tokenIndex: 0))
    }
}
