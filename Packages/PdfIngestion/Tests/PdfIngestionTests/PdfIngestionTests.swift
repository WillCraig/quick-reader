import XCTest
import Foundation
import CoreGraphics
import CoreText
import EpubKit
import PDFKit
import Vision
@testable import PdfIngestion
import RsvpEngine

/// Fixture 2/5 notes (SPEC §13): born-digital academic-style PDF (reflow)
/// and a scanned-style PDF with no text layer (Path B).
///
/// Born-digital fixture: 3 pages drawn at test time with CGPDFContext.
/// Every page carries the same header/footer plus a standalone page
/// number. Page 1 has a title line, a two-sentence paragraph with one
/// hyphenated line-break, and a second paragraph after a large gap.
/// Pages 2–3 mirror the structure with different sentences.
///
/// Outline chapters: CoreGraphics offers no practical API to *write* PDF
/// outline items, so the drawn fixtures exercise the documented fallback
/// (one chapter + `pageList` TOC), while
/// `testHandWrittenOutlinePDFReflowsToOutlineChapters` below hand-writes
/// `/Outlines` bytes to pin the outline path itself (issue #42) — see
/// README "Known limitations".
final class PdfIngestionTests: XCTestCase {

    // MARK: - Born-digital fixture builder

    struct DrawnLine {
        var text: String
        var x: CGFloat
        var y: CGFloat
        var fontName: String = "Helvetica"
        var size: CGFloat = 12
    }

