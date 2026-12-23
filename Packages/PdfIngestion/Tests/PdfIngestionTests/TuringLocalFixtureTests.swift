import Foundation
import PDFKit
import XCTest
@testable import PdfIngestion

/// SPEC §13 fixture 2 (Turing, *Computing Machinery and Intelligence*),
/// issue #42: real outlined-PDF verification.
///
/// The real publisher PDF is NEVER committed (no PDF bytes in this
/// repo). This test is env-var-guarded: set `LOCAL_TURING_PDF` to a
/// local path of a legally obtained copy to run it; otherwise it
/// skips cleanly (CI-safe). Assertions are copy-tolerant by design —
/// hosted copies differ (born-digital transcription with no outline,
/// scanned JSTOR copy with a per-page outline but no text layer) —
/// while the prints record the measured classification, outline
/// entries, chapter/token counts and import time for ACCEPTANCE.md.
///
/// The outline→chapters slicing itself is pinned copy-independently
/// by `testHandWrittenOutlinePDFReflowsToOutlineChapters` in
/// PdfIngestionTests (hand-written outline PDF, runs in CI).
final class TuringLocalFixtureTests: XCTestCase {

    private func localTuringURL() throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment["LOCAL_TURING_PDF"],
              !raw.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw XCTSkip(
                "LOCAL_TURING_PDF not set — real Turing PDF is local-only, never committed (SPEC §13 fixture 2)")
        }
        let url = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("LOCAL_TURING_PDF points at a missing file: \(url.path)")
        }
        return url
    }

    /// Destination pages of every outline entry, independent of the
    /// ingestor's own flattening (measurement + consistency check).
    private func outlineDestinationPages(document: PDFDocument) -> [Int] {
        var pages: [Int] = []
        func visit(_ outline: PDFOutline) {
            for index in 0..<outline.numberOfChildren {
                guard let child = outline.child(at: index) else { continue }
                if let destination = child.destination, let page = destination.page {
                    pages.append(document.index(for: page))
                }
                visit(child)
            }
        }
        if let root = document.outlineRoot { visit(root) }
        return pages
    }

    func testRealTuringPDFIngestsHonestly() throws {
        let url = try localTuringURL()
        let data = try Data(contentsOf: url)
        let document = try XCTUnwrap(PDFDocument(data: data), "PDFKit could not open the local file")
        let outlinePages = outlineDestinationPages(document: document)

        let start = Date()
        let ingest = try PdfIngestor.ingest(pdf: data)
        let elapsed = Date().timeIntervalSince(start)
        let classification = ingest.classification

        print("[TuringLocal] file=\(url.lastPathComponent) bytes=\(data.count) pages=\(classification.pageCount)")
        print("[TuringLocal] path=\(classification.path.rawValue) "
            + "avgCharsPerPage=\(classification.averageCharactersPerPage) "
            + "fractionTextPages=\(classification.fractionOfPagesWithText) outlineEntries=\(outlinePages.count)")
        print("[TuringLocal] reason=\(classification.reason) importTime=\(elapsed)s")

        XCTAssertEqual(classification.pageCount, document.pageCount)
        XCTAssertEqual(classification.path, try PdfIngestor.classify(pdf: data).path)

        switch ingest {
        case .pageMode(let pageMode):
            // Scanned-image copies (e.g. the JSTOR mirror: outline
            // present, zero text on article pages) must route to
            // Path B honestly, never silently reflow.
            XCTAssertEqual(pageMode.pageCount, document.pageCount)
            XCTAssertTrue(pageMode.bookSheetDescription.contains("OCR not run"),
                          pageMode.bookSheetDescription)
            print("[TuringLocal] pageMode bookSheet=\(pageMode.bookSheetDescription)")

        case .reflow(let result):
            XCTAssertGreaterThanOrEqual(result.tokens.count, 1000,
                                         "full paper should reflow to thousands of tokens")
            XCTAssertEqual(result.chapters.reduce(0) { $0 + $1.tokenCount },
                           result.tokens.count, "chapter slicing must not lose tokens")
            for chapter in result.chapters {
                let chapterTokens = result.tokens(inChapter: chapter.index)
                XCTAssertEqual(chapterTokens.map(\.tokenIndex), Array(0..<chapterTokens.count))
            }
            XCTAssertTrue(result.bookSheetDescription.hasPrefix("Reflowed"),
                          result.bookSheetDescription)
            print("[TuringLocal] chapters=\(result.chapters.count) tokens=\(result.tokens.count) "
                + "bookSheet=\(result.bookSheetDescription)")
            for chapter in result.chapters.prefix(40) {
                print("[TuringLocal]   chapter \(chapter.index): \(chapter.title ?? "(nil)") "
                    + "pages \(chapter.startPageIndex)...\(chapter.endPageIndex) tokens=\(chapter.tokenCount)")
            }

            // Known opening sentence, copy-tolerant (case and stray
            // quote tokens differ between hosted copies).
            let lowered = result.tokens.map { $0.text.lowercased() }
            assertSubsequence(["propose", "to", "consider", "the", "question"], in: lowered)

            // Outline consistency: when this copy carries outline
            // destinations, chapter count must match the unique-page
            // boundaries (+ untitled preface chapter when the first
            // bookmark is not on page 0) — the documented rule in
            // `chapterBoundaries`, applied to a real file.
            let uniquePages = Array(Set(outlinePages.filter {
                $0 >= 0 && $0 < document.pageCount
            })).sorted()
            if !uniquePages.isEmpty {
                let expected = uniquePages.count + (uniquePages[0] > 0 ? 1 : 0)
                XCTAssertEqual(result.chapters.count, expected,
                               "outline pages \(uniquePages) -> \(result.chapters.count) chapters, expected \(expected)")
            }
        }
    }

    private func assertSubsequence(
        _ expected: [String], in actual: [String],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        var searchFrom = 0
        for token in expected {
            guard let found = actual[searchFrom...].firstIndex(of: token) else {
                XCTFail("Token '\(token)' not found in order (searched \(actual.count) tokens, "
                    + "first 40: \(Array(actual.prefix(40))))", file: file, line: line)
                return
            }
            searchFrom = found + 1
        }
    }
}
