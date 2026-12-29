import Foundation
import XCTest

@testable import EpubKit

/// Issue #155: generated fixtures for EpubKit cases that previously had
/// no dedicated test — malformed XHTML chapters, cross-file chapter
/// continuation, `EpubBookPath` resolution, ZIP64 rejection, and
/// multiple `<nav>` elements with no `epub:type="toc"`. Every archive
/// is assembled in code at test time; no real book bytes are used.
final class EpubKitFixtureGapTests: XCTestCase {

    // MARK: - Malformed XHTML chapter (partial import)

    /// A spine chapter that is not well-formed XML is skipped with a
    /// warning; neighbouring readable chapters still import.
    func testMalformedXHTMLChapterIsSkippedWithWarning() throws {
        let book = try EpubParser.parse(
            data: makeTwoChapterEPUB(
                chapter1: wellFormedChapter(title: "Readable Opening", body: "Alpha beta gamma."),
                chapter2: malformedChapterXHTML),
            fileName: "malformed-chapter.epub")

        XCTAssertEqual(book.chapters.count, 1)
        XCTAssertEqual(book.chapters[0].title, "Readable Opening")
        XCTAssertEqual(book.chapters[0].tokens.map(\.text), ["Readable", "Opening", "Alpha", "beta", "gamma."])
        XCTAssertTrue(
            book.warnings.contains(where: { $0.contains("chapter2.xhtml") && $0.contains("could not be read") }),
            "expected a warning naming the malformed chapter, got \(book.warnings)")
        XCTAssertFalse(
            book.chapters[0].tokens.map(\.text).joined(separator: " ").contains("Broken"),
            "malformed chapter text must not leak into the surviving chapter")
    }

    /// When every spine chapter is malformed, import fails closed
    /// rather than returning an empty book.
    func testOnlyMalformedXHTMLChapterThrowsNoChaptersParsed() {
        let epub = makeTwoChapterEPUB(
            chapter1: malformedChapterXHTML,
            chapter2: malformedChapterXHTML,
            includeSecondChapter: false)
        XCTAssertThrowsError(try EpubParser.parse(data: epub, fileName: "all-malformed.epub")) { error in
            guard let epubError = error as? EpubError, case .noChaptersParsed = epubError else {
                return XCTFail("expected noChaptersParsed, got \(error)")
            }
        }
    }

    // MARK: - Cross-file continuation merge

    /// Gutenberg-style chunking can split one logical chapter across
    /// two spine files. Tokens before the next file's first TOC cut
    /// belong to the previous chapter, with chapter-relative indices.
    func testCrossFileContinuationMergesIntoPreviousChapter() throws {
        let book = try EpubParser.parse(
            data: makeCrossFileContinuationEPUB(),
            fileName: "cross-file.epub")

        XCTAssertEqual(book.chapters.count, 2)
        XCTAssertEqual(book.chapters.map(\.title), ["Chapter One", "Chapter Two"])
        XCTAssertEqual(book.chapters[0].href, "OEBPS/part1.xhtml")
        XCTAssertEqual(book.chapters[1].href, "OEBPS/part2.xhtml")

        let chapterOne = book.chapters[0].tokens.map(\.text)
        XCTAssertEqual(
            chapterOne,
            ["Chapter", "One", "Alpha", "beta", "gamma.", "Delta", "epsilon", "zeta."])
        XCTAssertEqual(
            book.chapters[1].tokens.map(\.text),
            ["Chapter", "Two", "Eta", "theta", "iota."])

        // Positions stay chapter-relative after the file-boundary merge.
        XCTAssertEqual(book.chapters[0].tokens.map(\.chapterIndex), Array(repeating: 0, count: 8))
        XCTAssertEqual(book.chapters[0].tokens.map(\.tokenIndex), Array(0..<8))
        XCTAssertEqual(book.chapters[1].tokens[0].tokenIndex, 0)
        XCTAssertEqual(book.chapters[0].tokens[5].text, "Delta")
        XCTAssertEqual(book.chapters[0].tokens[5].characterOffset, book.chapters[0].text.distance(
            from: book.chapters[0].text.startIndex,
            to: try XCTUnwrap(book.chapters[0].text.range(of: "Delta")).lowerBound))

        XCTAssertEqual(book.toc.map(\.chapterIndex), [0, 1])
        XCTAssertFalse(book.chapters[1].text.contains("Delta"), book.chapters[1].text)
    }