    func makePDF(pages: [[DrawnLine]]) throws -> Data {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PdfIngestionFixture-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            XCTFail("Could not create CGPDFContext")
            return Data()
        }
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        for pageLines in pages {
            ctx.beginPDFPage(nil)
            for line in pageLines {
                let font = CTFontCreateWithName(line.fontName as CFString, line.size, nil)
                let attr = NSAttributedString(
                    string: line.text, attributes: [.font: font as Any])
                let ctLine = CTLineCreateWithAttributedString(attr as CFAttributedString)
                ctx.textPosition = CGPoint(x: line.x, y: line.y)
                CTLineDraw(ctLine, ctx)
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return try Data(contentsOf: url)
    }

    func bornDigitalPDF() throws -> Data {
        try makePDF(pages: [
            [
                .init(text: "Quick Reader Test Header", x: 72, y: 750),
                .init(text: "The Quick Brown Fox", x: 72, y: 716, size: 18),
                .init(text: "The quick brown fox jumps over the lazy dog.", x: 72, y: 688),
                .init(text: "This sentence was hyphen-", x: 72, y: 668),
                .init(text: "ated across a line break in the PDF.", x: 72, y: 648),
                .init(text: "A brand new paragraph starts right here today.", x: 72, y: 608),
                .init(text: "It keeps going with one more short sentence.", x: 72, y: 588),
                .init(text: "Quick Reader Test Footer", x: 72, y: 40),
                .init(text: "1", x: 300, y: 15),
            ],
            [
                .init(text: "Quick Reader Test Header", x: 72, y: 750),
                .init(text: "Computing machinery can mimic thought itself.", x: 72, y: 688),
                .init(text: "The imitation game tests whether machines converse.", x: 72, y: 668),
                .init(text: "A second paragraph on page two follows on.", x: 72, y: 628),
                .init(text: "Quick Reader Test Footer", x: 72, y: 40),
                .init(text: "2", x: 300, y: 15),
            ],
            [
                .init(text: "Quick Reader Test Header", x: 72, y: 750),
                .init(text: "Adversarial passages sometimes break naive readers.", x: 72, y: 688),
                .init(text: "References and footnotes complicate the stream.", x: 72, y: 668),
                .init(text: "The final paragraph closes this little book.", x: 72, y: 628),
                .init(text: "Quick Reader Test Footer", x: 72, y: 40),
                .init(text: "3", x: 300, y: 15),
            ],
        ])
    }

    // MARK: - Classification + reflow

    func testBornDigitalClassifiesAsReflowAndStripsHeadersFooters() throws {
        let data = try bornDigitalPDF()

        let classification = try PdfIngestor.classify(pdf: data)
        XCTAssertEqual(classification.path, .reflow)
        XCTAssertEqual(classification.pageCount, 3)
        XCTAssertGreaterThan(classification.averageCharactersPerPage, 100)
        XCTAssertEqual(classification.fractionOfPagesWithText, 1.0, accuracy: 0.001)
        XCTAssertTrue(classification.reason.contains("reflow"), classification.reason)

        let ingest = try PdfIngestor.ingest(pdf: data)
        guard case .reflow(let result) = ingest else {
            XCTFail("Expected .reflow, got \(ingest.classification.path)")
            return
        }
        XCTAssertFalse(result.isOCR)

        // Headers/footers/page numbers stripped (token search over the stream).
        let joined = result.tokens.map(\.text).joined(separator: " ")
        XCTAssertFalse(joined.contains("Quick Reader Test Header"), joined)
        XCTAssertFalse(joined.contains("Quick Reader Test Footer"), joined)
        for digit in ["1", "2", "3"] {
            XCTAssertFalse(
                result.tokens.contains { $0.text == digit },
                "standalone page number \(digit) survived stripping")
        }

        // Title line is *not* repeated across pages, so repetition stripping
        // correctly keeps it (documented behaviour).
        XCTAssertEqual(result.tokens.first?.text, "The")
        XCTAssertEqual(result.tokens[1].text, "Quick")

        // Known sentence tokens present, in order.
        let words = result.tokens.map(\.text)
        assertSubsequence(
            ["The", "quick", "brown", "fox", "jumps", "over", "the", "lazy", "dog."],
            in: words)
        assertSubsequence(
            ["Computing", "machinery", "can", "mimic", "thought", "itself."],
            in: words)

        // Hyphenated line-break rejoined.
        XCTAssertTrue(words.contains("hyphenated"), "expected rejoined token, got: \(words)")

        // Word count sane for the fixture (~80 real words).
        XCTAssertGreaterThanOrEqual(result.wordCount, 60)
        XCTAssertLessThanOrEqual(result.wordCount, 100)

        // Punctuation classes: mid-paragraph sentence end vs paragraph end.
        let dogToken = result.tokens.first { $0.text == "dog." }
        XCTAssertEqual(dogToken?.punctuationClass, .sentenceEnd)
        let paragraphEndToken = result.tokens.first { $0.text == "sentence." }
        XCTAssertEqual(paragraphEndToken?.punctuationClass, .paragraphEnd)
        XCTAssertEqual(paragraphEndToken?.isParagraphStart, false)
        XCTAssertEqual(result.tokens.first?.isParagraphStart, true)
        XCTAssertEqual(result.tokens.first { $0.text == "A" }?.isParagraphStart, true,
                       "first token of the page-1 second paragraph")

        // Indexing invariants: sequential tokenIndex, single chapter,
        // strictly increasing character offsets.
        XCTAssertEqual(result.tokens.map(\.tokenIndex), Array(0..<result.tokens.count))
        XCTAssertTrue(result.tokens.allSatisfy { $0.chapterIndex == 0 })
        let offsets = result.tokens.map(\.characterOffset)
        XCTAssertTrue(zip(offsets, offsets.dropFirst()).allSatisfy { $0 < $1 },
                      "characterOffsets must increase: \(offsets)")

        // Fallback chapters (no outline can be written from CoreGraphics):
        // exactly one chapter + a 3-entry page list.
        XCTAssertEqual(result.chapters.count, 1)
        XCTAssertNil(result.chapters[0].title)
        XCTAssertEqual(result.chapters[0].startPageIndex, 0)
        XCTAssertEqual(result.chapters[0].endPageIndex, 2)
        XCTAssertEqual(result.chapters[0].tokenCount, result.tokens.count)
        XCTAssertEqual(result.pageList.count, 3)
        XCTAssertEqual(result.pageList.map(\.label), ["Page 1", "Page 2", "Page 3"])
        XCTAssertEqual(result.pageList[0].startPosition, BookPosition(chapterIndex: 0, tokenIndex: 0))
        XCTAssertNotNil(result.pageList[1].startPosition)
        XCTAssertLessThan(
            result.pageList[0].startPosition!, result.pageList[1].startPosition!)
        XCTAssertEqual(result.bookSheetDescription, "Reflowed · 3 pages → 1 chapter")
    }

    // MARK: - Character offsets after hyphen rejoins (#137)

    /// #137: `characterOffset` must index the *original* chapter text
    /// (lines joined "\n", paragraphs "\n\n" — the shared contract in
    /// RsvpEngine's Types/Tokenizer), not the hyphen-rejoined text.
    /// Each dropped hyphen + line break shifts every later token by 2
    /// in the original; the old code derived offsets (and paragraph 2's
    /// base) from the joined text, so they drifted after any rejoin.
    func testOffsetsAfterRejoinedHyphenPointIntoOriginalText() throws {
        let data = try makePDF(pages: [[
            .init(text: "This sentence was hyphen-", x: 72, y: 688),
            .init(text: "ated across a line break here.", x: 72, y: 668),
            .init(text: "A brand new paragraph starts right here today.", x: 72, y: 608),
            .init(text: "It keeps going with one more short sentence.", x: 72, y: 588),
        ]])
        let result = try PdfIngestor.reflow(pdf: data)

        let originalParagraph1 = "This sentence was hyphen-\nated across a line break here."
        let originalParagraph2 = "A brand new paragraph starts right here today.\nIt keeps going with one more short sentence."
        let originalChapter = originalParagraph1 + "\n\n" + originalParagraph2

        // Sanity: the rejoined word really is one token.
        let hyphenated = try XCTUnwrap(result.tokens.first { $0.text == "hyphenated" })

        // Every token except the rejoined word itself must slice the
        // original text at its offset.
        for token in result.tokens where token.text != "hyphenated" {
            let start = originalChapter.index(originalChapter.startIndex, offsetBy: token.characterOffset)
            XCTAssertEqual(
                String(originalChapter[start...].prefix(token.text.count)), token.text,
                "token \(token.text) at offset \(token.characterOffset) doesn't slice original text")
        }

        // The rejoined token points at its first fragment in the original.
        let fragmentStart = try XCTUnwrap(originalChapter.range(of: "hyphen-")?.lowerBound)
        XCTAssertEqual(
            hyphenated.characterOffset,
            originalChapter.distance(from: originalChapter.startIndex, to: fragmentStart))

        // Exact pins: the first token after the rejoin, and paragraph 2's
        // first token (its base accumulates paragraph 1's original length).
        let acrossStart = try XCTUnwrap(originalParagraph1.range(of: "across")?.lowerBound)
        let across = try XCTUnwrap(result.tokens.first { $0.text == "across" })
        XCTAssertEqual(
            across.characterOffset,
            originalParagraph1.distance(from: originalParagraph1.startIndex, to: acrossStart))
        let paragraph2First = try XCTUnwrap(result.tokens.first { $0.text == "A" })
        XCTAssertEqual(paragraph2First.characterOffset, originalParagraph1.count + 2)
    }

    func assertSubsequence(_ expected: [String], in actual: [String], file: StaticString = #filePath, line: UInt = #line) {
        var searchFrom = 0
        for token in expected {
            guard let found = actual[searchFrom...].firstIndex(of: token) else {
                XCTFail("Token '\(token)' not found in order after index \(searchFrom) in \(actual)",
                        file: file, line: line)
                return
            }
            searchFrom = found + 1
        }
    }

    // MARK: - Two-column reading order

    func testTwoColumnPageReadsLeftThenRight() throws {
        // Lines drawn interleaved (right first in content order) to prove
        // reading order comes from bounds + gutter detection, not draw order.
        let left: [DrawnLine] = [
            .init(text: "Leftside first line words here.", x: 72, y: 700),
            .init(text: "Leftside second line follows on.", x: 72, y: 680),
            .init(text: "Leftside third line ends it.", x: 72, y: 660),
            .init(text: "Leftside fourth line closes.", x: 72, y: 640),
        ]
        let right: [DrawnLine] = [
            .init(text: "Rightside first line begins now.", x: 340, y: 700),
            .init(text: "Rightside second line continues.", x: 340, y: 680),
            .init(text: "Rightside third line proceeds.", x: 340, y: 660),
            .init(text: "Rightside fourth line finishes.", x: 340, y: 640),
        ]
        var interleaved: [DrawnLine] = []
        for i in 0..<4 { interleaved.append(right[i]); interleaved.append(left[i]) }
        let data = try makePDF(pages: [interleaved])

        let result = try PdfIngestor.reflow(pdf: data)
        let words = result.tokens.map(\.text)
        let lastLeft = words.lastIndex(of: "Leftside")
        let firstRight = words.firstIndex(of: "Rightside")
        XCTAssertNotNil(lastLeft); XCTAssertNotNil(firstRight)
        if let lastLeft, let firstRight {
            XCTAssertLessThan(lastLeft, firstRight,
                              "left column must read fully before right column: \(words)")
        }
        // Within-column order preserved.
        assertSubsequence(["Leftside", "first", "Leftside", "second", "Leftside", "third"], in: words)
        assertSubsequence(["Rightside", "first", "Rightside", "second", "Rightside", "third"], in: words)
    }

    func testTwoColumnMidPageSpanningHeadingStaysInVerticalOrder() throws {
        let left: [DrawnLine] = [
            .init(text: "Alpha left first line.", x: 72, y: 720),
            .init(text: "Bravo left second line.", x: 72, y: 690),
            .init(text: "Charlie left third line.", x: 72, y: 650),
            .init(text: "Delta left fourth line.", x: 72, y: 620),
        ]
        let right: [DrawnLine] = [
            .init(text: "Echo right first line.", x: 340, y: 720),
            .init(text: "Foxtrot right second line.", x: 340, y: 690),
            .init(text: "Golf right third line.", x: 340, y: 650),
            .init(text: "Hotel right fourth line.", x: 340, y: 620),
        ]
        let spanning = DrawnLine(
            text: "Wide Middle Spanning Heading Across Both Columns Entire Page",
            x: 72, y: 670, size: 16
        )
        var interleaved: [DrawnLine] = []
        for index in 0..<4 {
            interleaved.append(right[index])
            interleaved.append(left[index])
            if index == 1 { interleaved.append(spanning) }
        }
        let data = try makePDF(pages: [interleaved])
        let result = try PdfIngestor.reflow(pdf: data)
        let words = result.tokens.map(\.text)
        let heading = try XCTUnwrap(words.firstIndex(of: "Wide"), "\(words)")
        let upperRight = try XCTUnwrap(words.firstIndex(of: "Foxtrot"), "\(words)")
        let lowerLeft = try XCTUnwrap(words.firstIndex(of: "Charlie"), "\(words)")
        let lowerRight = try XCTUnwrap(words.firstIndex(of: "Hotel"), "\(words)")
        // The spanning heading sits between the rows above and below it,
        // not after the entire left+right columns (#254).
        XCTAssertGreaterThan(heading, upperRight, "\(words)")
        XCTAssertLessThan(heading, lowerLeft, "\(words)")
        XCTAssertLessThan(heading, lowerRight, "\(words)")
    }

    // MARK: - Scanned / Path B

    func testBlankPDFClassifiesAsScannedPageMode() throws {
        let data = try makePDF(pages: [[], []])
        let classification = try PdfIngestor.classify(pdf: data)
        XCTAssertEqual(classification.path, .pageModeScanned)
        XCTAssertEqual(classification.fractionOfPagesWithText, 0, accuracy: 0.001)
        XCTAssertTrue(classification.reason.contains("Scanned"), classification.reason)

        guard case .pageMode(let pageMode) = try PdfIngestor.ingest(pdf: data) else {
            XCTFail("Expected .pageMode")
            return
        }
        XCTAssertEqual(pageMode.pageCount, 2)
        XCTAssertEqual(pageMode.bookSheetDescription, "Scanned · 2 pages — page view, OCR not run")

        // Page rendering works and yields real PNG bytes.
        let png = try PdfIngestor.renderPageData(pdf: data, pageIndex: 1, scale: 1)
        XCTAssertGreaterThan(png.count, 100)
        XCTAssertEqual([png[0], png[1]], [0x89, 0x50], "PNG magic bytes") // 0x89 'P'

        // Direct reflow on a scanned PDF is a plain-language error.
        XCTAssertThrowsError(try PdfIngestor.reflow(pdf: data)) { error in
            guard let pdfError = error as? PdfIngestionError,
                  case .noTextLayer = pdfError else {
                XCTFail("Expected noTextLayer, got \(error)")
                return
            }
        }
    }

    // MARK: - Emphasis (best effort via PDFKit selection fonts)

    func testBoldAndItalicAreDetected() throws {
        let data = try makePDF(pages: [[
            .init(text: "Plain words in a normal line here.", x: 72, y: 700),
            .init(text: "Bold words stand out clearly.", x: 72, y: 680, fontName: "Helvetica-Bold"),
            .init(text: "Italic words lean to one side.", x: 72, y: 660, fontName: "Helvetica-Oblique"),
            .init(text: "One more plain sentence finishes.", x: 72, y: 640),
        ]])
        let result = try PdfIngestor.reflow(pdf: data)
        XCTAssertTrue(result.tokens.contains { $0.text == "Bold" && $0.isBold },
                      "expected bold token: \(result.tokens.map { ($0.text, $0.isBold, $0.isItalic) })")
        XCTAssertTrue(result.tokens.contains { $0.text == "Italic" && $0.isItalic },
                      "expected italic token: \(result.tokens.map { ($0.text, $0.isBold, $0.isItalic) })")
    }

    // MARK: - Classification math (issue #37: mean over text pages only)

    func testClassifyMeanPerTextPageCountsTextPagesOnly() throws {
        // 4 text pages of 90 chars (mean 90 < 100 gate) + 4 sub-threshold
        // pages of 19 chars. Buggy math (total/textPageCount = 436/4 = 109)
        // would route this to reflow; correct text-page mean (90) must not.
        let borderline = try PdfIngestor.classify(
            pageCharacterCounts: [90, 90, 90, 90, 19, 19, 19, 19])
        XCTAssertEqual(borderline.path, .pageModeScanned)
        XCTAssertEqual(borderline.pageCount, 8)
        XCTAssertEqual(borderline.fractionOfPagesWithText, 0.5, accuracy: 0.001)
        XCTAssertEqual(borderline.averageCharactersPerPage, 54.5, accuracy: 0.001)

        // Same shape, text pages comfortably over the gate -> reflow.
        let dense = try PdfIngestor.classify(
            pageCharacterCounts: [150, 150, 150, 150, 0, 0, 0, 0])
        XCTAssertEqual(dense.path, .reflow)

        // Exactly at the gate (>= 100 mean over text pages) -> reflow.
        let atGate = try PdfIngestor.classify(pageCharacterCounts: [100, 100])
        XCTAssertEqual(atGate.path, .reflow)

        XCTAssertThrowsError(try PdfIngestor.classify(pageCharacterCounts: [])) { error in
            guard let pdfError = error as? PdfIngestionError,
                  case .emptyDocument = pdfError else {
                XCTFail("Expected emptyDocument, got \(error)")
                return
            }
        }
    }

    func testMixedTextAndShortPagePDFClassifiesByTextPageMean() throws {
        // Real generated PDF: 4 prose pages (~90 chars each, under the
        // 100 gate) interleaved with 4 short pages (~16 chars, under the
        // 20-char text-page gate). Fraction of text pages = 0.5, but the
        // text-page mean is < 100, so this must be page mode — sub-gate
        // page characters must not inflate the density (see unit above).
        let prose: [DrawnLine] = [
            .init(text: "Borderline prose carries honest words here today.", x: 72, y: 700),
            .init(text: "A second plain line follows right on now.", x: 72, y: 680),
        ]
        let short: [DrawnLine] = [
            .init(text: "Page number nine", x: 72, y: 700),
        ]
        let data = try makePDF(pages: [prose, short, prose, short, prose, short, prose, short])
        let classification = try PdfIngestor.classify(pdf: data)
        XCTAssertEqual(classification.pageCount, 8)
        XCTAssertEqual(classification.fractionOfPagesWithText, 0.5, accuracy: 0.001)
        XCTAssertEqual(classification.path, .pageModeScanned, classification.reason)
    }

    // MARK: - Password-protected PDFs (issue #37)

    /// Minimal hand-written 1-page PDF whose trailer carries a Standard
    /// security `/Encrypt` dict (V=1/R=2, zero O/U). No password unlocks
    /// it — that is fine: PDFKit reports `isLocked == true`, the exact
    /// state `PdfIngestor` must refuse. (Neither CGPDFContext nor
    /// PDFKit exposes an API to *write* an encrypted PDF, hence the
    /// hand-rolled bytes; generated in code like every fixture here.)
    func makeLockedPDF() -> Data {
        var out: [UInt8] = []
        func append(_ s: String) { out.append(contentsOf: s.utf8) }
        append("%PDF-1.4\n")
        let stream = "BT /F1 24 Tf 72 720 Td (Hello locked world) Tj ET"
        let bodies = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << >> >>",
            "<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream",
        ]
        var offsets: [Int] = []
        for (index, body) in bodies.enumerated() {
            offsets.append(out.count)
            append("\(index + 1) 0 obj\n\(body)\nendobj\n")
        }
        let xref = out.count
        append("xref\n0 5\n0000000000 65535 f \n")
        for offset in offsets { append(String(format: "%010d 00000 n \n", offset)) }
        let zeros = String(repeating: "00", count: 32)
        let id = "4e0f46666826f6abce95677eb28c678f"
        append("trailer\n<< /Size 5 /Root 1 0 R /ID [<\(id)><\(id)>] "
            + "/Encrypt << /Filter /Standard /V 1 /R 2 /O <\(zeros)> /U <\(zeros)> /P -3904 >> >>\n"
            + "startxref\n\(xref)\n%%EOF\n")
        return Data(out)
    }

