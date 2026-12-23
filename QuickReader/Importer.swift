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
    /// Plain-language notes about anything skipped during parse (§12
    /// partial import: missing spine files, a damaged chapter, a missing
    /// cover…). Empty for a clean import. EPUB only today — PdfIngestion
    /// has no per-page warning path.
    public var warnings: [String] = []

    public var wordCount: Int { chapters.reduce(0) { $0 + $1.tokens.count } }

    /// True when at least one chapter parsed but something was skipped
    /// (§12: offer "Import what parsed" instead of failing outright).
    public var isPartialImport: Bool { !warnings.isEmpty && !chapters.isEmpty }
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

    public static func containerDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("QuickReaderBooks", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Imports one EPUB/PDF file URL (caller holds the security-scoped
    /// resource for URLs from fileImporter). Parses FIRST and writes the
    /// source file + token cache only after a successful parse (§12: a
    /// failed import must never leave half-written files behind); if a
    /// write itself fails, both files are removed again.
    public func prepare(url: URL, directory: URL = BookImporter.containerDirectory()) throws -> PreparedBook {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let fileName = url.lastPathComponent
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw ImporterError.unreadable("“\(fileName)” couldn't be read. \(error.localizedDescription)") }
        guard !data.isEmpty else {
            throw ImporterError.unreadable("“\(fileName)” is empty, so it cannot be opened as a book.")
        }

        let hash = Self.fileHash(data: data)
        let id = UUID().uuidString
        let cacheName = "\(id).tokens.json"

        // Format by extension; sniff by content when the extension is
        // missing or foreign (Open-in/AirDrop files can arrive renamed).
        let ext = url.pathExtension.lowercased()
        let format: BookFormat
        if ext == "epub" {
            format = .epub
        } else if ext == "pdf" {
            format = .pdf
        } else if Self.sniffsAsPDF(data) {
            format = .pdf
        } else if Self.sniffsAsEPUB(data) {
            format = .epub
        } else {
            throw ImporterError.unsupported("“\(fileName)” isn't an EPUB or PDF Quick Reader can open. Supported: .epub and .pdf files.")
        }
        // Canonical source extension: rebuild() re-parses from this name.
        let sourceName = "\(id).\(format == .epub ? "epub" : "pdf")"

        let prepared: PreparedBook
        switch format {
        case .epub:
            let book: EpubBook
            do { book = try EpubParser.parse(data: data, fileName: fileName) }
            catch let error as EpubError {
                // EpubError messages already name the file and the problem
                // (§12) — pass through plainly, including future cases
                // (e.g. DRM-locked books); never rewrite into a generic
                // "couldn't be opened".
                throw ImporterError.unreadable(error.message)
            } catch {
                throw ImporterError.unreadable(Self.plainMessage(for: error, fileName: fileName))
            }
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
                tableRefs: book.tableRefs.map { TokenCacheFile.TableMarker(chapterIndex: $0.chapterIndex, tokenIndex: $0.tokenIndex) },
                coverData: book.coverData,
                fileHash: hash, sourceFileName: sourceName, tokenCacheFileName: cacheName,
                warnings: book.warnings
            )
        case .pdf:
            let result: PdfIngestResult
            do { result = try PdfIngestor.ingest(pdf: data) }
            catch let error as PdfIngestionError {
                // Plain-language package message (incl. future cases
                // like locked PDFs), prefixed with the file name.
                throw ImporterError.unreadable("“\(fileName)” — \(error.plainLanguageMessage)")
            } catch {
                throw ImporterError.unreadable(Self.plainMessage(for: error, fileName: fileName))
            }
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
        }

        // Parse succeeded — only now write files, cleaning up on failure
        // so a throw never orphans a source file without its cache (§12).
        do {
            try data.write(to: directory.appendingPathComponent(sourceName), options: [.atomic])
            try writeCache(prepared.tokenCache(), name: cacheName, directory: directory)
        } catch {
            Self.removeFiles(sourceFileName: sourceName, tokenCacheFileName: cacheName, directory: directory)
            throw ImporterError.unreadable("“\(fileName)” was read but couldn't be saved into your library. \(error.localizedDescription)")
        }
        return prepared
    }

    /// Catch-all error mapping (§12): pass a package error's
    /// plain-language description through untouched (adding the file
    /// name only if it is not already there) instead of rewriting it
    /// into a generic "couldn't be opened".
    private static func plainMessage(for error: Error, fileName: String) -> String {
        let message = error.localizedDescription
        return message.contains(fileName) ? message : "“\(fileName)” — \(message)"
    }

    private static func sniffsAsPDF(_ data: Data) -> Bool {
        data.starts(with: [0x25, 0x50, 0x44, 0x46, 0x2D]) // "%PDF-"
    }

    private static func sniffsAsEPUB(_ data: Data) -> Bool {
        data.starts(with: [0x50, 0x4B, 0x03, 0x04]) // zip local-file header
    }

    /// Removes a prepared book's source file + token cache. Called when
    /// the user cancels a duplicate or partial-import prompt, so declined
    /// imports don't litter the container (§7.4/§12).
    public func discard(_ prepared: PreparedBook, directory: URL = BookImporter.containerDirectory()) {
        Self.removeFiles(
            sourceFileName: prepared.sourceFileName,
            tokenCacheFileName: prepared.tokenCacheFileName,
            directory: directory
        )
    }

    public static func removeFiles(sourceFileName: String?, tokenCacheFileName: String?, directory: URL) {
        for name in [sourceFileName, tokenCacheFileName] {
            guard let name, !name.isEmpty else { continue }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Deletes container files (`*.epub`/`*.pdf` sources and
    /// `*.tokens.json` caches) not referenced by any live Book record.
    /// Sweeps up files orphaned by crashes or older cancelled imports;
    /// unrelated files in the container are left alone. Returns the
    /// removed file names, sorted.
    public static func purgeOrphanedFiles(referencedFileNames: Set<String>, directory: URL = BookImporter.containerDirectory()) -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        var removed: [String] = []
        for name in entries where !referencedFileNames.contains(name) {
            let lower = name.lowercased()
            guard lower.hasSuffix(".epub") || lower.hasSuffix(".pdf") || lower.hasSuffix(".tokens.json") else { continue }
            if (try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))) != nil {
                removed.append(name)
            }
        }
        return removed.sorted()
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

// MARK: - Batch duplicate planning (§7.4, issue #34)

/// Identity of one candidate file in a (possibly multi-file) import.
public struct ImportCandidateIdentity: Equatable, Sendable {
    public var fileHash: String?
    public var title: String
    public var author: String

    public init(fileHash: String?, title: String, author: String) {
        self.fileHash = fileHash
        self.title = title
        self.author = author
    }

    public init(prepared: PreparedBook) {
        self.init(fileHash: prepared.fileHash, title: prepared.title, author: prepared.author)
    }

    public var existingIdentity: ExistingBookIdentity {
        ExistingBookIdentity(hash: fileHash, title: title, author: author)
    }
}

/// The user's answer to one duplicate prompt (§7.4).
public enum DuplicateChoice: Equatable, Sendable {
    case replace
    case keepBoth
    case cancel
}

/// Pure sequential planner for batch imports. Holds the evolving list of
/// "books that exist" — seeded from the library, then updated by
/// `commit` as each file is imported, replaced, or cancelled — so a
/// candidate is always judged against everything imported before it in
/// the same batch, not just the library as it was at batch start. The
/// decision index refers to `existing` (which the caller keeps parallel
/// to its own Book array).
public struct ImportBatchPlanner: Equatable, Sendable {
    public private(set) var existing: [ExistingBookIdentity]

    public init(existing: [ExistingBookIdentity]) {
        self.existing = existing
    }

    public func decision(for candidate: ImportCandidateIdentity) -> DuplicateDecision {
        DuplicateDetector.decide(
            existing: existing,
            candidateHash: candidate.fileHash,
            candidateTitle: candidate.title,
            candidateAuthor: candidate.author
        )
    }

    /// Applies a prompt outcome (or a non-duplicate import) to the
    /// evolving list. `.cancel` registers nothing; `.replace` swaps the
    /// matched entry in place; `.keepBoth` and `.none` append.
    public mutating func commit(candidate: ImportCandidateIdentity, decision: DuplicateDecision, choice: DuplicateChoice) {
        switch decision {
        case .none:
            existing.append(candidate.existingIdentity)
        case .duplicate(let index, _):
            switch choice {
            case .replace:
                if existing.indices.contains(index) {
                    existing[index] = candidate.existingIdentity
                } else {
                    existing.append(candidate.existingIdentity)
                }
            case .keepBoth:
                existing.append(candidate.existingIdentity)
            case .cancel:
                break
            }
        }
    }

    public struct PlannedStep: Equatable, Sendable {
        public var candidate: ImportCandidateIdentity
        public var decision: DuplicateDecision
        /// The choice applied for this candidate (consulted only when
        /// `decision` is `.duplicate`).
        public var choice: DuplicateChoice
    }

    /// One-shot planning for a whole batch with pre-decided choices
    /// aligned by candidate index (missing choices default to
    /// `.keepBoth`). Pure; used by tests and available to callers that
    /// present one combined prompt.
    public static func plan(
        existing: [ExistingBookIdentity],
        candidates: [ImportCandidateIdentity],
        choices: [DuplicateChoice]
    ) -> [PlannedStep] {
        var planner = ImportBatchPlanner(existing: existing)
        var steps: [PlannedStep] = []
        steps.reserveCapacity(candidates.count)
        for (index, candidate) in candidates.enumerated() {
            let decision = planner.decision(for: candidate)
            let choice = index < choices.count ? choices[index] : .keepBoth
            steps.append(PlannedStep(candidate: candidate, decision: decision, choice: choice))
            planner.commit(candidate: candidate, decision: decision, choice: choice)
        }
        return steps
    }
}

// MARK: - Import route URL filtering (§7.4, issue #26)

/// Which incoming URLs (fileImporter, Open-in/OpenURL, drag-and-drop)
/// should enter the import pipeline: EPUB/PDF files, by extension.
public enum ImportRouteURLs {
    public static let supportedExtensions: Set<String> = ["epub", "pdf"]

    public static func isBookURL(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    /// Filters to book URLs, preserving order, dropping exact repeats
    /// of the same URL (a drop + open can reference the same file twice
    /// in one batch).
    public static func bookURLs(from urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { url in
            guard isBookURL(url) else { return false }
            return seen.insert(url.absoluteString).inserted
        }
    }
}
