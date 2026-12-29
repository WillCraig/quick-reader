import Foundation
import XCTest

@testable import EpubKit
import RsvpEngine

/// TXT/Markdown/HTML ingestion (SPEC §7.3, issue #48; §13 fixtures 1
/// and 3). Every fixture here is invented and generated in code at
/// test time — the Gutenberg header/footer and the hard-wrapped HTML
/// are *styles* modelled on the real fixtures, with nonsense words
/// (`Headerword`, `Footerword`) standing where the real license text
/// would be. No real book text appears anywhere.
final class TextBookParserTests: XCTestCase {

    // MARK: - TXT: Gutenberg stripping, rejoin, chapters (SPEC §13 #1)

    func testTXTStripsGutenbergHeaderFooterAndRejoinsParagraphs() throws {
        let book = try TextBookParser.parse(data: Data(gutenbergTXT.utf8), format: .txt, fileName: "gardens.txt")

        // Metadata from the (invented) Gutenberg header.
        XCTAssertEqual(book.metadata.title, "Imaginary Gardens")
        XCTAssertEqual(book.metadata.authors, ["Ada Invento"])
        XCTAssertTrue(book.warnings.isEmpty, "clean TXT import should not warn: \(book.warnings)")

        // Header/footer license words never reach the token stream.
        let allText = book.chapters.flatMap(\.tokens).map(\.text)
        XCTAssertFalse(allText.contains(where: { $0.contains("Headerword") }), allText.joined(separator: " "))
        XCTAssertFalse(allText.contains(where: { $0.contains("Footerword") }), allText.joined(separator: " "))

        // Chapters: "Chapter I", "Chapter II", ALL-CAPS heading.
        XCTAssertEqual(book.chapters.map(\.title), ["Chapter I", "Chapter II", "THE HARBOR LIGHT"])
        XCTAssertEqual(book.chapters.map(\.index), [0, 1, 2])
        XCTAssertEqual(book.chapters[0].tokens.count, 53)
        XCTAssertEqual(book.chapters[1].tokens.count, 25)
        XCTAssertEqual(book.chapters[2].tokens.count, 12)

        let chapter1 = book.chapters[0]
        // Heading tokens lead the chapter, flagged as headings.
        XCTAssertEqual(chapter1.tokens[0].text, "Chapter")
        XCTAssertTrue(chapter1.tokens[0].isHeading)
        XCTAssertTrue(chapter1.tokens[1].isHeading)
        // Hard-wrapped lines rejoined into one paragraph: the first
        // body token starts a paragraph, wrapped lines do not.
        XCTAssertEqual(chapter1.tokens[2].text, "A")
        XCTAssertTrue(chapter1.tokens[2].isParagraphStart)
        XCTAssertFalse(chapter1.tokens[19].isParagraphStart) // "and" (wrapped line 2)
        XCTAssertEqual(chapter1.tokens[19].text, "and")
        // Known sentence lands at a known token (SPEC §13 shape).
        XCTAssertEqual(chapter1.tokens[33].text, "dawn")
        XCTAssertEqual(book.search("dawn"), [BookPosition(chapterIndex: 0, tokenIndex: 33)])
        XCTAssertEqual(chapter1.tokens[39].text, "spring.")
        XCTAssertEqual(chapter1.tokens[39].punctuationClass, .paragraphEnd)
        // Blank line = new paragraph.
        XCTAssertEqual(chapter1.tokens[40].text, "The")
        XCTAssertTrue(chapter1.tokens[40].isParagraphStart)

        // A "Chapter records show…" line mid-paragraph is body text,
        // not a heading (no blank line before it).
        let chapter2 = book.chapters[1]
        let midParagraphChapter = chapter2.tokens.map(\.text).lastIndex(of: "Chapter")
        XCTAssertEqual(midParagraphChapter, 14)
        XCTAssertTrue(chapter2.tokens[14].isParagraphStart == false)

        // Hyphenated hard wrap rejoined by the shared tokenizer.
        let chapter3 = book.chapters[2]
        XCTAssertEqual(chapter3.tokens.map(\.text),
                       ["THE", "HARBOR", "LIGHT", "Morning", "ferries", "sounded",
                        "their", "horns", "across", "the", "gray", "water."])
    }