    func testPasswordProtectedPDFThrowsDedicatedError() throws {
        let data = makeLockedPDF()
        // Fixture sanity: PDFKit really sees this file as locked, so the
        // assertions below exercise the isLocked branch, not corruption.
        let document = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertTrue(document.isLocked)

        XCTAssertThrowsError(try PdfIngestor.checkNotLocked(document)) { error in
            guard let pdfError = error as? PdfIngestionError,
                  case .passwordProtected = pdfError else {
                XCTFail("Expected passwordProtected, got \(error)")
                return
            }
        }
        for attempt: (Data) throws -> Void in [
            { _ = try PdfIngestor.classify(pdf: $0) },
            { _ = try PdfIngestor.ingest(pdf: $0) },
            { _ = try PdfIngestor.reflow(pdf: $0) },
        ] {
            XCTAssertThrowsError(try attempt(data)) { error in
                guard let pdfError = error as? PdfIngestionError,
                      case .passwordProtected = pdfError else {
                    XCTFail("Expected passwordProtected, got \(error)")
                    return
                }
                XCTAssertTrue(
                    pdfError.plainLanguageMessage.contains("password-protected"),
                    pdfError.plainLanguageMessage)
            }
        }
    }

    // MARK: - Footnote wording (issue #37 item 8: never promise popovers)

    func testPDFResultsNeverPromiseFootnotes() throws {
        // PDF footnotes stay inline (documented limitation): the result
        // carries none, and no Book Sheet string may claim otherwise.
        let reflowed = try PdfIngestor.reflow(pdf: bornDigitalPDF())
        XCTAssertTrue(reflowed.footnotes.isEmpty)
        XCTAssertFalse(
            reflowed.bookSheetDescription.lowercased().contains("footnote"),
            reflowed.bookSheetDescription)

        let scanned = try PdfIngestor.pageMode(pdf: makePDF(pages: [[]]))
        XCTAssertFalse(
            scanned.bookSheetDescription.lowercased().contains("footnote"),
            scanned.bookSheetDescription)
    }

    // MARK: - Outline → chapters (issue #42, hand-written outline PDF)

    /// Hand-written 4-page PDF carrying a real `/Outlines` tree, so the
    /// outline→chapters path in `chapterBoundaries` runs end-to-end
    /// through the public ingest API (CoreGraphics cannot write
    /// outlines; these bytes are generated in code like
    /// `makeLockedPDF`, with our own words only — license-clean).
    ///
    /// Layout: page 0 is an untitled preface (before the first
    /// bookmark); "Alpha Opening" (page 1) nests "Alpha Detail"
    /// (page 2); "Beta Closing" (page 3) is followed by a duplicate
    /// bookmark to the same page, which the documented
    /// first-bookmark-wins dedupe must drop.
    func makeOutlinedPDF() -> Data {
        func contentStream(lines: [String]) -> String {
            var out = "BT /F1 12 Tf 72 716 Td"
            for (index, line) in lines.enumerated() {
                if index > 0 { out += " 0 -28 Td" }
                out += " (\(line)) Tj"
            }
            return out + " ET"
        }
        let pageLines: [[String]] = [
            [
                "Preface words before the first bookmark in this book.",
                "A short preface paragraph introduces the handmade fixture.",
            ],
            [
                "Alpha Opening",
                "Alpha chapter body sentence one stands here today.",
                "A second Alpha sentence follows on the same page.",
            ],
            [
                "Alpha Detail",
                "Detail body words continue the handmade story onward.",
                "More detail sentences fill this short page fully now.",
            ],
            [
                "Beta Closing",
                "Beta closing words finish the handmade book here today.",
                "The final sentence ends this little generated fixture.",
            ],
        ]
        func streamObject(_ content: String) -> String {
            "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream"
        }
        // Object map (fixed numbering, referenced by the xref below):
        // 1 catalog, 2 pages, 3-6 page bodies, 7-10 content streams,
        // 11 font, 12 outlines root, 13 Alpha, 14 Alpha Detail,
        // 15 Beta, 16 Beta duplicate (same destination page as 15).
        let pageObjects = (0..<4).map { page in
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
                + "/Contents \(7 + page) 0 R "
                + "/Resources << /Font << /F1 11 0 R >> >> >>"
        }
        let bodies: [String] = [
            "<< /Type /Catalog /Pages 2 0 R /Outlines 12 0 R /PageMode /UseOutlines >>",
            "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R 6 0 R] /Count 4 >>",
            pageObjects[0], pageObjects[1], pageObjects[2], pageObjects[3],
            streamObject(contentStream(lines: pageLines[0])),
            streamObject(contentStream(lines: pageLines[1])),
            streamObject(contentStream(lines: pageLines[2])),
            streamObject(contentStream(lines: pageLines[3])),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
            "<< /Type /Outlines /First 13 0 R /Last 16 0 R /Count 4 >>",
            "<< /Title (Alpha Opening) /Parent 12 0 R /Next 15 0 R "
                + "/First 14 0 R /Last 14 0 R /Count 1 /Dest [4 0 R /XYZ 0 792 null] >>",
            "<< /Title (Alpha Detail) /Parent 13 0 R /Dest [5 0 R /XYZ 0 792 null] >>",
            "<< /Title (Beta Closing) /Parent 12 0 R /Prev 13 0 R /Next 16 0 R "
                + "/Dest [6 0 R /XYZ 0 792 null] >>",
            "<< /Title (Beta Closing Duplicate) /Parent 12 0 R /Prev 15 0 R "
                + "/Dest [6 0 R /XYZ 0 792 null] >>",
        ]
        var out: [UInt8] = []
        func append(_ s: String) { out.append(contentsOf: s.utf8) }
        append("%PDF-1.4\n")
        var offsets: [Int] = []
        for (index, body) in bodies.enumerated() {
            offsets.append(out.count)
            append("\(index + 1) 0 obj\n\(body)\nendobj\n")
        }
        let xref = out.count
        append("xref\n0 17\n0000000000 65535 f \n")
        for offset in offsets { append(String(format: "%010d 00000 n \n", offset)) }
        append("trailer\n<< /Size 17 /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n")
        return Data(out)
    }

