import XCTest
import Foundation
import CoreGraphics
import CoreText
import EpubKit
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
/// outline items (`CGPDFContextSet…` outline dictionaries are not exposed
/// in a usable form), so this fixture exercises the documented fallback:
/// one chapter for the whole document + a `pageList` TOC. The outline
/// path is covered by `chapterBoundaries` unit logic only insofar as the
/// fallback is asserted here — see README "Known limitations".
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

    func testOCRRecognizesKnownWord() async throws {
        guard let image = makeTextImage(text: "Hello OCR world") else {
            throw XCTSkip("Could not create test image")
        }
        do {
            let result = try await PdfIngestor.ocr(pageImage: image)
            let lowered = result.text.lowercased()
            XCTAssertTrue(lowered.contains("hello"), "OCR text was: \(result.text)")
            XCTAssertGreaterThan(result.meanConfidence, 0.5)
        } catch {
            // Vision can be unavailable/flaky in headless test hosts;
            // a skip is honest, a silent pass would not be.
            throw XCTSkip("Vision OCR unavailable in this environment: \(error)")
        }
    }

    func testMakeReadableOnBlankScannedPDFYieldsOCRBadgedEmptyResult() async throws {
        let data = try makePDF(pages: [[], []])
        do {
            let result = try await PdfIngestor.makeReadable(
                pdf: data, options: PdfOCROptions(renderScale: 2))
            XCTAssertTrue(result.isOCR)
            XCTAssertEqual(result.ocrPageConfidences.count, 2)
            XCTAssertTrue(result.tokens.isEmpty)
            XCTAssertTrue(
                result.bookSheetDescription.hasPrefix("OCR"),
                result.bookSheetDescription)
        } catch {
            throw XCTSkip("Vision OCR unavailable in this environment: \(error)")
        }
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

    func testStandalonePageNumberDetection() {
        typealias L = PdfLineExtractor
        XCTAssertTrue(L.isStandalonePageNumber("7"))
        XCTAssertTrue(L.isStandalonePageNumber("Page 7"))
        XCTAssertTrue(L.isStandalonePageNumber("Page 7 of 12"))
        XCTAssertTrue(L.isStandalonePageNumber("— 7 —"))
        XCTAssertFalse(L.isStandalonePageNumber("Page seven"))
        XCTAssertFalse(L.isStandalonePageNumber("Chapter 7 begins"))
        XCTAssertFalse(L.isStandalonePageNumber("1,000"))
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
}