    func testTXTOnlyChapterSplitOnChapterWordAndHyphenRejoin() throws {
        let text = """
        The well-known exam-
        ple began at nine sharp in the morning hall today.

        A second paragraph of plain prose follows with several words.
        """
        let book = try TextBookParser.parse(data: Data(text.utf8), format: .txt, fileName: "exam.txt")
        XCTAssertEqual(book.chapters.count, 1)
        XCTAssertEqual(book.chapters[0].title, "Chapter 1") // single-chapter fallback
        XCTAssertEqual(book.metadata.title, "exam") // filename fallback
        let texts = book.chapters[0].tokens.map(\.text)
        XCTAssertTrue(texts.contains("example"), texts.joined(separator: " "))
        XCTAssertFalse(texts.contains("exam-"))
        XCTAssertTrue(book.chapters[0].tokens[0].isParagraphStart)
    }

    func testTXTShortLinesAreVerse() throws {
        let text = """
        Short lines fall
        like rain on tin
        roofs above sleepy
        lanes of the town.

        A prose paragraph follows here with enough ordinary words to read plainly today.
        """
        let book = try TextBookParser.parse(data: Data(text.utf8), format: .txt, fileName: "verse.txt")
        XCTAssertEqual(book.chapters.count, 1)
        let chapter = book.chapters[0]
        XCTAssertEqual(chapter.tokens.map(\.text),
                       ["Short", "lines", "fall", "like", "rain", "on", "tin",
                        "roofs", "above", "sleepy", "lanes", "of", "the", "town.",
                        "A", "prose", "paragraph", "follows", "here", "with",
                        "enough", "ordinary", "words", "to", "read", "plainly", "today."])
        // Each verse line starts a paragraph; the prose paragraph does too.
        for index in [0, 3, 7, 10, 14] {
            XCTAssertTrue(chapter.tokens[index].isParagraphStart, "token \(index) \(chapter.tokens[index].text)")
        }
        XCTAssertFalse(chapter.tokens[1].isParagraphStart)
        // Preserved as a verse block with per-line token ranges.
        XCTAssertEqual(chapter.verseBlocks.count, 1)
        let verse = chapter.verseBlocks[0]
        XCTAssertEqual(verse.kind, .verse)
        XCTAssertEqual(verse.chapterIndex, 0)
        XCTAssertEqual(verse.startTokenIndex, 0)
        XCTAssertEqual(verse.lines.map { [$0.startToken, $0.endToken] },
                       [[0, 3], [3, 7], [7, 10], [10, 14]])
    }

    func testTXLEncodingsUTF16BOMAndWindows1252() throws {
        // UTF-16LE with BOM.
        let markdown = "# Heading One\n\nBody words here now today.\n"
        var utf16 = Data([0xFF, 0xFE])
        utf16.append(markdown.data(using: .utf16LittleEndian)!)
        let utf16Book = try TextBookParser.parse(data: utf16, format: .markdown, fileName: "enc.md")
        XCTAssertEqual(utf16Book.metadata.title, "Heading One")
        XCTAssertEqual(utf16Book.chapters.count, 1)
        XCTAssertTrue(utf16Book.chapters[0].tokens.map(\.text).contains("words"))

        // UTF-8 with BOM.
        var utf8 = Data([0xEF, 0xBB, 0xBF])
        utf8.append(Data("# Titled\n\nBody words here now today please.\n".utf8))
        let utf8Book = try TextBookParser.parse(data: utf8, format: .markdown, fileName: "bom.md")
        XCTAssertEqual(utf8Book.metadata.title, "Titled")

        // Windows-1252 bytes: 0xE9 = é, 0x92 = ’ (old Gutenberg files).
        var latin = Data("Caf".utf8)
        latin.append(0xE9)
        latin.append(contentsOf: Array(" morning light fell over the quiet harbor town, and it".utf8))
        latin.append(0x92)
        latin.append(contentsOf: Array("s view was wide.\n".utf8))
        let latinBook = try TextBookParser.parse(data: latin, format: .txt, fileName: "cafe.txt")
        let latinTexts = latinBook.chapters[0].tokens.map(\.text)
        XCTAssertTrue(latinTexts.contains("Café"), latinTexts.joined(separator: " "))
        XCTAssertTrue(latinTexts.contains("it’s"), latinTexts.joined(separator: " "))
    }