    func testHandWrittenOutlinePDFReflowsToOutlineChapters() throws {
        let data = makeOutlinedPDF()

        // Fixture sanity: PDFKit really sees the outline, so the
        // assertions below exercise outline→chapter slicing, not the
        // no-outline fallback.
        let document = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertNotNil(document.outlineRoot)
        let boundaries = PdfIngestor.chapterBoundaries(document: document)
        XCTAssertEqual(boundaries.map(\.startPageIndex), [0, 1, 2, 3])
        XCTAssertEqual(boundaries.map(\.title),
                       [nil, "Alpha Opening", "Alpha Detail", "Beta Closing"])

        let ingest = try PdfIngestor.ingest(pdf: data)
        guard case .reflow(let result) = ingest else {
            XCTFail("Expected .reflow, got \(ingest.classification.path)")
            return
        }
        XCTAssertEqual(result.classification.pageCount, 4)

        // Chapters: untitled preface + 3 outline chapters; the
        // same-page duplicate bookmark is dropped (first wins).
        XCTAssertEqual(result.chapters.map(\.title),
                       [nil, "Alpha Opening", "Alpha Detail", "Beta Closing"])
        XCTAssertEqual(result.chapters.map(\.startPageIndex), [0, 1, 2, 3])
        XCTAssertEqual(result.chapters.map(\.endPageIndex), [0, 1, 2, 3])
        XCTAssertEqual(result.chapters.map(\.tokenCount), [17, 19, 19, 19])
        XCTAssertEqual(result.bookSheetDescription, "Reflowed · 4 pages → 4 chapters")

        // No text lost to slicing: chapter counts sum to the stream.
        XCTAssertEqual(result.wordCount, 74)
        XCTAssertEqual(result.chapters.reduce(0) { $0 + $1.tokenCount }, result.wordCount)
        XCTAssertEqual(result.pageList.count, 4)

        // Known sentence lands at an exact (chapter, token) position:
        // "Alpha chapter body sentence one stands here today." opens
        // chapter 1's body, right after its 2-token heading line.
        let alphaTokens = result.tokens(inChapter: 1)
        XCTAssertEqual(Array(alphaTokens.prefix(2)).map(\.text), ["Alpha", "Opening"])
        XCTAssertTrue(alphaTokens[0].isHeading)
        let known = try XCTUnwrap(alphaTokens.first { $0.text == "Alpha" && $0.tokenIndex == 2 })
        XCTAssertEqual(known.chapterIndex, 1)
        XCTAssertEqual(Array(alphaTokens[2...9]).map(\.text),
                       ["Alpha", "chapter", "body", "sentence", "one", "stands", "here", "today."])

        // Per-chapter tokenIndex restarts at 0 and stays sequential.
        for chapter in result.chapters {
            let chapterTokens = result.tokens(inChapter: chapter.index)
            XCTAssertEqual(chapterTokens.map(\.tokenIndex), Array(0..<chapterTokens.count))
        }
    }

    // MARK: - Errors

    func testCorruptDataThrowsPlainLanguageError() {
        let garbage = Data("this is not a pdf at all".utf8)
        XCTAssertThrowsError(try PdfIngestor.classify(pdf: garbage)) { error in
            guard let pdfError = error as? PdfIngestionError,
                  case .corrupt = pdfError else {
                XCTFail("Expected .corrupt, got \(error)")
                return
            }
            XCTAssertFalse(pdfError.plainLanguageMessage.isEmpty)
        }
        XCTAssertThrowsError(try PdfIngestor.classify(pdf: Data())) { error in
            guard let pdfError = error as? PdfIngestionError,
                  case .corrupt = pdfError else {
                XCTFail("Expected .corrupt for empty data, got \(error)")
                return
            }
        }
    }

    func testRenderPageOutOfRangeThrows() throws {
        let data = try bornDigitalPDF()
        XCTAssertThrowsError(try PdfIngestor.renderPage(pdf: data, pageIndex: 9)) { error in
            guard let pdfError = error as? PdfIngestionError,
                  case .pageOutOfRange(let index, let count) = pdfError else {
                XCTFail("Expected pageOutOfRange, got \(error)")
                return
            }
            XCTAssertEqual(index, 9)
            XCTAssertEqual(count, 3)
        }
    }

    // MARK: - Document-backed render session (#122)

    func testRenderSessionRendersTwoPagesFromOneOpen() async throws {
        let data = try makePDF(pages: [[], []])
        let session = try PdfPageRenderSession(pdf: data)
        let pageCount = await session.pageCount
        XCTAssertEqual(pageCount, 2)

        let first = try await session.renderPage(pageIndex: 0, scale: 1)
        let second = try await session.renderPage(pageIndex: 1, scale: 1)
        XCTAssertGreaterThan(first.width, 0)
        XCTAssertGreaterThan(first.height, 0)
        XCTAssertGreaterThan(second.width, 0)
        XCTAssertGreaterThan(second.height, 0)

        let png = try await session.renderPageData(pageIndex: 1, scale: 1)
        XCTAssertGreaterThan(png.count, 100)
        XCTAssertEqual([png[0], png[1]], [0x89, 0x50], "PNG magic bytes")
    }

    func testRenderSessionRejectsOutOfRangePages() async throws {
        let data = try bornDigitalPDF()
        let session = try PdfPageRenderSession(pdf: data)
        do {
            _ = try await session.renderPage(pageIndex: 9)
            XCTFail("Expected pageOutOfRange")
        } catch let error as PdfIngestionError {
            guard case .pageOutOfRange(let index, let count) = error else {
                XCTFail("Expected pageOutOfRange, got \(error)")
                return
            }
            XCTAssertEqual(index, 9)
            XCTAssertEqual(count, 3)
        }
    }

    func testRenderSessionFromURLRendersAPage() async throws {
        let data = try makePDF(pages: [[], []])
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PdfRenderSession-\(UUID().uuidString).pdf")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let session = try PdfPageRenderSession(pdf: url)
        let image = try await session.renderPage(pageIndex: 0, scale: 1)
        XCTAssertGreaterThan(image.width, 0)
        XCTAssertGreaterThan(image.height, 0)
    }

    // MARK: - Regression: render bounds (#87)

