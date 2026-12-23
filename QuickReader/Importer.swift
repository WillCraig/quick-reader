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

    // MARK: Compact on-disk token form
    //
    // A synthesized `[[Token]]` cache is ~175 bytes/word in JSON (every
    // field name repeated per token): 38 MB and >1 s to encode for a
    // 215k-word novel. The packed form stores only what cannot be
    // re-derived from position — text, a flags bitfield (paragraph
    // start / heading / italic / bold / punctuation class) and the
    // character offset — at ~28 bytes/word. `chapterIndex` and
    // `tokenIndex` are positional (array coordinates) and are restored
    // on decode. Decoding accepts both forms, so caches written by
    // older builds keep loading (SPEC §9 caches are regenerable, but a
    // reader must never lose its place over a format upgrade).

    /// One token in packed form: `t` text, `f` flags, `o` offset.
    /// Flags: bit0 paragraphStart, bit1 heading, bit2 italic, bit3
    /// bold, bits4+ punctuation-class index (see `punctuationOrder`).
    struct PackedToken: Codable, Equatable, Sendable {
        var t: String
        var f: Int
        var o: Int
        private enum CodingKeys: String, CodingKey { case t, f, o }
    }

    static let punctuationOrder: [PunctuationClass] =
        [.none, .comma, .semicolonColon, .sentenceEnd, .paragraphEnd, .other]

    static func packedFlags(for token: Token) -> Int {
        var flags = punctuationOrder.firstIndex(of: token.punctuationClass).map { $0 << 4 } ?? 0
        if token.isParagraphStart { flags |= 1 }
        if token.isHeading { flags |= 2 }
        if token.isItalic { flags |= 4 }
        if token.isBold { flags |= 8 }
        return flags
    }

    static func unpack(_ packed: PackedToken, chapterIndex: Int, tokenIndex: Int) -> Token {
        let punctIndex = packed.f >> 4
        return Token(
            text: packed.t,
            chapterIndex: chapterIndex,
            tokenIndex: tokenIndex,
            characterOffset: packed.o,
            isParagraphStart: packed.f & 1 != 0,
            isHeading: packed.f & 2 != 0,
            isItalic: packed.f & 4 != 0,
            isBold: packed.f & 8 != 0,
            punctuationClass: punctuationOrder.indices.contains(punctIndex)
                ? punctuationOrder[punctIndex] : .none)
    }

    // Backcompatible decoding: pre-packed caches carry `chapters` as
    // full `[[Token]]`; pre-#19/#20/#21 caches lack the newest keys.
    private enum CodingKeys: String, CodingKey {
        case chapters, chaptersPacked, chapterTitles, footnotes, tableRefs, imagePlacements, verseBlocks
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let packed = try? c.decode([[PackedToken]].self, forKey: .chaptersPacked) {
            var decodedChapters: [[Token]] = []
            decodedChapters.reserveCapacity(packed.count)
            for (chapterIndex, chapter) in packed.enumerated() {
                var tokens: [Token] = []
                tokens.reserveCapacity(chapter.count)
                for (tokenIndex, token) in chapter.enumerated() {
                    tokens.append(Self.unpack(token, chapterIndex: chapterIndex, tokenIndex: tokenIndex))
                }
                decodedChapters.append(tokens)
            }
            chapters = decodedChapters
        } else {
            chapters = try c.decode([[Token]].self, forKey: .chapters)
        }
        chapterTitles = try c.decode([String].self, forKey: .chapterTitles)
        footnotes = try c.decodeIfPresent([FootnoteRef].self, forKey: .footnotes) ?? []
        tableRefs = try c.decodeIfPresent([TableMarker].self, forKey: .tableRefs) ?? []
        imagePlacements = try c.decodeIfPresent([ImagePlacementData].self, forKey: .imagePlacements) ?? []
        verseBlocks = try c.decodeIfPresent([VerseBlockData].self, forKey: .verseBlocks) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        var packed: [[PackedToken]] = []
        packed.reserveCapacity(chapters.count)
        for chapter in chapters {
            var packedChapter: [PackedToken] = []
            packedChapter.reserveCapacity(chapter.count)
            for token in chapter {
                packedChapter.append(PackedToken(
                    t: token.text, f: Self.packedFlags(for: token), o: token.characterOffset))
            }
            packed.append(packedChapter)
        }
        try c.encode(packed, forKey: .chaptersPacked)
        try c.encode(chapterTitles, forKey: .chapterTitles)
        try c.encode(footnotes, forKey: .footnotes)
        try c.encode(tableRefs, forKey: .tableRefs)
        try c.encode(imagePlacements, forKey: .imagePlacements)
        try c.encode(verseBlocks, forKey: .verseBlocks)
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
    /// Plain-language notes about anything skipped during parse (§12
    /// partial import: missing spine files, a damaged chapter, a missing
    /// cover…). Empty for a clean import. EPUB only today — PdfIngestion
    /// has no per-page warning path.
    public var warnings: [String] = []

    public var wordCount: Int { chapters.reduce(0) { $0 + $1.tokens.count } }
    /// Persisted full-text index file beside the token cache (#24, §9).
    /// Derived from `tokenCacheFileName`, never stored separately.
    public var searchIndexFileName: String {
        FullTextIndexStore.fileName(forTokenCacheFileName: tokenCacheFileName)
    }

    /// True when at least one chapter parsed but something was skipped
    /// (§12: offer "Import what parsed" instead of failing outright).
    public var isPartialImport: Bool { !warnings.isEmpty && !chapters.isEmpty }

    /// [a11y #36] Right-to-left book by EPUB language metadata (§12).
    /// Derived from `language`, never stored: import succeeds, the book
    /// opens in Full Page, and the import notice / Book Sheet say RSVP
    /// RTL is a later version. Deliberately NOT a `warnings` entry —
    /// warnings trigger the partial-import prompt, which RTL is not.
    public var isRTLLanguage: Bool { BookLanguagePolicy.isRTLLanguage(language) }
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

    /// Imports one EPUB/PDF/TXT/Markdown/HTML file URL (caller holds the security-scoped
    /// resource for URLs from fileImporter). Parses FIRST and writes the
    /// source file + token cache only after a successful parse (§12: a
    /// failed import must never leave half-written files behind); if a
    /// write itself fails, both files are removed again. With no
    /// `directory`, the source goes to the §9 location (iCloud Drive when
    /// iCloud is on, local otherwise — `BookFileStore`) and the cache
    /// always stays local; an explicit `directory` keeps the legacy
    /// both-files-there behavior.
    public func prepare(url: URL, directory: URL? = nil) throws -> PreparedBook {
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
        guard let canonicalExt = Self.canonicalExtension(ext: ext, data: data) else {
            throw ImporterError.unsupported("“\(fileName)” isn't a type Quick Reader can open. Supported: .epub, .pdf, .txt, .md/.markdown, and .html files.")
        }
        // Canonical source extension: rebuild() re-parses from this name.
        let sourceName = "\(id).\(canonicalExt)"

        // Parse FIRST (§12): nothing is written until parsing succeeds,
        // so a failed import never orphans a source file.
        let store = Self.resolveBookFileStore(directory: directory)
        let prepared = try Self.parseBook(
            data: data, ext: canonicalExt, fileName: fileName,
            hash: hash, sourceName: sourceName, cacheName: cacheName
        )
        do {
            try data.write(to: store.sourceDirectory.appendingPathComponent(sourceName), options: [.atomic])
            try writeCache(prepared.tokenCache(), name: cacheName, directory: store.cacheDirectory)
            // #24: no search index here — prepare returns as soon as the
            // cache is written (indexing a novel takes a noticeable
            // slice of a second). The caller schedules it after the
            // book is inserted via `scheduleSearchIndexPersist(for:)`.
        } catch {
            Self.removeFiles(sourceFileName: sourceName, tokenCacheFileName: nil, directory: store.sourceDirectory)
            Self.removeFiles(sourceFileName: nil, tokenCacheFileName: cacheName, directory: store.cacheDirectory)
            throw ImporterError.unreadable("“\(fileName)” was read but couldn't be saved into your library. \(error.localizedDescription)")
        }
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
            catch let error as EpubError {
                // EpubError messages already name the file and the problem
                // (§12) — pass through plainly, including DRM-locked
                // books; never rewrite into a generic "couldn't be opened".
                throw ImporterError.unreadable(error.message)
            } catch {
                throw ImporterError.unreadable(Self.plainMessage(for: error, fileName: fileName))
            }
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
                },
                warnings: book.warnings
            )
        case "pdf":
            let result: PdfIngestResult
            do { result = try PdfIngestor.ingest(pdf: data) }
            catch let error as PdfIngestionError {
                // Plain-language package message (incl. locked PDFs),
                // prefixed with the file name.
                throw ImporterError.unreadable("“\(fileName)” — \(error.plainLanguageMessage)")
            } catch {
                throw ImporterError.unreadable(Self.plainMessage(for: error, fileName: fileName))
            }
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
        case "txt", "md", "markdown", "html", "htm":
            // TXT/Markdown/HTML (SPEC §7.3, issue #48): EpubKit's
            // additive TextBookParser produces the same EpubBook
            // shape, so the PreparedBook mapping mirrors EPUB above.
            let textFormat: TextBookFormat = ext == "txt" ? .txt
                : (ext == "html" || ext == "htm") ? .html : .markdown
            let book: EpubBook
            do { book = try TextBookParser.parse(data: data, format: textFormat, fileName: fileName) }
            catch let error as TextBookError {
                throw ImporterError.unreadable(error.message)
            } catch let error as EpubError {
                throw ImporterError.unreadable(error.message)
            } catch {
                throw ImporterError.unreadable(Self.plainMessage(for: error, fileName: fileName))
            }
            let bookFormat: BookFormat = textFormat == .txt ? .txt
                : textFormat == .markdown ? .markdown : .html
            return PreparedBook(
                title: book.metadata.title.isEmpty ? fallbackTitle : book.metadata.title,
                author: book.metadata.author,
                language: book.metadata.language,
                seriesName: book.metadata.series,
                seriesIndex: book.metadata.seriesIndex.flatMap(Double.init),
                format: bookFormat, isOCR: false, isPdfPageMode: false, pdfPageCount: 0,
                ingestionDescription: book.warnings.first,
                chapters: book.chapters.map { PreparedChapter(title: $0.title, tokens: $0.tokens) },
                footnotes: book.footnotes,
                tableRefs: book.tableRefs.map { TokenCacheFile.TableMarker(chapterIndex: $0.chapterIndex, tokenIndex: $0.tokenIndex, rows: $0.rows, caption: $0.caption) },
                coverData: book.coverData,
                fileHash: hash, sourceFileName: sourceName, tokenCacheFileName: cacheName,
                verseBlocks: book.chapters.flatMap { chapter in
                    chapter.verseBlocks.map {
                        TokenCacheFile.VerseBlockData(chapterIndex: $0.chapterIndex, startTokenIndex: $0.startTokenIndex,
                                                      kind: $0.kind.rawValue,
                                                      lines: $0.lines.map { .init(start: $0.startToken, end: $0.endToken) })
                    }
                },
                warnings: book.warnings
            )
        default:
            throw ImporterError.unsupported("“\(fileName)” isn't a type Quick Reader can open. Supported: .epub, .pdf, .txt, .md/.markdown, and .html files.")
        }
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

    /// Resolves the canonical source extension for an import
    /// (SPEC §7.3/§7.4): `.epub`/`.pdf` extensions win outright;
    /// otherwise content is sniffed first (PDF magic, EPUB zip,
    /// then HTML/Markdown/text via `TextBookParser.sniffFormat`) so
    /// renamed files still import correctly — EPUB bytes under a
    /// `.txt` name stay EPUB. Text extensions keep their spelling
    /// (`md` vs `markdown`); `htm` canonicalises to `html`. Nil
    /// means no supported format matched.
    public static func canonicalExtension(ext: String, data: Data) -> String? {
        let lower = ext.lowercased()
        if lower == "epub" || lower == "pdf" { return lower }
        if sniffsAsPDF(data) { return "pdf" }
        if sniffsAsEPUB(data) { return "epub" }
        if let format = TextBookFormat.fromExtension(lower) {
            // Keep the arrived spelling for Markdown (md vs markdown);
            // htm canonicalises to html.
            switch format {
            case .markdown: return lower == "markdown" ? "markdown" : "md"
            case .txt: return "txt"
            case .html: return "html"
            }
        }
        return TextBookParser.sniffFormat(data: data)?.canonicalExtension
    }

    /// Removes a prepared book's source file + token cache + search
    /// index (#24). Called when the user cancels a duplicate or
    /// partial-import prompt, so declined imports don't litter the
    /// container (§7.4/§12).
    public func discard(_ prepared: PreparedBook, directory: URL = BookImporter.containerDirectory()) {
        Self.removeFiles(
            sourceFileName: prepared.sourceFileName,
            tokenCacheFileName: prepared.tokenCacheFileName,
            directory: directory
        )
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent(prepared.searchIndexFileName)
        )
    }

    public static func removeFiles(sourceFileName: String?, tokenCacheFileName: String?, directory: URL) {
        for name in [sourceFileName, tokenCacheFileName] {
            guard let name, !name.isEmpty else { continue }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Deletes container files (`*.epub`/`*.pdf`/`*.txt`/`*.md`/
    /// `*.markdown`/`*.html`/`*.htm` sources and `*.tokens.json`
    /// caches) not referenced by any live Book record.
    /// Sweeps up files orphaned by crashes or older cancelled imports;
    /// unrelated files in the container are left alone. Returns the
    /// removed file names, sorted.
    public static func purgeOrphanedFiles(referencedFileNames: Set<String>, directory: URL = BookImporter.containerDirectory()) -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        var removed: [String] = []
        for name in entries where !referencedFileNames.contains(name) {
            let lower = name.lowercased()
            guard lower.hasSuffix(".epub") || lower.hasSuffix(".pdf")
                || lower.hasSuffix(".txt") || lower.hasSuffix(".md")
                || lower.hasSuffix(".markdown") || lower.hasSuffix(".html")
                || lower.hasSuffix(".htm") || lower.hasSuffix(".tokens.json")
                || lower.hasSuffix(".searchindex.json") else { continue }
            if (try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))) != nil {
                removed.append(name)
            }
        }
        return removed.sorted()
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

    /// Fire-and-forget search-index build (§7.1 step 6): indexing a
    /// 200k-word novel takes a noticeable slice of a second, and the
    /// book is fully readable before it finishes — search falls back to
    /// the in-memory token stream until the persisted file appears.
    /// Callers schedule this after the book is safely in the library
    /// (never from `prepare` itself, so discarded imports can never
    /// resurrect an index file after `discard` has cleaned up).
    public static func scheduleSearchIndexPersist(
        for prepared: PreparedBook,
        directory: URL = BookImporter.containerDirectory()
    ) {
        Task.detached(priority: .utility) {
            try? await BookImporter().persistSearchIndex(for: prepared, directory: directory)
        }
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

    // MARK: - Persisted full-text index (#24, SPEC §7.1 step 6, §5, §9)

    /// Builds the inverted index from the prepared chapters and writes it
    /// beside the token cache. Runs on this actor (off the main thread)
    /// during import — one linear pass over tokens already in hand.
    /// Page-mode PDFs have no token stream yet, so nothing is written;
    /// search reports that honestly until OCR runs (§7.2).
    public func persistSearchIndex(for prepared: PreparedBook, directory: URL = BookImporter.containerDirectory()) throws {
        guard !prepared.isPdfPageMode, !prepared.chapters.isEmpty else { return }
        let index = FullTextIndex(tokenChapters: prepared.chapters.map(\.tokens))
        try FullTextIndexStore.save(index, tokenCount: prepared.wordCount,
                                    chapterCount: prepared.chapters.count,
                                    tokenCacheFileName: prepared.tokenCacheFileName, in: directory)
    }

    /// Loads the persisted index beside a token cache, or nil when it is
    /// missing/stale (the caller rebuilds from the token stream — §9).
    public static func loadSearchIndex(tokenCacheFileName: String?, directory: URL = BookImporter.containerDirectory()) -> FullTextIndex? {
        guard let tokenCacheFileName else { return nil }
        return FullTextIndexStore.loadIndex(tokenCacheFileName: tokenCacheFileName, in: directory)
    }

    /// The index file name that sits beside `tokenCacheFileName` (§9).
    public static func searchIndexFileName(forTokenCacheFileName name: String) -> String {
        FullTextIndexStore.fileName(forTokenCacheFileName: name)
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
/// should enter the import pipeline: EPUB/PDF/TXT/Markdown/HTML
/// files, by extension (renamed files are rescued by content
/// sniffing in `BookImporter.prepare`, SPEC §7.3/§7.4).
public enum ImportRouteURLs {
    public static let supportedExtensions: Set<String> = ["epub", "pdf", "txt", "md", "markdown", "html", "htm"]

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