    // MARK: - Markdown (SPEC §7.3)

    func testMarkdownHeadingsListsLinksTableAndFence() throws {
        let book = try TextBookParser.parse(data: Data(markdownFixture.utf8), format: .markdown, fileName: "gardens.md")

        XCTAssertEqual(book.metadata.title, "Imaginary Gardens")
        XCTAssertEqual(book.chapters.map(\.title), ["Chapter One", "Chapter Two"])
        XCTAssertEqual(book.chapters.map(\.index), [0, 1])

        let chapter1 = book.chapters[0]
        XCTAssertEqual(chapter1.tokens.count, 35)
        XCTAssertEqual(chapter1.tokens[0].text, "Chapter")
        XCTAssertTrue(chapter1.tokens[0].isHeading)

        let texts = chapter1.tokens.map(\.text)
        // Emphasis markers stripped, words kept; link text kept, URL gone.
        XCTAssertFalse(texts.joined(separator: " ").contains("*"), texts.joined(separator: " "))
        XCTAssertTrue(texts.contains("bold") && texts.contains("soft"))
        XCTAssertTrue(texts.contains("garden") && texts.contains("link"))
        XCTAssertFalse(texts.contains(where: { $0.contains("example.invalid") }))
        // List items are their own paragraphs; blockquote joins prose.
        XCTAssertEqual(chapter1.tokens[texts.firstIndex(of: "first")!].isParagraphStart, true)
        XCTAssertEqual(chapter1.tokens[texts.firstIndex(of: "second")!].isParagraphStart, true)
        XCTAssertEqual(chapter1.tokens[texts.firstIndex(of: "quoted")!].isParagraphStart, true)
        // Fenced code: preserved lines as a code verse block.
        XCTAssertEqual(chapter1.verseBlocks.count, 1)
        XCTAssertEqual(chapter1.verseBlocks[0].kind, .code)
        XCTAssertEqual(chapter1.verseBlocks[0].lines.map { [$0.startToken, $0.endToken] },
                       [[26, 29], [29, 32], [32, 35]])
        XCTAssertEqual(chapter1.tokens[26].text, "red")

        // Pipe table: excluded from tokens, recorded as a TableRef at
        // the insertion point (after the 26 preceding tokens).
        XCTAssertFalse(texts.contains("hedges"))
        XCTAssertFalse(texts.contains("Name"))
        XCTAssertEqual(book.tableRefs,
                       [TableRef(chapterIndex: 0, tokenIndex: 26,
                                 rows: [["Name", "Count"], ["hedges", "4"], ["lamps", "2"]])])

        let chapter2 = book.chapters[1]
        XCTAssertEqual(chapter2.tokens.map(\.text),
                       ["Chapter", "Two", "Final", "words", "under", "the",
                        "second", "heading", "close", "the", "book", "today."])
    }

    func testMarkdownSetextAndDeeperHeadingStaysInChapter() throws {
        let text = """
        Deep Title
        ===

        Body text follows here today now.

        ### Small Section

        More body text under the small heading stands here.
        """
        let book = try TextBookParser.parse(data: Data(text.utf8), format: .markdown, fileName: "deep.md")
        XCTAssertEqual(book.metadata.title, "Deep Title")
        XCTAssertEqual(book.chapters.count, 1)
        XCTAssertEqual(book.chapters[0].title, "Deep Title")
        let tokens = book.chapters[0].tokens
        let small = tokens.first(where: { $0.text == "Small" })
        XCTAssertEqual(small?.isHeading, true)
        XCTAssertTrue(tokens.map(\.text).contains("now."))
    }

    // MARK: - HTML title capture and colspan bounds (#255/#256)