    func testRenderDimensionsRejectNonFiniteScalesAndOversizedPages() throws {
        // NaN/infinity/zero/negative scales throw .renderingFailed (the
        // old `max(scale, 0.1)` passed NaN through into trapping Int()).
        for badScale: CGFloat in [.nan, .infinity, 0, -1] {
            XCTAssertThrowsError(
                try PdfIngestor.validatedRenderDimensions(
                    pageWidth: 612, pageHeight: 792, scale: badScale),
                "scale \(badScale) must throw") { error in
                guard let pdfError = error as? PdfIngestionError,
                      case .renderingFailed = pdfError else {
                    XCTFail("Expected renderingFailed for scale \(badScale), got \(error)")
                    return
                }
            }
        }
        // Pathological page boxes throw instead of allocating gigabytes,
        // and no Double input can trap the Int conversions.
        for (w, h) in [(20_000.0, 20_000.0), (1e308, 10.0), (Double.nan, 792.0),
                       (612.0, Double.infinity), (0.0, 792.0), (-5.0, 792.0)] {
            XCTAssertThrowsError(
                try PdfIngestor.validatedRenderDimensions(
                    pageWidth: w, pageHeight: h, scale: 3)) { error in
                guard let pdfError = error as? PdfIngestionError,
                      case .renderingFailed = pdfError else {
                    XCTFail("Expected renderingFailed for \(w)×\(h), got \(error)")
                    return
                }
            }
        }
        // Normal pages size exactly; scales clamp to 0.1...8.
        let letter = try PdfIngestor.validatedRenderDimensions(
            pageWidth: 612, pageHeight: 792, scale: 2)
        XCTAssertEqual(letter.width, 1224)
        XCTAssertEqual(letter.height, 1584)
        XCTAssertEqual(letter.scale, 2)
        let clampedHigh = try PdfIngestor.validatedRenderDimensions(
            pageWidth: 100, pageHeight: 100, scale: 100)
        XCTAssertEqual(clampedHigh.scale, PdfIngestor.maximumRenderScale)
        XCTAssertEqual(clampedHigh.width, 800)
        let clampedLow = try PdfIngestor.validatedRenderDimensions(
            pageWidth: 612, pageHeight: 792, scale: 0.01)
        XCTAssertEqual(clampedLow.scale, PdfIngestor.minimumRenderScale)
        XCTAssertEqual(clampedLow.width, 61)
        XCTAssertEqual(clampedLow.height, 79)

        // The public entry point traps on nothing: NaN scale is a throw.
        let data = try bornDigitalPDF()
        XCTAssertThrowsError(try PdfIngestor.renderPage(pdf: data, pageIndex: 0, scale: .nan)) { error in
            guard let pdfError = error as? PdfIngestionError,
                  case .renderingFailed = pdfError else {
                XCTFail("Expected renderingFailed, got \(error)")
                return
            }
        }
    }

    // MARK: - Regression: missing-page alignment (#138)

    func testCollectExtractedPagesKeepsMissingPageSlot() {
        let pages = PdfIngestor.collectExtractedPages(pageCount: 3) { index in
            if index == 1 { return nil } // PDFKit could not vend this page
            return [makeExtractedLine("page \(index + 1) text", pageIndex: index)]
        }
        XCTAssertEqual(pages.count, 3)
        XCTAssertEqual(pages[0].map(\.text), ["page 1 text"])
        XCTAssertTrue(pages[1].isEmpty, "missing page must keep its slot empty (#138)")
        XCTAssertEqual(pages[2].map(\.pageIndex), [2],
                       "later pages must not shift index after a missing page")
    }

    // MARK: - Regression: outline ordering + caps (#139)

    func testDeduplicatedBoundariesSortByPageThenInsertionOrder() {
        // Shuffled input: sort must be by (pageIndex, insertionOrder), and
        // the earliest-inserted bookmark wins a shared page — `sorted(by:)`
        // alone is unstable and guarantees neither.
        let boundaries = PdfIngestor.deduplicatedBoundaries(
            entries: [
                (title: "Duplicate inserted later", pageIndex: 2, insertionOrder: 5),
                (title: "Chapter Two", pageIndex: 2, insertionOrder: 1),
                (title: "Chapter One", pageIndex: 1, insertionOrder: 9),
                (title: "Out of range", pageIndex: 99, insertionOrder: 0),
                (title: "Negative", pageIndex: -1, insertionOrder: 0),
            ],
            pageCount: 4)
        XCTAssertEqual(boundaries.map(\.startPageIndex), [0, 1, 2])
        XCTAssertEqual(boundaries.map(\.title), [nil, "Chapter One", "Chapter Two"])

        // No in-range entries -> single untitled chapter (existing fallback).
        let empty = PdfIngestor.deduplicatedBoundaries(entries: [], pageCount: 3)
        XCTAssertEqual(empty.map(\.startPageIndex), [0])
        XCTAssertEqual(empty.map(\.title), [nil as String?])

        // Caps exist and are finite (the walk itself is exercised
        // end-to-end by testHandWrittenOutlinePDFReflowsToOutlineChapters).
        XCTAssertGreaterThan(PdfIngestor.maximumOutlineDepth, 0)
        XCTAssertGreaterThan(PdfIngestor.maximumOutlineEntries, 0)
    }

    // MARK: - Regression: OCR cancellation + single-flight (#88)

    func testOCRJobRegistryCancelsPriorJob() async throws {
        let registry = PdfOCRJobRegistry<String>()
        let firstID = UUID()
        let secondID = UUID()
        let first = Task<String, Error> {
            try await Task.sleep(for: .seconds(30))
            return "first"
        }
        registry.register(key: "book", id: firstID, task: first)
        XCTAssertTrue(registry.isRegistered(key: "book", id: firstID))

        // A different book's job must not disturb this one.
        let otherID = UUID()
        let other = Task<String, Error> { "other" }
        registry.register(key: "other-book", id: otherID, task: other)
        XCTAssertTrue(registry.isRegistered(key: "book", id: firstID))
        XCTAssertTrue(registry.isRegistered(key: "other-book", id: otherID))

        // Re-registering the same book cancels its prior job (#88 dedupe).
        let second = Task<String, Error> { "second" }
        registry.register(key: "book", id: secondID, task: second)
        XCTAssertFalse(registry.isRegistered(key: "book", id: firstID))
        XCTAssertTrue(registry.isRegistered(key: "book", id: secondID))

        do {
            _ = try await first.value
            XCTFail("prior OCR job must be cancelled by the new registration")
        } catch is CancellationError {
            // expected
        }
        let secondValue = try await second.value
        XCTAssertEqual(secondValue, "second")
        let otherValue = try await other.value
        XCTAssertEqual(otherValue, "other")
        registry.finish(key: "book", id: secondID)
        registry.finish(key: "other-book", id: otherID)
        XCTAssertFalse(registry.isRegistered(key: "book", id: secondID))
        XCTAssertFalse(registry.isRegistered(key: "other-book", id: otherID))

        // Job keys are content digests: same bytes -> same key, different
        // bytes -> different key.
        let data = Data("same book".utf8)
        XCTAssertEqual(
            PdfIngestor.makeReadableJobKey(pdfData: data),
            PdfIngestor.makeReadableJobKey(pdfData: data))
        XCTAssertNotEqual(
            PdfIngestor.makeReadableJobKey(pdfData: data),
            PdfIngestor.makeReadableJobKey(pdfData: Data("other book".utf8)))
    }

