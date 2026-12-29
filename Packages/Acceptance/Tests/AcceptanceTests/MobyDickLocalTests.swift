import EpubKit
import Foundation
import XCTest

/// Real-book regression leg (env-guarded, like the Turing fixture):
/// Project Gutenberg #2701 Moby Dick — the EPUB 3 (images) file chunks
/// the text into arbitrary ~140 KB spine files, so this pins the
/// logical-chapter split (136 chapters + front/back matter), the
/// Gutenberg boilerplate skip, and the measured word count.
///
/// Set QR_MOBY_EPUB3 to a local pg2701.epub3.images path to run;
/// skips cleanly without it. Measured shape on that file
/// (2026-12-23): 139 chapters, 212,063 words, ~0.8 s parse (release).
final class MobyDickLocalTests: XCTestCase {
    func testMobyDickEPUB3LogicalChapters() throws {
        let path = ProcessInfo.processInfo.environment["QR_MOBY_EPUB3"] ?? ""
        try XCTSkipUnless(
            !path.isEmpty && FileManager.default.fileExists(atPath: path),
            "QR_MOBY_EPUB3 not set to a local Moby Dick EPUB3 — skipping real-book leg")

        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let started = Date()
        let book = try EpubParser.parse(data: data, fileName: "pg2701.epub3.images")
        let elapsed = Date().timeIntervalSince(started)
        print("[MobyDick] parse \(elapsed)s chapters=\(book.chapters.count) words=\(book.chapters.reduce(0) { $0 + $1.tokens.count })")

        // Logical chapters come from nav fragments, not spine chunks.
        XCTAssertGreaterThanOrEqual(book.chapters.count, 135)
        XCTAssertTrue(
            book.chapters.map(\.title).contains { $0.contains("Loomings") },
            "expected CHAPTER 1. Loomings. among titles: \(book.chapters.prefix(6).map(\.title))")
        XCTAssertTrue(book.chapters.map(\.title).contains { $0.contains("Epilogue") })

        // Measured word count ±5% (both Gutenberg variants agree).
        let words = book.chapters.reduce(0) { $0 + $1.tokens.count }
        XCTAssertTrue((200_000...225_000).contains(words), "words=\(words)")

        // Boilerplate skipped: first token is the title page itself,
        // and license text never enters the stream.
        XCTAssertEqual(book.chapters.first?.tokens.first?.text, "MOBY-DICK;")
        let gutenbergTokens = book.chapters.flatMap(\.tokens)
            .filter { $0.text.lowercased().contains("gutenberg") }.count
        XCTAssertLessThanOrEqual(gutenbergTokens, 2)
        XCTAssertFalse(
            book.chapters.map(\.title).contains { $0.lowercased().contains("license") })

        // TOC indices land on the logical chapters.
        let loomings = try XCTUnwrap(
            book.toc.first { $0.title.contains("Loomings") },
            "expected CHAPTER 1. Loomings. in TOC")
        let chapterIndex = try XCTUnwrap(
            loomings.chapterIndex,
            "Loomings TOC entry must carry a chapterIndex")
        let chapter = try XCTUnwrap(
            book.chapters.indices.contains(chapterIndex) ? book.chapters[chapterIndex] : nil,
            "Loomings chapterIndex \(chapterIndex) is outside 0..<\(book.chapters.count)")
        XCTAssertEqual(chapter.title, loomings.title)

        XCTAssertLessThan(elapsed, 20.0, "parse took \(elapsed)s (debug budget guard)")
    }
}
