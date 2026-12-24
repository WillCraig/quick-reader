import Foundation
import XCTest

@testable import EpubKit
import RsvpEngine

/// Full Page data extraction (SPEC §5, issues #19/#20/#21): image
/// placements with bytes, table grids, verse/code line blocks —
/// all built from a generated EPUB, no real book bytes.
final class FullPageDataTests: XCTestCase {

    func testImagePlacementTableGridAndVerseBlocks() throws {
        let book = try EpubParser.parse(data: makeFixture(), fileName: "fullpage.epub")
        let chapter = book.chapters[0]
        let texts = chapter.tokens.map(\.text)

        // Image (#19): placed between "here." and "After", alt kept,
        // bytes loaded by href.
        XCTAssertEqual(chapter.imagePlacements.count, 1)
        let placement = chapter.imagePlacements[0]
        XCTAssertEqual(placement.href, "OEBPS/images/diagram.png")
        XCTAssertEqual(placement.altText, "A diagram")
        XCTAssertEqual(placement.tokenIndex, 6) // heading(2) + Before image words here.(4)
        XCTAssertEqual(texts[placement.tokenIndex], "After")
        XCTAssertEqual(book.imageDataByHref[placement.href], diagramBytes)

        // Table (#20): grid rows + caption, cell text out of the stream.
        XCTAssertEqual(book.tableRefs.count, 1)
        let table = book.tableRefs[0]
        XCTAssertEqual(table.caption, "Tides")
        XCTAssertEqual(table.rows, [["Day", "Height"], ["Mon", "3", "3"]])
        XCTAssertEqual(texts[table.tokenIndex], "Roses")
        XCTAssertFalse(texts.contains("Height"))

        // Verse by class (#21): three preserved lines as token ranges.
        let verse = try XCTUnwrap(chapter.verseBlocks.first { $0.kind == .verse && $0.startTokenIndex == table.tokenIndex })
        XCTAssertEqual(verse.lines.count, 3)
        XCTAssertEqual(verse.lines.map { texts[$0.startToken..<$0.endToken].joined(separator: " ") },
                       ["Roses are red", "Violets are blue", "Sugar is sweet"])

        // `<br>` heuristic (#21): unmarked short line-broken block.
        let heuristic = chapter.verseBlocks.first { $0.lines.first.map { texts[$0.startToken] } == "Short" }
        XCTAssertNotNil(heuristic)
        XCTAssertEqual(heuristic?.lines.count, 3)

        // `<pre>` code (#21): preserved lines, kind .code.
        let code = try XCTUnwrap(chapter.verseBlocks.first { $0.kind == .code })
        XCTAssertEqual(code.lines.count, 2)
        XCTAssertTrue(texts[code.lines[0].startToken].contains("let"))
        XCTAssertTrue(texts[code.lines[1].startToken].contains("print"))
    }

    // Issue #27: a full parse merges the placement's alt text onto the
    // manifest ref for the same href, so `EpubBook.images` is directly
    // listable in the cover picker.
    func testFullParseMergesPlacementAltOntoManifestImageRef() throws {
        let book = try EpubParser.parse(data: makeFixture(), fileName: "fullpage.epub")
        XCTAssertEqual(book.images.count, 1)
        XCTAssertEqual(book.images[0].href, "OEBPS/images/diagram.png")
        XCTAssertEqual(book.images[0].altText, "A diagram")
        XCTAssertEqual(book.images[0].alt, "A diagram")
        XCTAssertFalse(book.images[0].isDeclaredCover)
        XCTAssertNil(book.declaredCoverHref)
    }