    func testRunOCRTaskPropagatesCancellationToSyncWork() async throws {
        // The plumbing makeReadable uses: cancelling the caller must cancel
        // the synchronous work promptly (it polls Task.isCancelled the way
        // the per-page loop polls checkCancellation()).
        let registry = PdfOCRJobRegistry<String>()
        let task = Task<String, Error> {
            try await PdfIngestor.runOCRTask(registry: registry) { () throws -> String in
                var spins = 0
                while !Task.isCancelled && spins < 500 {
                    Thread.sleep(forTimeInterval: 0.01)
                    spins += 1
                }
                try Task.checkCancellation()
                return "completed"
            }
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("cancelled OCR work must throw CancellationError, not complete")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
    }

    // MARK: - Regression: OCR reading order + per-page failure isolation (#140)

    func testOCRReadingOrderBucketsByYBandThenMinX() {
        struct Obs { var id: String; var midY: Double; var minX: Double }
        // Band 60 spans midY [0.900, 0.915): within it minX decides, so the
        // left line wins despite sitting lower — the old tolerance
        // comparator was not transitive for such close baselines.
        let items = [
            Obs(id: "bottom", midY: 0.02, minX: 0.0),
            Obs(id: "right-top", midY: 0.908, minX: 0.5),
            Obs(id: "mid", midY: 0.895, minX: 0.0),
            Obs(id: "left-top", midY: 0.902, minX: 0.1),
        ]
        let ordered = PdfIngestor.ocrReadingOrder(
            items, midY: { $0.midY }, minX: { $0.minX })
        XCTAssertEqual(ordered.map(\.id), ["left-top", "right-top", "mid", "bottom"])
        XCTAssertEqual(PdfIngestor.ocrYBand(midY: 0.905), 60)
        XCTAssertEqual(PdfIngestor.ocrYBand(midY: 0.895), 59)
        XCTAssertEqual(PdfIngestor.ocrYBand(midY: .nan), 0)
        XCTAssertEqual(PdfIngestor.ocrYBand(midY: .infinity), 0)
    }

    func testCollectOCRPagesIsolatesPerPageFailures() throws {
        let collection = try PdfIngestor.collectOCRPages(pageCount: 3) { index in
            if index == 1 {
                throw PdfIngestionError.ocrFailed(reason: "boom")
            }
            return (lines: [makeExtractedLine("text", pageIndex: 999)],
                    confidence: Double(index) + 0.5)
        }
        XCTAssertEqual(collection.failedPageIndices, [1])
        XCTAssertEqual(collection.pages.count, 3)
        XCTAssertTrue(collection.pages[1].isEmpty)
        XCTAssertEqual(collection.pages[2].map(\.pageIndex), [2])
        XCTAssertEqual(collection.confidences, [0.5, 0, 2.5])

        // Cancellation is never swallowed as a per-page failure.
        XCTAssertThrowsError(
            try PdfIngestor.collectOCRPages(pageCount: 3) { _ -> (lines: [ExtractedLine], confidence: Double) in
                throw CancellationError()
            }) { error in
            XCTAssertTrue(error is CancellationError, "got \(error)")
        }
    }

    func testMakeReadableThrowsWhenEveryPageFails() throws {
        // At 8× a letter page exceeds the render pixel budget (#87), so
        // every page fails to render; with nothing OCR'd the sync core
        // must throw .ocrFailed reporting the pages (end report, #140)
        // rather than returning an empty book.
        let data = try makePDF(pages: [[], []])
        XCTAssertThrowsError(
            try PdfIngestor.makeReadableSync(
                pdfData: data, options: PdfOCROptions(renderScale: 8))) { error in
            guard let pdfError = error as? PdfIngestionError,
                  case .ocrFailed(let reason) = pdfError else {
                XCTFail("Expected ocrFailed, got \(error)")
                return
            }
            XCTAssertTrue(reason.contains("page 1"), reason)
            XCTAssertTrue(reason.contains("page 2"), reason)
        }
    }

    // MARK: - OCR

    func makeTextImage(text: String, width: Int = 1200, height: Int = 300) -> CGImage? {
        guard let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Helvetica" as CFString, 72, nil)
        let attr = NSAttributedString(string: text, attributes: [.font: font as Any])
        let line = CTLineCreateWithAttributedString(attr as CFAttributedString)
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.textPosition = CGPoint(x: 60, y: 110)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }

    /// Skip only when this host cannot run Vision at all. A successful
    /// probe means later OCR throws and assertion failures must fail.
    func skipUnlessVisionOCRAvailable() throws {
        guard let image = makeTextImage(text: "Vision probe", width: 400, height: 120) else {
            throw XCTSkip("Could not create Vision probe image")
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw XCTSkip("Vision OCR unavailable in this environment: \(error)")
        }
    }

    func testOCRRecognizesKnownWord() async throws {
        guard let image = makeTextImage(text: "Hello OCR world") else {
            throw XCTSkip("Could not create test image")
        }
        try skipUnlessVisionOCRAvailable()
        let result = try await PdfIngestor.ocr(pageImage: image)
        let lowered = result.text.lowercased()
        XCTAssertTrue(lowered.contains("hello"), "OCR text was: \(result.text)")
        XCTAssertGreaterThan(result.meanConfidence, 0.5)
    }

    func testMakeReadableOnBlankScannedPDFYieldsOCRBadgedEmptyResult() async throws {
        let data = try makePDF(pages: [[], []])
        try skipUnlessVisionOCRAvailable()
        let result = try await PdfIngestor.makeReadable(
            pdf: data, options: PdfOCROptions(renderScale: 2))
        XCTAssertTrue(result.isOCR)
        XCTAssertEqual(result.ocrPageConfidences.count, 2)
        XCTAssertTrue(result.tokens.isEmpty)
        XCTAssertTrue(
            result.bookSheetDescription.hasPrefix("OCR"),
            result.bookSheetDescription)
    }

    // MARK: - Scanned fixture 5 OCR quality (issue #43, SPEC §13/§17.7)

    /// Real scanned-style fixture leg: an image-only PDF (no text layer)
    /// generated locally OUTSIDE the repo by
    /// `scripts/generate_scanned_fixture.swift`, plus its
    /// `<pdf>.ground-truth.txt` sidecar. No PDF bytes are committed.
    ///
    /// Skips cleanly unless `QR_SCANNED_FIXTURE_PDF` points at a local
    /// file with its sidecar. When present it verifies the full Path B
    /// contract — classification, page-mode badge, page rendering — then
    /// runs manual OCR (`makeReadable`) and measures word accuracy
    /// against ground truth (multiset-matched, case/punctuation-folded):
    /// recall = matched / ground-truth words, precision = matched /
    /// OCR words. Thresholds sit below the 2026-12-22 measured values
    /// recorded in ACCEPTANCE.md (fixture 5).
    func testLocalScannedFixtureOCRQuality() async throws {
        guard let path = ProcessInfo.processInfo.environment["QR_SCANNED_FIXTURE_PDF"],
              !path.isEmpty else {
            throw XCTSkip(
                "Set QR_SCANNED_FIXTURE_PDF to a locally generated image-only scanned PDF "
                + "(scripts/generate_scanned_fixture.swift) to run the fixture-5 OCR quality check.")
        }
        guard FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("QR_SCANNED_FIXTURE_PDF not found at \(path); skipping fixture-5 check.")
        }
        let sidecar = URL(fileURLWithPath: path + ".ground-truth.txt")
        guard let groundTruthText = try? String(contentsOf: sidecar, encoding: .utf8),
              !groundTruthText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw XCTSkip(
                "Missing or empty ground-truth sidecar \(sidecar.lastPathComponent); "
                + "regenerate the fixture with scripts/generate_scanned_fixture.swift.")
        }

        let data = try Data(contentsOf: URL(fileURLWithPath: path))

        // Path B classification + badge (SPEC §7.2), before any OCR.
        let classification = try PdfIngestor.classify(pdf: data)
        XCTAssertEqual(classification.path, .pageModeScanned, classification.reason)
        XCTAssertEqual(classification.pageCount, 3)
        XCTAssertEqual(classification.fractionOfPagesWithText, 0, accuracy: 0.001)
        guard case .pageMode(let pageMode) = try PdfIngestor.ingest(pdf: data) else {
            XCTFail("Expected .pageMode for an image-only PDF")
            return
        }
        XCTAssertEqual(
            pageMode.bookSheetDescription,
            "Scanned · 3 pages — page view, OCR not run")

        // Page rendering works on the image-only pages.
        let png = try PdfIngestor.renderPageData(pdf: data, pageIndex: 0, scale: 1)
        XCTAssertGreaterThan(png.count, 100)
        XCTAssertEqual([png[0], png[1]], [0x89, 0x50], "PNG magic bytes")

        // Manual OCR: badged Path-A stream with per-page confidences.
        try skipUnlessVisionOCRAvailable()
        let result = try await PdfIngestor.makeReadable(
            pdf: data, options: PdfOCROptions(renderScale: 3))
        XCTAssertTrue(result.isOCR)
        XCTAssertEqual(result.ocrPageConfidences.count, classification.pageCount)
        XCTAssertTrue(
            result.ocrPageConfidences.allSatisfy { $0 > 0.3 },
            "per-page OCR confidences: \(result.ocrPageConfidences)")
        XCTAssertTrue(
            result.bookSheetDescription.hasPrefix("OCR"),
            result.bookSheetDescription)
        XCTAssertEqual(result.pageList.count, classification.pageCount)

        // Word accuracy vs ground truth.
        func normalisedWord(_ word: String) -> String {
            var w = word.lowercased()
            while let first = w.first, first.isPunctuation { w.removeFirst() }
            while let last = w.last, last.isPunctuation { w.removeLast() }
            return w
        }
        func normalisedWords(_ text: String) -> [String] {
            text.split(whereSeparator: { $0.isWhitespace })
                .map { normalisedWord(String($0)) }
                .filter { !$0.isEmpty }
        }
        let groundTruthWords = normalisedWords(groundTruthText)
        let ocrWords = result.tokens.map { normalisedWord($0.text) }.filter { !$0.isEmpty }

        var remaining = ocrWords.reduce(into: [String: Int]()) { counts, word in
            counts[word, default: 0] += 1
        }
        var matched = 0
        for word in groundTruthWords where (remaining[word] ?? 0) > 0 {
            remaining[word]! -= 1
            matched += 1
        }
        let recall = groundTruthWords.isEmpty
            ? 0 : Double(matched) / Double(groundTruthWords.count)
        let precision = ocrWords.isEmpty
            ? 0 : Double(matched) / Double(ocrWords.count)
        print("[Fixture5] ground-truth words=\(groundTruthWords.count) "
            + "ocr words=\(ocrWords.count) matched=\(matched) "
            + "recall=\(String(format: "%.3f", recall)) "
            + "precision=\(String(format: "%.3f", precision)) "
            + "confidences=\(result.ocrPageConfidences) "
            + "description=\(result.bookSheetDescription)")
        print("[Fixture5] first OCR tokens: \(ocrWords.prefix(20).joined(separator: " "))")

