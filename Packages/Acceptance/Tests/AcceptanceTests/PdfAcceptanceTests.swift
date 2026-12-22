import CoreGraphics
import CoreText
import Foundation
import PdfIngestion
import XCTest

/// SPEC §13 fixture 2 stand-in + fixture 5 acceptance leg: generated PDFs
/// drawn at test time with CGPDFContext (the PdfIngestionTests pattern).
/// No real academic PDF is committed. The born-digital fixture is
/// "Turing-like": repeated header/footer/page numbers, a title line, a
/// hyphenated line break, footnote-style references, and several
/// paragraphs across 4 pages. Per PdfIngestion's documented limitation,
/// PDF footnote text stays inline in the stream (asserted as such), and
/// with no writable PDF outline the result is 1 chapter + page list.
final class PdfAcceptanceTests: XCTestCase {

    private struct DrawnLine {
        var text: String
        var x: CGFloat
        var y: CGFloat
        var size: CGFloat = 12
    }

    private func makePDF(pages: [[DrawnLine]]) throws -> Data {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AcceptancePDF-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw XCTSkip("Could not create CGPDFContext")
        }
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        for pageLines in pages {
            ctx.beginPDFPage(nil)
            for line in pageLines {
                let font = CTFontCreateWithName("Helvetica" as CFString, line.size, nil)
                let attr = NSAttributedString(string: line.text, attributes: [.font: font as Any])
                let ctLine = CTLineCreateWithAttributedString(attr as CFAttributedString)
                ctx.textPosition = CGPoint(x: line.x, y: line.y)
                CTLineDraw(ctLine, ctx)
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return try Data(contentsOf: url)
    }

    /// The Turing-like academic fixture plus its exact expected word
    /// count, computed from the body-line strings themselves (header,
    /// footer and page-number lines are excluded because they must be
    /// stripped; the hyphenated pair counts once, not twice).
    private func turingLikeFixture() throws -> (data: Data, expectedWordCount: Int) {
        let header = "Annals of Computable Minds"
        let footer = "Journal of Generated Tests"

        let bodyPages: [[String]] = [
            [
                "Computing Machinery and Intelligence",
                "The imitation game asks whether a machine can converse.",
                "A stored-programme computer was hyphen-",
                "ated into memory during the demonstration.",
                "The machine answers questions and learns from replies [1].",
                "1. The stored programme is described in reference one.",
            ],
            [
                "Computing machinery can mimic thought itself, Turing argued.",
                "Questions about thinking invite careful and patient analysis.",
                "A digital computer can be programmed to imitate answers well.",
            ],
            [
                "Adversarial passages sometimes break naive readers in tests.",
                "References and footnotes complicate any reading stream here.",
                "The final sections consider learning, sense organs, and play.",
            ],
            [
                "A conclusion follows from the evidence gathered above today.",
                "Machines may one day pass tests once reserved for minds.",
                "Notes appear inline because PDFKit gives no footnote bounds.",
            ],
        ]

        var expected = 0
        for page in bodyPages {
            for line in page {
                expected += line.split(separator: " ").count
            }
        }
        expected -= 1 // "hyphen-" + "ated" rejoins into one token

        let ys: [[CGFloat]] = [
            [716, 688, 668, 648, 628, 608],
            [688, 668, 628],
            [688, 668, 628],
            [688, 668, 628],
        ]
        var pages: [[DrawnLine]] = []
        for (pageIndex, lines) in bodyPages.enumerated() {
            var drawn = [
                DrawnLine(text: header, x: 72, y: 750),
                DrawnLine(text: footer, x: 72, y: 40),
                DrawnLine(text: "\(pageIndex + 1)", x: 300, y: 15),
            ]
            for (lineIndex, line) in lines.enumerated() {
                let isTitle = pageIndex == 0 && lineIndex == 0
                drawn.append(DrawnLine(
                    text: line, x: 72, y: ys[pageIndex][lineIndex],
                    size: isTitle ? 18 : 12))
            }
            pages.append(drawn)
        }

        return (try makePDF(pages: pages), expected)
    }

    func testTuringLikeAcademicPDFReflowsStripsHeadersAndCountsWords() throws {
        let fixture = try turingLikeFixture()

        let classification = try PdfIngestor.classify(pdf: fixture.data)
        XCTAssertEqual(classification.path, .reflow)
        XCTAssertEqual(classification.pageCount, 4)

        let ingest = try PdfIngestor.ingest(pdf: fixture.data)
        guard case .reflow(let result) = ingest else {
            XCTFail("Expected .reflow, got \(ingest.classification.path)")
            return
        }
        XCTAssertFalse(result.isOCR)

        // Headers/footers/page numbers stripped; title (not repeated) kept.
        let words = result.tokens.map(\.text)
        XCTAssertFalse(words.contains("Annals"), words.joined(separator: " "))
        XCTAssertFalse(words.contains("Journal"), words.joined(separator: " "))
        for digit in ["1", "2", "3", "4"] {
            XCTAssertFalse(
                words.contains(digit),
                "standalone page number \(digit) survived stripping"
            )
        }
        XCTAssertEqual(words.first, "Computing")

        // Hyphenated line-break rejoined (§4.2).
        XCTAssertTrue(words.contains("hyphenated"), words.joined(separator: " "))

        // Footnote-style material stays inline — PdfIngestion documents
        // that PDFKit gives no reliable footnote boundaries, so the
        // reference marker and note text remain in the stream rather
        // than being guessed at (unlike EPUB footnotes, §7.1 step 4).
        XCTAssertTrue(words.contains("[1]."), words.joined(separator: " "))

        // Known sentence tokens present, in order (fixture 2 shape).
        assertSubsequence(
            ["Computing", "machinery", "can", "mimic", "thought", "itself,"],
            in: words
        )

        // Word count within ±1% of the generated count (SPEC §13), and
        // the exact delta is printed for the ACCEPTANCE.md record.
        let delta = result.wordCount - fixture.expectedWordCount
        print("[Acceptance] Turing-like PDF words: got \(result.wordCount), "
            + "expected \(fixture.expectedWordCount) (delta \(delta))")
        let tolerance = max(1, fixture.expectedWordCount / 100)
        XCTAssertLessThanOrEqual(abs(delta), tolerance)

        // Fallback structure: no outline can be written from CoreGraphics,
        // so one chapter + a 4-entry page list (PdfIngestion README).
        XCTAssertEqual(result.chapters.count, 1)
        XCTAssertEqual(result.pageList.count, 4)
        XCTAssertEqual(result.bookSheetDescription, "Reflowed · 4 pages → 1 chapter")
        XCTAssertEqual(result.tokens.map(\.tokenIndex), Array(0..<result.tokens.count))
        XCTAssertTrue(result.tokens.allSatisfy { $0.chapterIndex == 0 })
    }

    func testScannedStylePDFClassifiesAsPageMode() throws {
        // §13 fixture 5 acceptance leg (full Path B/OCR behaviour is
        // covered in PdfIngestionTests): a generated PDF with no text
        // layer must route to page mode, never silently reflow.
        let data = try makePDF(pages: [[], []])

        let classification = try PdfIngestor.classify(pdf: data)
        XCTAssertEqual(classification.path, .pageModeScanned)

        guard case .pageMode(let pageMode) = try PdfIngestor.ingest(pdf: data) else {
            XCTFail("Expected .pageMode for a textless PDF")
            return
        }
        XCTAssertEqual(pageMode.pageCount, 2)
        XCTAssertEqual(
            pageMode.bookSheetDescription,
            "Scanned · 2 pages — page view, OCR not run"
        )
    }

    private func assertSubsequence(
        _ expected: [String], in actual: [String],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        var searchFrom = 0
        for token in expected {
            guard let found = actual[searchFrom...].firstIndex(of: token) else {
                XCTFail("Token '\(token)' not found in order in \(actual)", file: file, line: line)
                return
            }
            searchFrom = found + 1
        }
    }
}