    // Issue #27 additive Codable: refs persisted before `altText` /
    // `isDeclaredCover` existed must still decode.
    func testManifestImageRefDecodesPreAltJSON() throws {
        let json = #"{"id":"diagram-img","href":"OEBPS/images/diagram.png","mediaType":"image/png"}"#
        let decoded = try JSONDecoder().decode(EpubImageRef.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.id, "diagram-img")
        XCTAssertEqual(decoded.href, "OEBPS/images/diagram.png")
        XCTAssertEqual(decoded.mediaType, "image/png")
        XCTAssertNil(decoded.altText)
        XCTAssertFalse(decoded.isDeclaredCover)

        let roundTrip = try JSONDecoder().decode(
            EpubImageRef.self, from: JSONEncoder().encode(decoded))
        XCTAssertEqual(roundTrip, decoded)
    }

    func testTableRefDecodesPreRowsJSON() throws {
        let json = #"{"chapterIndex":0,"tokenIndex":3}"#
        let decoded = try JSONDecoder().decode(TableRef.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, TableRef(chapterIndex: 0, tokenIndex: 3))
        XCTAssertTrue(decoded.rows.isEmpty)
        XCTAssertNil(decoded.caption)
    }

    // MARK: - Fixture

    private var diagramBytes: Data { Data([0x89, 0x50, 0x4E, 0x47, 9, 9, 9]) }