        // Measured 2026-12-22 (this Mac, Vision accurate): recall and
        // precision both 409/410 = 0.998 on the generated fixture.
        // Gates sit well below that to absorb Vision-version variance
        // while still catching real OCR regressions.
        XCTAssertGreaterThanOrEqual(recall, 0.90,
                                    "fixture-5 OCR word recall \(recall) below 0.90")
        XCTAssertGreaterThanOrEqual(precision, 0.90,
                                    "fixture-5 OCR word precision \(precision) below 0.90")
    }

    // MARK: - Tokenizer unit checks (via @testable internals)

    func testPunctuationClassesAndAbbreviations() {
        typealias T = PdfTokenizer
        XCTAssertEqual(T.punctuationClass(of: "word,", isParagraphEnd: false), .comma)
        XCTAssertEqual(T.punctuationClass(of: "word;", isParagraphEnd: false), .semicolonColon)
        XCTAssertEqual(T.punctuationClass(of: "word:", isParagraphEnd: false), .semicolonColon)
        XCTAssertEqual(T.punctuationClass(of: "end.", isParagraphEnd: false), .sentenceEnd)
        XCTAssertEqual(T.punctuationClass(of: "end.", isParagraphEnd: true), .paragraphEnd)
        XCTAssertEqual(T.punctuationClass(of: "Dr.", isParagraphEnd: false), .none)
        XCTAssertEqual(T.punctuationClass(of: "e.g.", isParagraphEnd: false), .none)
        XCTAssertEqual(T.punctuationClass(of: "U.S.", isParagraphEnd: false), .none)
        XCTAssertEqual(T.punctuationClass(of: "plain", isParagraphEnd: false), .none)
        XCTAssertEqual(T.punctuationClass(of: "wait…", isParagraphEnd: false), .other)
        XCTAssertEqual(T.punctuationClass(of: "1,000.50", isParagraphEnd: false), .none)
        XCTAssertEqual(T.punctuationClass(of: "quoted.\"", isParagraphEnd: false), .sentenceEnd)
    }

    /// #136: PDF punctuation classification is RsvpEngine's shared
    /// classifier, not a private copy. The pinned divergence was
    /// sentence-final `etc.`: PDF used to class it `.none` always,
    /// RsvpEngine classes it `.sentenceEnd` before a capitalized next
    /// token. Both must now agree in every context.
    func testPdfAndRsvpEngineClassifiersAgreeOnEtc() {
        typealias T = PdfTokenizer
        // Sentence-final etc. before a capitalized token.
        XCTAssertEqual(T.punctuationClass(of: "etc.", isParagraphEnd: false, nextTokenText: "She"),
                       .sentenceEnd)
        XCTAssertEqual(T.punctuationClass(of: "etc.", isParagraphEnd: false, nextTokenText: "She"),
                       Tokenizer.punctuationClass(for: "etc.", isLastInParagraph: false, nextTokenText: "She"))
        // Lowercase continuation and no-context keep `.none` in both.
        XCTAssertEqual(T.punctuationClass(of: "etc.", isParagraphEnd: false, nextTokenText: "right"),
                       .none)
        XCTAssertEqual(T.punctuationClass(of: "etc.", isParagraphEnd: false), .none)
        XCTAssertEqual(T.punctuationClass(of: "etc.", isParagraphEnd: false),
                       Tokenizer.punctuationClass(for: "etc.", isLastInParagraph: false, nextTokenText: nil))
        // Paragraph end still wins over the contextual rule.
        XCTAssertEqual(T.punctuationClass(of: "etc.", isParagraphEnd: true, nextTokenText: "She"),
                       .paragraphEnd)
        // Never-ending abbreviations stay `.none` before a capital name.
        XCTAssertEqual(T.punctuationClass(of: "Dr.", isParagraphEnd: false, nextTokenText: "Smith"),
                       .none)
        XCTAssertEqual(T.punctuationClass(of: "e.g.", isParagraphEnd: false, nextTokenText: "This"),
                       .none)
    }

    /// #136: the shared classifier covers the tokens the old PDF copy
    /// handled (full-width comma included — #135) and vice versa.
    func testPdfClassifierMatchesRsvpEngineOnSharedCases() {
        typealias T = PdfTokenizer
        let cases: [(token: String, next: String?)] = [
            ("word,", nil), ("word，", nil), ("word;", nil), ("word:", nil),
            ("word؛", nil), ("end.", nil), ("end!", nil), ("wait…", nil),
            ("word—", nil), ("plain", nil), ("1,000.50", nil),
            ("U.S.", "Army"), ("cf.", nil), ("govt.", nil),
        ]
        for (token, next) in cases {
            XCTAssertEqual(
                T.punctuationClass(of: token, isParagraphEnd: false, nextTokenText: next),
                Tokenizer.punctuationClass(for: token, isLastInParagraph: false, nextTokenText: next),
                "\(token) (next: \(next ?? "nil"))")
        }
        XCTAssertEqual(T.punctuationClass(of: "word，", isParagraphEnd: false), .comma)
    }

    /// #136 follow-up: the production stream passes next-token text, so
    /// sentence-final `etc.` before a capital classes `.sentenceEnd`
    /// (not the old PDF-only `.none`) in ingested tokens.
    func testIngestedEtcBeforeCapitalIsSentenceEnd() throws {
        let data = try makePDF(pages: [
            [
                .init(text: "We bought apples, bread, cheese, etc. She cooked dinner tonight.", x: 72, y: 700),
                .init(text: "More ordinary sentences follow on this first page here.", x: 72, y: 680),
                .init(text: "Another line of plain body text keeps the page reflowable.", x: 72, y: 660),
            ],
            [
                .init(text: "The second page carries enough ordinary prose to classify.", x: 72, y: 700),
                .init(text: "It also ends with a normal sentence for the token stream.", x: 72, y: 680),
            ],
        ])
        guard case .reflow(let result) = try PdfIngestor.ingest(pdf: data) else {
            XCTFail("Expected .reflow")
            return
        }
        let etc = try XCTUnwrap(result.tokens.first { $0.text == "etc." })
        XCTAssertEqual(etc.punctuationClass, .sentenceEnd)
    }

    func testStandalonePageNumberDetection() {
        typealias L = PdfLineExtractor
        // #141: detection now requires document context; a value is a
        // plausible folio only in 1...pageCount.
        XCTAssertTrue(L.isStandalonePageNumber("7", pageIndex: 6, pageCount: 12))
        XCTAssertTrue(L.isStandalonePageNumber("Page 7", pageIndex: 6, pageCount: 12))
        XCTAssertTrue(L.isStandalonePageNumber("Page 7 of 12", pageIndex: 6, pageCount: 12))
        XCTAssertTrue(L.isStandalonePageNumber("— 7 —", pageIndex: 6, pageCount: 12))
        XCTAssertFalse(L.isStandalonePageNumber("Page seven", pageIndex: 6, pageCount: 12))
        XCTAssertFalse(L.isStandalonePageNumber("Chapter 7 begins", pageIndex: 6, pageCount: 12))
        XCTAssertFalse(L.isStandalonePageNumber("1,000", pageIndex: 6, pageCount: 12))
        // Numeric headings/years outside the folio range are kept (#141).
        XCTAssertFalse(L.isStandalonePageNumber("1984", pageIndex: 0, pageCount: 400))
        XCTAssertFalse(L.isStandalonePageNumber("1914", pageIndex: 3, pageCount: 100))
        XCTAssertFalse(L.isStandalonePageNumber("Page 1984", pageIndex: 0, pageCount: 100))
        XCTAssertFalse(L.isStandalonePageNumber("0", pageIndex: 0, pageCount: 12))
        XCTAssertFalse(L.isStandalonePageNumber("13", pageIndex: 0, pageCount: 12))
        // In-range values still strip, and invalid context never strips.
        XCTAssertTrue(L.isStandalonePageNumber("1984", pageIndex: 1983, pageCount: 2_000))
        XCTAssertFalse(L.isStandalonePageNumber("1", pageIndex: 0, pageCount: 0))
        XCTAssertFalse(L.isStandalonePageNumber("1", pageIndex: 5, pageCount: 3))
    }

    func makeExtractedLine(_ text: String, pageIndex: Int = 0) -> ExtractedLine {
        ExtractedLine(
            text: text,
            bounds: .zero,
            pageRect: CGRect(x: 0, y: 0, width: 612, height: 792),
            pageIndex: pageIndex,
            isBold: false,
            isItalic: false,
            hasReliableBounds: false)
    }

    func testStrippingKeepsOutOfRangeNumericHeadingButStripsFolio() {
        // #141 end-to-end through the stripper: on page 1 of a 2-page
        // book, "1984" cannot be a folio so the heading survives; the
        // trailing "2" on page 2 is in 1...2 so it is stripped.
        let pages: [[ExtractedLine]] = [
            [makeExtractedLine("1984", pageIndex: 0),
             makeExtractedLine("Opening words follow here now.", pageIndex: 0),
             makeExtractedLine("More body text on this page.", pageIndex: 0)],
            [makeExtractedLine("Chapter body begins right here.", pageIndex: 1),
             makeExtractedLine("Second line of body text.", pageIndex: 1),
             makeExtractedLine("2", pageIndex: 1)],
        ]
        let stripped = PdfLineExtractor.strippingHeadersFooters(
            pages: pages, options: PdfReflowOptions())
        XCTAssertEqual(stripped[0].map(\.text),
                       ["1984", "Opening words follow here now.", "More body text on this page."])
        XCTAssertEqual(stripped[1].map(\.text),
                       ["Chapter body begins right here.", "Second line of body text."])
    }

    // MARK: - Full-text index over reflow tokens (#24, SPEC §7.2 Path A)

    func testReflowTokensBuildExactFullTextIndex() throws {
        let data = try bornDigitalPDF()
        let result = try PdfIngestor.reflow(pdf: data)

        // Path A behaves exactly like an EPUB: the flat stamped token
        // stream inverts to exact §4.2 positions.
        let index = FullTextIndex(tokens: result.tokens)

        let hyphenatedIndex = try XCTUnwrap(result.tokens.firstIndex { $0.text == "hyphenated" })
        let hyphenated = result.tokens[hyphenatedIndex]
        XCTAssertEqual(index.search("hyphenated"),
                       [BookPosition(chapterIndex: hyphenated.chapterIndex, tokenIndex: hyphenated.tokenIndex)])

        // Phrase search over the index lands on real consecutive tokens.
        let phraseHits = index.search("quick brown")
        XCTAssertFalse(phraseHits.isEmpty)
        for hit in phraseHits {
            XCTAssertEqual(result.tokens[hit.tokenIndex].chapterIndex, hit.chapterIndex)
            XCTAssertEqual(FullTextIndex.normalisedTerm(result.tokens[hit.tokenIndex].text), "quick")
            XCTAssertEqual(FullTextIndex.normalisedTerm(result.tokens[hit.tokenIndex + 1].text), "brown")
        }

        // Ranked search agrees on the phrase hit and stays in reading order.
        let ranked = index.rankedSearch("computing machinery")
        XCTAssertEqual(ranked.first?.position,
                       BookPosition(chapterIndex: 0,
                                    tokenIndex: try XCTUnwrap(result.tokens.firstIndex { $0.text == "Computing" })))
        XCTAssertEqual(ranked.first?.isPhraseMatch, true)

        // Header/footer words were stripped before indexing (§7.2), so
        // they must not be findable.
        XCTAssertEqual(index.search("header"), [])
        XCTAssertEqual(index.search("footer"), [])
    }

    func testPageModePDFHasNoIndexableText() throws {
        // Path B scanned PDFs carry no token stream until OCR runs, so
        // there is honestly nothing to index (the search UI says so).
        let data = try makePDF(pages: [[], []])
        guard case .pageMode = try PdfIngestor.ingest(pdf: data) else {
            XCTFail("Expected .pageMode")
            return
        }
        let emptyIndex = FullTextIndex(tokens: [])
        XCTAssertEqual(emptyIndex.termCount, 0)
        XCTAssertEqual(emptyIndex.search("anything"), [])
        XCTAssertEqual(emptyIndex.rankedSearch("anything"), [])
    }

    // MARK: - Token flush semantics (#123)

    /// Pins the token stream `flushToken` emits: text, original-text
    /// offsets (#137), paragraph-start flags, last-token paragraph-end
    /// class, contextual `etc.` (#136), and heading match after
    /// `ExtractedLine.normalize`. A linear rewrite of the flush must
    /// keep every one of these values.
    func testTokenFlushKeepsTextOffsetsParagraphStartsAndHeadings() throws {
        let data = try makePDF(pages: [[
            .init(text: "Placeholder page so PDFKit opens a document.", x: 72, y: 700),
            .init(text: "Second line keeps the page classified as text.", x: 72, y: 680),
            .init(text: "Third line fills the density gate for this fixture.", x: 72, y: 660),
        ]])
        let document = try XCTUnwrap(PDFDocument(data: data))
        let classification = PdfClassification(
            path: .reflow,
            pageCount: 1,
            averageCharactersPerPage: 120,
            fractionOfPagesWithText: 1,
            reason: "test")

        func extracted(_ text: String, y: CGFloat, italic: Bool = false, bold: Bool = false) -> ExtractedLine {
            ExtractedLine(
                text: text,
                bounds: CGRect(x: 72, y: y, width: 400, height: 12),
                pageRect: CGRect(x: 0, y: 0, width: 612, height: 792),
                pageIndex: 0,
                isBold: bold,
                isItalic: italic,
                hasReliableBounds: true)
        }

        // Leading/trailing whitespace on the first line: paragraph start
        // is the first non-whitespace token, and the last token of the
        // paragraph is still `.paragraphEnd` after trailing spaces.
        // Line gap 700→680 stays inside the paragraph; 680→640 breaks.
        let result = PdfIngestor.buildResult(
            document: document,
            classification: classification,
            orderedPages: [[
                extracted("  Hello world.  ", y: 700, italic: true),
                extracted("Next line here.", y: 680),
                extracted("Fresh paragraph starts.", y: 640, bold: true),
                extracted("We bought apples, etc. She cooked.", y: 600),
            ]],
            isOCR: false,
            ocrPageConfidences: [])

        XCTAssertEqual(
            result.tokens.map(\.text),
            ["Hello", "world.", "Next", "line", "here.",
             "Fresh", "paragraph", "starts.",
             "We", "bought", "apples,", "etc.", "She", "cooked."])

        // Paragraph 1 original text: "  Hello world.  \nNext line here."
        // Hello/world. keep their leading-space offsets; Next starts
        // after the original newline.
        XCTAssertEqual(
            result.tokens.map(\.characterOffset),
            [2, 8, 17, 22, 27,
             34, 40, 50,
             59, 62, 69, 77, 82, 86])

        XCTAssertEqual(
            result.tokens.map(\.isParagraphStart),
            [true, false, false, false, false,
             true, false, false,
             true, false, false, false, false, false])

        XCTAssertEqual(result.tokens[0].isItalic, true)
        XCTAssertEqual(result.tokens[1].isItalic, true)
        XCTAssertEqual(result.tokens[2].isItalic, false)
        XCTAssertEqual(result.tokens[5].isBold, true)
        XCTAssertEqual(result.tokens[7].isBold, true)
        XCTAssertEqual(result.tokens[8].isBold, false)

        XCTAssertEqual(result.tokens[1].punctuationClass, .sentenceEnd)
        XCTAssertEqual(result.tokens[4].punctuationClass, .paragraphEnd)
        XCTAssertEqual(result.tokens[7].punctuationClass, .paragraphEnd)
        XCTAssertEqual(result.tokens[10].punctuationClass, .comma)
        // Contextual abbreviation: `etc.` before capital `She`.
        XCTAssertEqual(result.tokens[11].punctuationClass, .sentenceEnd)
        XCTAssertEqual(result.tokens[13].punctuationClass, .paragraphEnd)
        XCTAssertTrue(result.tokens.allSatisfy { !$0.isHeading })

        // Heading match uses normalize: extra spaces + case still hit
        // the outline title "Alpha Opening".
        let outlined = try XCTUnwrap(PDFDocument(data: makeOutlinedPDF()))
        let headingResult = PdfIngestor.buildResult(
            document: outlined,
            classification: PdfClassification(
                path: .reflow,
                pageCount: 4,
                averageCharactersPerPage: 120,
                fractionOfPagesWithText: 1,
                reason: "test"),
            orderedPages: [
                [extracted("Preface words stay untitled here today.", y: 700)],
                [extracted("  ALPHA   OPENING  ", y: 716),
                 extracted("Alpha chapter body sentence one stands here today.", y: 650)],
                [extracted("Alpha Detail", y: 716),
                 extracted("Detail body words continue the handmade story onward.", y: 650)],
                [extracted("Beta Closing", y: 716),
                 extracted("Beta closing words finish the handmade book here today.", y: 650)],
            ],
            isOCR: false,
            ocrPageConfidences: [])

        let alphaHeading = headingResult.tokens(inChapter: 1).prefix(2)
        XCTAssertEqual(Array(alphaHeading).map(\.text), ["ALPHA", "OPENING"])
        XCTAssertTrue(alphaHeading.allSatisfy(\.isHeading))
        XCTAssertEqual(alphaHeading.first?.isParagraphStart, true)
        XCTAssertEqual(
            headingResult.tokens(inChapter: 1).first { $0.text == "Alpha" }?.isHeading,
            false)
        XCTAssertEqual(
            headingResult.tokens(inChapter: 1).first { $0.text == "Alpha" }?.isParagraphStart,
            true)
    }
}
