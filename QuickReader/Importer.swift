import CryptoKit
import Foundation
import SwiftData
@preconcurrency import EpubKit
@preconcurrency import PdfIngestion
import RsvpEngine

// Import glue (SPEC §7.1 EPUB, §7.2 PDF both paths, §7.4 duplicates, §9 storage).
// The actor does all heavy work off the main thread and writes two files into
// the app container: the original source (so caches can be rebuilt, §9) and
// the regenerable token cache JSON ([[Token]] per chapter, plus footnotes /
// table markers the Full Page reader needs, §5).

public struct TokenCacheFile: Codable, Equatable, Sendable {
    public var chapters: [[Token]]
    public var chapterTitles: [String]
    public var footnotes: [FootnoteRef]
    /// (chapterIndex, tokenIndex) insertion points — tables render as
    /// real grids in Full Page, skipped in RSVP (§5, issue #20).
    public var tableRefs: [TableMarker]
    /// Placed chapter images with bytes (issue #19, additive).
    public var imagePlacements: [ImagePlacementData]
    /// Detected poetry/code blocks with line token ranges (issue #21, additive).
    public var verseBlocks: [VerseBlockData]

    public struct TableMarker: Codable, Equatable, Sendable {
        public var chapterIndex: Int
        public var tokenIndex: Int
        /// Grid rows (issue #20); empty in pre-#20 caches.
        public var rows: [[String]]
        public var caption: String?

        public init(chapterIndex: Int, tokenIndex: Int, rows: [[String]] = [], caption: String? = nil) {
            self.chapterIndex = chapterIndex
            self.tokenIndex = tokenIndex
            self.rows = rows
            self.caption = caption
        }

        private enum CodingKeys: String, CodingKey { case chapterIndex, tokenIndex, rows, caption }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            chapterIndex = try c.decode(Int.self, forKey: .chapterIndex)
            tokenIndex = try c.decode(Int.self, forKey: .tokenIndex)
            rows = try c.decodeIfPresent([[String]].self, forKey: .rows) ?? []
            caption = try c.decodeIfPresent(String.self, forKey: .caption)
        }
    }

    /// One placed chapter image + its bytes (issue #19). `data` is nil
    /// when the EPUB entry was unreadable — Full Page then shows the
    /// alt caption placeholder instead of breaking layout.
    public struct ImagePlacementData: Codable, Equatable, Sendable {
        public var chapterIndex: Int
        public var tokenIndex: Int
        public var href: String
        public var altText: String?
        public var data: Data?

        public init(chapterIndex: Int, tokenIndex: Int, href: String, altText: String? = nil, data: Data? = nil) {
            self.chapterIndex = chapterIndex
            self.tokenIndex = tokenIndex
            self.href = href
            self.altText = altText
            self.data = data
        }
    }

    /// One detected poetry/code block (issue #21): preserved lines as
    /// token ranges within the chapter stream.
    public struct VerseBlockData: Codable, Equatable, Sendable {
        public struct LineSpan: Codable, Equatable, Sendable {
            public var start: Int
            public var end: Int
            public init(start: Int, end: Int) { self.start = start; self.end = end }
        }

        public var chapterIndex: Int
        public var startTokenIndex: Int
        /// `"verse"` or `"code"` (EpubKit `VerseKind` raw value).
        public var kind: String
        public var lines: [LineSpan]

        public init(chapterIndex: Int, startTokenIndex: Int, kind: String, lines: [LineSpan]) {
            self.chapterIndex = chapterIndex
            self.startTokenIndex = startTokenIndex
            self.kind = kind
            self.lines = lines
        }
    }

    public init(chapters: [[Token]], chapterTitles: [String], footnotes: [FootnoteRef] = [], tableRefs: [TableMarker] = [], imagePlacements: [ImagePlacementData] = [], verseBlocks: [VerseBlockData] = []) {
        self.chapters = chapters
        self.chapterTitles = chapterTitles
        self.footnotes = footnotes
        self.tableRefs = tableRefs
        self.imagePlacements = imagePlacements
        self.verseBlocks = verseBlocks
    }

    // Backcompatible decoding: pre-#19/#20/#21 caches lack the new keys.
    private enum CodingKeys: String, CodingKey {
        case chapters, chapterTitles, footnotes, tableRefs, imagePlacements, verseBlocks
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        chapters = try c.decode([[Token]].self, forKey: .chapters)
        chapterTitles = try c.decode([String].self, forKey: .chapterTitles)
        footnotes = try c.decodeIfPresent([FootnoteRef].self, forKey: .footnotes) ?? []
        tableRefs = try c.decodeIfPresent([TableMarker].self, forKey: .tableRefs) ?? []
        imagePlacements = try c.decodeIfPresent([ImagePlacementData].self, forKey: .imagePlacements) ?? []
        verseBlocks = try c.decodeIfPresent([VerseBlockData].self, forKey: .verseBlocks) ?? []
    }
}

