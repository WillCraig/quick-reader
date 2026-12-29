import Compression
import Foundation
import XCTest

@testable import EpubKit
import RsvpEngine

/// Tests build a minimal EPUB entirely in code at test time (SPEC §13
/// fixture 6 shape, scaled down): a zip written entry-by-entry — STORE
/// by default, DEFLATE on request — containing mimetype, container.xml,
/// OPF, an EPUB 3 nav, two XHTML chapters with heading/paragraph/italic/
/// bold/footnote/table, and cover bytes. No real .epub files anywhere.
final class EpubKitTests: XCTestCase {

    // MARK: - EPUB 3 fixture (nav, footnotes, table, cover, series)

    func testEPUB3MetadataChaptersTokensFootnoteCoverAndIndex() throws {
        let book = try EpubParser.parse(data: makeEPUB3Fixture(), fileName: "fixture.epub")

        // Metadata (SPEC §7.1 step 1)
        XCTAssertEqual(book.metadata.title, "The Quiet Comet")
        XCTAssertEqual(book.metadata.authors, ["Ada Example"]) // editor role excluded
        XCTAssertEqual(book.metadata.author, "Ada Example")
        XCTAssertEqual(book.metadata.language, "en")
        XCTAssertEqual(book.metadata.series, "Comet Cycle")
        XCTAssertEqual(book.metadata.seriesIndex, "2")
        XCTAssertEqual(book.metadata.identifier, "urn:uuid:fixture-1")
        XCTAssertTrue(book.warnings.isEmpty, "clean import should not warn: \(book.warnings)")

        // Cover + manifest images (SPEC §7.1 step 5)
        XCTAssertEqual(book.coverData, coverBytes)
        XCTAssertEqual(book.images.map(\.id), ["cover-img", "diagram-img"])
        XCTAssertEqual(book.images.first?.href, "OEBPS/images/cover.png")

        // Chapters: nav titles beat the in-document headings (§7.1 step 2)
        XCTAssertEqual(book.chapters.count, 2)
        XCTAssertEqual(book.chapters[0].title, "Departure at Dawn")
        XCTAssertEqual(book.chapters[1].title, "The Harbor Light")
        XCTAssertEqual(book.chapters[0].href, "OEBPS/chapter1.xhtml")
        XCTAssertEqual(book.chapters[0].imageHrefs, ["OEBPS/images/diagram.png"])

        // TOC keeps nav order, nesting depth, fragments (§7.1 step 2)
        XCTAssertEqual(book.toc.count, 3)
        XCTAssertEqual(book.toc[0].title, "Departure at Dawn")
        XCTAssertEqual(book.toc[0].chapterIndex, 0)
        XCTAssertEqual(book.toc[1].title, "The Harbor Light")
        XCTAssertEqual(book.toc[1].fragment, "top")
        XCTAssertEqual(book.toc[1].depth, 0)
        XCTAssertEqual(book.toc[2].title, "Second Sailing")
        XCTAssertEqual(book.toc[2].depth, 1)
        XCTAssertEqual(book.toc[2].chapterIndex, 1)

        // Token stream (SPEC §4.2) — hand-counted from the fixture text.
        let chapter1 = book.chapters[0]
        XCTAssertEqual(chapter1.tokens.count, 31)
        XCTAssertEqual(book.chapters[1].tokens.count, 20)

        XCTAssertTrue(chapter1.tokens[0].isHeading)
        XCTAssertTrue(chapter1.tokens[0].isParagraphStart)
        XCTAssertEqual(chapter1.tokens[0].text, "Chapter")
        XCTAssertTrue(chapter1.tokens[2].isParagraphStart)
        XCTAssertFalse(chapter1.tokens[2].isHeading)
        XCTAssertTrue(chapter1.tokens[17].isParagraphStart)
        XCTAssertTrue(chapter1.tokens[26].isParagraphStart)

        // Style runs (§4.2): italics and bold preserved.
        XCTAssertTrue(chapter1.tokens[9].isItalic)
        XCTAssertTrue(chapter1.tokens[10].isItalic)
        XCTAssertFalse(chapter1.tokens[9].isBold)
        XCTAssertTrue(book.chapters[1].tokens[7].isBold)
        XCTAssertEqual(book.chapters[1].tokens[7].text, "dark")

        // Punctuation classes incl. abbreviation exceptions (§4.2/§4.3).
        XCTAssertEqual(chapter1.tokens[2].text, "Dr.")
        XCTAssertEqual(chapter1.tokens[2].punctuationClass, .none)
        XCTAssertEqual(chapter1.tokens[5].text, "1,000.50") // number stays one token
        XCTAssertEqual(chapter1.tokens[6].punctuationClass, .comma)
        XCTAssertEqual(chapter1.tokens[21].punctuationClass, .sentenceEnd) // "said."
        XCTAssertEqual(chapter1.tokens[16].punctuationClass, .paragraphEnd) // "harbor."
        XCTAssertEqual(book.chapters[1].tokens[8].punctuationClass, .semicolonColon) // "water;"
        XCTAssertEqual(book.chapters[1].tokens[17].text, "e.g.")
        XCTAssertEqual(book.chapters[1].tokens[17].punctuationClass, .none)
        XCTAssertEqual(book.chapters[1].tokens[18].punctuationClass, .sentenceEnd) // "calm..."

        // Hyphenated line break rejoined (§4.2).
        XCTAssertEqual(book.chapters[1].tokens[15].text, "example")

        // Positions + character offsets into chapter plain text (§4.2).
        let harbor = chapter1.tokens[16]
        XCTAssertEqual(harbor.text, "harbor.")
        XCTAssertEqual(chapter1.tokens[0].characterOffset, 0)
        let harborRange = try XCTUnwrap(chapter1.text.range(of: "harbor."))
        XCTAssertEqual(harbor.characterOffset, chapter1.text.distance(from: chapter1.text.startIndex, to: harborRange.lowerBound))
        XCTAssertEqual(harbor.chapterIndex, 0)
        XCTAssertEqual(harbor.tokenIndex, 16)

        // Footnote (§7.1 step 4): excluded from stream, kept as popover
        // data anchored at the reference marker (next token index 26).
        XCTAssertEqual(book.footnotes.count, 1)
        XCTAssertEqual(book.footnotes[0].id, "fn1")
        XCTAssertEqual(book.footnotes[0].chapterIndex, 0)
        XCTAssertEqual(book.footnotes[0].tokenIndex, 26)
        XCTAssertEqual(book.footnotes[0].text, "The ferry once carried oranges to the island.")
        let allTokenText = book.chapters.flatMap(\.tokens).map(\.text).joined(separator: " ")
        XCTAssertFalse(allTokenText.contains("oranges"), "footnote text must not be in the token stream")
        XCTAssertFalse(allTokenText.contains("[1]"), "reference marker must not be a token")

        // Table (§5): skipped from tokens, recorded as a marker carrying
        // its grid rows for Full Page (issue #20).
        XCTAssertFalse(allTokenText.contains("tidal"))
        XCTAssertEqual(book.tableRefs, [TableRef(chapterIndex: 0, tokenIndex: 26, rows: [["tidal figures cannot be read aloud"]])])

        // Full-text index (§7.1 step 6).
        XCTAssertEqual(book.search("harbor"), [BookPosition(chapterIndex: 0, tokenIndex: 16)])
        XCTAssertEqual(book.search("HARBOR"), [BookPosition(chapterIndex: 0, tokenIndex: 16)])
        XCTAssertEqual(book.search("soon now"), [BookPosition(chapterIndex: 0, tokenIndex: 9)])
        XCTAssertEqual(book.search("oranges"), [])
        XCTAssertEqual(book.search("tidal"), [])
        XCTAssertEqual(book.search(""), [])
    }

    // MARK: - Chunked spine (Gutenberg EPUB 3 shape)

    /// One spine file chunking three logical chapters (the Gutenberg
    /// Ebookmaker shape): chapters must come from nav TOC fragments,
    /// Gutenberg boilerplate must not be tokenised, and a nested
    /// subtitle entry must not become its own chapter.
    func testChunkedSpineSplitsAtNavFragmentsAndSkipsBoilerplate() throws {
        let book = try EpubParser.parse(data: makeChunkedEPUB3Fixture(), fileName: "chunked.epub")

        XCTAssertEqual(book.chapters.count, 3)
        XCTAssertEqual(book.chapters.map(\.title), ["Title Page", "Chapter One", "Chapter Two"])
        XCTAssertEqual(book.chapters.map(\.tokens.count), [6, 9, 5])

        // Boilerplate never reaches the token stream.
        let allText = book.chapters.flatMap(\.tokens).map(\.text).joined(separator: " ")
        XCTAssertFalse(allText.contains("Licensejunk"), allText)

        // Renumbering is logical-chapter-relative (§4.2).
        let chapterOne = book.chapters[1]
        XCTAssertEqual(chapterOne.tokens[0].text, "Chapter")
        XCTAssertEqual(chapterOne.tokens[0].chapterIndex, 1)
        XCTAssertEqual(chapterOne.tokens[0].tokenIndex, 0)
        XCTAssertEqual(chapterOne.tokens[0].characterOffset, 0)
        XCTAssertEqual(book.chapters[2].tokens.map(\.text), ["Chapter", "Two", "Zeta", "eta", "theta."])

        // Footnote anchored inside the second logical chapter.
        XCTAssertEqual(book.footnotes.count, 1)
        XCTAssertEqual(book.footnotes[0].chapterIndex, 1)
        XCTAssertEqual(book.footnotes[0].tokenIndex, 7)

        // TOC mapping: chapters at their cuts, nested subtitle in its
        // containing chapter.
        XCTAssertEqual(book.toc.map { $0.chapterIndex }, [0, 1, 1, 2])
    }

