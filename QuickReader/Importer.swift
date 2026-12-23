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

public struct TokenCacheFile: Codable, Sendable {
    public var chapters: [[Token]]
    public var chapterTitles: [String]
    public var footnotes: [FootnoteRef]
    /// (chapterIndex, tokenIndex) insertion points — tables render as
    /// "Table — view" markers in Full Page, skipped in RSVP (§5).
    public var tableRefs: [TableMarker]

    public struct TableMarker: Codable, Equatable, Sendable {
        public var chapterIndex: Int
        public var tokenIndex: Int
    }

    public init(chapters: [[Token]], chapterTitles: [String], footnotes: [FootnoteRef] = [], tableRefs: [TableMarker] = []) {
        self.chapters = chapters
        self.chapterTitles = chapterTitles
        self.footnotes = footnotes
        self.tableRefs = tableRefs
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

    public var wordCount: Int { chapters.reduce(0) { $0 + $1.tokens.count } }
    public func tokenCache() -> TokenCacheFile {
        TokenCacheFile(
            chapters: chapters.map(\.tokens),
            chapterTitles: chapters.map(\.title),
            footnotes: footnotes,
            tableRefs: tableRefs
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

    /// Legacy local directory (Application Support/QuickReaderBooks).
    /// Unchanged since before #33, so existing installs find every source
    /// and cache exactly where they were left. Token caches live here
    /// forever (§9: regenerable, never synced); see `BookFileStore`.
    public static func containerDirectory() -> URL {
        BookFileStore.localDirectory()
    }

    /// Where token caches go (§9: always local). Same directory as
    /// `containerDirectory()` — kept as a named seam so the split between
    /// synced sources and local caches is explicit at call sites.
    public static func cacheDirectory() -> URL {
        containerDirectory()
    }

    /// Where NEW source files go: the iCloud Drive container when iCloud
    /// is on (§9), else the local directory. Existing sources are found
    /// across both locations by `BookFileStore.existingSourceURL`.
    public static func sourceDirectory(isLocalOnlyForBook: Bool = false) -> URL {
        BookFileStore.makeDefault(isLocalOnlyForBook: isLocalOnlyForBook).sourceDirectory
    }

    /// Explicit-directory callers (tests, previews) keep the legacy
    /// both-files-in-one-directory behavior; nil resolves the §9 split
    /// (source per policy, cache always local).
    static func resolveBookFileStore(directory: URL?) -> BookFileStore {
        if let directory {
            return BookFileStore(
                localDirectory: directory,
                iCloudDirectory: nil,
                iCloudEnabled: false,
                isLocalOnlyForBook: true
            )
        }
        return BookFileStore.makeDefault()
    }

    /// Imports one EPUB/PDF file URL (caller holds the security-scoped
    /// resource for URLs from fileImporter). Writes source + token cache.
    /// With no `directory`, the source goes to the §9 location (iCloud
    /// Drive when iCloud is on, local otherwise — `BookFileStore`) and the
    /// cache always stays local; an explicit `directory` keeps the legacy
    /// both-files-there behavior.
    public func prepare(url: URL, directory: URL? = nil) throws -> PreparedBook {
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
        let store = Self.resolveBookFileStore(directory: directory)
        try data.write(to: store.sourceDirectory.appendingPathComponent(sourceName), options: [.atomic])

        let prepared = try Self.parseBook(
            data: data, ext: ext, fileName: url.lastPathComponent,
            hash: hash, sourceName: sourceName, cacheName: cacheName
        )
        try writeCache(prepared.tokenCache(), name: cacheName, directory: store.cacheDirectory)
        return prepared
    }

    /// Parses already-read source bytes without writing any source file —
    /// the shared core of `prepare` (new import) and `rebuild` (cache
    /// regeneration from the canonical stored source, §9).
    private static func parseBook(
        data: Data, ext: String, fileName: String,
        hash: String, sourceName: String, cacheName: String
    ) throws -> PreparedBook {
        let fallbackTitle = (fileName as NSString).deletingPathExtension
        switch ext {
        case "epub":
            let book: EpubBook
            do { book = try EpubParser.parse(data: data, fileName: fileName) }
            catch { throw ImporterError.unreadable("“\(fileName)” couldn't be opened as an EPUB. \(error.localizedDescription)") }
            return PreparedBook(
                title: book.metadata.title.isEmpty ? fallbackTitle : book.metadata.title,
                author: book.metadata.author,
                language: book.metadata.language,
                seriesName: book.metadata.series,
                seriesIndex: book.metadata.seriesIndex.flatMap(Double.init),
                format: .epub, isOCR: false, isPdfPageMode: false, pdfPageCount: 0,
                ingestionDescription: book.warnings.first,
                chapters: book.chapters.map { PreparedChapter(title: $0.title, tokens: $0.tokens) },
                footnotes: book.footnotes,
                tableRefs: book.tableRefs.map { TokenCacheFile.TableMarker(chapterIndex: $0.chapterIndex, tokenIndex: $0.tokenIndex) },
                coverData: book.coverData,
                fileHash: hash, sourceFileName: sourceName, tokenCacheFileName: cacheName
            )
        case "pdf":
            let result: PdfIngestResult
            do { result = try PdfIngestor.ingest(pdf: data) }
            catch { throw ImporterError.unreadable("“\(fileName)” couldn't be opened as a PDF. \(error.localizedDescription)") }
            switch result {
            case .reflow(let r):
                return Self.prepared(fromReflow: r, hash: hash, sourceName: sourceName, cacheName: cacheName,
                                     fallbackTitle: fallbackTitle)
            case .pageMode(let r):
                return PreparedBook(
                    title: fallbackTitle, author: "",
                    language: nil, seriesName: nil, seriesIndex: nil,
                    format: .pdf, isOCR: false, isPdfPageMode: true, pdfPageCount: r.pageCount,
                    ingestionDescription: r.bookSheetDescription,
                    chapters: [], footnotes: [], tableRefs: [], coverData: nil,
                    fileHash: hash, sourceFileName: sourceName, tokenCacheFileName: cacheName
                )
            }
        default:
            // Also try sniffing by content when the extension lies.
            throw ImporterError.unsupported("“\(fileName)” isn't an EPUB or PDF Quick Reader can open. Supported: .epub and .pdf files.")
        }
    }

    /// §7.2 Path B → "Make readable": Vision OCR, only ever called from an
    /// explicit user tap. Rewrites the token cache in place; source kept.
    public func makeReadable(sourceFileName: String, directory: URL? = nil) async throws -> PreparedBook {
        let store = Self.resolveBookFileStore(directory: directory)
        let sourceURL = try await Self.downloadedSourceURL(
            sourceFileName: sourceFileName, store: store
        )
        let data: Data
        do { data = try Data(contentsOf: sourceURL) }
        catch { throw ImporterError.unreadable("“\(sourceFileName)” couldn't be read. \(error.localizedDescription)") }
        let result = try await PdfIngestor.makeReadable(pdf: data)
        var prepared = Self.prepared(fromReflow: result, hash: Self.fileHash(data: data),
                                     sourceName: sourceFileName, cacheName: UUID().uuidString + ".tokens.json",
                                     fallbackTitle: sourceURL.deletingPathExtension().lastPathComponent)
        prepared.isOCR = true
        try writeCache(prepared.tokenCache(), name: prepared.tokenCacheFileName, directory: store.cacheDirectory)
        return prepared
    }

    /// Rebuilds a token cache from the stored source file (§9: caches are
    /// regenerable, the source is canonical). Used when a cache file is
    /// missing on this device — e.g. the book record synced from the other
    /// device but its cache (by design) did not. The source is located
    /// across local/iCloud locations and downloaded on demand if it
    /// arrived as a placeholder; the returned `PreparedBook` keeps the
    /// ORIGINAL `sourceFileName` (no duplicate source is written) with a
    /// fresh cache name, and the cache lands in the local directory.
    /// Also opportunistically copies a legacy local-only source into the
    /// iCloud Drive container when policy says it belongs there
    /// (copy-never-delete; see `BookFileStore.migrateSourceIfNeeded`).
    public func rebuild(sourceFileName: String, directory: URL? = nil) async throws -> PreparedBook {
        let store = Self.resolveBookFileStore(directory: directory)
        let sourceURL = try await Self.downloadedSourceURL(
            sourceFileName: sourceFileName, store: store
        )
        _ = store.migrateSourceIfNeeded(forFileName: sourceFileName)
        let data: Data
        do { data = try Data(contentsOf: sourceURL) }
        catch { throw ImporterError.unreadable("“\(sourceFileName)” couldn't be read. \(error.localizedDescription)") }
        let ext = (sourceFileName as NSString).pathExtension.lowercased()
        let prepared = try Self.parseBook(
            data: data, ext: ext, fileName: sourceFileName,
            hash: Self.fileHash(data: data), sourceName: sourceFileName,
            cacheName: UUID().uuidString + ".tokens.json"
        )
        try writeCache(prepared.tokenCache(), name: prepared.tokenCacheFileName, directory: store.cacheDirectory)
        return prepared
    }

    /// Finds the source across locations and waits (bounded) for an
    /// iCloud placeholder to download. Throws plain-language errors for
    /// the missing / still-downloading states instead of letting callers
    /// try to parse a placeholder file.
    private static func downloadedSourceURL(
        sourceFileName: String, store: BookFileStore
    ) async throws -> URL {
        guard let sourceURL = store.existingSourceURL(forFileName: sourceFileName) else {
            throw ImporterError.unreadable("This book's file isn't on this device yet. It may still be arriving from iCloud — please try again in a moment.")
        }
        let state = await store.ensureDownloaded(at: sourceURL)
        guard state == .downloaded else {
            throw ImporterError.unreadable("“\(sourceFileName)” is in iCloud but hasn't finished downloading to this device yet — check your connection and try again.")
        }
        return sourceURL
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

/// Token-cache file IO (SPEC §9). Caches are local-only and regenerable:
/// with no explicit `directory` they resolve through
/// `BookFileStore.cacheDirectory` (the legacy local container), never the
/// ubiquity container, so a cache read/miss can never depend on iCloud.
public enum TokenCacheStore {
    public static func load(fileName: String?, directory: URL? = nil) -> TokenCacheFile? {
        guard let fileName else { return nil }
        let url = (directory ?? BookImporter.cacheDirectory()).appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let decoded = try? JSONDecoder().decode(TokenCacheFile.self, from: data) { return decoded }
        // Legacy plain [[Token]] caches.
        if let chapters = try? JSONDecoder().decode([[Token]].self, from: data) {
            return TokenCacheFile(chapters: chapters, chapterTitles: chapters.enumerated().map { "Chapter \($0.offset + 1)" })
        }
        return nil
    }

    public static func save(_ cache: TokenCacheFile, fileName: String, directory: URL? = nil) {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: (directory ?? BookImporter.cacheDirectory()).appendingPathComponent(fileName), options: [.atomic])
    }

    private static func store(for book: Book) -> BookFileStore {
        BookFileStore.makeDefault(
            isLocalOnlyForBook: BookLocalOnlyStore.isLocalOnly(bookID: book.id)
        )
    }

    /// Resolves a book's source file across local/iCloud locations (§9):
    /// the existing file wins (real URL even for an iCloud placeholder —
    /// a download is kicked off so a following read can succeed);
    /// otherwise the preferred write location, as before. Honors the §11
    /// per-book local-only registry for this book.
    public static func sourceURL(for book: Book) -> URL? {
        guard let name = book.sourceFileName else { return nil }
        let store = store(for: book)
        if let existing = store.existingSourceURL(forFileName: name) {
            _ = store.startDownloadingIfNeeded(at: existing)
            return existing
        }
        return store.sourceURL(forFileName: name)
    }

    /// The book's source IF present on this device in any location (real
    /// file, or an iCloud placeholder whose real URL is returned), else
    /// nil. Presence seam for the Reader load path (issue #33 steering):
    /// load-fail + source present → `BookImporter.rebuild`; load-fail +
    /// source absent → the "isn't on this device yet" plain-language state.
    public static func existingSourceURL(for book: Book) -> URL? {
        guard let name = book.sourceFileName else { return nil }
        return store(for: book).existingSourceURL(forFileName: name)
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