public struct PreparedChapter: Sendable {
    public var title: String
    public var tokens: [Token]
}

public struct PreparedBook: Sendable {
    public var title: String
    public var author: String
    public var language: String?
    public var seriesName: String?
    public var seriesIndex: Double?
    public var format: BookFormat
    public var isOCR: Bool
    public var isPdfPageMode: Bool
    public var pdfPageCount: Int
    public var ingestionDescription: String?
    public var chapters: [PreparedChapter]
    public var footnotes: [FootnoteRef]
    public var tableRefs: [TokenCacheFile.TableMarker]
    public var coverData: Data?
    public var fileHash: String
    public var sourceFileName: String
    public var tokenCacheFileName: String
    /// Full Page assets (issues #19/#21, additive; PDF paths leave empty).
    public var imagePlacements: [TokenCacheFile.ImagePlacementData] = []
    public var verseBlocks: [TokenCacheFile.VerseBlockData] = []

    public var wordCount: Int { chapters.reduce(0) { $0 + $1.tokens.count } }
    public func tokenCache() -> TokenCacheFile {
        TokenCacheFile(
            chapters: chapters.map(\.tokens),
            chapterTitles: chapters.map(\.title),
            footnotes: footnotes,
            tableRefs: tableRefs,
            imagePlacements: imagePlacements,
            verseBlocks: verseBlocks
        )
    }
}

public enum ImporterError: LocalizedError, Sendable {
    case unreadable(String)
    case unsupported(String)
    public var errorDescription: String? {
        switch self {
        case .unreadable(let m): return m
        case .unsupported(let m): return m
        }
    }
}