    private func makeFixture() -> Data {
        let container = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Full Page Fixture</dc:title><dc:creator>Fixture Author</dc:creator><dc:language>en</dc:language></metadata>
        <manifest>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        <item id="diagram-img" href="images/diagram.png" media-type="image/png"/>
        </manifest>
        <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let chapter = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Only Chapter</title></head><body>
        <h1>Only Chapter</h1>
        <p>Before image words here. <img src="images/diagram.png" alt="A diagram"/> After image words follow.</p>
        <table><caption>Tides</caption><thead><tr><th>Day</th><th>Height</th></tr></thead><tbody><tr><td>Mon</td><td colspan="2">3</td></tr></tbody></table>
        <div class="verse"><p>Roses are red<br/>Violets are blue<br/>Sugar is sweet</p></div>
        <p>Short one<br/>Short two<br/>Short three</p>
        <pre>let x = 1
        print(x)</pre>
        </body></html>
        """
        return makeZip(files: [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(container.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/chapter1.xhtml", Data(chapter.utf8)),
            ("OEBPS/images/diagram.png", diagramBytes),
        ])
    }

    // Minimal STORE-only zip writer (same shape as EpubKitTests).
    private func makeZip(files: [(name: String, data: Data)]) -> Data {
        var out: [UInt8] = []
        struct Central { var name: [UInt8]; var crc: UInt32; var size: UInt32; var offset: UInt32 }
        var centrals: [Central] = []
        func put16(_ v: UInt16) { out.append(UInt8(v & 0xFF)); out.append(UInt8((v >> 8) & 0xFF)) }
        func put32(_ v: UInt32) { for s in [0, 8, 16, 24] { out.append(UInt8((v >> UInt32(s)) & 0xFF)) } }
        for file in files {
            let nameBytes = [UInt8](file.name.utf8)
            let crc = crc32(file.data)
            let offset = UInt32(out.count)
            put32(0x0403_4B50); put16(20); put16(0x0800); put16(0); put16(0); put16(0)
            put32(crc); put32(UInt32(file.data.count)); put32(UInt32(file.data.count))
            put16(UInt16(nameBytes.count)); put16(0)
            out.append(contentsOf: nameBytes)
            out.append(contentsOf: file.data)
            centrals.append(Central(name: nameBytes, crc: crc, size: UInt32(file.data.count), offset: offset))
        }
        let centralStart = UInt32(out.count)
        for c in centrals {
            put32(0x0201_4B50); put16(20); put16(20); put16(0x0800); put16(0); put16(0); put16(0)
            put32(c.crc); put32(c.size); put32(c.size); put16(UInt16(c.name.count))
            put16(0); put16(0); put16(0); put16(0); put32(0); put32(c.offset)
            out.append(contentsOf: c.name)
        }
        let centralSize = UInt32(out.count) - centralStart
        put32(0x0605_4B50); put16(0); put16(0); put16(UInt16(centrals.count)); put16(UInt16(centrals.count))
        put32(centralSize); put32(centralStart); put16(0)
        return Data(out)
    }

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) != 0 ? 0xEDB8_8320 : 0) }
        }
        return crc ^ 0xFFFF_FFFF
    }

    // MARK: - Explicit verse class marking (issue #132)

    func testVerseClassConversationNotVerse() throws {
        // "conversation" must NOT match as a verse class (substring false positive fix)
        let book = try makeTestBook(chapterHTML: """
        <div class="conversation"><p>Hello world</p></div>
        """)
        XCTAssertEqual(book.chapters[0].verseBlocks.count, 0,
                       "conversation class should NOT be detected as verse")
    }

    func testVerseClassUniversityNotVerse() throws {
        // "university" must NOT match as a verse class (substring false positive fix)
        let book = try makeTestBook(chapterHTML: """
        <div class="university"><p>Hello world</p></div>
        """)
        XCTAssertEqual(book.chapters[0].verseBlocks.count, 0,
                       "university class should NOT be detected as verse")
    }

    func testVerseClassVerseIsVerse() throws {
        // "verse" exact match should detect as verse
        let book = try makeTestBook(chapterHTML: """
        <div class="verse"><p>Roses are red<br/>Violets are blue<br/>Sugar is sweet</p></div>
        """)
        XCTAssertEqual(book.chapters[0].verseBlocks.count, 1,
                       "verse class should be detected as verse")
        XCTAssertEqual(book.chapters[0].verseBlocks[0].kind, .verse)
    }

    func testVerseClassVersePrefixIsVerse() throws {
        // "verse-*" prefix should detect as verse
        let book = try makeTestBook(chapterHTML: """
        <div class="verse-line"><p>Roses are red<br/>Violets are blue</p></div>
        """)
        XCTAssertEqual(book.chapters[0].verseBlocks.count, 1,
                       "verse-line class should be detected as verse")
        XCTAssertEqual(book.chapters[0].verseBlocks[0].kind, .verse)
    }

    func testVerseClassPoetryIsVerse() throws {
        // "poetry" exact match should detect as verse
        let book = try makeTestBook(chapterHTML: """
        <div class="poetry"><p>Roses are red<br/>Violets are blue</p></div>
        """)
        XCTAssertEqual(book.chapters[0].verseBlocks.count, 1,
                       "poetry class should be detected as verse")
        XCTAssertEqual(book.chapters[0].verseBlocks[0].kind, .verse)
    }

    func testVerseClassPoemIsVerse() throws {
        // "poem" exact match should detect as verse
        let book = try makeTestBook(chapterHTML: """
        <div class="poem"><p>Roses are red<br/>Violets are blue</p></div>
        """)
        XCTAssertEqual(book.chapters[0].verseBlocks.count, 1,
                       "poem class should be detected as verse")
        XCTAssertEqual(book.chapters[0].verseBlocks[0].kind, .verse)
    }

    func testVerseClassMultiTokenContainsVerse() throws {
        // A multi-token class list containing "verse" amid others should detect as verse
        let book = try makeTestBook(chapterHTML: """
        <div class="fa verse poetry"><p>Roses are red<br/>Violets are blue</p></div>
        """)
        XCTAssertEqual(book.chapters[0].verseBlocks.count, 1,
                       "multi-token class list with verse should be detected as verse")
        XCTAssertEqual(book.chapters[0].verseBlocks[0].kind, .verse)
    }

    private func makeTestBook(chapterHTML: String) throws -> EpubBook {
        let container = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        <metadata><dc:title>Test Fixture</dc:title><dc:language>en</dc:language></metadata>
        <manifest>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let chapter = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Test Chapter</title></head><body>
        \(chapterHTML)
        </body></html>
        """
        return try EpubParser.parse(data: makeZip(files: [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(container.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/chapter1.xhtml", Data(chapter.utf8)),
        ]))
    }
}