    func testHTMLSkippedSVGTitleDoesNotPolluteBookTitle() throws {
        let withHeadTitle = """
        <html><head><title>Book</title></head><body>
        <svg><title>Icon</title></svg>
        <h1>Heading</h1><p>Body words arrive here.</p>
        </body></html>
        """
        let book = try TextBookParser.parse(
            data: Data(withHeadTitle.utf8), format: .html, fileName: "titled.html")
        XCTAssertEqual(book.metadata.title, "Book")
        XCTAssertTrue(book.chapters.flatMap(\.tokens).map(\.text).contains("Body"))

        let withoutHeadTitle = """
        <html><body>
        <svg><title>Icon</title></svg>
        <h1>Heading</h1><p>Body words arrive here.</p>
        </body></html>
        """
        let fallback = try TextBookParser.parse(
            data: Data(withoutHeadTitle.utf8), format: .html, fileName: "svg-title.html")
        XCTAssertEqual(fallback.metadata.title, "Heading")
        XCTAssertTrue(fallback.chapters.flatMap(\.tokens).map(\.text).contains("Body"))
    }

    func testHTMLUnclosedTitleEndsAtHeadClose() throws {
        let html = """
        <html><head><title>Book</head><body><p>Body words arrive here.</p></body></html>
        """
        let book = try TextBookParser.parse(
            data: Data(html.utf8), format: .html, fileName: "unclosed-title.html")
        XCTAssertEqual(book.metadata.title, "Book")
        let words = book.chapters.flatMap(\.tokens).map(\.text)
        XCTAssertEqual(words, ["Body", "words", "arrive", "here."])

        let unclosedHead = """
        <html><head><title>Book<body><p>Body words arrive here.</p></body></html>
        """
        let second = try TextBookParser.parse(
            data: Data(unclosedHead.utf8), format: .html, fileName: "unclosed-head.html")
        XCTAssertEqual(second.metadata.title, "Book")
        XCTAssertEqual(second.chapters.flatMap(\.tokens).map(\.text),
                       ["Body", "words", "arrive", "here."])
    }

    func testHTMLAbsurdColspanIsClamped() throws {
        let html = """
        <html><body><p>Before table.</p>
        <table><tr><td colspan="1000000000">cell</td><td>next</td></tr></table>
        <p>After table.</p></body></html>
        """
        let book = try TextBookParser.parse(
            data: Data(html.utf8), format: .html, fileName: "colspan.html")
        let row = try XCTUnwrap(book.tableRefs.first?.rows.first)
        XCTAssertEqual(row.count, HTMLTextParser.maximumExpandedColumns + 1)
        XCTAssertTrue(book.chapters.flatMap(\.tokens).map(\.text).contains("After"))
    }

    // MARK: - HTML: Vinge-style hard breaks (SPEC §13 #3)

    func testHTMLHardBreaksHeadingsTableAndEntities() throws {
        let book = try TextBookParser.parse(data: Data(htmlFixture.utf8), format: .html, fileName: "gardens.html")

        // <title> beats the first <h1>; meta author captured.
        XCTAssertEqual(book.metadata.title, "Imaginary Gardens")
        XCTAssertEqual(book.metadata.authors, ["Ada Invento"])
        XCTAssertEqual(book.chapters.map(\.title), ["Chapter One", "Chapter Two"])

        let chapter1 = book.chapters[0]
        XCTAssertEqual(chapter1.tokens.count, 33)
        let texts1 = chapter1.tokens.map(\.text)
        // Entities decoded (&amp; → &, &mdash; → —, orphan-merged).
        XCTAssertTrue(texts1.contains("Brothers&sisters"), texts1.joined(separator: " "))
        XCTAssertTrue(texts1.contains("dawn—"), texts1.joined(separator: " "))
        XCTAssertTrue(texts1.contains("humming."))
        // Single <br> joins with a space: "continues" is mid-paragraph.
        let continues = chapter1.tokens[texts1.firstIndex(of: "continues")!]
        XCTAssertEqual(continues.isParagraphStart, false)
        XCTAssertEqual(chapter1.tokens[texts1.firstIndex(of: "line")!].isParagraphStart, false)
        // Double <br> = paragraph break.
        let fresh = chapter1.tokens[texts1.firstIndex(of: "New")!]
        XCTAssertEqual(fresh.isParagraphStart, true)
        // List items are paragraphs.
        XCTAssertEqual(chapter1.tokens[texts1.firstIndex(of: "apple")!].isParagraphStart, true)
        XCTAssertEqual(chapter1.tokens[texts1.firstIndex(of: "banana")!].isParagraphStart, true)
        // Skipped subtrees (head/style/script) contribute nothing.
        XCTAssertFalse(texts1.contains(where: { $0.contains("hiddenword") || $0.contains("scriptword") }))

        let chapter2 = book.chapters[1]
        XCTAssertEqual(chapter2.tokens.count, 22)
        let texts2 = chapter2.tokens.map(\.text)
        // Single <br> inside <div> also joins.
        XCTAssertEqual(chapter2.tokens[texts2.firstIndex(of: "onto")!].isParagraphStart, false)
        // <pre> preserved as code verse lines.
        XCTAssertEqual(chapter2.verseBlocks.count, 1)
        XCTAssertEqual(chapter2.verseBlocks[0].kind, .code)
        XCTAssertEqual(chapter2.verseBlocks[0].lines.map { [$0.startToken, $0.endToken] },
                       [[13, 16], [16, 19], [19, 22]])
        // Table excluded from tokens, recorded with caption at the
        // insertion point after the <pre> tokens.
        XCTAssertFalse(texts2.contains("tidal"))
        XCTAssertEqual(book.tableRefs,
                       [TableRef(chapterIndex: 1, tokenIndex: 22,
                                 rows: [["tidal", "42"]], caption: "Harbor figures")])
    }