/// Background importer actor (§15: ingestion as background actors).
public actor BookImporter {
    public init() {}

    public static func fileHash(data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func containerDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("QuickReaderBooks", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Imports one EPUB/PDF file URL (caller holds the security-scoped
    /// resource for URLs from fileImporter). Writes source + token cache.
    public func prepare(url: URL, directory: URL = BookImporter.containerDirectory()) throws -> PreparedBook {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw ImporterError.unreadable("“\(url.lastPathComponent)” couldn't be read. \(error.localizedDescription)") }

        let ext = url.pathExtension.lowercased()
        let hash = Self.fileHash(data: data)
        let id = UUID().uuidString
        let sourceName = "\(id).\(ext.isEmpty ? "book" : ext)"
        let cacheName = "\(id).tokens.json"
        try data.write(to: directory.appendingPathComponent(sourceName), options: [.atomic])

        let prepared: PreparedBook
        switch ext {
        case "epub":
            let book: EpubBook
            do { book = try EpubParser.parse(data: data, fileName: url.lastPathComponent) }
            catch { throw ImporterError.unreadable("“\(url.lastPathComponent)” couldn't be opened as an EPUB. \(error.localizedDescription)") }
            prepared = PreparedBook(
                title: book.metadata.title.isEmpty ? url.deletingPathExtension().lastPathComponent : book.metadata.title,
                author: book.metadata.author,
                language: book.metadata.language,
                seriesName: book.metadata.series,
                seriesIndex: book.metadata.seriesIndex.flatMap(Double.init),
                format: .epub, isOCR: false, isPdfPageMode: false, pdfPageCount: 0,
                ingestionDescription: book.warnings.first,
                chapters: book.chapters.map { PreparedChapter(title: $0.title, tokens: $0.tokens) },
                footnotes: book.footnotes,
                tableRefs: book.tableRefs.map { TokenCacheFile.TableMarker(chapterIndex: $0.chapterIndex, tokenIndex: $0.tokenIndex, rows: $0.rows, caption: $0.caption) },
                coverData: book.coverData,
                fileHash: hash, sourceFileName: sourceName, tokenCacheFileName: cacheName,
                imagePlacements: book.chapters.flatMap { chapter in
                    chapter.imagePlacements.map {
                        TokenCacheFile.ImagePlacementData(chapterIndex: $0.chapterIndex, tokenIndex: $0.tokenIndex,
                                                          href: $0.href, altText: $0.altText,
                                                          data: book.imageDataByHref[$0.href])
                    }
                },
                verseBlocks: book.chapters.flatMap { chapter in
                    chapter.verseBlocks.map {
                        TokenCacheFile.VerseBlockData(chapterIndex: $0.chapterIndex, startTokenIndex: $0.startTokenIndex,
                                                      kind: $0.kind.rawValue,
                                                      lines: $0.lines.map { .init(start: $0.startToken, end: $0.endToken) })
                    }
                }
            )
        case "pdf":
            let result: PdfIngestResult
            do { result = try PdfIngestor.ingest(pdf: data) }
            catch { throw ImporterError.unreadable("“\(url.lastPathComponent)” couldn't be opened as a PDF. \(error.localizedDescription)") }
            switch result {
            case .reflow(let r):
                prepared = Self.prepared(fromReflow: r, hash: hash, sourceName: sourceName, cacheName: cacheName,
                                         fallbackTitle: url.deletingPathExtension().lastPathComponent)
            case .pageMode(let r):
                prepared = PreparedBook(
                    title: url.deletingPathExtension().lastPathComponent, author: "",
                    language: nil, seriesName: nil, seriesIndex: nil,
                    format: .pdf, isOCR: false, isPdfPageMode: true, pdfPageCount: r.pageCount,
                    ingestionDescription: r.bookSheetDescription,
                    chapters: [], footnotes: [], tableRefs: [], coverData: nil,
                    fileHash: hash, sourceFileName: sourceName, tokenCacheFileName: cacheName
                )
            }
        default:
            // Also try sniffing by content when the extension lies.
            throw ImporterError.unsupported("“\(url.lastPathComponent)” isn't an EPUB or PDF Quick Reader can open. Supported: .epub and .pdf files.")
        }
        try writeCache(prepared.tokenCache(), name: cacheName, directory: directory)
        return prepared
    }

    /// §7.2 Path B → "Make readable": Vision OCR, only ever called from an
    /// explicit user tap. Rewrites the token cache in place; source kept.
    public func makeReadable(sourceFileName: String, directory: URL = BookImporter.containerDirectory()) async throws -> PreparedBook {
        let sourceURL = directory.appendingPathComponent(sourceFileName)
        let data = try Data(contentsOf: sourceURL)
        let result = try await PdfIngestor.makeReadable(pdf: data)
        var prepared = Self.prepared(fromReflow: result, hash: Self.fileHash(data: data),
                                     sourceName: sourceFileName, cacheName: UUID().uuidString + ".tokens.json",
                                     fallbackTitle: sourceURL.deletingPathExtension().lastPathComponent)
        prepared.isOCR = true
        try writeCache(prepared.tokenCache(), name: prepared.tokenCacheFileName, directory: directory)
        return prepared
    }

    /// Rebuilds a token cache from the stored source file (§9: caches are
    /// regenerable). Used when a cache file is missing on this device.
    public func rebuild(sourceFileName: String, directory: URL = BookImporter.containerDirectory()) throws -> PreparedBook {
        let ext = (sourceFileName as NSString).pathExtension.lowercased()
        let url = directory.appendingPathComponent(sourceFileName)
        return try prepare(url: url, directory: directory)
    }

    private func writeCache(_ cache: TokenCacheFile, name: String, directory: URL) throws {
        let data = try JSONEncoder().encode(cache)
        try data.write(to: directory.appendingPathComponent(name), options: [.atomic])
    }

    private static func prepared(fromReflow r: PdfReflowResult, hash: String, sourceName: String, cacheName: String, fallbackTitle: String) -> PreparedBook {
        var chapters: [PreparedChapter] = []
        if !r.chapters.isEmpty {
            for info in r.chapters {
                chapters.append(PreparedChapter(
                    title: info.title ?? "Chapter \(info.index + 1)",
                    tokens: r.tokens(inChapter: info.index)
                ))
            }
        } else if !r.tokens.isEmpty {
            chapters = [PreparedChapter(title: fallbackTitle, tokens: r.tokens)]
        }
        // Title: PDFKit outline rarely carries doc title; keep file title.
        return PreparedBook(
            title: fallbackTitle, author: "", language: nil, seriesName: nil, seriesIndex: nil,
            format: .pdf, isOCR: r.isOCR, isPdfPageMode: false, pdfPageCount: r.classification.pageCount,
            ingestionDescription: r.bookSheetDescription,
            chapters: chapters, footnotes: r.footnotes,
            tableRefs: [], coverData: nil,
            fileHash: hash, sourceFileName: sourceName, tokenCacheFileName: cacheName
        )
    }
}

/// Token-cache file IO (SPEC §9).
public enum TokenCacheStore {
    public static func load(fileName: String?, directory: URL = BookImporter.containerDirectory()) -> TokenCacheFile? {
        guard let fileName else { return nil }
        let url = directory.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let decoded = try? JSONDecoder().decode(TokenCacheFile.self, from: data) { return decoded }
        // Legacy plain [[Token]] caches.
        if let chapters = try? JSONDecoder().decode([[Token]].self, from: data) {
            return TokenCacheFile(chapters: chapters, chapterTitles: chapters.enumerated().map { "Chapter \($0.offset + 1)" })
        }
        return nil
    }

    public static func save(_ cache: TokenCacheFile, fileName: String, directory: URL = BookImporter.containerDirectory()) {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: directory.appendingPathComponent(fileName), options: [.atomic])
    }

    public static func sourceURL(for book: Book) -> URL? {
        guard let name = book.sourceFileName else { return nil }
        return BookImporter.containerDirectory().appendingPathComponent(name)
    }
}

/// Inserts a prepared import into SwiftData (main-actor; §7.4 replace keeps
/// the reading place when the new stream has the same shape).
@MainActor
public enum BookInserter {
    @discardableResult
    public static func insert(_ prepared: PreparedBook, into context: ModelContext, replacing existing: Book? = nil) -> Book {
        var preservedPosition: BookPosition?
        if let existing {
            let oldWords = existing.wordCount
            if oldWords == prepared.wordCount && existing.chapterCount == prepared.chapters.count {
                preservedPosition = existing.bookPosition
            }
            context.delete(existing)
        }
        let book = Book(
            title: prepared.title, author: prepared.author, format: prepared.format,
            shelf: .wantToRead
        )
        book.language = prepared.language
        book.seriesName = prepared.seriesName
        book.seriesIndex = prepared.seriesIndex
        book.isOCR = prepared.isOCR
        book.isPdfPageMode = prepared.isPdfPageMode
        book.pdfPageCount = prepared.pdfPageCount
        book.ingestionDescription = prepared.ingestionDescription
        book.wordCount = prepared.wordCount
        book.chapterCount = prepared.chapters.count
        book.sourceFileName = prepared.sourceFileName
        book.tokenCacheFileName = prepared.tokenCacheFileName
        book.coverData = prepared.coverData
        book.fileHash = prepared.fileHash
        book.chapters = prepared.chapters.enumerated().map {
            ChapterInfoRecord(chapterIndex: $0.offset, title: $0.element.title, tokenCount: $0.element.tokens.count)
        }
        if !prepared.isPdfPageMode {
            book.position = PositionRecord(
                chapterIndex: preservedPosition?.chapterIndex ?? 0,
                tokenIndex: preservedPosition?.tokenIndex ?? 0
            )
            book.shelf = preservedPosition != nil ? .currentlyReading : .wantToRead
        }
        context.insert(book)
        try? context.save()
        return book
    }
}