    // MARK: - EpubBookPath

    func testEpubBookPathDirectoryResolveCandidatesAndFragments() {
        XCTAssertEqual(EpubBookPath.directory(of: "OEBPS/content.opf"), "OEBPS")
        XCTAssertEqual(EpubBookPath.directory(of: "OEBPS/text/ch.xhtml"), "OEBPS/text")
        XCTAssertEqual(EpubBookPath.directory(of: "content.opf"), "")

        XCTAssertEqual(
            EpubBookPath.resolve(baseDir: "OEBPS", href: "chapter1.xhtml"),
            "OEBPS/chapter1.xhtml")
        XCTAssertEqual(
            EpubBookPath.resolve(baseDir: "OEBPS/text", href: "../images/cover.png"),
            "OEBPS/images/cover.png")
        XCTAssertEqual(
            EpubBookPath.resolve(baseDir: "OEBPS", href: "./chapter1.xhtml#frag"),
            "OEBPS/chapter1.xhtml")
        XCTAssertEqual(
            EpubBookPath.resolve(baseDir: "OEBPS", href: "chapter1.xhtml?cache=1"),
            "OEBPS/chapter1.xhtml")
        XCTAssertEqual(
            EpubBookPath.resolve(baseDir: "", href: "/OEBPS/chapter1.xhtml"),
            "OEBPS/chapter1.xhtml")
        XCTAssertEqual(
            EpubBookPath.resolve(baseDir: "OEBPS", href: "chapter%201.xhtml"),
            "OEBPS/chapter 1.xhtml")

        XCTAssertEqual(
            EpubBookPath.candidateEntryNames(for: "OEBPS/chapter 1.xhtml"),
            ["OEBPS/chapter 1.xhtml", "OEBPS/chapter%201.xhtml"])
        XCTAssertEqual(
            EpubBookPath.candidateEntryNames(for: "OEBPS/chapter%201.xhtml"),
            ["OEBPS/chapter%201.xhtml", "OEBPS/chapter 1.xhtml", "OEBPS/chapter%25201.xhtml"])

        let plain = EpubBookPath.splitFragment("chapter1.xhtml#top")
        XCTAssertEqual(plain.file, "chapter1.xhtml")
        XCTAssertEqual(plain.fragment, "top")
        let encoded = EpubBookPath.splitFragment("chapter%201.xhtml#a%20b")
        XCTAssertEqual(encoded.file, "chapter 1.xhtml")
        // File part is percent-decoded; the fragment is kept as written.
        XCTAssertEqual(encoded.fragment, "a%20b")
        let emptyFragment = EpubBookPath.splitFragment("chapter1.xhtml#")
        XCTAssertEqual(emptyFragment.file, "chapter1.xhtml")
        XCTAssertNil(emptyFragment.fragment)
        let noFragment = EpubBookPath.splitFragment("chapter1.xhtml")
        XCTAssertEqual(noFragment.file, "chapter1.xhtml")
        XCTAssertNil(noFragment.fragment)
    }