    func testHTMLLooseTextAndFirstH1Title() throws {
        // No <p> wrappers, no <title>: the Vinge shape. Title falls
        // back to the first <h1>; single <br> joins, double breaks.
        let text = "<h1>Loose Essay</h1>\nSoftly wrapped<br>second line here<br><br>Fresh paragraph begins now."
        let book = try TextBookParser.parse(data: Data(text.utf8), format: .html, fileName: "loose.html")
        XCTAssertEqual(book.metadata.title, "Loose Essay")
        XCTAssertEqual(book.chapters.count, 1)
        XCTAssertEqual(book.chapters[0].title, "Loose Essay")
        let tokens = book.chapters[0].tokens
        XCTAssertEqual(tokens.map(\.text),
                       ["Loose", "Essay", "Softly", "wrapped", "second", "line",
                        "here", "Fresh", "paragraph", "begins", "now."])
        XCTAssertEqual(tokens[4].isParagraphStart, false) // "second"
        XCTAssertEqual(tokens[7].isParagraphStart, true) // "Fresh"
    }

    // MARK: - Format detection + failures

    func testFormatFromExtensionAndContentSniff() throws {
        XCTAssertEqual(TextBookFormat.fromExtension("txt"), .txt)
        XCTAssertEqual(TextBookFormat.fromExtension("MD"), .markdown)
        XCTAssertEqual(TextBookFormat.fromExtension("markdown"), .markdown)
        XCTAssertEqual(TextBookFormat.fromExtension("html"), .html)
        XCTAssertEqual(TextBookFormat.fromExtension("htm"), .html)
        XCTAssertNil(TextBookFormat.fromExtension("epub"))
        XCTAssertNil(TextBookFormat.fromExtension(""))

        XCTAssertEqual(TextBookParser.sniffFormat(data: Data("<!DOCTYPE html><html><body>Words here.</body></html>".utf8)), .html)
        XCTAssertEqual(TextBookParser.sniffFormat(data: Data("# Heading\n\nBody words here today.\n".utf8)), .markdown)
        XCTAssertEqual(TextBookParser.sniffFormat(data: Data("Plain paragraph words here today.\n".utf8)), .txt)
        XCTAssertNil(TextBookParser.sniffFormat(data: Data([0x00, 0x01, 0x02, 0xFF, 0x00, 0x01])))

        // Foreign extension: sniffed by content.
        let sniffed = try TextBookParser.parse(
            data: Data("<html><head><title>Sniffed Title</title></head><body>Body words arrive here.</body></html>".utf8),
            fileName: "renamed.dat")
        XCTAssertEqual(sniffed.metadata.title, "Sniffed Title")
    }

