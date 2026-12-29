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
    ///
    /// #124: `data` stays in memory for Full Page, but new cache JSON
    /// omits it. Bytes go to sidecar files beside the cache so every
    /// open does not inflate and decode a base64 payload. Decode still
    /// accepts the old base64 `data` field so existing books open.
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

        private enum CodingKeys: String, CodingKey {
            case chapterIndex, tokenIndex, href, altText, data
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            chapterIndex = try c.decode(Int.self, forKey: .chapterIndex)
            tokenIndex = try c.decode(Int.self, forKey: .tokenIndex)
            href = try c.decode(String.self, forKey: .href)
            altText = try c.decodeIfPresent(String.self, forKey: .altText)
            data = try c.decodeIfPresent(Data.self, forKey: .data)
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(chapterIndex, forKey: .chapterIndex)
            try c.encode(tokenIndex, forKey: .tokenIndex)
            try c.encode(href, forKey: .href)
            try c.encodeIfPresent(altText, forKey: .altText)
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
        hexString(SHA256.hash(data: data))
    }

    /// Lowercase hex of a SHA-256 digest in one 64-byte buffer (#124).
    /// The previous `map { String(format:) }.joined()` path allocated a
    /// string per digest byte.
    private static func hexString(_ digest: SHA256.Digest) -> String {
        let digits: [UInt8] = [
            0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
            0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66,
        ]
        var buffer = [UInt8](repeating: 0, count: SHA256.byteCount * 2)
        var offset = 0
        for byte in digest {
            buffer[offset] = digits[Int(byte >> 4)]
            buffer[offset + 1] = digits[Int(byte & 0x0f)]
            offset += 2
        }
        return String(decoding: buffer, as: UTF8.self)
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
    ///
    /// #94: with no explicit `directory`, removal goes through the same
    /// default `BookFileStore` that `prepare` wrote through — the source
    /// is removed from every location it searches (iCloud Drive when sync
    /// wrote it there, local otherwise, plus any iCloud placeholder) and
    /// the cache/index from the local cache directory. The previous
    /// signature defaulted to the local container only, orphaning the
    /// iCloud source of every cancelled import. An explicit `directory`
    /// keeps the legacy both-files-there behavior (tests) and additionally
    /// sweeps the default locations; prepared file names are per-import
    /// UUIDs, so the extra sweep can never remove a live book's file.
    public func discard(_ prepared: PreparedBook, directory: URL? = nil) {
        if let directory {
            Self.removeFiles(
                sourceFileName: prepared.sourceFileName,
                tokenCacheFileName: prepared.tokenCacheFileName,
                directory: directory
            )
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(prepared.searchIndexFileName)
            )
        }
        Self.removeFromDefaultLocations(prepared: prepared)
    }

    /// #94: removes a prepared book's files from the default store's
    /// locations — source (and its iCloud placeholder) from every
    /// source-search directory, cache + search index from the cache
    /// directory.
    private static func removeFromDefaultLocations(prepared: PreparedBook) {
        let store = BookFileStore.makeDefault()
        Self.removeSourceFile(named: prepared.sourceFileName, store: store)
        Self.removeTokenCacheFiles(
            tokenCacheFileName: prepared.tokenCacheFileName,
            directory: store.cacheDirectory
        )
    }

    /// Removes one source file (and its ubiquity placeholder, when
    /// present) from every location `store` searches.
    public static func removeSourceFile(named fileName: String?, store: BookFileStore) {
        guard let fileName, !fileName.isEmpty else { return }
        for directory in store.sourceSearchDirectories {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(fileName))
        }
        if let iCloudDirectory = store.iCloudDirectory {
            try? FileManager.default.removeItem(
                at: store.placeholderURL(forFileName: fileName, in: iCloudDirectory)
            )
        }
    }

    /// Removes a token cache and its derived search index (#96: called
    /// with the *previous* cache name after a successful rebuild, so
    /// rebuilds no longer orphan the old pair on disk).
    public static func removeTokenCacheFiles(
        tokenCacheFileName: String?,
        directory: URL = BookImporter.cacheDirectory()
    ) {
        guard let tokenCacheFileName, !tokenCacheFileName.isEmpty else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(tokenCacheFileName))
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent(searchIndexFileName(forTokenCacheFileName: tokenCacheFileName))
        )
        TokenCacheStore.removeImageSidecars(forTokenCacheFileName: tokenCacheFileName, directory: directory)
    }

    public static func removeFiles(sourceFileName: String?, tokenCacheFileName: String?, directory: URL) {
        for name in [sourceFileName, tokenCacheFileName] {
            guard let name, !name.isEmpty else { continue }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            if name.lowercased().hasSuffix(".tokens.json") {
                TokenCacheStore.removeImageSidecars(forTokenCacheFileName: name, directory: directory)
            }
        }
    }

    /// Deletes container files (`*.epub`/`*.pdf`/`*.txt`/`*.md`/
    /// `*.markdown`/`*.html`/`*.htm` sources and `*.tokens.json`
    /// caches) not referenced by any live Book record.
    /// Sweeps up files orphaned by crashes or older cancelled imports;
    /// unrelated files in the container are left alone. Returns the
    /// removed file names, sorted.
    public static func purgeOrphanedFiles(referencedFileNames: Set<String>, directory: URL = BookImporter.containerDirectory()) -> [String] {
        purgeOrphanedFiles(referencedFileNames: referencedFileNames, directories: [directory])
    }

    /// #94: multi-location form — sweeps every directory given (the
    /// caller passes the default store's local *and* iCloud locations,
    /// so orphaned iCloud sources are collected too). ICloud
    /// placeholders (`.<name>.icloud`) count as their real file name:
    /// removed when that name is unreferenced, and reported under the
    /// real name. Returns the removed file names, sorted and deduped.
    public static func purgeOrphanedFiles(referencedFileNames: Set<String>, directories: [URL]) -> [String] {
        var seenDirectories = Set<String>()
        var removed = Set<String>()
        for directory in directories where seenDirectories.insert(directory.path).inserted {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { continue }
            for name in entries {
                let effectiveName = UbiquityPlaceholder.realFileName(fromPlaceholderFileName: name) ?? name
                guard !referencedFileNames.contains(effectiveName) else { continue }
                let lower = effectiveName.lowercased()
                if lower.hasSuffix(".tokens.json.images") {
                    let cacheName = String(effectiveName.dropLast(".images".count))
                    guard !referencedFileNames.contains(cacheName) else { continue }
                    if (try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))) != nil {
                        removed.insert(effectiveName)
                    }
                    continue
                }
                guard lower.hasSuffix(".epub") || lower.hasSuffix(".pdf")
                    || lower.hasSuffix(".txt") || lower.hasSuffix(".md")
                    || lower.hasSuffix(".markdown") || lower.hasSuffix(".html")
                    || lower.hasSuffix(".htm") || lower.hasSuffix(".tokens.json")
                    || lower.hasSuffix(".searchindex.json") else { continue }
                if (try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))) != nil {
                    removed.insert(effectiveName)
                }
                if lower.hasSuffix(".tokens.json") {
                    TokenCacheStore.removeImageSidecars(forTokenCacheFileName: effectiveName, directory: directory)
                }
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
    ///
    /// `previouslyOCR` is the Book record's `isOCR` flag. Token caches
    /// never sync, and `PdfIngestor.ingest` classifies a scan as page
    /// mode with no tokens, so an OCR'd book would otherwise rebuild
    /// into an empty stream (#234). When the book was already made
    /// readable, this regenerates OCR text from the source. First-time
    /// OCR stays a user tap; this path only rebuilds text the user
    /// already asked for. If OCR cannot produce tokens, the page-mode
    /// parse is returned so callers can restore page view and
    /// “Make readable”.
    public func rebuild(
        sourceFileName: String,
        directory: URL? = nil,
        previouslyOCR: Bool = false
    ) async throws -> PreparedBook {
        let store = Self.resolveBookFileStore(directory: directory)
        let sourceURL = try await Self.downloadedSourceURL(
            sourceFileName: sourceFileName, store: store
        )
        _ = store.migrateSourceIfNeeded(forFileName: sourceFileName)
        let data: Data
        do { data = try Data(contentsOf: sourceURL) }
        catch { throw ImporterError.unreadable("“\(sourceFileName)” couldn't be read. \(error.localizedDescription)") }
        let ext = (sourceFileName as NSString).pathExtension.lowercased()
        let cacheName = UUID().uuidString + ".tokens.json"
        var prepared = try Self.parseBook(
            data: data, ext: ext, fileName: sourceFileName,
            hash: Self.fileHash(data: data), sourceName: sourceFileName,
            cacheName: cacheName
        )
        if previouslyOCR, prepared.format == .pdf, prepared.isPdfPageMode {
            do {
                let result = try await PdfIngestor.makeReadable(pdf: data)
                if !result.tokens.isEmpty {
                    prepared = Self.prepared(
                        fromReflow: result,
                        hash: Self.fileHash(data: data),
                        sourceName: sourceFileName,
                        cacheName: cacheName,
                        fallbackTitle: sourceURL.deletingPathExtension().lastPathComponent
                    )
                    prepared.isOCR = true
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Keep the page-mode parse: callers restore page view so
                // “Make readable” is available again.
            }
        }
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
        try TokenCacheStore.write(cache, fileName: name, directory: directory)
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
    /// Sidecar directory for one cache file: `"id.tokens.json"` →
    /// `"id.tokens.json.images"`. Image bytes live here (#124) so the
    /// hot JSON path stays free of base64 payloads.
    public static func imageSidecarDirectoryName(forTokenCacheFileName name: String) -> String {
        name + ".images"
    }

    public static func load(fileName: String?, directory: URL? = nil) -> TokenCacheFile? {
        guard let fileName else { return nil }
        let dir = directory ?? BookImporter.cacheDirectory()
        let url = dir.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        if var decoded = try? JSONDecoder().decode(TokenCacheFile.self, from: data) {
            let hadEmbeddedImages = decoded.imagePlacements.contains { $0.data != nil }
            if hadEmbeddedImages {
                // Decode-once: keep serving the old base64 bytes, then
                // rewrite into sidecar files so later opens skip JSON.
                try? write(decoded, fileName: fileName, directory: dir)
            } else {
                hydrateImageSidecars(&decoded, fileName: fileName, directory: dir)
            }
            return decoded
        }
        // Legacy plain [[Token]] caches.
        if let chapters = try? JSONDecoder().decode([[Token]].self, from: data) {
            return TokenCacheFile(chapters: chapters, chapterTitles: chapters.enumerated().map { "Chapter \($0.offset + 1)" })
        }
        return nil
    }

    public static func save(_ cache: TokenCacheFile, fileName: String, directory: URL? = nil) {
        try? write(cache, fileName: fileName, directory: directory ?? BookImporter.cacheDirectory())
    }

    static func write(_ cache: TokenCacheFile, fileName: String, directory: URL) throws {
        try writeImageSidecars(cache.imagePlacements, fileName: fileName, directory: directory)
        let data = try JSONEncoder().encode(cache)
        try data.write(to: directory.appendingPathComponent(fileName), options: [.atomic])
    }

    static func removeImageSidecars(forTokenCacheFileName fileName: String, directory: URL) {
        try? FileManager.default.removeItem(at: sidecarDirectory(forTokenCacheFileName: fileName, in: directory))
    }

    private static func sidecarDirectory(forTokenCacheFileName fileName: String, in directory: URL) -> URL {
        directory.appendingPathComponent(imageSidecarDirectoryName(forTokenCacheFileName: fileName), isDirectory: true)
    }

    private static func writeImageSidecars(
        _ placements: [TokenCacheFile.ImagePlacementData],
        fileName: String,
        directory: URL
    ) throws {
        let sidecarDir = sidecarDirectory(forTokenCacheFileName: fileName, in: directory)
        try? FileManager.default.removeItem(at: sidecarDir)
        let images = placements.enumerated().compactMap { index, placement -> (Int, Data)? in
            guard let data = placement.data else { return nil }
            return (index, data)
        }
        guard !images.isEmpty else { return }
        try FileManager.default.createDirectory(at: sidecarDir, withIntermediateDirectories: true)
        for (index, data) in images {
            try data.write(to: sidecarDir.appendingPathComponent(String(index)), options: [.atomic])
        }
    }

    private static func hydrateImageSidecars(
        _ cache: inout TokenCacheFile,
        fileName: String,
        directory: URL
    ) {
        let sidecarDir = sidecarDirectory(forTokenCacheFileName: fileName, in: directory)
        for index in cache.imagePlacements.indices where cache.imagePlacements[index].data == nil {
            let url = sidecarDir.appendingPathComponent(String(index))
            cache.imagePlacements[index].data = try? Data(contentsOf: url)
        }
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

/// Inserts a prepared import into SwiftData (main-actor; §7.4 replace).
///
/// Replacing a duplicate (#98): the old `Book` record is deleted, and
/// its cascade relationships would take highlights, bookmarks,
/// reading sessions and per-book settings with it. So before the
/// delete, those records are re-pointed at the new `Book` (their
/// chapter/token indices remapped into the new stream — see
/// `mappedPosition`), collection membership carries over, and the
/// shelf / progress / timestamps are preserved from the old record.
/// The reading position is mapped robustly (exact match, then chapter
/// title, then progress ratio) instead of surviving only when the
/// new stream has exactly the same shape as the old.
///
/// Code-side migration only — no schema change. Models.swift keeps
/// its cascade delete rules (correct for a real delete via
/// `BookDeleter`); re-pointing first empties the old book's
/// relationships, so the cascade has nothing left to delete.
///
/// Device-local state keyed by the old book's UUID: `lastBookID` and
/// the resume-widget snapshot are rewritten onto the replacement
/// (#238) so launch/widget resume still names a live book. The
/// crash-safe position file, verse-step choice, and local-only
/// registry stay with the old UUID; the mapped SwiftData position
/// is the resume truth. After a successful save, superseded source
/// and cache files from the replaced book are removed.
///
/// Scanned PDFs (#238): `prepare` always re-ingests Path B as page
/// mode with an empty stream. When the existing book is already OCR'd
/// and the replacement file hash matches, the OCR cache is copied
/// onto the new book so readable text and annotation positions
/// survive. A different scan stays honest page mode; annotations
/// keep their original indices instead of collapsing to `(0,0)`.
@MainActor
public enum BookInserter {
    @discardableResult
    public static func insert(
        _ prepared: PreparedBook,
        into context: ModelContext,
        replacing existing: Book? = nil,
        directory: URL? = nil,
        defaults: UserDefaults = .standard,
        resumeDefaults: UserDefaults? = ResumeSnapshotStore.sharedDefaults()
    ) -> Book {
        var prepared = prepared
        var replacedBookID: UUID?
        var replacedSourceFileName: String?
        var replacedTokenCacheFileName: String?
        if let existing {
            replacedBookID = existing.id
            replacedSourceFileName = existing.sourceFileName
            replacedTokenCacheFileName = existing.tokenCacheFileName
            prepared = Self.preparedPreservingOCRIfSameFile(
                prepared, replacing: existing, directory: directory
            )
        }

        let newChapters: [(title: String, tokenCount: Int)] =
            prepared.chapters.map { ($0.title, $0.tokens.count) }
        let newStreamIsEmpty = newChapters.isEmpty || prepared.wordCount == 0

        // Capture the old stream shape + position before anything is
        // deleted (post-delete relationship reads are unsafe, #95).
        var oldChapters: [(title: String, tokenCount: Int)] = []
        var mappedPosition: BookPosition?
        if let existing {
            oldChapters = (existing.chapters ?? [])
                .sorted { $0.chapterIndex < $1.chapterIndex }
                .map { ($0.title, $0.tokenCount) }
            if !prepared.isPdfPageMode {
                mappedPosition = Self.mappedPosition(
                    from: existing.bookPosition,
                    oldChapters: oldChapters,
                    oldWordCount: existing.wordCount,
                    oldChapterCount: existing.chapterCount,
                    newChapters: newChapters,
                    newWordCount: prepared.wordCount
                )
            } else if newStreamIsEmpty {
                // Page-mode replacement has no token stream. Keep the
                // previous indices rather than collapsing to (0,0).
                mappedPosition = existing.bookPosition
            }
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
        if let existing {
            // The replacement is the same book to the user: keep its
            // shelf placement and library timestamps.
            book.shelf = existing.shelf
            book.lastReadAt = existing.lastReadAt
            book.createdAt = existing.createdAt
        }
        book.chapters = prepared.chapters.enumerated().map {
            ChapterInfoRecord(chapterIndex: $0.offset, title: $0.element.title, tokenCount: $0.element.tokens.count)
        }
        if !prepared.isPdfPageMode {
            let position = PositionRecord(
                chapterIndex: mappedPosition?.chapterIndex ?? 0,
                tokenIndex: mappedPosition?.tokenIndex ?? 0
            )
            if let existingPosition = existing?.position {
                // Keep the §9 conflict metadata with the mapped place.
                position.updatedAt = existingPosition.updatedAt
                position.lastSessionSeconds = existingPosition.lastSessionSeconds
                position.pdfPageIndex = existingPosition.pdfPageIndex
            }
            book.position = position
            if let existing, prepared.wordCount > 0, let mappedPosition {
                // Recompute progress against the NEW stream (the old
                // fraction described the old stream's shape).
                var read = mappedPosition.tokenIndex
                for index in 0..<mappedPosition.chapterIndex where newChapters.indices.contains(index) {
                    read += newChapters[index].tokenCount
                }
                book.progressFraction = min(1, Double(read) / Double(prepared.wordCount))
            } else if let existing {
                book.progressFraction = existing.progressFraction
            }
        } else if let existing {
            // Honest page mode still keeps the previous place so a later
            // OCR pass (or a same-file restore) has a defined position.
            book.progressFraction = existing.progressFraction
            if let mappedPosition {
                let position = PositionRecord(
                    chapterIndex: mappedPosition.chapterIndex,
                    tokenIndex: mappedPosition.tokenIndex
                )
                if let existingPosition = existing.position {
                    position.updatedAt = existingPosition.updatedAt
                    position.lastSessionSeconds = existingPosition.lastSessionSeconds
                    position.pdfPageIndex = existingPosition.pdfPageIndex
                }
                book.position = position
            }
        }
        context.insert(book)

        if let existing {
            Self.migrateAnnotations(
                from: existing, to: book,
                oldChapters: oldChapters, oldWordCount: existing.wordCount,
                newChapters: newChapters, newWordCount: prepared.wordCount
            )
            context.delete(existing)
        }
        let saved = context.saveOrLog("insert imported book")
        if saved, let replacedBookID {
            Self.cleanupSupersededReplaceFiles(
                oldSourceFileName: replacedSourceFileName,
                oldTokenCacheFileName: replacedTokenCacheFileName,
                newSourceFileName: prepared.sourceFileName,
                newTokenCacheFileName: prepared.tokenCacheFileName,
                directory: directory
            )
            Self.rewriteResumePointers(
                from: replacedBookID,
                to: book,
                defaults: defaults,
                resumeDefaults: resumeDefaults
            )
        }
        return book
    }

    /// When replacing an OCR'd scanned PDF with the same file bytes,
    /// `prepare` still returns Path B page mode. Copy the existing OCR
    /// cache onto the replacement so readable text is not thrown away.
    static func preparedPreservingOCRIfSameFile(
        _ prepared: PreparedBook,
        replacing existing: Book,
        directory: URL? = nil
    ) -> PreparedBook {
        guard existing.isOCR, !existing.isPdfPageMode else { return prepared }
        guard prepared.isPdfPageMode || prepared.chapters.isEmpty else { return prepared }
        guard let existingHash = existing.fileHash, !existingHash.isEmpty,
              existingHash == prepared.fileHash else { return prepared }
        guard let cacheName = existing.tokenCacheFileName,
              let cache = TokenCacheStore.load(fileName: cacheName, directory: directory),
              cache.chapters.contains(where: { !$0.isEmpty }) else { return prepared }

        let cacheDirectory = directory ?? BookImporter.cacheDirectory()
        do {
            try TokenCacheStore.write(cache, fileName: prepared.tokenCacheFileName, directory: cacheDirectory)
        } catch {
            return prepared
        }

        var restored = prepared
        restored.isOCR = true
        restored.isPdfPageMode = false
        restored.pdfPageCount = prepared.pdfPageCount > 0 ? prepared.pdfPageCount : existing.pdfPageCount
        restored.ingestionDescription = existing.ingestionDescription ?? prepared.ingestionDescription
        restored.chapters = cache.chapters.enumerated().map { index, tokens in
            let title = cache.chapterTitles.indices.contains(index)
                ? cache.chapterTitles[index]
                : "Chapter \(index + 1)"
            return PreparedChapter(title: title, tokens: tokens)
        }
        restored.footnotes = cache.footnotes
        restored.tableRefs = cache.tableRefs
        restored.imagePlacements = cache.imagePlacements
        restored.verseBlocks = cache.verseBlocks
        return restored
    }

    /// Removes the replaced book's source + cache after the new record
    /// has saved. Never deletes the replacement's own files.
    private static func cleanupSupersededReplaceFiles(
        oldSourceFileName: String?,
        oldTokenCacheFileName: String?,
        newSourceFileName: String,
        newTokenCacheFileName: String,
        directory: URL?
    ) {
        if oldSourceFileName != newSourceFileName {
            if let directory {
                BookImporter.removeFiles(
                    sourceFileName: oldSourceFileName, tokenCacheFileName: nil, directory: directory
                )
            } else {
                BookImporter.removeSourceFile(
                    named: oldSourceFileName, store: BookFileStore.makeDefault()
                )
            }
        }
        if oldTokenCacheFileName != newTokenCacheFileName {
            let cacheDirectory = directory ?? BookImporter.cacheDirectory()
            BookImporter.removeTokenCacheFiles(
                tokenCacheFileName: oldTokenCacheFileName, directory: cacheDirectory
            )
        }
    }

    /// Points last-book and widget resume at the replacement UUID when
    /// they still named the deleted book.
    private static func rewriteResumePointers(
        from oldBookID: UUID,
        to book: Book,
        defaults: UserDefaults,
        resumeDefaults: UserDefaults?
    ) {
        if defaults.string(forKey: SettingsKeys.lastBookID) == oldBookID.uuidString {
            defaults.set(book.id.uuidString, forKey: SettingsKeys.lastBookID)
        }
        guard var snapshot = ResumeSnapshotStore.load(from: resumeDefaults),
              snapshot.bookID == oldBookID else { return }
        snapshot.bookID = book.id
        snapshot.bookTitle = book.title
        snapshot.author = book.author
        snapshot.chapterIndex = book.bookPosition.chapterIndex
        snapshot.tokenIndex = book.bookPosition.tokenIndex
        snapshot.progressFraction = book.progressFraction
        snapshot.updatedAt = Date()
        _ = ResumeSnapshotStore.save(snapshot, to: resumeDefaults)
    }

    /// Re-points the old book's highlights, bookmarks, reading
    /// sessions, per-book settings and collection membership at the
    /// new book, remapping stream indices into the new stream.
    /// Called while both books are in the context, before the old
    /// record is deleted, so the cascade rules find empty
    /// relationships on the old book and delete nothing.
    private static func migrateAnnotations(
        from existing: Book,
        to book: Book,
        oldChapters: [(title: String, tokenCount: Int)],
        oldWordCount: Int,
        newChapters: [(title: String, tokenCount: Int)],
        newWordCount: Int
    ) {
        func map(_ chapterIndex: Int, _ tokenIndex: Int) -> BookPosition {
            // Empty replacement stream (honest page mode): keep the
            // original indices. `mappedPosition` would otherwise return
            // (0,0) and silently destroy every highlight and bookmark.
            if newChapters.isEmpty || newWordCount == 0 {
                return BookPosition(chapterIndex: chapterIndex, tokenIndex: tokenIndex)
            }
            return mappedPosition(
                from: BookPosition(chapterIndex: chapterIndex, tokenIndex: tokenIndex),
                oldChapters: oldChapters, oldWordCount: oldWordCount,
                oldChapterCount: oldChapters.count,
                newChapters: newChapters, newWordCount: newWordCount
            )
        }

        let highlights = existing.highlights ?? []
        for highlight in highlights {
            let oldChapter = highlight.chapterIndex
            let start = map(oldChapter, highlight.tokenIndex)
            highlight.chapterIndex = start.chapterIndex
            highlight.tokenIndex = start.tokenIndex
            if let endTokenIndex = highlight.endTokenIndex {
                let end = map(oldChapter, endTokenIndex)
                // Keep the range inside the mapped chapter; a highlight
                // whose end landed in another chapter collapses to a
                // point at its (mapped) start rather than spanning.
                highlight.endTokenIndex = end.chapterIndex == start.chapterIndex
                    ? max(start.tokenIndex, end.tokenIndex)
                    : start.tokenIndex
            }
            highlight.book = book
        }
        if !highlights.isEmpty { book.highlights = highlights }

        let bookmarks = existing.bookmarks ?? []
        for bookmark in bookmarks {
            let mapped = map(bookmark.chapterIndex, bookmark.tokenIndex)
            bookmark.chapterIndex = mapped.chapterIndex
            bookmark.tokenIndex = mapped.tokenIndex
            bookmark.book = book
        }
        if !bookmarks.isEmpty { book.bookmarks = bookmarks }

        let sessions = existing.sessions ?? []
        for session in sessions {
            let start = map(session.startChapterIndex, session.startTokenIndex)
            session.startChapterIndex = start.chapterIndex
            session.startTokenIndex = start.tokenIndex
            let end = map(session.endChapterIndex, session.endTokenIndex)
            session.endChapterIndex = end.chapterIndex
            session.endTokenIndex = end.tokenIndex
            session.book = book
        }
        if !sessions.isEmpty { book.sessions = sessions }

        if let settings = existing.settings {
            settings.book = book
            book.settings = settings
        }

        let collections = existing.collections ?? []
        if !collections.isEmpty {
            book.collections = collections
            for collection in collections {
                var books = collection.books ?? []
                if !books.contains(where: { $0 === book }) {
                    books.append(book)
                    collection.books = books
                }
            }
        }
    }

    /// Maps a position in the old token stream into the new stream
    /// (#98). Preference order:
    /// 1. Exact shape match (same word + chapter counts, the
    ///    pre-#98 rule): keep the position verbatim, clamped.
    /// 2. Chapter-title match: the old chapter's normalized title
    ///    found in the new stream (closest relative position when a
    ///    title repeats), token scaled by the chapter-size ratio.
    /// 3. Global progress ratio: the position's fraction through the
    ///    old stream applied to the new stream, clamped into bounds.
    /// Returns the start of the book when the new stream is empty.
    /// Pure (no model access), hence `nonisolated` despite the enum's
    /// `@MainActor` isolation — unit-testable without a context.
    nonisolated static func mappedPosition(
        from position: BookPosition,
        oldChapters: [(title: String, tokenCount: Int)],
        oldWordCount: Int,
        oldChapterCount: Int,
        newChapters: [(title: String, tokenCount: Int)],
        newWordCount: Int
    ) -> BookPosition {
        guard !newChapters.isEmpty, newWordCount > 0 else {
            return BookPosition(chapterIndex: 0, tokenIndex: 0)
        }

        // 1. Exact match — unchanged stream shape, keep verbatim.
        if oldWordCount == newWordCount && oldChapterCount == newChapters.count {
            return clamped(position, in: newChapters)
        }

        // 2. Chapter-title match, token scaled within the chapter.
        if oldChapters.indices.contains(position.chapterIndex) {
            let oldChapter = oldChapters[position.chapterIndex]
            let needle = DuplicateDetector.normalize(oldChapter.title)
            if !needle.isEmpty {
                let matches = newChapters.enumerated()
                    .filter { DuplicateDetector.normalize($0.element.title) == needle }
                    .map(\.offset)
                if !matches.isEmpty {
                    let target = matches.min(by: {
                        abs(relativePosition($0, in: newChapters.count)
                            - relativePosition(position.chapterIndex, in: oldChapters.count))
                            < abs(relativePosition($1, in: newChapters.count)
                                  - relativePosition(position.chapterIndex, in: oldChapters.count))
                    }) ?? matches[0]
                    let newCount = newChapters[target].tokenCount
                    guard newCount > 0 else {
                        return BookPosition(chapterIndex: target, tokenIndex: 0)
                    }
                    let scaled: Int
                    if oldChapter.tokenCount > 0 {
                        scaled = Int((Double(position.tokenIndex) * Double(newCount)
                                      / Double(oldChapter.tokenCount)).rounded())
                    } else {
                        scaled = position.tokenIndex
                    }
                    return BookPosition(
                        chapterIndex: target,
                        tokenIndex: min(max(scaled, 0), newCount - 1)
                    )
                }
            }
        }

        // 3. Global progress ratio through the whole stream.
        let oldTotal = oldWordCount > 0
            ? oldWordCount
            : oldChapters.reduce(0) { $0 + $1.tokenCount }
        guard oldTotal > 0 else { return BookPosition(chapterIndex: 0, tokenIndex: 0) }
        var offset = position.tokenIndex
        for index in 0..<position.chapterIndex where oldChapters.indices.contains(index) {
            offset += oldChapters[index].tokenCount
        }
        offset = min(max(offset, 0), oldTotal - 1)
        let ratio = Double(offset) / Double(oldTotal)
        var newOffset = Int((ratio * Double(newWordCount)).rounded())
        newOffset = min(max(newOffset, 0), newWordCount - 1)
        for (index, chapter) in newChapters.enumerated() {
            if newOffset < chapter.tokenCount {
                return BookPosition(chapterIndex: index, tokenIndex: newOffset)
            }
            newOffset -= chapter.tokenCount
        }
        let last = newChapters.count - 1
        return BookPosition(
            chapterIndex: last,
            tokenIndex: newChapters[last].tokenCount > 0 ? newChapters[last].tokenCount - 1 : 0
        )
    }

    private nonisolated static func relativePosition(_ index: Int, in count: Int) -> Double {
        count > 0 ? Double(index) / Double(count) : 0
    }

    private nonisolated static func clamped(
        _ position: BookPosition,
        in chapters: [(title: String, tokenCount: Int)]
    ) -> BookPosition {
        guard !chapters.isEmpty else { return BookPosition(chapterIndex: 0, tokenIndex: 0) }
        let chapter = min(max(position.chapterIndex, 0), chapters.count - 1)
        let count = chapters[chapter].tokenCount
        let token = count > 0 ? min(max(position.tokenIndex, 0), count - 1) : 0
        return BookPosition(chapterIndex: chapter, tokenIndex: token)
    }
}

extension Book {
    /// #96: re-syncs the persisted chapter records (and word/chapter
    /// counts) from a freshly prepared/rebuilt book, replacing the old
    /// `ChapterInfoRecord` set wholesale. Used by every rebuild path
    /// (ReaderView load, OCR "Make readable", Settings "Rebuild token
    /// caches") so the Book Sheet chapter list/titles never go stale
    /// against the new token cache. Caller assigns
    /// `tokenCacheFileName` and saves the context.
    public func syncChapterRecords(from prepared: PreparedBook) {
        chapters = prepared.chapters.enumerated().map {
            ChapterInfoRecord(chapterIndex: $0.offset, title: $0.element.title, tokenCount: $0.element.tokens.count)
        }
        wordCount = prepared.wordCount
        chapterCount = prepared.chapters.count
    }

    /// #234: writes a rebuilt cache onto the Book, including page-mode /
    /// OCR flags. Settings rebuild and Reader missing-cache recovery both
    /// call this so a scanned PDF cannot be left as an empty text reader
    /// with no “Make readable” button.
    public func applyRebuiltCache(from prepared: PreparedBook) {
        tokenCacheFileName = prepared.tokenCacheFileName
        fileHash = prepared.fileHash
        isOCR = prepared.isOCR
        isPdfPageMode = prepared.isPdfPageMode
        pdfPageCount = prepared.pdfPageCount
        ingestionDescription = prepared.ingestionDescription
        syncChapterRecords(from: prepared)
    }
}

/// Shared Settings rebuild + Reader missing-cache recovery (#234).
enum BookCacheRebuild {
    /// Rebuilds the token cache from the stored source and writes the
    /// result onto `book`. Callers still save the context and delete any
    /// superseded cache after a successful save.
    @MainActor
    static func rebuildAndApply(book: Book, directory: URL? = nil) async throws -> PreparedBook {
        guard let sourceFileName = book.sourceFileName, !sourceFileName.isEmpty else {
            throw ImporterError.unreadable("This book has no stored source file.")
        }
        let prepared = try await BookImporter().rebuild(
            sourceFileName: sourceFileName,
            directory: directory,
            previouslyOCR: book.isOCR
        )
        book.applyRebuiltCache(from: prepared)
        return prepared
    }
}

// MARK: - Delete-book routine (#95)

/// The one delete-book routine shared by single-book removal and
/// "Delete all data": removes the SwiftData record **and** every
/// on-disk/defaults artifact the book owns — source file (local *and*
/// iCloud locations, plus any placeholder), token cache + search
/// index, crash-safe position file, the App Group resume-widget
/// snapshot (when it points at this book), and per-book defaults
/// (local-only registry entry, verse-step choice, `lastBookID` when it
/// names this book).
///
/// Order matters: file names/ids are captured *before* the record is
/// deleted, the record deletion is saved first, and files are only
/// removed once the save has succeeded — a failed save rolls the
/// context back and leaves every file in place, so the book never
/// reappears pointing at missing files. Returns whether the record
/// deletion persisted; callers surface `false` to the user.
@MainActor
public enum BookDeleter {
    /// A book's file/defaults identity, captured while the record
    /// still exists (SwiftData cascades make post-delete reads unsafe).
    public struct CapturedBook: Sendable {
        public var bookID: UUID
        public var sourceFileName: String?
        public var tokenCacheFileName: String?

        public var searchIndexFileName: String? {
            tokenCacheFileName.map(BookImporter.searchIndexFileName(forTokenCacheFileName:))
        }
    }

    public static func capture(_ book: Book) -> CapturedBook {
        CapturedBook(
            bookID: book.id,
            sourceFileName: book.sourceFileName,
            tokenCacheFileName: book.tokenCacheFileName
        )
    }

    /// Deletes one book: record (saved) first, then its files/defaults.
    @discardableResult
    public static func delete(_ book: Book, in context: ModelContext) -> Bool {
        let captured = capture(book)
        context.delete(book)
        guard context.saveOrLog("delete book") else {
            context.rollback()
            return false
        }
        deleteFiles(captured)
        return true
    }

    /// "Delete all data": deletes every record (one save), then each
    /// book's files/defaults, then sweeps both storage directories
    /// outright (any orphaned files of already-gone books included),
    /// clears the whole local-only registry / `lastBookID` / widget
    /// snapshot, and removes every position file.
    @discardableResult
    public static func deleteAll(_ books: [Book], in context: ModelContext) -> Bool {
        let captured = books.map(capture)
        for book in books { context.delete(book) }
        guard context.saveOrLog("delete all data") else {
            context.rollback()
            return false
        }
        for entry in captured { deleteFiles(entry) }
        let store = BookFileStore.makeDefault()
        // Whole-directory sweep of both storage locations (the previous
        // behavior for the local directory, extended to iCloud).
        var seen = Set<String>()
        for directory in [store.localDirectory, store.iCloudDirectory].compactMap({ $0 }) where seen.insert(directory.path).inserted {
            if let contents = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                for url in contents { try? FileManager.default.removeItem(at: url) }
            }
        }
        // Every position file belongs to a now-deleted book.
        if let contents = try? FileManager.default.contentsOfDirectory(
            at: PositionFileStore.defaultDirectory(), includingPropertiesForKeys: nil
        ) {
            for url in contents { try? FileManager.default.removeItem(at: url) }
        }
        ResumeSnapshotStore.clear(in: ResumeSnapshotStore.sharedDefaults())
        UserDefaults.standard.removeObject(forKey: BookLocalOnlyStore.defaultsKey)
        UserDefaults.standard.removeObject(forKey: SettingsKeys.lastBookID)
        return true
    }

    /// Removes one captured book's files + per-book defaults from both
    /// storage locations. Best-effort per file (a missing file is not an
    /// error); the caller has already persisted the record deletion.
    public static func deleteFiles(
        _ captured: CapturedBook,
        store: BookFileStore = BookFileStore.makeDefault(),
        defaults: UserDefaults = .standard,
        positionStore: PositionFileStore = PositionFileStore()
    ) {
        BookImporter.removeSourceFile(named: captured.sourceFileName, store: store)
        BookImporter.removeTokenCacheFiles(
            tokenCacheFileName: captured.tokenCacheFileName,
            directory: store.cacheDirectory
        )
        positionStore.remove(bookID: captured.bookID)
        // Widget snapshot: clear only when it points at this book, so
        // removing some other book never blanks the resume widget.
        if ResumeSnapshotStore.load(from: ResumeSnapshotStore.sharedDefaults())?.bookID == captured.bookID {
            ResumeSnapshotStore.clear(in: ResumeSnapshotStore.sharedDefaults())
        }
        BookLocalOnlyStore.remove(bookID: captured.bookID, defaults: defaults)
        defaults.removeObject(forKey: "verseStepChoice-\(captured.bookID.uuidString)")
        if defaults.string(forKey: SettingsKeys.lastBookID) == captured.bookID.uuidString {
            defaults.removeObject(forKey: SettingsKeys.lastBookID)
        }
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