    /// Manifest hrefs that are percent-encoded or `..`-relative still
    /// resolve onto the literal zip entry names.
    func testEncodedAndParentRelativeManifestHrefsResolve() throws {
        let encoded = try EpubParser.parse(
            data: makePathFixtureEPUB(
                chapterHref: "chapter%201.xhtml",
                chapterEntryName: "OEBPS/chapter 1.xhtml"),
            fileName: "encoded-href.epub")
        XCTAssertEqual(encoded.chapters.count, 1)
        XCTAssertEqual(encoded.chapters[0].href, "OEBPS/chapter 1.xhtml")
        XCTAssertTrue(encoded.chapters[0].tokens.map(\.text).contains("Pathword"))

        let parentRelative = try EpubParser.parse(
            data: makePathFixtureEPUB(
                chapterHref: "../Text/chapter1.xhtml",
                chapterEntryName: "Text/chapter1.xhtml"),
            fileName: "parent-href.epub")
        XCTAssertEqual(parentRelative.chapters.count, 1)
        XCTAssertEqual(parentRelative.chapters[0].href, "Text/chapter1.xhtml")
        XCTAssertTrue(parentRelative.chapters[0].tokens.map(\.text).contains("Pathword"))

        let archive = try ZipArchive(
            data: makeStoreZip(files: [("OEBPS/chapter 1.xhtml", Data("payload".utf8))]),
            fileName: "paths.zip")
        XCTAssertEqual(try archive.data(forBookPath: "OEBPS/chapter%201.xhtml"), Data("payload".utf8))
        XCTAssertTrue(archive.containsBookPath("OEBPS/chapter 1.xhtml"))
    }

    // MARK: - ZIP64 errors

    func testZIP64EndOfCentralDirectorySentinelsAreRejected() {
        let zip = makeStoreZip(files: [("plain.txt", Data("hello".utf8))])

        // entriesOnDisk must match totalEntries or the multi-disk guard
        // fires before the ZIP64 sentinel check.
        assertUnsupportedZIP64(patchEOCD(zip) { bytes, eocd in
            writeUInt16(&bytes, at: eocd + 8, value: 0xFFFF)
            writeUInt16(&bytes, at: eocd + 10, value: 0xFFFF)
        })
        assertUnsupportedZIP64(patchEOCD(zip) { bytes, eocd in
            writeUInt32(&bytes, at: eocd + 12, value: 0xFFFF_FFFF)
        })
        assertUnsupportedZIP64(patchEOCD(zip) { bytes, eocd in
            writeUInt32(&bytes, at: eocd + 16, value: 0xFFFF_FFFF)
        })
    }

    func testZIP64CentralDirectoryEntrySizesAreRejected() {
        let zip = makeStoreZip(files: [("plain.txt", Data("hello".utf8))])

        assertUnsupportedZIP64(patchCentral(zip) { bytes, central in
            writeUInt32(&bytes, at: central + 20, value: 0xFFFF_FFFF)
        })
        assertUnsupportedZIP64(patchCentral(zip) { bytes, central in
            writeUInt32(&bytes, at: central + 24, value: 0xFFFF_FFFF)
        })
        assertUnsupportedZIP64(patchCentral(zip) { bytes, central in
            writeUInt32(&bytes, at: central + 42, value: 0xFFFF_FFFF)
        })
    }

    func testZIP64EPUBThrowsUnsupportedZipFeature() {
        let zip64 = patchEOCD(makeMinimalReadableEPUB()) { bytes, eocd in
            writeUInt16(&bytes, at: eocd + 8, value: 0xFFFF)
            writeUInt16(&bytes, at: eocd + 10, value: 0xFFFF)
        }
        XCTAssertThrowsError(try EpubParser.parse(data: zip64, fileName: "zip64.epub")) { error in
            guard let epubError = error as? EpubError,
                  case .unsupportedZipFeature(let file, let feature) = epubError else {
                return XCTFail("expected unsupportedZipFeature, got \(error)")
            }
            XCTAssertEqual(file, "zip64.epub")
            XCTAssertTrue(feature.contains("ZIP64"), feature)
            XCTAssertTrue(epubError.message.contains("zip64.epub"), epubError.message)
        }
    }

    // MARK: - Multiple <nav>s