    func testEmptyAndTextlessInputsThrowNamedErrors() {
        XCTAssertThrowsError(try TextBookParser.parse(data: Data(), format: .txt, fileName: "empty.txt")) { error in
            XCTAssertEqual(error as? TextBookError, .emptyFile(file: "empty.txt"))
        }
        XCTAssertThrowsError(try TextBookParser.parse(data: Data("  \n\n  ".utf8), format: .txt, fileName: "blank.txt")) { error in
            XCTAssertEqual(error as? TextBookError, .noReadableText(file: "blank.txt"))
        }
        XCTAssertThrowsError(try TextBookParser.parse(
            data: Data("<html><body>   </body></html>".utf8), format: .html, fileName: "blank.html")) { error in
            XCTAssertEqual(error as? TextBookError, .noReadableText(file: "blank.html"))
        }
        XCTAssertThrowsError(try TextBookParser.parse(data: Data([0x00, 0x01, 0x02]), fileName: "blob.dat")) { error in
            XCTAssertEqual(error as? TextBookError, .noReadableText(file: "blob.dat"))
        }
    }

    // MARK: - Issue #131: insertion indexes mirror the final tokenizer

    func testMarkdownTableIndexAfterHyphenRejoin() throws {
        // `exam-\nple` rejoins to ONE final token, so the table marker
        // after the paragraph lands at token 6 — the old raw-group
        // count said 7 (`exam-` and `ple` counted separately).
        let text = "An exam-\nple sits right here today.\n\n"
            + "| Name | Count |\n| --- | --- |\n| hedges | 4 |\n\n"
            + "After the table some words follow along today.\n"
        let book = try TextBookParser.parse(data: Data(text.utf8), format: .markdown, fileName: "hyphen.md")
        let tokens = book.chapters[0].tokens
        XCTAssertEqual(tokens.map(\.text),
                       ["An", "example", "sits", "right", "here", "today.",
                        "After", "the", "table", "some", "words", "follow", "along", "today."])
        XCTAssertEqual(book.tableRefs,
                       [TableRef(chapterIndex: 0, tokenIndex: 6,
                                  rows: [["Name", "Count"], ["hedges", "4"]])])
        XCTAssertEqual(tokens[6].text, "After") // marker precedes this token
    }

    func testMarkdownTableIndexAfterOrphanPunctuation() throws {
        // Standalone `...` and `—` merge into the preceding final
        // tokens (`Wait...`, `hello—`), so they must not advance the
        // insertion index (raw-group counting said 8, final says 6).
        let text = "Wait ... hello — what happened here today.\n\n"
            + "| Name | Count |\n| --- | --- |\n| hedges | 4 |\n\n"
            + "After the table some words follow along today.\n"
        let book = try TextBookParser.parse(data: Data(text.utf8), format: .markdown, fileName: "orphan.md")
        let tokens = book.chapters[0].tokens
        XCTAssertEqual(Array(tokens.map(\.text).prefix(6)),
                       ["Wait...", "hello—", "what", "happened", "here", "today."])
        XCTAssertEqual(book.tableRefs.first?.tokenIndex, 6)
        XCTAssertEqual(tokens[6].text, "After")
    }

    func testTXTverseLineIndexesAfterOrphanPunctuation() throws {
        // The `...` on line 2 merges into `Wait...`, so verse line 3
        // starts at token 6 (raw-group counting said 7).
        let text = """
        short line one
        Wait ... now here
        third short line
        fourth short line end

        A prose paragraph follows here with enough ordinary words to read plainly today.
        """
        let book = try TextBookParser.parse(data: Data(text.utf8), format: .txt, fileName: "verse131.txt")
        let chapter = book.chapters[0]
        XCTAssertEqual(chapter.tokens[3].text, "Wait...")
        XCTAssertEqual(chapter.verseBlocks.count, 1)
        XCTAssertEqual(chapter.verseBlocks[0].lines.map { [$0.startToken, $0.endToken] },
                       [[0, 3], [3, 6], [6, 9], [9, 13]])
        XCTAssertEqual(chapter.tokens[6].text, "third")
    }

    // MARK: - Issue #134: TextBookError.unreadableFile + legacy encodings

