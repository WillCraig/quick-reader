import Foundation

/// One generated §13 fixture-6 novel: the EPUB bytes plus the exact
/// expectations the tests assert against. Everything is deterministic —
/// no randomness, no clock, no real book text (SPEC §13/issue #7:
/// legally clean fixtures only).
struct SyntheticNovel {
    var data: Data
    /// Total tokens EpubKit must produce: body words + heading words.
    /// Footnote definition words and footnote markers are NOT counted.
    var expectedWordCount: Int
    var expectedChapterCount: Int
    var knownSentenceText: String
    var knownSentenceChapterIndex: Int
    /// tokenIndex of the known sentence's first token in its chapter.
    var knownSentenceTokenIndex: Int
    var footnoteCount: Int
    /// Distinctive words that appear ONLY inside footnote definitions.
    var footnoteMarkerWords: [String]
}

/// Builds a 520-"page" synthetic novel EPUB entirely in code (the
/// EpubKitTests in-code zip pattern): 26 chapters × 20 pages × 2
/// paragraphs × 5 sentences × 10 words, one footnote per chapter, a
/// cover image and a per-chapter diagram image. "Pages" are a generation
/// grouping — EPUB has no page term — sized so the whole book carries
/// ~52k tokens, a sixth of a real novel, keeping debug-build import
/// times inside the §7.1 budget discussion honestly.
enum SyntheticNovelBuilder {
    static let chapterCount = 26
    static let pagesPerChapter = 20
    static let paragraphsPerPage = 2
    static let sentencesPerParagraph = 5
    static let wordsPerSentence = 10

    static let knownSentenceText =
        "The violet comet crossed the quiet harbor beneath silver morning rain."
    static let knownSentenceChapterIndex = 0
    /// Heading "Chapter 1" occupies tokens 0–1 of chapter 0.
    static let knownSentenceTokenIndex = 2

    static let footnoteMarkerWords = ["footnoteonly", "zanzibar"]

    private static let vocabulary = [
        "the", "river", "runs", "past", "green", "fields", "under", "pale",
        "morning", "light", "while", "small", "birds", "cross", "wide", "sky",
        "and", "distant", "hills", "hold", "their", "quiet", "shadow", "slow",
    ]