    /// With several `<nav>`s and none marked `epub:type="toc"`, the
    /// first nav is the table of contents.
    func testMultipleNavsWithoutTocTypeUseFirstNav() throws {
        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body>
        <nav epub:type="landmarks"><ol><li><a href="chapter1.xhtml">Landmarks Only</a></li></ol></nav>
        <nav epub:type="page-list"><ol><li><a href="chapter1.xhtml">Page List</a></li><li><a href="chapter2.xhtml">Page Two</a></li></ol></nav>
        </body></html>
        """
        let book = try EpubParser.parse(
            data: makeNavEPUB(nav: nav),
            fileName: "multi-nav-no-toc.epub")

        XCTAssertEqual(book.toc.map(\.title), ["Landmarks Only"])
        XCTAssertEqual(book.chapters.map(\.title), ["Landmarks Only", "Chapter Two Heading"])
    }

    /// A later `epub:type="toc"` nav wins even when earlier navs exist.
    func testMultipleNavsPreferLaterTocNav() throws {
        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body>
        <nav epub:type="landmarks"><ol><li><a href="chapter1.xhtml">Landmarks Only</a></li></ol></nav>
        <nav epub:type="page-list"><ol><li><a href="chapter2.xhtml">Page Two</a></li></ol></nav>
        <nav epub:type="toc"><ol><li><a href="chapter1.xhtml">Toc One</a></li><li><a href="chapter2.xhtml">Toc Two</a></li></ol></nav>
        </body></html>
        """
        let book = try EpubParser.parse(
            data: makeNavEPUB(nav: nav),
            fileName: "multi-nav-later-toc.epub")

        XCTAssertEqual(book.toc.map(\.title), ["Toc One", "Toc Two"])
        XCTAssertEqual(book.chapters.map(\.title), ["Toc One", "Toc Two"])
    }

    /// Absurd colspan in an XHTML chapter table is clamped instead of
    /// expanding a billion cells (#255).
    func testAbsurdColspanInXHTMLChapterIsClamped() throws {
        let chapter = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Huge Table</title></head><body>
        <h1>Huge Table</h1>
        <p>Before the table.</p>
        <table><tr><td colspan="1000000000">cell</td><td>second</td></tr></table>
        <p>After the table.</p>
        </body></html>
        """
        let book = try EpubParser.parse(
            data: makeTwoChapterEPUB(
                chapter1: chapter,
                chapter2: wellFormedChapter(title: "Second", body: "Second chapter words.")),
            fileName: "colspan.epub")
        let row = try XCTUnwrap(book.tableRefs.first?.rows.first)
        XCTAssertEqual(row.count, HTMLTextParser.maximumExpandedColumns + 1)
        XCTAssertTrue(book.chapters.flatMap(\.tokens).map(\.text).contains("After"))
    }

    // MARK: - Fixture construction

    private var malformedChapterXHTML: String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Broken</title></head><body>
        <p>Broken chapter words that never close
        """
    }