    func testParseURLOfMissingFileThrowsTextBookUnreadableFile() {
        let url = URL(fileURLWithPath: "/tmp/quick-reader-definitely-missing-134.txt")
        XCTAssertThrowsError(try TextBookParser.parse(url: url, format: .txt)) { error in
            XCTAssertNil(error as? EpubError, "must not leak EpubError: \(error)")
            guard let textError = error as? TextBookError,
                  case .unreadableFile(let path, let detail) = textError
            else {
                return XCTFail("expected TextBookError.unreadableFile, got \(error)")
            }
            XCTAssertEqual(path, url.path)
            XCTAssertFalse(detail.isEmpty)
            XCTAssertTrue(textError.message.contains(path), textError.message)
        }
    }

    /// Encodes `text` in the legacy encoding named by IANA name.
    private func dataEncoded(_ text: String, iana: String) throws -> Data {
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(iana as CFString)
        XCTAssertNotEqual(cfEncoding, kCFStringEncodingInvalidId)
        let encoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
        return try XCTUnwrap(text.data(using: encoding), "cannot encode fixture as \(iana)")
    }

    func testLegacyGBKEncodingDecodedWithWarning() throws {
        let chinese = "你好世界，这是一个用于测试编码的中文文本。今天的天气很好，我们一起去公园里散散步，呼吸新鲜空气。"
        let data = try dataEncoded(chinese, iana: "GBK")
        XCTAssertNil(String(data: data, encoding: .utf8), "fixture must not be valid UTF-8")
        let book = try TextBookParser.parse(data: data, format: .txt, fileName: "chinese.txt")
        XCTAssertTrue(book.chapters[0].text.contains("你好世界"), book.chapters[0].text)
        XCTAssertTrue(book.chapters[0].text.contains("公园里散散步"), book.chapters[0].text)
        XCTAssertFalse(book.chapters[0].text.contains("Äã"), book.chapters[0].text)
        let warning = book.warnings.first ?? ""
        XCTAssertTrue(warning.lowercased().contains("gb18030") || warning.lowercased().contains("gbk"), warning)
        XCTAssertTrue(warning.lowercased().contains("guessed"), warning)
    }

    func testLegacyShiftJISEncodingDecodedWithWarning() throws {
        let japanese = "こんにちは世界、これはエンコーディングをテストするための日本語テキストです。今日は良い天気なので公園を散歩します。"
        let data = try XCTUnwrap(japanese.data(using: .shiftJIS))
        XCTAssertNil(String(data: data, encoding: .utf8), "fixture must not be valid UTF-8")
        let book = try TextBookParser.parse(data: data, format: .txt, fileName: "japanese.txt")
        XCTAssertTrue(book.chapters[0].text.contains("こんにちは"), book.chapters[0].text)
        XCTAssertTrue(book.chapters[0].text.contains("公園を散歩します"), book.chapters[0].text)
        let warning = book.warnings.first ?? ""
        XCTAssertTrue(warning.lowercased().contains("932") || warning.lowercased().contains("shift"), warning)
        XCTAssertTrue(warning.lowercased().contains("guessed"), warning)
    }

    func testLegacyKOI8REncodingDecodedWithWarning() throws {
        let russian = "Привет мир, это русский текст для проверки кодировки. "
            + "Сегодня хорошая погода, и мы идем в парк через старый мост, "
            + "покупаем хлеб в пекарне на углу и весело говорим о последних уроках в школе."
        let data = try dataEncoded(russian, iana: "KOI8-R")
        XCTAssertNil(String(data: data, encoding: .utf8), "fixture must not be valid UTF-8")
        let book = try TextBookParser.parse(data: data, format: .txt, fileName: "russian.txt")
        let texts = book.chapters[0].tokens.map(\.text)
        XCTAssertTrue(texts.contains("Привет"), texts.joined(separator: " "))
        XCTAssertTrue(texts.contains("русский"), texts.joined(separator: " "))
        XCTAssertTrue(book.chapters[0].text.contains("Сегодня"), book.chapters[0].text)
        let warning = book.warnings.first ?? ""
        XCTAssertTrue(warning.lowercased().contains("koi8"), warning)
        XCTAssertTrue(warning.lowercased().contains("guessed"), warning)
    }