    static func make() -> SyntheticNovel {
        var wordCursor = 0
        func nextWord() -> String {
            defer { wordCursor += 1 }
            return vocabulary[wordCursor % vocabulary.count]
        }
        func generatedSentence() -> String {
            var words = (0..<wordsPerSentence).map { _ in nextWord() }
            words[words.count - 1] += "."
            return words.joined(separator: " ")
        }

        var expectedWordCount = 0
        var files: [(name: String, data: Data)] = []

        let container = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"

        var manifestItems = """
        <item id="cover-img" href="images/cover.png" media-type="image/png" properties="cover-image"/>
        <item id="diagram-img" href="images/diagram.png" media-type="image/png"/>
        <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
        """
        var spineRefs = ""
        var navLinks = ""
        for chapter in 1...chapterCount {
            manifestItems += "\n<item id=\"ch\(chapter)\" href=\"chapter\(chapter).xhtml\" media-type=\"application/xhtml+xml\"/>"
            spineRefs += "<itemref idref=\"ch\(chapter)\"/>"
            navLinks += "<li><a href=\"chapter\(chapter).xhtml\">Chapter \(chapter)</a></li>"
        }

        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
        <dc:identifier id="book-id">urn:uuid:synthetic-novel</dc:identifier>
        <dc:title>Synthetic Novel</dc:title>
        <dc:creator opf:role="aut">Generated Fixture</dc:creator>
        <dc:language>en</dc:language>
        <meta name="cover" content="cover-img"/>
        </metadata>
        <manifest>
        \(manifestItems)
        </manifest>
        <spine>\(spineRefs)</spine>
        </package>
        """

        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body>
        <nav epub:type="toc"><ol>\(navLinks)</ol></nav>
        </body></html>
        """

        var chapterFiles: [(name: String, data: Data)] = []
        for chapter in 1...chapterCount {
            var body = "<h1>Chapter \(chapter)</h1>\n"
            expectedWordCount += 2 // "Chapter" + number

            for page in 1...pagesPerChapter {
                for paragraph in 1...paragraphsPerPage {
                    var sentences: [String] = []
                    for sentenceIndex in 0..<sentencesPerParagraph {
                        if chapter == 1, page == 1, paragraph == 1, sentenceIndex == 0 {
                            sentences.append(knownSentenceText)
                        } else {
                            sentences.append(generatedSentence())
                        }
                    }
                    let paragraphText = sentences.joined(separator: " ")
                    expectedWordCount += paragraphText.split(separator: " ").count

                    let isChapterLastParagraph =
                        page == pagesPerChapter && paragraph == paragraphsPerPage
                    let marker = isChapterLastParagraph
                        ? "<a epub:type=\"noteref\" id=\"ref-c\(chapter)\" href=\"#fn-c\(chapter)\">[\(chapter)]</a>"
                        : ""
                    body += "<p>\(paragraphText)\(marker)</p>\n"

                    if page == 1 && paragraph == 1 {
                        body += "<img src=\"images/diagram.png\"/>\n"
                    }
                }
            }

            // Footnote definition: excluded from the stream (SPEC §7.1
            // step 4). Its marker words must never appear as tokens, and
            // its words are never added to expectedWordCount.
            body += "<aside epub:type=\"footnote\" id=\"fn-c\(chapter)\">"
                + "<p>Footnoteonly zanzibar oranges mark note \(chapter)."
                + "<a epub:type=\"backlink\" href=\"#ref-c\(chapter)\">\u{21A9}</a></p></aside>\n"

            let xhtml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                + "<html xmlns=\"http://www.w3.org/1999/xhtml\" xmlns:epub=\"http://www.idpf.org/2007/ops\">"
                + "<head><title>Chapter \(chapter)</title></head><body>\n"
                + body
                + "</body></html>\n"
            chapterFiles.append(("OEBPS/chapter\(chapter).xhtml", Data(xhtml.utf8)))
        }

        let coverBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])
        let diagramBytes = Data([0x89, 0x50, 0x4E, 0x47, 5, 6, 7, 8])

        files.append(("mimetype", Data("application/epub+zip".utf8)))
        files.append(("META-INF/container.xml", Data(container.utf8)))
        files.append(("OEBPS/content.opf", Data(opf.utf8)))
        files.append(("OEBPS/nav.xhtml", Data(nav.utf8)))
        files.append(contentsOf: chapterFiles)
        files.append(("OEBPS/images/cover.png", coverBytes))
        files.append(("OEBPS/images/diagram.png", diagramBytes))

        return SyntheticNovel(
            data: makeZip(files: files),
            expectedWordCount: expectedWordCount,
            expectedChapterCount: chapterCount,
            knownSentenceText: knownSentenceText,
            knownSentenceChapterIndex: knownSentenceChapterIndex,
            knownSentenceTokenIndex: knownSentenceTokenIndex,
            footnoteCount: chapterCount,
            footnoteMarkerWords: footnoteMarkerWords
        )
    }

    // MARK: - STORE zip writer (same in-code pattern as EpubKitTests)

    private static func makeZip(files: [(name: String, data: Data)]) -> Data {
        var out: [UInt8] = []
        struct Central {
            var name: [UInt8]
            var crc: UInt32
            var size: UInt32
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
            let payloadBytes = [UInt8](file.data)
            let crc = crc32(file.data)
            let localOffset = UInt32(out.count)

            put32(0x0403_4B50)
            put16(20)
            put16(0x0800)
            put16(0) // STORE
            put16(0)
            put16(0)
            put32(crc)
            put32(UInt32(payloadBytes.count))
            put32(UInt32(file.data.count))
            put16(UInt16(nameBytes.count))
            put16(0)
            out.append(contentsOf: nameBytes)
            out.append(contentsOf: payloadBytes)

            centrals.append(Central(
                name: nameBytes, crc: crc,
                size: UInt32(file.data.count), localOffset: localOffset))
        }

        let centralStart = UInt32(out.count)
        for central in centrals {
            put32(0x0201_4B50)
            put16(20)
            put16(20)
            put16(0x0800)
            put16(0)
            put16(0)
            put16(0)
            put32(central.crc)
            put32(central.size)
            put32(central.size)
            put16(UInt16(central.name.count))
            put16(0)
            put16(0)
            put16(0)
            put16(0)
            put32(0)
            put32(central.localOffset)
            out.append(contentsOf: central.name)
        }
        let centralSize = UInt32(out.count) - centralStart

        put32(0x0605_4B50)
        put16(0)
        put16(0)
        put16(UInt16(centrals.count))
        put16(UInt16(centrals.count))
        put32(centralSize)
        put32(centralStart)
        put16(0)
        return Data(out)
    }

    private static func crc32(_ data: Data) -> UInt32 {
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