    private func wellFormedChapter(title: String, body: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>\(title)</title></head><body>
        <h1>\(title)</h1>
        <p>\(body)</p>
        </body></html>
        """
    }

    private func makeTwoChapterEPUB(
        chapter1: String,
        chapter2: String,
        includeSecondChapter: Bool = true
    ) -> Data {
        let container = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let secondItem = includeSecondChapter
            ? "<item id=\"ch2\" href=\"chapter2.xhtml\" media-type=\"application/xhtml+xml\"/>"
            : ""
        let secondRef = includeSecondChapter ? "<itemref idref=\"ch2\"/>" : ""
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Malformed Book</dc:title><dc:language>en</dc:language></metadata>
        <manifest>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        \(secondItem)
        </manifest>
        <spine><itemref idref="ch1"/>\(secondRef)</spine>
        </package>
        """
        var files: [(name: String, data: Data)] = [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(container.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/chapter1.xhtml", Data(chapter1.utf8)),
        ]
        if includeSecondChapter {
            files.append(("OEBPS/chapter2.xhtml", Data(chapter2.utf8)))
        }
        return makeStoreZip(files: files)
    }

    private func makeCrossFileContinuationEPUB() -> Data {
        let container = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Cross File Book</dc:title><dc:language>en</dc:language></metadata>
        <manifest>
        <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        <item id="p1" href="part1.xhtml" media-type="application/xhtml+xml"/>
        <item id="p2" href="part2.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="p1"/><itemref idref="p2"/></spine>
        </package>
        """
        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body>
        <nav epub:type="toc"><ol>
        <li><a href="part1.xhtml#ch1">Chapter One</a></li>
        <li><a href="part2.xhtml#ch2">Chapter Two</a></li>
        </ol></nav>
        </body></html>
        """
        let part1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Part One</title></head><body>
        <h1 id="ch1">Chapter One</h1>
        <p>Alpha beta gamma.</p>
        </body></html>
        """
        let part2 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Part Two</title></head><body>
        <p>Delta epsilon zeta.</p>
        <h1 id="ch2">Chapter Two</h1>
        <p>Eta theta iota.</p>
        </body></html>
        """
        return makeStoreZip(files: [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(container.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/nav.xhtml", Data(nav.utf8)),
            ("OEBPS/part1.xhtml", Data(part1.utf8)),
            ("OEBPS/part2.xhtml", Data(part2.utf8)),
        ])
    }

    private func makePathFixtureEPUB(chapterHref: String, chapterEntryName: String) -> Data {
        let container = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Path Book</dc:title><dc:language>en</dc:language></metadata>
        <manifest>
        <item id="ch1" href="\(chapterHref)" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let chapter = wellFormedChapter(title: "Path Chapter", body: "Pathword stays readable.")
        return makeStoreZip(files: [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(container.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            (chapterEntryName, Data(chapter.utf8)),
        ])
    }

    private func makeNavEPUB(nav: String) -> Data {
        let container = "<?xml version=\"1.0\"?><container xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Nav Book</dc:title><dc:language>en</dc:language></metadata>
        <manifest>
        <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        <item id="ch2" href="chapter2.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/><itemref idref="ch2"/></spine>
        </package>
        """
        return makeStoreZip(files: [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(container.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/nav.xhtml", Data(nav.utf8)),
            ("OEBPS/chapter1.xhtml", Data(wellFormedChapter(title: "Chapter One Heading", body: "First chapter body.").utf8)),
            ("OEBPS/chapter2.xhtml", Data(wellFormedChapter(title: "Chapter Two Heading", body: "Second chapter body.").utf8)),
        ])
    }

    private func makeMinimalReadableEPUB() -> Data {
        makeTwoChapterEPUB(
            chapter1: wellFormedChapter(title: "Only Chapter", body: "Readable words here."),
            chapter2: "",
            includeSecondChapter: false)
    }

    private func assertUnsupportedZIP64(_ data: Data, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try ZipArchive(data: data, fileName: "zip64.zip"), file: file, line: line) { error in
            guard let epubError = error as? EpubError,
                  case .unsupportedZipFeature(_, let feature) = epubError,
                  feature.contains("ZIP64") else {
                return XCTFail("expected ZIP64 unsupportedZipFeature, got \(error)", file: file, line: line)
            }
        }
    }

    private func patchEOCD(_ zip: Data, mutate: (inout [UInt8], Int) -> Void) -> Data {
        var bytes = [UInt8](zip)
        let eocd = bytes.count - 22
        mutate(&bytes, eocd)
        return Data(bytes)
    }

    private func patchCentral(_ zip: Data, mutate: (inout [UInt8], Int) -> Void) -> Data {
        var bytes = [UInt8](zip)
        let signature: [UInt8] = [0x50, 0x4B, 0x01, 0x02]
        var central: Int?
        for i in 0...(bytes.count - 4) where Array(bytes[i..<(i + 4)]) == signature {
            central = i
        }
        mutate(&bytes, central!)
        return Data(bytes)
    }

    private func writeUInt16(_ bytes: inout [UInt8], at offset: Int, value: UInt16) {
        bytes[offset] = UInt8(value & 0xFF)
        bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    private func writeUInt32(_ bytes: inout [UInt8], at offset: Int, value: UInt32) {
        for (index, shift) in [0, 8, 16, 24].enumerated() {
            bytes[offset + index] = UInt8((value >> UInt32(shift)) & 0xFF)
        }
    }

    /// STORE-only zip writer, same shape as the other EpubKit fixtures.
    private func makeStoreZip(files: [(name: String, data: Data)]) -> Data {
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
}