    func testWindows1252FallbackDecodesAndWarns() throws {
        // Same bytes as the Latin-1 case in
        // testTXLEncodingsUTF16BOMAndWindows1252: the fallback now
        // decodes identically AND surfaces a guessing warning.
        var latin = Data("Caf".utf8)
        latin.append(0xE9)
        latin.append(contentsOf: Array(" morning light fell over the quiet harbor town, and it".utf8))
        latin.append(0x92)
        latin.append(contentsOf: Array("s view was wide.\n".utf8))
        let book = try TextBookParser.parse(data: latin, format: .txt, fileName: "cafe1252.txt")
        let texts = book.chapters[0].tokens.map(\.text)
        XCTAssertTrue(texts.contains("Café"), texts.joined(separator: " "))
        XCTAssertTrue(texts.contains("it’s"), texts.joined(separator: " "))
        let warning = book.warnings.first ?? ""
        XCTAssertTrue(warning.lowercased().contains("windows-1252"), warning)
        XCTAssertTrue(warning.lowercased().contains("guessed"), warning)
    }

    // MARK: - Fixtures (invented; no real book text)

    /// Gutenberg-style TXT: invented header/footer marker words, a
    /// "Chapter I" hard-wrapped opening, a mid-paragraph "Chapter
    /// records…" line that must not split, an ALL-CAPS chapter, and a
    /// standalone "THE END" before the END marker.
    private var gutenbergTXT: String {
        """
        Headerword release notes for the imaginary edition below.
        Title: Imaginary Gardens
        Author: Ada Invento

        *** START OF THE PROJECT GUTENBERG EBOOK IMAGINARY GARDENS ***

        Chapter I

        A quiet garden path wound between the tall hedges and the cold stone wall beside the river
        and nobody in the whole village had ever walked that narrow path alone
        before dawn on the first morning of spring.

        The gate stood open and the lamp above it burned a steady gold.

        Chapter II

        Ships crossed the bay under a sky the color of hammered tin.
        Chapter records show that the bay freezes over in hard winter.

        THE HARBOR LIGHT

        Morning ferries sounded their horns across the gray water.

        THE END

        *** END OF THE PROJECT GUTENBERG EBOOK IMAGINARY GARDENS ***
        Footerword license text that must never be tokenised at all.
        """
    }

    private var markdownFixture: String {
        """
        # Imaginary Gardens

        ## Chapter One

        Opening **bold words** and *soft words* with a [garden link](https://example.invalid/page) inside.

        - first list item
        - second list item

        > quoted words carry over
        > the next line

        | Name | Count |
        | --- | --- |
        | hedges | 4 |
        | lamps | 2 |

        ```swift
        red apple tree
        blue river stone
        green hill path
        ```

        ## Chapter Two

        Final words under the second heading close the book today.
        """
    }

    // MARK: - Explicit verse class marking (issue #132)

    func testVerseClassConversationNotVerse() throws {
        // "conversation" must NOT match as a verse class (substring false positive fix)
        let html = """
        <html><body>
        <div class="conversation"><p>Hello world</p></div>
        </body></html>
        """
        let book = try TextBookParser.parse(data: Data(html.utf8), format: .html, fileName: "conv.html")
        XCTAssertEqual(book.chapters[0].verseBlocks.count, 0,
                       "conversation class should NOT be detected as verse")
    }

    /// Vinge-style hard-wrapped HTML: <br> line joins, <br><br>
    /// paragraph breaks, entities, a <pre>, a table, skipped
    /// head/style/script content. All words invented.
    private var htmlFixture: String {
        """
        <!DOCTYPE html>
        <html><head><title>Imaginary Gardens</title><meta name="author" content="Ada Invento"><style>hiddenword{}</style></head>
        <body>
        <h1>Chapter One</h1>
        <p>Brothers&amp;sisters crossed the wide stone bridge at dawn &mdash; humming.</p>
        First hard wrapped line<br>
        continues here<br><br>
        New paragraph starts after double break with enough words today.
        <ul><li>apple orchard path</li><li>banana harbor light</li></ul>
        <h2>Chapter Two</h2>
        <div>Closing div text wraps<br>onto the next line without a break.</div>
        <pre>red apple tree
        blue river stone
        green hill path</pre>
        <table><caption>Harbor figures</caption><tr><td>tidal</td><td>42</td></tr></table>
        <script>scriptword()</script>
        </body></html>
        """
    }
}
