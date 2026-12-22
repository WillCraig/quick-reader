import Acceptance
import EpubKit
import Foundation
import XCTest

/// SPEC §13 fixture 6 + §7.1 import budget + §17 position sync, against a
/// generated 520-page synthetic novel (no real/copyrighted book anywhere).
/// Import time is measured here on this Mac in a debug `swift test` build:
/// the 3 s budget (§7.1) is recorded, the hard assert is a generous 10 s
/// CI guard — see ACCEPTANCE.md for the measured number and caveats.
final class EpubAcceptanceTests: XCTestCase {

    func testSyntheticNovelImportTimeWordCountChaptersAndFootnoteExclusion() throws {
        let novel = SyntheticNovelBuilder.make()

        let start = Date()
        let book = try EpubParser.parse(data: novel.data, fileName: "synthetic-novel.epub")
        let elapsed = Date().timeIntervalSince(start)
        print("[Acceptance] synthetic novel (\(novel.expectedWordCount) tokens, "
            + "\(novel.expectedChapterCount) chapters) import: "
            + String(format: "%.3f", elapsed)
            + " s — §7.1 budget 3.0 s; hard assert 10 s (debug Mac build)")

        XCTAssertLessThan(elapsed, 10, "generated novel import took \(elapsed) s")
        XCTAssertTrue(book.warnings.isEmpty, "clean generated import should not warn: \(book.warnings)")
        XCTAssertEqual(book.metadata.title, "Synthetic Novel")

        // Chapter + word counts (§13: expected chapters, word count ±1% —
        // here exact, because the generator counts its own words).
        XCTAssertEqual(book.chapters.count, novel.expectedChapterCount)
        let totalWords = book.chapters.reduce(0) { $0 + $1.tokens.count }
        XCTAssertEqual(totalWords, novel.expectedWordCount)

        // §7.1 step 4: one footnote per chapter, anchored in its chapter,
        // and its distinctive words appear ZERO times in the token stream.
        XCTAssertEqual(book.footnotes.count, novel.footnoteCount)
        XCTAssertEqual(book.footnotes.map(\.chapterIndex), Array(0..<novel.footnoteCount))
        let streamWords = book.chapters.flatMap(\.tokens).map { $0.text.lowercased() }
        for marker in novel.footnoteMarkerWords {
            XCTAssertEqual(
                streamWords.filter { $0 == marker }.count, 0,
                "footnote-only word '\(marker)' leaked into the RSVP stream"
            )
        }
        for footnote in book.footnotes {
            XCTAssertTrue(
                footnote.text.lowercased().contains(novel.footnoteMarkerWords[0]),
                "footnote \(footnote.id) should carry its definition text"
            )
        }

        // Images (§13 fixture 6): cover + diagram manifest refs, one
        // diagram reference per chapter.
        XCTAssertEqual(Set(book.images.map(\.id)), ["cover-img", "diagram-img"])
        XCTAssertNotNil(book.coverData)
        for chapter in book.chapters {
            XCTAssertEqual(chapter.imageHrefs, ["OEBPS/images/diagram.png"], chapter.title)
        }
    }

    func testKnownSentencePositionSyncAndBookPositionRoundTrip() throws {
        let manifest = try AcceptanceSupport.loadManifest()
        let entry = try XCTUnwrap(manifest.fixture(id: "synthetic-novel-520-page-epub"))
        let known = try XCTUnwrap(entry.knownSentence)
        let novel = SyntheticNovelBuilder.make()

        // Manifest and generator must still agree (also pinned in
        // ManifestTests; repeated here so this test stands alone).
        XCTAssertEqual(known.text, novel.knownSentenceText)
        XCTAssertEqual(known.chapterIndex, novel.knownSentenceChapterIndex)
        XCTAssertEqual(known.tokenIndex, novel.knownSentenceTokenIndex)

        let book = try EpubParser.parse(data: novel.data, fileName: "synthetic-novel.epub")
        let chapter = try XCTUnwrap(book.chapters[safe: known.chapterIndex])
        let wordCount = known.text.split(separator: " ").count
        let sentenceTokens = chapter.tokens[known.tokenIndex..<(known.tokenIndex + wordCount)]
        XCTAssertEqual(sentenceTokens.map(\.text).joined(separator: " "), known.text)
        XCTAssertEqual(sentenceTokens.first?.tokenIndex, known.tokenIndex)

        // §17 position sync: the position survives a Codable round-trip
        // (the "device switch" leg available without Workstream F sync) —
        // decoding it lands on exactly the known sentence's first token.
        let position = BookPosition(chapterIndex: known.chapterIndex, tokenIndex: known.tokenIndex)
        let data = try JSONEncoder().encode(position)
        let decoded = try JSONDecoder().decode(BookPosition.self, from: data)
        XCTAssertEqual(decoded, position)
        let landed = try XCTUnwrap(book.chapters[safe: decoded.chapterIndex])
            .tokens[safe: decoded.tokenIndex]
        XCTAssertEqual(landed?.text, "The")
    }

    func testFullTextIndexFindsKnownSentenceAndExcludesFootnotes() throws {
        let novel = SyntheticNovelBuilder.make()
        let book = try EpubParser.parse(data: novel.data, fileName: "synthetic-novel.epub")

        // "The"(2) "violet"(3) "comet"(4): phrase search returns the
        // position of its first term (§7.1 step 6).
        XCTAssertEqual(
            book.search("violet comet"),
            [BookPosition(chapterIndex: 0, tokenIndex: 3)]
        )
        XCTAssertEqual(book.search(novel.footnoteMarkerWords[0]), [])
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