    /// Issue #130: when many TOC entries resolve to the same token, the
    /// first in document order must win the cuts dedupe deterministically.
    /// Swift's sort is not guaranteed stable, so the pre-fix
    /// sort-then-dedupe order for tied tokens is unspecified (on current
    /// toolchains it happens to preserve order, making the bug latent).
    /// This test locks the required semantics regardless of sort internals:
    /// dedupe in document order first, then sort.
    func testTOCSameTokenKeepsFirstInDocumentOrder() throws {
        let container = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
        <dc:identifier id="book-id">urn:uuid:same-token-test</dc:identifier>
        <dc:title>Same Token Test</dc:title>
        <dc:language>en</dc:language>
        </metadata>
        <manifest>
        <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        <item id="ch1" href="chunk.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let items = (0..<40).map { i -> String in
            let title = i == 0 ? "FirstEntry" : "Other\(i)"
            return "<li><a href=\"chunk.xhtml#ch1\">\(title)</a></li>"
        }.joined()
        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body>
        <nav epub:type="toc"><ol>\(items)</ol></nav>
        </body></html>
        """
        let chunk = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Chunked Book</title></head><body>
        <h1 id="ch1">Chapter One</h1>
        <p>Some body text here.</p>
        </body></html>
        """
        let zipFiles: [(name: String, data: Data, deflate: Bool)] = [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), false),
            ("OEBPS/content.opf", Data(opf.utf8), false),
            ("OEBPS/nav.xhtml", Data(nav.utf8), false),
            ("OEBPS/chunk.xhtml", Data(chunk.utf8), false),
        ]
        let book = try EpubParser.parse(data: makeZip(files: zipFiles), fileName: "same-token.epub")

        XCTAssertEqual(book.toc.count, 40)
        XCTAssertEqual(book.chapters.count, 1)
        XCTAssertEqual(book.chapters[0].title, "FirstEntry",
                       "first TOC entry in document order should win when tokens tie")
    }

    func testDeflatedEPUBParsesTheSame() throws {
        // Real-world EPUBs DEFLATE their XHTML; Compression raw-deflate
        // entries must round-trip through the ZIP reader.
        let book = try EpubParser.parse(data: makeEPUB3Fixture(deflate: true), fileName: "deflated.epub")
        XCTAssertEqual(book.metadata.title, "The Quiet Comet")
        XCTAssertEqual(book.chapters.count, 2)
        XCTAssertEqual(book.chapters[0].tokens.count, 31)
        XCTAssertEqual(book.footnotes.count, 1)
        XCTAssertEqual(book.coverData, coverBytes)
    }

    // MARK: - Issue #128: cover lookup rejects non-image items

    /// <meta name="cover"> pointing at a non-image item (e.g. XHTML) should
    /// result in nil coverData — not XHTML bytes.
    func testMetaCoverPointingAtXHTML() throws {
        let container = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"

        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
        <dc:identifier id="book-id">urn:uuid:meta-cover-xhtml</dc:identifier>
        <dc:title>The Quiet Comet</dc:title>
        <dc:creator opf:role="aut">Ada Example</dc:creator>
        <dc:language>en</dc:language>
        <meta name="cover" content="cover-xhtml"/>
        </metadata>
        <manifest>
        <item id="cover-img" href="images/cover.png" media-type="image/png"/>
        <item id="cover-xhtml" href="cover.xhtml" media-type="application/xhtml+xml"/>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/></spine>
        </package>
        """

        let chapter1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter One</title></head><body><p>Chapter text.</p></body></html>
        """

        let zipFiles: [(name: String, data: Data, deflate: Bool)] = [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), false),
            ("OEBPS/content.opf", Data(opf.utf8), false),
            ("OEBPS/cover.xhtml", Data("<html><body><h1>Cover</h1></body></html>".utf8), false),
            ("OEBPS/chapter1.xhtml", Data(chapter1.utf8), false),
        ]

        let book = try EpubParser.parse(data: makeZip(files: zipFiles), fileName: "meta-cover-xhtml.epub")
        // The meta cover points at an XHTML item; coverData must be nil,
        /// not the XHTML source bytes.
        XCTAssertNil(book.coverData, "meta cover pointing at XHTML should yield nil coverData, got \(String(describing: book.coverData))")
    }

    /// `id="cover"` on a non-image item (e.g. XHTML) should result in no cover,
    /// i.e. coverData nil. The meta-name-pointer and properties="cover-image"
    /// paths are excluded by construction so only the id="cover" fallback is tested.
    func testIdCoverOnXHTML() throws {
        let container = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"

        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
        <dc:identifier id="book-id">urn:uuid:id-cover-xhtml</dc:identifier>
        <dc:title>The Quiet Comet</dc:title>
        <dc:creator opf:role="aut">Ada Example</dc:creator>
        <dc:language>en</dc:language>
        </metadata>
        <manifest>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        <item id="cover" href="cover.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/></spine>
        </package>
        """

        let chapter1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter One</title></head><body><p>Chapter text.</p></body></html>
        """

        let zipFiles: [(name: String, data: Data, deflate: Bool)] = [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), false),
            ("OEBPS/content.opf", Data(opf.utf8), false),
            ("OEBPS/cover.xhtml", Data("<html><body><h1>Cover</h1></body></html>".utf8), false),
            ("OEBPS/chapter1.xhtml", Data(chapter1.utf8), false),
        ]

        let book = try EpubParser.parse(data: makeZip(files: zipFiles), fileName: "id-cover-xhtml.epub")
        // id="cover" points at XHTML; coverData must be nil.
        XCTAssertNil(book.coverData, "id='cover' pointing at XHTML should yield nil coverData, got \(String(describing: book.coverData))")
    }

    /// Each legitimate image-cover path (properties="cover-image", meta-name,
    /// id="cover") still returns image bytes for coverData.
    func testImageCoverViaEachPath() throws {
        // --- path 1: properties="cover-image" (EPUB 3) ---
        // resolvedHref = OEBPS/images/cover.png (baseDir OEBPS/ + href images/cover.png)
        let container1 = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"

        let opf1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
        <dc:identifier id="book-id">urn:uuid:path1</dc:identifier>
        <dc:title>Path1 Book</dc:title>
        <dc:language>en</dc:language>
        </metadata>
        <manifest>
        <item id="cover-img" href="images/cover.png" media-type="image/png" properties="cover-image"/>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/></spine>
        </package>
        """

        let chapter1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter One</title></head><body><p>Chapter text.</p></body></html>
        """

        let zip1: [(name: String, data: Data, deflate: Bool)] = [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container1.utf8), false),
            ("OEBPS/content.opf", Data(opf1.utf8), false),
            ("OEBPS/images/cover.png", Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4]), false),
            ("OEBPS/chapter1.xhtml", Data(chapter1.utf8), false),
        ]

        let book1 = try EpubParser.parse(data: makeZip(files: zip1), fileName: "path1.epub")
        XCTAssertEqual(book1.coverData, Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4]),
                       "properties='cover-image' path should return image bytes for coverData")

        // --- path 2: <meta name="cover"> pointer (EPUB 2) ---
        // resolvedHref = OEBPS/images/cover2.png
        let container2 = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"

        let opf2 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="2.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
        <dc:identifier id="book-id">urn:uuid:path2</dc:identifier>
        <dc:title>Path2 Book</dc:title>
        <dc:language>en</dc:language>
        <meta name="cover" content="cover-img2"/>
        </metadata>
        <manifest>
        <item id="cover-img2" href="images/cover2.png" media-type="image/png"/>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/></spine>
        </package>
        """

        let zip2: [(name: String, data: Data, deflate: Bool)] = [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container2.utf8), false),
            ("OEBPS/content.opf", Data(opf2.utf8), false),
            ("OEBPS/images/cover2.png", Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 5, 6, 7, 8]), false),
            ("OEBPS/chapter1.xhtml", Data(chapter1.utf8), false),
        ]

        let book2 = try EpubParser.parse(data: makeZip(files: zip2), fileName: "path2.epub")
        XCTAssertEqual(book2.coverData, Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 5, 6, 7, 8]),
                       "<meta name='cover'> path should return image bytes for coverData")

        // --- path 3: id="cover" fallback (no meta, no properties="cover-image") ---
        // resolvedHref = OEBPS/images/cover3.png
        let container3 = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"

        let opf3 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
        <dc:identifier id="book-id">urn:uuid:path3</dc:identifier>
        <dc:title>Path3 Book</dc:title>
        <dc:language>en</dc:language>
        </metadata>
        <manifest>
        <item id="cover" href="images/cover3.png" media-type="image/png"/>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/></spine>
        </package>
        """

        let zip3: [(name: String, data: Data, deflate: Bool)] = [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container3.utf8), false),
            ("OEBPS/content.opf", Data(opf3.utf8), false),
            ("OEBPS/images/cover3.png", Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 9, 10, 11, 12]), false),
            ("OEBPS/chapter1.xhtml", Data(chapter1.utf8), false),
        ]

        let book3 = try EpubParser.parse(data: makeZip(files: zip3), fileName: "path3.epub")
        XCTAssertEqual(book3.coverData, Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 9, 10, 11, 12]),
                       "id='cover' fallback path should return image bytes for coverData")
    }

    // MARK: - EPUB 2 fixture (NCX, meta cover, calibre series)

    func testEPUB2NCXChaptersAndMetaCover() throws {
        let book = try EpubParser.parse(data: makeEPUB2Fixture(), fileName: "epub2.epub")

        XCTAssertEqual(book.metadata.title, "NCX Book")
        XCTAssertEqual(book.metadata.authors, ["Grace Hopper"])
        XCTAssertEqual(book.metadata.series, "Old Series")
        XCTAssertEqual(book.metadata.seriesIndex, "7")
        XCTAssertEqual(book.coverData, coverBytes) // via <meta name="cover">

        XCTAssertEqual(book.chapters.count, 1)
        XCTAssertEqual(book.chapters[0].title, "NCX Opening Title") // NCX beats heading
        XCTAssertEqual(book.chapters[0].tokens.count, 10)

        XCTAssertEqual(book.toc.count, 2)
        XCTAssertEqual(book.toc[0].chapterIndex, 0)
        XCTAssertEqual(book.toc[0].fragment, "start")
        XCTAssertEqual(book.toc[1].depth, 1)
        XCTAssertEqual(book.toc[1].title, "Nested Part")
    }

    func testCrossChapterFootnoteAndHeadingFallbackTitle() throws {
        // Reference marker in chapter 1, definition in a separate
        // endnotes spine file (which produces no chapter of its own).
        // No nav/NCX here, so the title falls back to the heading.
        let book = try EpubParser.parse(
            data: makeCrossChapterFootnoteFixture(), fileName: "endnotes.epub")

        XCTAssertEqual(book.chapters.count, 1)
        XCTAssertEqual(book.chapters[0].title, "Real Heading")
        XCTAssertEqual(book.chapters[0].tokens.count, 9)
        XCTAssertEqual(book.chapters[0].tokens.map(\.text),
                       ["Real", "Heading", "Body", "text", "here.", "More", "text", "follows", "now."])

        XCTAssertEqual(book.footnotes.count, 1)
        XCTAssertEqual(book.footnotes[0].id, "fn9")
        XCTAssertEqual(book.footnotes[0].chapterIndex, 0)
        XCTAssertEqual(book.footnotes[0].tokenIndex, 5)
        XCTAssertEqual(book.footnotes[0].text, "Endnote words here.")
        XCTAssertEqual(book.search("endnote"), [])
    }

    // MARK: - Failure + partial import (SPEC §12)

    func testCorruptZipThrowsNamedError() {
        let corrupt = Data("this is not a zip archive at all, not even close......".utf8)
        XCTAssertThrowsError(try EpubParser.parse(data: corrupt, fileName: "broken.epub")) { error in
            guard let epubError = error as? EpubError, case .corruptZip(let file, _) = epubError else {
                return XCTFail("expected EpubError.corruptZip, got \(error)")
            }
            XCTAssertEqual(file, "broken.epub")
            XCTAssertTrue(epubError.message.contains("broken.epub"), epubError.message)
        }

        // A truncated real zip must also fail as corrupt, not crash.
        var truncated = makeEPUB3Fixture()
        truncated.removeLast(10)
        XCTAssertThrowsError(try EpubParser.parse(data: truncated, fileName: "truncated.epub")) { error in
            guard let epubError = error as? EpubError, case .corruptZip = epubError else {
                return XCTFail("expected corruptZip for truncated zip, got \(error)")
            }
        }
    }

    func testMissingContainerAndMissingOPFThrowNamedErrors() {
        let noContainer = makeZip(files: [("mimetype", Data("application/epub+zip".utf8), false)])
        XCTAssertThrowsError(try EpubParser.parse(data: noContainer, fileName: "nocontainer.epub")) { error in
            guard let epubError = error as? EpubError, case .missingContainerXML(let file) = epubError else {
                return XCTFail("expected missingContainerXML, got \(error)")
            }
            XCTAssertEqual(file, "nocontainer.epub")
        }

        let container = """
        <?xml version="1.0"?><container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/absent.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
        """
        let noOPF = makeZip(files: [("META-INF/container.xml", Data(container.utf8), false)])
        XCTAssertThrowsError(try EpubParser.parse(data: noOPF, fileName: "noopf.epub")) { error in
            guard let epubError = error as? EpubError, case .missingOPF = epubError else {
                return XCTFail("expected missingOPF, got \(error)")
            }
        }
    }

    func testPartialImportReturnsChaptersAroundMissingSpineFile() throws {
        let book = try EpubParser.parse(
            data: makeEPUB3Fixture(spineIncludesMissingChapter: true),
            fileName: "partial.epub")
        XCTAssertEqual(book.chapters.count, 2)
        XCTAssertEqual(book.chapters.map(\.title), ["Departure at Dawn", "The Harbor Light"])
        XCTAssertTrue(
            book.warnings.contains(where: { $0.contains("missing.xhtml") }),
            "expected a warning naming the missing file, got \(book.warnings)")
        XCTAssertEqual(book.footnotes.count, 1)
    }

    // MARK: - DRM + non-linear spine (issue #37 ingestion halves)

    func testDRMProtectedEPUBThrowsDedicatedError() {
        // Otherwise-valid EPUB whose encryption.xml encrypts the OPF
        // and a chapter with a content cipher (AES-128-CBC): must fail
        // as DRM-protected (SPEC §1 non-goal), not "no chapters parsed"
        // (issue #89: presence of the file alone is no longer enough —
        // see the font-obfuscation test below).
        let data = makeEPUB3Fixture(encryptionXML: encryptionDocument(contentEncryptedDataXML))
        XCTAssertThrowsError(try EpubParser.parse(data: data, fileName: "drm.epub")) { error in
            guard let epubError = error as? EpubError,
                  case .drmProtected(let file) = epubError else {
                return XCTFail("expected EpubError.drmProtected, got \(error)")
            }
            XCTAssertEqual(file, "drm.epub")
            XCTAssertTrue(epubError.message.contains("DRM-protected"), epubError.message)
            XCTAssertTrue(epubError.message.contains("DRM-free"), epubError.message)
        }
    }

    /// Issue #89: an EPUB whose encryption.xml only declares IDPF/Adobe
    /// font obfuscation is readable and must open like the plain
    /// fixture — through both the full parse and the lightweight
    /// manifest-image API (which shares the DRM check).
    func testFontObfuscatedEPUBOpensSuccessfully() throws {
        let data = makeEPUB3Fixture(encryptionXML: encryptionDocument(fontObfuscatedEncryptedDataXML))

        let book = try EpubParser.parse(data: data, fileName: "font-obfuscated.epub")
        XCTAssertEqual(book.metadata.title, "The Quiet Comet")
        XCTAssertEqual(book.chapters.count, 2)
        XCTAssertEqual(book.chapters[0].tokens.count, 31)
        XCTAssertEqual(book.chapters[1].tokens.count, 20)
        XCTAssertTrue(book.warnings.isEmpty, "font obfuscation should not warn: \(book.warnings)")

        XCTAssertEqual(
            try EpubParser.manifestImages(data: data, fileName: "font-obfuscated.epub").map(\.href),
            ["OEBPS/images/cover.png", "OEBPS/images/diagram.png"])
    }

    /// Issue #89: font obfuscation alongside genuine content
    /// encryption is still DRM — the content entry must not be masked
    /// by the ignorable font entries around it.
    func testMixedFontAndContentEncryptionStillRejected() {
        let fragments = fontObfuscatedEncryptedDataXML + contentEncryptedDataXML
        let data = makeEPUB3Fixture(encryptionXML: encryptionDocument(fragments))
        XCTAssertThrowsError(try EpubParser.parse(data: data, fileName: "mixed.epub")) { error in
            guard let epubError = error as? EpubError, case .drmProtected = epubError else {
                return XCTFail("expected EpubError.drmProtected, got \(error)")
            }
        }
    }

    /// Issue #89 judgment call: an encryption.xml that cannot be
    /// understood (unparseable XML, or a content-cipher entry with no
    /// CipherData at all — the shape of the pre-fix fixture) fails
    /// closed as DRM, preserving the old presence-based stance rather
    /// than falling through to a misleading "no chapters parsed".
    func testUnusableEncryptionXMLFailsClosedAsDRM() {
        let malformed = makeEPUB3Fixture(encryptionXML: "this is not xml <<<")
        XCTAssertThrowsError(try EpubParser.parse(data: malformed, fileName: "malformed-encryption.epub")) { error in
            guard let epubError = error as? EpubError, case .drmProtected = epubError else {
                return XCTFail("expected EpubError.drmProtected for malformed encryption.xml, got \(error)")
            }
        }

        let cipherless = """
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container">\
        <EncryptedData xmlns="http://www.w3.org/2001/04/xmlenc#">\
        <EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/>\
        </EncryptedData></encryption>
        """
        let noCipherData = makeEPUB3Fixture(
            encryptionXML: "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" + cipherless)
        XCTAssertThrowsError(try EpubParser.parse(data: noCipherData, fileName: "cipherless.epub")) { error in
            guard let epubError = error as? EpubError, case .drmProtected = epubError else {
                return XCTFail("expected EpubError.drmProtected for CipherData-less entry, got \(error)")
            }
        }
    }

    func testNonLinearSpineItemIsExcludedFromChapters() throws {
        let book = try EpubParser.parse(
            data: makeNonLinearSpineFixture(), fileName: "nonlinear.epub")
        // The linear="no" cover page (with real text) is not a chapter;
        // the two linear chapters keep their order and titles.
        XCTAssertEqual(book.chapters.count, 2)
        XCTAssertEqual(book.chapters.map(\.title), ["Opening Chapter", "Closing Chapter"])
        XCTAssertEqual(book.chapters.map(\.index), [0, 1])
        let allTokenText = book.chapters.flatMap(\.tokens).map(\.text).joined(separator: " ")
        XCTAssertFalse(allTokenText.contains("Coverword"), allTokenText)
        XCTAssertTrue(allTokenText.contains("Opening"), allTokenText)
    }

    // MARK: - Lightweight manifest-image API (issue #27, §7.5 cover picker)

    func testManifestImagesAPIListsRefsAndBytesWithoutParsingChapters() throws {
        let epub = makeEPUB3Fixture()

        let refs = try EpubParser.manifestImages(data: epub, fileName: "images.epub")
        XCTAssertEqual(refs.map(\.id), ["cover-img", "diagram-img"])
        XCTAssertEqual(refs.map(\.href), ["OEBPS/images/cover.png", "OEBPS/images/diagram.png"])
        XCTAssertEqual(refs.map(\.mediaType), ["image/png", "image/png"])
        XCTAssertEqual(refs.map(\.isDeclaredCover), [true, false])
        // The manifest carries no alt text; alt arrives only via a
        // full parse's `<img>` placements (see FullPageDataTests).
        XCTAssertTrue(refs.allSatisfy { $0.altText == nil && $0.alt == nil })

        XCTAssertEqual(
            try EpubParser.imageData(data: epub, href: "OEBPS/images/cover.png", fileName: "images.epub"),
            coverBytes)
        XCTAssertEqual(
            try EpubParser.imageData(data: epub, href: "OEBPS/images/diagram.png", fileName: "images.epub"),
            Data([0x89, 0x50, 0x4E, 0x47, 5, 6, 7, 8]))

        // One open serves repeated reads (picker grid shape).
        let archive = try EpubParser.imageArchive(data: epub, fileName: "images.epub")
        XCTAssertEqual(archive.images.map(\.href), refs.map(\.href))
        XCTAssertEqual(try archive.data(forHref: "OEBPS/images/diagram.png"), Data([0x89, 0x50, 0x4E, 0x47, 5, 6, 7, 8]))

        // Unknown hrefs and non-image manifest entries are not images.
        XCTAssertThrowsError(
            try EpubParser.imageData(data: epub, href: "OEBPS/images/nope.png", fileName: "images.epub")
        ) { error in
            guard let epubError = error as? EpubError, case .missingFile = epubError else {
                return XCTFail("expected EpubError.missingFile, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try archive.data(forHref: "OEBPS/chapter1.xhtml"))
    }

    func testFullParseImagesCarryCoverFlagAndDataAccessor() throws {
        let book = try EpubParser.parse(data: makeEPUB3Fixture(), fileName: "fixture.epub")
        XCTAssertEqual(book.images.map(\.isDeclaredCover), [true, false])
        XCTAssertEqual(book.declaredCoverHref, "OEBPS/images/cover.png")
        // Placed image: bytes from imageDataByHref; declared cover:
        // bytes from coverData via the same accessor.
        XCTAssertEqual(book.imageData(forHref: "OEBPS/images/diagram.png"), Data([0x89, 0x50, 0x4E, 0x47, 5, 6, 7, 8]))
        XCTAssertEqual(book.imageData(forHref: "OEBPS/images/cover.png"), coverBytes)
        XCTAssertNil(book.imageData(forHref: "OEBPS/images/absent.png"))
    }

    func testManifestImagesFromURL() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cover-picker-fixture-\(UUID().uuidString).epub")
        defer { try? FileManager.default.removeItem(at: url) }
        try makeEPUB3Fixture().write(to: url)

        let refs = try EpubParser.manifestImages(url: url)
        XCTAssertEqual(refs.map(\.href), ["OEBPS/images/cover.png", "OEBPS/images/diagram.png"])
        XCTAssertEqual(try EpubParser.imageData(url: url, href: "OEBPS/images/cover.png"), coverBytes)
        XCTAssertEqual(
            try EpubParser.imageArchive(url: url).data(forHref: "OEBPS/images/diagram.png"),
            Data([0x89, 0x50, 0x4E, 0x47, 5, 6, 7, 8]))
    }

    // MARK: - ZIP reader units (@testable)

    func testZipArchiveStoreDeflateAndCRC() throws {
        XCTAssertEqual(ZipArchive.crc32(Data("123456789".utf8)), 0xCBF4_3926)

        let plainData = Data("hello hello hello, deflate me".utf8)
        let zip = makeZip(files: [
            ("plain.txt", plainData, false),
            ("packed.txt", plainData, true),
        ])
        let archive = try ZipArchive(data: zip, fileName: "units.zip")
        XCTAssertEqual(try archive.data(forEntryNamed: "plain.txt"), plainData)
        XCTAssertEqual(try archive.data(forEntryNamed: "packed.txt"), plainData)
        XCTAssertThrowsError(try archive.data(forEntryNamed: "absent.txt")) { error in
            guard let epubError = error as? EpubError, case .missingFile = epubError else {
                return XCTFail("expected missingFile, got \(error)")
            }
        }
    }

    /// Issue #125: CRC-32 must stay the ZIP/IEEE value after replacing
    /// the bitwise inner loop, including empty input and a payload whose
    /// stored checksum no longer matches the inflated bytes.
    func testZipCRC32KnownVectorsAndMismatch() throws {
        XCTAssertEqual(ZipArchive.crc32(Data()), 0)
        XCTAssertEqual(ZipArchive.crc32(Data("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(ZipArchive.crc32(Data([0x00])), 0xD202_EF8D)
        XCTAssertEqual(ZipArchive.crc32(Data("The quick brown fox jumps over the lazy dog".utf8)), 0x414F_A339)

        let payload = Data("checksum me".utf8)
        var zipBytes = [UInt8](makeZip(files: [("crc.txt", payload, false)]))
        let signature: [UInt8] = [0x50, 0x4B, 0x01, 0x02]
        var centralIndex: Int?
        for i in 0...(zipBytes.count - 4) where Array(zipBytes[i..<(i + 4)]) == signature {
            centralIndex = i
        }
        let central = try XCTUnwrap(centralIndex)
        zipBytes[central + 16] ^= 0xFF
        let archive = try ZipArchive(data: Data(zipBytes), fileName: "crc-mismatch.zip")
        XCTAssertThrowsError(try archive.data(forEntryNamed: "crc.txt")) { error in
            guard let epubError = error as? EpubError,
                  case .corruptZip(_, let detail) = epubError,
                  detail.contains("checksum") else {
                return XCTFail("expected corruptZip checksum error, got \(error)")
            }
        }
    }

    /// Issue #125: a `Data` slice (non-zero `startIndex`) must still
    /// parse; the reader should index through the slice, not assume 0.
    func testZipArchiveReadsNonZeroStartIndexSlice() throws {
        let payload = Data("sliced archive payload".utf8)
        let zip = makeZip(files: [("slice.txt", payload, true)])
        var padded = Data([0xDE, 0xAD, 0xBE, 0xEF])
        padded.append(zip)
        let slice = padded.dropFirst(4)
        XCTAssertNotEqual(slice.startIndex, 0)
        let archive = try ZipArchive(data: slice, fileName: "slice.zip")
        XCTAssertEqual(try archive.data(forEntryNamed: "slice.txt"), payload)
    }

    // MARK: - Hostile input: zip-bomb guard (issue #85)

    /// A central directory claiming an inflated size over the absolute
    /// cap must throw per entry, before any inflation allocation —
    /// a small compressed payload must never drive a ~1 GB preallocation.
    func testZipEntryClaimingOverCapThrows() throws {
        let small = Data("hello hello hello, deflate me".utf8)
        var zipBytes = [UInt8](makeZip(files: [("bomb.txt", small, true)]))
        // Patch the (single) central-directory entry's uncompressed-size
        // field (central header +24) to just over the cap, as a hostile
        // producer would; the payload stays tiny.
        let signature: [UInt8] = [0x50, 0x4B, 0x01, 0x02]
        var centralIndex: Int?
        for i in 0...(zipBytes.count - 4) where Array(zipBytes[i..<(i + 4)]) == signature {
            centralIndex = i
        }
        let central = try XCTUnwrap(centralIndex)
        let claimed = UInt32(ZipArchive.maxUncompressedEntrySize + 1)
        for (offset, shift) in [0, 8, 16, 24].enumerated() {
            zipBytes[central + 24 + offset] = UInt8((claimed >> UInt32(shift)) & 0xFF)
        }
        let archive = try ZipArchive(data: Data(zipBytes), fileName: "bomb.zip")
        XCTAssertThrowsError(try archive.data(forEntryNamed: "bomb.txt")) { error in
            guard let epubError = error as? EpubError,
                  case .corruptZip(_, let detail) = epubError,
                  detail.contains("limit") else {
                return XCTFail("expected corruptZip over-limit error, got \(error)")
            }
        }
    }

    func testInflateRawDeflateRejectsOversizedClaimsAndOutput() throws {
        let payload = Data(repeating: 0x61, count: 10_000)
        let compressed = deflateRaw(payload)

        // Over the absolute cap: rejected up front, no allocation.
        XCTAssertThrowsError(
            try ZipArchive.inflateRawDeflate(
                compressed, expectedSize: ZipArchive.maxUncompressedEntrySize + 1,
                entryName: "bomb.txt", fileName: "bomb.zip")
        ) { error in
            guard let epubError = error as? EpubError, case .corruptZip = epubError else {
                return XCTFail("expected corruptZip, got \(error)")
            }
        }

        // Stream producing more than the declared size also throws
        // (bounded abort) instead of overflowing a preallocated buffer.
        XCTAssertThrowsError(
            try ZipArchive.inflateRawDeflate(
                compressed, expectedSize: 100,
                entryName: "bomb.txt", fileName: "bomb.zip")
        ) { error in
            guard let epubError = error as? EpubError, case .corruptZip = epubError else {
                return XCTFail("expected corruptZip, got \(error)")
            }
        }
    }

    func testInflateRawDeflateMultiChunkAndTruncated() throws {
        // ~240 KB of highly compressible text far exceeds one 64 KiB
        // inflate chunk, exercising the streaming loop across chunks
        // through the archive path as well as directly.
        var big = Data()
        let pattern = Data("hello hostile world ".utf8)
        for _ in 0..<12_000 { big.append(pattern) }
        XCTAssertGreaterThan(big.count, ZipArchive.inflateChunkSize * 2)
        let zip = makeZip(files: [("big.txt", big, true)])
        let archive = try ZipArchive(data: zip, fileName: "big.zip")
        XCTAssertEqual(try archive.data(forEntryNamed: "big.txt"), big)

        // A truncated stream throws instead of looping or trapping.
        let compressed = deflateRaw(big)
        let truncated = Array(compressed.dropLast(max(1, compressed.count / 2)))
        XCTAssertThrowsError(
            try ZipArchive.inflateRawDeflate(
                truncated, expectedSize: big.count,
                entryName: "big.txt", fileName: "big.zip")
        ) { error in
            guard let epubError = error as? EpubError, case .corruptZip = epubError else {
                return XCTFail("expected corruptZip, got \(error)")
            }
        }
    }

    // MARK: - Hostile input: DOM depth limit (issue #86)

    /// Crafted deeply-nested XHTML is rejected while building the DOM
    /// (depth limit 512), not by a stack overflow in a later walk.
    func testXMLDOMParserRejectsDeeplyNestedDocument() {
        let deep = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            + "<html><body>"
            + String(repeating: "<div>", count: 600)
            + "deep"
            + String(repeating: "</div>", count: 600)
            + "</body></html>"
        XCTAssertThrowsError(try XMLDOMParser.parse(Data(deep.utf8))) { error in
            guard let failure = error as? XMLParseFailure,
                  failure.detail.contains("too deeply") else {
                return XCTFail("expected XMLParseFailure for excess depth, got \(error)")
            }
        }
    }

    /// Nesting exactly at the limit (html + body + 510 divs = 512
    /// elements) still parses — the guard must not reject sane books.
    func testXMLDOMParserAcceptsDocumentAtDepthLimit() throws {
        let divs = XMLDOMParser.maxElementDepth - 2
        let xml = "<html><body>"
            + String(repeating: "<div>", count: divs)
            + "at the limit"
            + String(repeating: "</div>", count: divs)
            + "</body></html>"
        let root = try XMLDOMParser.parse(Data(xml.utf8))
        XCTAssertEqual(root.textContent, "at the limit")
    }

    /// Even a hand-built tree far deeper than the parser limit (which
    /// production never builds) must not overflow: every walk —
    /// `textContent`, `descendants`, `firstDescendant`, heading and
    /// footnote pre-scans, and the chapter walker itself — is iterative.
    func testIterativeWalksHandleHandBuiltDeepTree() {
        let root = XMLElement(rawName: "#document", attributes: [:])
        var parent = root
        for _ in 0..<1200 {
            let div = XMLElement(rawName: "div", attributes: [:])
            parent.children.append(.element(div))
            parent = div
        }
        let span = XMLElement(rawName: "span", attributes: [:])
        span.children.append(.text("deepwords"))
        parent.children.append(.element(span))
        let heading = XMLElement(rawName: "h1", attributes: [:])
        heading.children.append(.text("Deep Heading"))
        parent.children.append(.element(heading))

        XCTAssertEqual(root.textContent, "deepwords Deep Heading")
        XCTAssertEqual(root.descendants(where: { $0.name == "div" }).count, 1200)
        XCTAssertEqual(root.firstDescendant(where: { $0.name == "span" })?.textContent, "deepwords")
        XCTAssertEqual(ChapterWalker.firstHeading(in: root), "Deep Heading")
        XCTAssertEqual(ChapterWalker.footnoteDefinitionIDs(in: root), [])

        let walker = ChapterWalker(spineIndex: 0, baseDirectory: "", knownFootnoteIDs: [])
        let result = walker.walk(document: root)
        let walkedText = result.tokens.map(\.text).joined(separator: " ")
        XCTAssertTrue(walkedText.contains("deepwords"))
        XCTAssertTrue(walkedText.contains("Deep Heading"))
    }

    /// End to end: an EPUB whose only chapter is crafted deep nesting
    /// fails cleanly (`noChaptersParsed`) instead of crashing.
    func testEpubParserRejectsDeeplyNestedChapterWithoutCrashing() {
        let container = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Deep Book</dc:title><dc:language>en</dc:language></metadata>
        <manifest><item id="ch1" href="deep.xhtml" media-type="application/xhtml+xml"/></manifest>
        <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let deepChapter = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            + "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>Deep</title></head><body>"
            + String(repeating: "<div>", count: 600)
            + "deep words here"
            + String(repeating: "</div>", count: 600)
            + "</body></html>"
        let epub = makeZip(files: [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), false),
            ("content.opf", Data(opf.utf8), false),
            ("deep.xhtml", Data(deepChapter.utf8), false),
        ])
        XCTAssertThrowsError(try EpubParser.parse(data: epub, fileName: "deep.epub")) { error in
            guard let epubError = error as? EpubError, case .noChaptersParsed = epubError else {
                return XCTFail("expected noChaptersParsed, got \(error)")
            }
        }
    }

    // MARK: - Inline text joining, entities, encodings (issues #127, #92)

    /// Issue #127: a word split across inline markup stays joined in
    /// `textContent` (headings, titles, table cells), while block
    /// boundaries still separate words.
    func testTextContentJoinsWordSplitAcrossInlineMarkup() throws {
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            + "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body>"
            + "<h1>Hel<em>lo</em> <strong>Wor</strong>ld</h1>"
            + "<p>one</p><p>two</p>"
            + "<table><tr><td>Hel<em>lo</em></td><td>again</td></tr></table>"
            + "</body></html>"
        let root = try XMLDOMParser.parse(Data(xml.utf8))

        let heading = try XCTUnwrap(root.firstDescendant(where: { $0.name == "h1" }))
        XCTAssertEqual(heading.textContent, "Hello World")
        let cell = try XCTUnwrap(root.firstDescendant(where: { $0.name == "td" }))
        XCTAssertEqual(cell.textContent, "Hello")
        let row = try XCTUnwrap(root.firstDescendant(where: { $0.name == "tr" }))
        XCTAssertEqual(row.textContent, "Hello again")
        XCTAssertEqual(root.textContent, "Hello World one two Hello again")
    }

    /// Issue #92: named entities missing from the table (and wholly
    /// made-up ones) must not fail the chapter — previously one such
    /// entity made XMLParser abort and the chapter was skipped.
    func testUnknownHTMLEntitiesDoNotLoseChapter() throws {
        let container = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Entity Book</dc:title><dc:language>en</dc:language></metadata>
        <manifest><item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/></manifest>
        <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let chapter = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Entities</title></head><body>
        <h1>Chap<em>ter</em> One</h1>
        <p>Alpha &shy; beta &thinsp; gamma &hearts; delta &nosuchentity; epsilon.</p>
        </body></html>
        """
        let epub = makeZip(files: [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), false),
            ("content.opf", Data(opf.utf8), false),
            ("chapter1.xhtml", Data(chapter.utf8), false),
        ])
        let book = try EpubParser.parse(data: epub, fileName: "entities.epub")

        XCTAssertEqual(book.chapters.count, 1)
        // Heading fallback title goes through textContent (#127 join).
        XCTAssertEqual(book.chapters[0].title, "Chapter One")
        XCTAssertFalse(book.warnings.contains { $0.contains("could not be read") },
                       "warnings: \(book.warnings.joined(separator: "; "))")
        let tokenText = book.chapters[0].tokens.map(\.text).joined(separator: " ")
        XCTAssertTrue(tokenText.contains("Alpha"), tokenText)
        XCTAssertTrue(tokenText.contains("epsilon"), tokenText)
        XCTAssertTrue(tokenText.contains("♥"), tokenText) // &hearts; resolved, not dropped
        XCTAssertFalse(tokenText.contains("&shy;"), tokenText)
        XCTAssertFalse(tokenText.contains("&nosuchentity;"), tokenText)
    }

    /// Issue #92: a UTF-16 XHTML chapter (BOM + declared encoding,
    /// with named entities that need rewriting) parses end to end;
    /// BOM-less UTF-16BE also parses through the DOM parser.
    func testUTF16XHTMLChapterParses() throws {
        let container = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Utf16 Book</dc:title><dc:language>en</dc:language></metadata>
        <manifest><item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/></manifest>
        <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let chapterText = """
        <?xml version="1.0" encoding="UTF-16"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Utf16</title></head><body>
        <h1>Utf<em>16</em> Heading</h1>
        <p>Encoded &mdash; text &hearts; here.</p>
        </body></html>
        """
        var chapterData = Data([0xFF, 0xFE]) // UTF-16LE BOM
        chapterData.append(try XCTUnwrap(chapterText.data(using: .utf16LittleEndian)))
        let epub = makeZip(files: [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), false),
            ("content.opf", Data(opf.utf8), false),
            ("chapter1.xhtml", chapterData, false),
        ])
        let book = try EpubParser.parse(data: epub, fileName: "utf16.epub")

        XCTAssertEqual(book.chapters.count, 1)
        XCTAssertEqual(book.chapters[0].title, "Utf16 Heading")
        let tokenText = book.chapters[0].tokens.map(\.text).joined(separator: " ")
        XCTAssertTrue(tokenText.contains("Encoded"), tokenText)
        XCTAssertTrue(tokenText.contains("here"), tokenText)
        XCTAssertTrue(tokenText.contains("♥"), tokenText) // &hearts; rewritten despite UTF-16

        // BOM-less UTF-16BE through the DOM parser directly.
        let beText = "<?xml version=\"1.0\" encoding=\"UTF-16BE\"?><html><body><p>Big endian &copy; ok</p></body></html>"
        let beData = try XCTUnwrap(beText.data(using: .utf16BigEndian))
        let root = try XMLDOMParser.parse(beData)
        XCTAssertTrue(root.textContent.contains("Big endian"), root.textContent)
        XCTAssertTrue(root.textContent.contains("©"), root.textContent) // &copy; -> U+00A9
    }

    func testBookPositionOrdering() {
        XCTAssertTrue(BookPosition(chapterIndex: 0, tokenIndex: 5) < BookPosition(chapterIndex: 1, tokenIndex: 0))
        XCTAssertTrue(BookPosition(chapterIndex: 1, tokenIndex: 2) < BookPosition(chapterIndex: 1, tokenIndex: 3))
        XCTAssertFalse(BookPosition(chapterIndex: 1, tokenIndex: 3) < BookPosition(chapterIndex: 1, tokenIndex: 3))
        XCTAssertEqual(
            [BookPosition(chapterIndex: 1, tokenIndex: 0), BookPosition(chapterIndex: 0, tokenIndex: 9)].sorted(),
            [BookPosition(chapterIndex: 0, tokenIndex: 9), BookPosition(chapterIndex: 1, tokenIndex: 0)])
    }

    // MARK: - Nav epub:type parsing

    /// Issue #129: prefer nav[epub:type="toc"], fall back to first <nav>
    func testNavTocPreference_LandmarksBeforeToc() throws {
        // A nav document where landmarks nav appears before toc nav
        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body>
        <nav epub:type="landmarks"><ol><li><a href="chapter1.xhtml">Chapter 1</a></li></ol></nav>
        <nav epub:type="toc"><ol><li><a href="chapter1.xhtml">Chapter 1</a></li><li><a href="chapter2.xhtml">Chapter 2</a></li></ol></nav>
        </body></html>
        """

        let container = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"

        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
        <dc:identifier id="book-id">urn:uuid:nav-test-1</dc:identifier>
        <dc:title>Nav Test 1</dc:title>
        <dc:creator opf:role="aut">Test Author</dc:creator>
        <dc:language>en</dc:language>
        </metadata>
        <manifest>
        <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        <item id="ch2" href="chapter2.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/><itemref idref="ch2"/></spine>
        </package>
        """

        let chapter1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Chapter 1</title></head><body><h1>Chapter 1</h1><p>Content...</p></body></html>
        """

        let chapter2 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Chapter 2</title></head><body><h1>Chapter 2</h1><p>Content...</p></body></html>
        """

        let zipFiles: [(name: String, data: Data, deflate: Bool)] = [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), false),
            ("OEBPS/content.opf", Data(opf.utf8), false),
            ("OEBPS/nav.xhtml", Data(nav.utf8), false),
            ("OEBPS/chapter1.xhtml", Data(chapter1.utf8), false),
            ("OEBPS/chapter2.xhtml", Data(chapter2.utf8), false),
        ]

        let book = try EpubParser.parse(data: makeZip(files: zipFiles), fileName: "nav-test-1.epub")

        // The toc nav should be selected (not the landmarks nav)
        XCTAssertEqual(book.toc.count, 2, "toc nav entries should be used even when landmarks nav comes first")
        XCTAssertEqual(book.toc[0].title, "Chapter 1")
        XCTAssertEqual(book.toc[1].title, "Chapter 2")
    }

    /// Issue #129: fallback to first <nav> when no epub:type="toc"
    func testNavTocPreference_NoTocTypeFallback() throws {
        // A nav document with a single <nav> without epub:type
        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body>
        <nav><ol><li><a href="chapter1.xhtml">Chapter 1</a></li><li><a href="chapter2.xhtml">Chapter 2</a></li></ol></nav>
        </body></html>
        """

        let container = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"

        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
        <dc:identifier id="book-id">urn:uuid:nav-test-2</dc:identifier>
        <dc:title>Nav Test 2</dc:title>
        <dc:creator opf:role="aut">Test Author</dc:creator>
        <dc:language>en</dc:language>
        </metadata>
        <manifest>
        <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        <item id="ch2" href="chapter2.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/><itemref idref="ch2"/></spine>
        </package>
        """

        let chapter1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Chapter 1</title></head><body><h1>Chapter 1</h1><p>Content...</p></body></html>
        """

        let chapter2 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Chapter 2</title></head><body><h1>Chapter 2</h1><p>Content...</p></body></html>
        """

        let zipFiles: [(name: String, data: Data, deflate: Bool)] = [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), false),
            ("OEBPS/content.opf", Data(opf.utf8), false),
            ("OEBPS/nav.xhtml", Data(nav.utf8), false),
            ("OEBPS/chapter1.xhtml", Data(chapter1.utf8), false),
            ("OEBPS/chapter2.xhtml", Data(chapter2.utf8), false),
        ]

        let book = try EpubParser.parse(data: makeZip(files: zipFiles), fileName: "nav-test-2.epub")

        // Fallback to first <nav> should work when no epub:type="toc" exists
        XCTAssertEqual(book.toc.count, 2, "first nav should be used as fallback when no toc nav exists")
        XCTAssertEqual(book.toc[0].title, "Chapter 1")
        XCTAssertEqual(book.toc[1].title, "Chapter 2")
    }

    /// Issue #129: toc nav first -> unchanged behavior
    func testNavTocPreference_TocFirst() throws {
        // A nav document where toc nav is the first (and only) nav
        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body>
        <nav epub:type="toc"><ol><li><a href="chapter1.xhtml">Chapter 1</a></li><li><a href="chapter2.xhtml">Chapter 2</a></li></ol></nav>
        </body></html>
        """

        let container = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"

        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
        <dc:identifier id="book-id">urn:uuid:nav-test-3</dc:identifier>
        <dc:title>Nav Test 3</dc:title>
        <dc:creator opf:role="aut">Test Author</dc:creator>
        <dc:language>en</dc:language>
        </metadata>
        <manifest>
        <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        <item id="ch2" href="chapter2.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/><itemref idref="ch2"/></spine>
        </package>
        """

        let chapter1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Chapter 1</title></head><body><h1>Chapter 1</h1><p>Content...</p></body></html>
        """

        let chapter2 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Chapter 2</title></head><body><h1>Chapter 2</h1><p>Content...</p></body></html>
        """

        let zipFiles: [(name: String, data: Data, deflate: Bool)] = [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), false),
            ("OEBPS/content.opf", Data(opf.utf8), false),
            ("OEBPS/nav.xhtml", Data(nav.utf8), false),
            ("OEBPS/chapter1.xhtml", Data(chapter1.utf8), false),
            ("OEBPS/chapter2.xhtml", Data(chapter2.utf8), false),
        ]

        let book = try EpubParser.parse(data: makeZip(files: zipFiles), fileName: "nav-test-3.epub")

        // Toc nav first should behave identically to previous behavior
        XCTAssertEqual(book.toc.count, 2, "toc nav entries should be used when it is the first nav")
        XCTAssertEqual(book.toc[0].title, "Chapter 1")
        XCTAssertEqual(book.toc[1].title, "Chapter 2")
    }

    // MARK: - Superscript footnote-marker suppression (issue #133)

    private func makeSupBook(chapterHTML: String) throws -> EpubBook {
        let container = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
        <dc:identifier id="book-id">urn:uuid:sup-test</dc:identifier>
        <dc:title>Sup Test</dc:title>
        <dc:language>en</dc:language>
        </metadata>
        <manifest>
        <item id="ch1" href="chunk.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let chunk = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Chunk</title></head><body>
        \(chapterHTML)
        </body></html>
        """
        return try EpubParser.parse(data: makeZip(files: [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), false),
            ("OEBPS/content.opf", Data(opf.utf8), false),
            ("OEBPS/chunk.xhtml", Data(chunk.utf8), false),
        ]))
    }

    /// Issue #133: a plain digit superscript (no anchor, no noteref
    /// semantics) is content, not a footnote marker — E = mc<sup>2</sup>
    /// must keep the exponent.
    func testPlainSuperscriptExponentIsTokenized() throws {
        let book = try makeSupBook(chapterHTML: "<p>The equation E = mc<sup>2</sup> holds.</p>")
        XCTAssertTrue(book.chapters[0].tokens.map(\.text).contains("mc2"),
                      "plain <sup>2</sup> exponent should be tokenized, got \(book.chapters[0].tokens.map(\.text))")
        XCTAssertEqual(book.footnotes.count, 0)
    }

    /// Issue #133: a superscript wrapping a noteref anchor to a known
    /// footnote definition is still suppressed and still anchors the footnote.
    func testSupWrappedNoterefStillSuppressed() throws {
        let html = """
        <p>Claim follows.<sup><a epub:type="noteref" href="#fn1">1</a></sup> More text here.</p>
        <aside epub:type="footnote" id="fn1"><p>Footnote body words.</p></aside>
        """
        let book = try makeSupBook(chapterHTML: html)
        XCTAssertFalse(book.chapters[0].tokens.map(\.text).contains("1"),
                       "noteref superscript digit should be suppressed from body tokens")
        XCTAssertEqual(book.footnotes.count, 1)
        XCTAssertEqual(book.footnotes[0].text, "Footnote body words.")
    }

    /// Issue #133: <a epub:type="noteref"><sup>1</sup></a> — semantics on the
    /// wrapping anchor — is still suppressed without leaking the digit.
    func testAnchorWrappedSupNoterefStillSuppressed() throws {
        let html = """
        <p>Claim follows.<a epub:type="noteref" href="#fn1"><sup>1</sup></a> More text here.</p>
        <aside epub:type="footnote" id="fn1"><p>Footnote body words.</p></aside>
        """
        let book = try makeSupBook(chapterHTML: html)
        XCTAssertFalse(book.chapters[0].tokens.map(\.text).contains("1"),
                       "anchor-wrapped superscript digit should be suppressed from body tokens")
        XCTAssertEqual(book.footnotes.count, 1)
        XCTAssertEqual(book.footnotes[0].text, "Footnote body words.")
    }

    // MARK: - Fixture construction

    private var coverBytes: Data {
        Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])
    }

    /// Wraps `EncryptedData` fragments in a container-namespace
    /// `encryption` document (issue #89 fixtures).
    private func encryptionDocument(_ fragments: String) -> String {
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            + "<encryption xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\">"
            + fragments
            + "</encryption>"
    }

    /// Genuine DRM shape: AES-128-CBC (a content cipher) over the OPF
    /// and a chapter. The declared targets mirror this fixture's paths.
    private var contentEncryptedDataXML: String {
        "<EncryptedData xmlns=\"http://www.w3.org/2001/04/xmlenc#\">"
            + "<EncryptionMethod Algorithm=\"http://www.w3.org/2001/04/xmlenc#aes128-cbc\"/>"
            + "<CipherData><CipherReference URI=\"OEBPS/content.opf\"/></CipherData>"
            + "</EncryptedData>"
            + "<EncryptedData xmlns=\"http://www.w3.org/2001/04/xmlenc#\">"
            + "<EncryptionMethod Algorithm=\"http://www.w3.org/2001/04/xmlenc#aes128-cbc\"/>"
            + "<CipherData><CipherReference URI=\"OEBPS/chapter1.xhtml\"/></CipherData>"
            + "</EncryptedData>"
    }

    /// Readable-book shape (issue #89): IDPF + Adobe font obfuscation
    /// over embedded fonts only. The chapters in this fixture stay
    /// plaintext and reference no fonts, so — as in a real
    /// font-obfuscated EPUB — only the encryption declarations differ
    /// from the plain fixture.
    private var fontObfuscatedEncryptedDataXML: String {
        "<EncryptedData xmlns=\"http://www.w3.org/2001/04/xmlenc#\">"
            + "<EncryptionMethod Algorithm=\"http://www.idpf.org/2008/embedding\"/>"
            + "<CipherData><CipherReference URI=\"OEBPS/fonts/body.otf\"/></CipherData>"
            + "</EncryptedData>"
            + "<EncryptedData xmlns=\"http://www.w3.org/2001/04/xmlenc#\">"
            + "<EncryptionMethod Algorithm=\"http://ns.adobe.com/pdf/enc#RC\"/>"
            + "<CipherData><CipherReference URI=\"OEBPS/fonts/display.ttf\"/></CipherData>"
            + "</EncryptedData>"
    }

    private func makeEPUB3Fixture(deflate: Bool = false, spineIncludesMissingChapter: Bool = false, encryptionXML: String? = nil) -> Data {
        let missingItem = spineIncludesMissingChapter
            ? "<item id=\"chX\" href=\"missing.xhtml\" media-type=\"application/xhtml+xml\"/>"
            : ""
        let missingRef = spineIncludesMissingChapter ? "<itemref idref=\"chX\"/>" : ""

        let container = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"

        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
        <dc:identifier id="book-id">urn:uuid:fixture-1</dc:identifier>
        <dc:title>The Quiet Comet</dc:title>
        <dc:creator opf:role="aut">Ada Example</dc:creator>
        <dc:creator opf:role="edt">Ed Torial</dc:creator>
        <dc:language>en</dc:language>
        <meta property="belongs-to-collection" id="series-col">Comet Cycle</meta>
        <meta refines="#series-col" property="group-position">2</meta>
        <meta name="cover" content="cover-img"/>
        </metadata>
        <manifest>
        <item id="cover-img" href="images/cover.png" media-type="image/png" properties="cover-image"/>
        <item id="diagram-img" href="images/diagram.png" media-type="image/png"/>
        <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        <item id="ch2" href="chapter2.xhtml" media-type="application/xhtml+xml"/>
        \(missingItem)
        </manifest>
        <spine>\(missingRef)<itemref idref="ch1"/><itemref idref="ch2"/></spine>
        </package>
        """

        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body>
        <nav epub:type="toc"><ol>
        <li><a href="chapter1.xhtml">Departure at Dawn</a></li>
        <li><a href="chapter2.xhtml#top">The Harbor Light</a><ol><li><a href="chapter2.xhtml#part2">Second Sailing</a></li></ol></li>
        </ol></nav>
        </body></html>
        """

        let chapter1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Chapter One</title></head><body>
        <h1>Chapter One</h1>
        <p>Dr. Alvarez paid 1,000.50 credits, then whispered <em>soon now</em> as the ferry left the harbor.</p>
        <p>“We will return,” she said. A gull cried twice.<a epub:type="noteref" href="#fn1">[1]</a></p>
        <aside epub:type="footnote" id="fn1"><p>The ferry once carried oranges to the island.<a epub:type="backlink" href="#ref1">↩</a></p></aside>
        <table><tr><td>tidal figures cannot be read aloud</td></tr></table>
        <p><a id="ref1"></a>The next paragraph begins here.</p>
        <img src="images/diagram.png"/>
        </body></html>
        """

        let chapter2 = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
            + "<html xmlns=\"http://www.w3.org/1999/xhtml\" xmlns:epub=\"http://www.idpf.org/2007/ops\"><head><title>Chapter Two</title></head><body>\n"
            + "<h1>Chapter Two</h1>\n"
            + "<p>Comet Hale brightened over the <strong>dark</strong> water; nobody slept that night.</p>\n"
            + "<p>The well-known exam-\nple changed; e.g. calm... 42</p>\n"
            + "</body></html>\n"

        let diagramBytes = Data([0x89, 0x50, 0x4E, 0x47, 5, 6, 7, 8])
        var files: [(name: String, data: Data, deflate: Bool)] = [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), deflate),
            ("OEBPS/content.opf", Data(opf.utf8), deflate),
            ("OEBPS/nav.xhtml", Data(nav.utf8), deflate),
            ("OEBPS/chapter1.xhtml", Data(chapter1.utf8), deflate),
            ("OEBPS/chapter2.xhtml", Data(chapter2.utf8), deflate),
            ("OEBPS/images/cover.png", coverBytes, deflate),
            ("OEBPS/images/diagram.png", diagramBytes, deflate),
        ]
        if let encryptionXML {
            // Caller-supplied META-INF/encryption.xml (issue #89
            // fixtures: content cipher, font obfuscation, mixed, or
            // deliberately malformed). The chapters here stay readable,
            // so only the dedicated encryption.xml check can catch the
            // DRM shapes.
            files.append(("META-INF/encryption.xml", Data(encryptionXML.utf8), false))
        }
        return makeZip(files: files)
    }

    private func makeEPUB2Fixture() -> Data {
        let container = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"

        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="2.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
        <dc:identifier id="book-id">urn:uuid:fixture-2</dc:identifier>
        <dc:title>NCX Book</dc:title>
        <dc:creator opf:role="aut">Grace Hopper</dc:creator>
        <dc:language>en</dc:language>
        <meta name="calibre:series" content="Old Series"/>
        <meta name="calibre:series_index" content="7"/>
        <meta name="cover" content="cov2"/>
        </metadata>
        <manifest>
        <item id="cov2" href="images/cover.png" media-type="image/png"/>
        <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine toc="ncx"><itemref idref="ch1"/></spine>
        </package>
        """

        let ncx = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1"><head></head><docTitle><text>NCX Book</text></docTitle>
        <navMap>
        <navPoint id="n1" playOrder="1"><navLabel><text>NCX Opening Title</text></navLabel><content src="chapter1.xhtml#start"/>
        <navPoint id="n2" playOrder="2"><navLabel><text>Nested Part</text></navLabel><content src="chapter1.xhtml#part"/></navPoint>
        </navPoint>
        </navMap></ncx>
        """

        let chapter1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Heading Title</title></head><body>
        <h1>Heading Title That Loses</h1>
        <p>Only NCX matters here now today.</p>
        </body></html>
        """

        return makeZip(files: [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), false),
            ("OEBPS/content.opf", Data(opf.utf8), false),
            ("OEBPS/toc.ncx", Data(ncx.utf8), false),
            ("OEBPS/chapter1.xhtml", Data(chapter1.utf8), false),
            ("OEBPS/images/cover.png", coverBytes, false),
        ])
    }

    private func makeCrossChapterFootnoteFixture() -> Data {
        let container = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Endnotes Book</dc:title><dc:creator>Sam Annotator</dc:creator><dc:language>en</dc:language></metadata>
        <manifest>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        <item id="notes" href="endnotes.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/><itemref idref="notes"/></spine>
        </package>
        """
        let chapter1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Ignored</title></head><body>
        <h1>Real Heading</h1>
        <p>Body text here.<sup><a id="cite1" href="#fn9">9</a></sup> More text follows now.</p>
        </body></html>
        """
        let endnotes = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Endnotes</title></head><body>
        <section epub:type="endnotes"><ol><li id="fn9"><p>Endnote words here.<a epub:type="backlink" href="#cite1">↩</a></p></li></ol></section>
        </body></html>
        """
        return makeZip(files: [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), false),
            ("content.opf", Data(opf.utf8), false),
            ("chapter1.xhtml", Data(chapter1.utf8), false),
            ("endnotes.xhtml", Data(endnotes.utf8), false),
        ])
    }

    /// Spine: cover page (linear="no", carries text), then two linear
    /// chapters. Root-level OPF like the endnotes fixture (no nav/NCX,
    /// so titles fall back to in-document headings).
    private func makeNonLinearSpineFixture() -> Data {
        let container = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>NonLinear Book</dc:title><dc:creator>Sam Annotator</dc:creator><dc:language>en</dc:language></metadata>
        <manifest>
        <item id="cover" href="cover.xhtml" media-type="application/xhtml+xml"/>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        <item id="ch2" href="chapter2.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="cover" linear="no"/><itemref idref="ch1"/><itemref idref="ch2"/></spine>
        </package>
        """
        let cover = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Cover</title></head><body>
        <h1>Coverword Title Page</h1>
        <p>Coverword auxiliary text that is not part of the book proper.</p>
        </body></html>
        """
        let chapter1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Ignored</title></head><body>
        <h1>Opening Chapter</h1>
        <p>Opening chapter body text starts the book.</p>
        </body></html>
        """
        let chapter2 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Ignored</title></head><body>
        <h1>Closing Chapter</h1>
        <p>Closing chapter body text ends the book.</p>
        </body></html>
        """
        return makeZip(files: [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), false),
            ("content.opf", Data(opf.utf8), false),
            ("cover.xhtml", Data(cover.utf8), false),
            ("chapter1.xhtml", Data(chapter1.utf8), false),
            ("chapter2.xhtml", Data(chapter2.utf8), false),
        ])
    }

    /// Single spine file chunking three logical chapters behind nav
    /// fragments, with a Gutenberg boilerplate header block and a
    /// nested (depth-1) subtitle entry inside Chapter One.
    private func makeChunkedEPUB3Fixture() -> Data {
        let container = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="book-id">urn:uuid:chunked-1</dc:identifier><dc:title>Chunked Book</dc:title><dc:creator xmlns:opf="http://www.idpf.org/2007/opf" opf:role="aut">Ann Scribe</dc:creator><dc:language>en</dc:language></metadata>
        <manifest>
        <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        <item id="chunk" href="chunk.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="chunk"/></spine>
        </package>
        """
        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body>
        <nav epub:type="toc"><ol>
        <li><a href="chunk.xhtml#ch0">Title Page</a></li>
        <li><a href="chunk.xhtml#ch1">Chapter One</a><ol><li><a href="chunk.xhtml#ch1sub">A Subtitle</a></li></ol></li>
        <li><a href="chunk.xhtml#ch2">Chapter Two</a></li>
        </ol></nav>
        </body></html>
        """
        let chunk = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Chunked Book</title></head><body>
        <header id="pg-header"><p>Licensejunk boilerplate words</p></header>
        <h1 id="ch0">Title Page</h1>
        <p>Front matter words here.</p>
        <h1 id="ch1">Chapter One</h1>
        <h2 id="ch1sub">A Subtitle</h2>
        <p>Alpha beta gamma.<a epub:type="noteref" href="#fn1">[1]</a></p>
        <aside epub:type="footnote" id="fn1"><p>Footnote text here.<a epub:type="backlink" href="#ch1">↩</a></p></aside>
        <p>Delta epsilon.</p>
        <h1 id="ch2">Chapter Two</h1>
        <p>Zeta eta theta.</p>
        </body></html>
        """
        return makeZip(files: [
            ("mimetype", Data("application/epub+zip".utf8), false),
            ("META-INF/container.xml", Data(container.utf8), false),
            ("OEBPS/content.opf", Data(opf.utf8), false),
            ("OEBPS/nav.xhtml", Data(nav.utf8), false),
            ("OEBPS/chunk.xhtml", Data(chunk.utf8), false),
        ])
    }

    // MARK: - Zip writer (STORE, or DEFLATE via Compression raw stream)

    private func makeZip(files: [(name: String, data: Data, deflate: Bool)]) -> Data {
        var out: [UInt8] = []
        struct Central {
            var name: [UInt8]
            var method: UInt16
            var crc: UInt32
            var compressedSize: UInt32
            var uncompressedSize: UInt32
            var localOffset: UInt32
        }
        var centrals: [Central] = []

        func put16(_ value: UInt16) {
            out.append(UInt8(value & 0xFF))
            out.append(UInt8((value >> 8) & 0xFF))
        }
        func put32(_ value: UInt32) {
            for shift in [0, 8, 16, 24] { out.append(UInt8((value >> UInt32(shift)) & 0xFF)) }
        }

        for file in files {
            let nameBytes = [UInt8](file.name.utf8)
            let payloadBytes: [UInt8] = file.deflate ? deflateRaw(file.data) : [UInt8](file.data)
            let crc = crc32(file.data)
            let localOffset = UInt32(out.count)

            put32(0x0403_4B50) // local file header
            put16(20) // version needed
            put16(0x0800) // UTF-8 flag
            put16(file.deflate ? 8 : 0)
            put16(0) // mod time
            put16(0) // mod date
            put32(crc)
            put32(UInt32(payloadBytes.count))
            put32(UInt32(file.data.count))
            put16(UInt16(nameBytes.count))
            put16(0) // extra length
            out.append(contentsOf: nameBytes)
            out.append(contentsOf: payloadBytes)

            centrals.append(Central(
                name: nameBytes,
                method: file.deflate ? 8 : 0,
                crc: crc,
                compressedSize: UInt32(payloadBytes.count),
                uncompressedSize: UInt32(file.data.count),
                localOffset: localOffset))
        }

        let centralStart = UInt32(out.count)
        for central in centrals {
            put32(0x0201_4B50) // central directory signature
            put16(20) // made by
            put16(20) // needed
            put16(0x0800)
            put16(central.method)
            put16(0)
            put16(0)
            put32(central.crc)
            put32(central.compressedSize)
            put32(central.uncompressedSize)
            put16(UInt16(central.name.count))
            put16(0) // extra
            put16(0) // comment
            put16(0) // disk
            put16(0) // internal attrs
            put32(0) // external attrs
            put32(central.localOffset)
            out.append(contentsOf: central.name)
        }
        let centralSize = UInt32(out.count) - centralStart

        put32(0x0605_4B50) // end of central directory
        put16(0)
        put16(0)
        put16(UInt16(centrals.count))
        put16(UInt16(centrals.count))
        put32(centralSize)
        put32(centralStart)
        put16(0)
        return Data(out)
    }

    /// Raw DEFLATE (RFC 1951) via Compression's `COMPRESSION_ZLIB`, which
    /// Apple defines as exactly that format — the same payload ZIP
    /// method 8 carries.
    private func deflateRaw(_ data: Data) -> [UInt8] {
        let input = [UInt8](data)
        var output = [UInt8](repeating: 0, count: input.count + 1024 + input.count / 2)
        let written: Int = input.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                compression_encode_buffer(
                    dst.baseAddress!,
                    dst.count,
                    src.baseAddress!,
                    src.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        precondition(written > 0, "deflate encode failed")
        return Array(output[..<written])
    }

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ ((crc & 1) != 0 ? 0xEDB8_8320 : 0)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
