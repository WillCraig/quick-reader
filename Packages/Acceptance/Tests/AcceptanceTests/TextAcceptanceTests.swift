import Foundation
import XCTest
import EpubKit
import RsvpEngine

/// SPEC §13 fixtures 1 (TXT twin) and 3 (Vinge HTML), v1.1 ingestion
/// (SPEC §7.3, issue #48). The real Mill/Vinge files are never
/// committed (see ACCEPTANCE.md fixture legality), so both legs use
/// generated stand-ins built in code at test time: an invented
/// Gutenberg-style header/footer TXT, and a Vinge-style
/// hard-wrapped HTML page. Everything else — chapter counts, word
/// counts, known-sentence positions — is exact, like fixture 6.
final class TextAcceptanceTests: XCTestCase {

    /// §13 fixture 1 TXT leg: Gutenberg header/footer stripping.
    /// Expected: 2 chapters ("Chapter I/II" headings tokenised),
    /// 20 tokens total (2 heading + 8 body words per chapter), the
    /// known sentence at chapter 0 token 2.
    func testGutenbergStyleTXTTripsHeaderFooter() throws {
        let text = """
        Headerword release line for the imaginary edition.
        Title: Imaginary Gardens
        Author: Ada Invento

        *** START OF THE PROJECT GUTENBERG EBOOK IMAGINARY GARDENS ***

        Chapter I

        Alpha beta gamma delta epsilon zeta eta theta.

        Chapter II

        Iota kappa lambda mu nu xi omicron pi.

        *** END OF THE PROJECT GUTENBERG EBOOK IMAGINARY GARDENS ***
        Footerword license line that must never be tokenised.
        """
        let book = try TextBookParser.parse(data: Data(text.utf8), format: .txt, fileName: "imaginary-gardens.txt")

        XCTAssertEqual(book.metadata.title, "Imaginary Gardens")
        XCTAssertEqual(book.metadata.authors, ["Ada Invento"])
        XCTAssertEqual(book.chapters.map(\.title), ["Chapter I", "Chapter II"])

        let totalWords = book.chapters.reduce(0) { $0 + $1.tokens.count }
        XCTAssertEqual(totalWords, 20)
        XCTAssertEqual(book.chapters[0].tokens[2].text, "Alpha")
        XCTAssertEqual(book.search("theta"), [BookPosition(chapterIndex: 0, tokenIndex: 9)])
        XCTAssertEqual(book.search("omicron"), [BookPosition(chapterIndex: 1, tokenIndex: 8)])

        let stream = book.chapters.flatMap(\.tokens).map(\.text)
        XCTAssertFalse(stream.contains(where: { $0.contains("Headerword") || $0.contains("Footerword") }))
    }

    /// §13 fixture 3 HTML leg: hard line breaks rejoin into
    /// paragraphs — single <br> is a space, double <br><br> is a
    /// paragraph break. Expected: 1 chapter, 9 tokens, the known
    /// sentence ("Epsilon zeta eta theta.") starting at token 5.
    func testVingeStyleHTMLHardBreaksRejoin() throws {
        let html = """
        <html><head><title>Imaginary Essay</title></head><body><h1>Opening</h1>Alpha beta<br>gamma delta<br><br>Epsilon zeta eta theta.</body></html>
        """
        let book = try TextBookParser.parse(data: Data(html.utf8), format: .html, fileName: "imaginary-essay.html")

        XCTAssertEqual(book.metadata.title, "Imaginary Essay")
        XCTAssertEqual(book.chapters.count, 1)
        XCTAssertEqual(book.chapters[0].title, "Opening")

        let tokens = book.chapters[0].tokens
        XCTAssertEqual(tokens.map(\.text),
                       ["Opening", "Alpha", "beta", "gamma", "delta",
                        "Epsilon", "zeta", "eta", "theta."])
        // Single <br>: "gamma" continues the paragraph.
        XCTAssertEqual(tokens[3].isParagraphStart, false)
        // Double <br>: "Epsilon" starts a paragraph at a known index.
        XCTAssertEqual(tokens[5].isParagraphStart, true)
        XCTAssertEqual(book.search("theta"), [BookPosition(chapterIndex: 0, tokenIndex: 8)])
    }
}
