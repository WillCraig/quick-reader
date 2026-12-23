import Foundation
import RsvpEngine

/// OPF metadata (SPEC §7.1 step 1). Absent fields are nil/empty rather
/// than failing the import — real-world OPFs are routinely incomplete.
public struct EpubMetadata: Codable, Equatable, Sendable {
    public var title: String
    /// Authors in document order (creators with role `aut`, or no role).
    public var authors: [String]
    public var language: String?
    /// Series/collection name when declared (`belongs-to-collection` in
    /// EPUB 3, `calibre:series` in EPUB 2), else nil.
    public var series: String?
    /// Series position as written (`group-position` / `calibre:series_index`).
    public var seriesIndex: String?
    /// First `dc:identifier`, when present.
    public var identifier: String?

    public init(
        title: String,
        authors: [String],
        language: String? = nil,
        series: String? = nil,
        seriesIndex: String? = nil,
        identifier: String? = nil
    ) {
        self.title = title
        self.authors = authors
        self.language = language
        self.series = series
        self.seriesIndex = seriesIndex
        self.identifier = identifier
    }

    /// All authors joined for display (`"A, B"`); empty string when none.
    public var author: String { authors.joined(separator: ", ") }
}

/// One manifest image. Only the cover's bytes are loaded into
/// `EpubBook.coverData`; other images stay references (href + media type)
/// so a 500-page novel's illustrations are not all held in memory (§13).
/// Bytes for any manifest image can be fetched on demand after a parse
/// (`EpubBook.imageData(forHref:)`) or without a full chapter parse via
/// the lightweight `EpubParser` image APIs / ``EpubImageArchive`` —
/// the cover picker (§7.5, issue #27) uses those, so picking a cover
/// never re-imports a book.
public struct EpubImageRef: Codable, Equatable, Sendable {
    public var id: String
    /// Book-internal path resolved against the OPF directory.
    public var href: String
    public var mediaType: String
    /// `alt` text of the first `<img>` placement of this image in a
    /// chapter body, when a full parse saw one; nil for manifest-only
    /// listings (the OPF manifest carries no alt text) and for images
    /// never placed. Additive in #27: pre-existing JSON without this
    /// key still decodes (nil).
    public var altText: String?
    /// True when this item is the book's declared cover (EPUB 3
    /// `cover-image` property, EPUB 2 `<meta name="cover">`, or the
    /// `cover` id fallback — same resolution as `EpubBook.coverData`).
    /// Additive in #27: pre-existing JSON decodes as false.
    public var isDeclaredCover: Bool

    public init(id: String, href: String, mediaType: String, altText: String? = nil, isDeclaredCover: Bool = false) {
        self.id = id
        self.href = href
        self.mediaType = mediaType
        self.altText = altText
        self.isDeclaredCover = isDeclaredCover
    }

    /// Short alias for `altText` (the manifest/`alt` vocabulary of §7.5).
    public var alt: String? { altText }

    private enum CodingKeys: String, CodingKey { case id, href, mediaType, altText, isDeclaredCover }

    /// Tolerant decode: caches written before #27 have no
    /// `altText`/`isDeclaredCover` keys.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        href = try c.decode(String.self, forKey: .href)
        mediaType = try c.decode(String.self, forKey: .mediaType)
        altText = try c.decodeIfPresent(String.self, forKey: .altText)
        isDeclaredCover = try c.decodeIfPresent(Bool.self, forKey: .isDeclaredCover) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(href, forKey: .href)
        try c.encode(mediaType, forKey: .mediaType)
        try c.encodeIfPresent(altText, forKey: .altText)
        try c.encode(isDeclaredCover, forKey: .isDeclaredCover)
    }
}

/// One table encountered in the body (SPEC §5: tables render as tables in
/// Full Page; in RSVP they are skipped with a tappable "Table — view"
/// card). `tokenIndex` is the insertion point: the index of the first
/// token after the table. Cell text is kept out of the token stream but
/// carried here (whitespace-collapsed, `colspan` expanded) so Full Page
/// can draw a real grid (§5, issue #20). `rows` defaults to empty so
/// pre-#20 caches still decode.
public struct TableRef: Codable, Equatable, Sendable {
    public var chapterIndex: Int
    public var tokenIndex: Int
    /// Grid rows, top to bottom; each row is its cells left to right.
    public var rows: [[String]]
    /// `<caption>` text when the table declared one.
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

/// One `<img>` placed in a chapter body (SPEC §5, issue #19).
/// `tokenIndex` is the insertion point: the token before which the
/// image renders (== chapter token count for a trailing image). Image
/// bytes live in ``EpubBook/imageDataByHref`` keyed by `href`, loaded
/// only for placements that actually occur in chapter bodies.
public struct ImagePlacement: Codable, Equatable, Sendable {
    public var chapterIndex: Int
    public var tokenIndex: Int
    /// Book-internal path resolved against the OPF directory.
    public var href: String
    /// `alt` attribute when present (caption/fallback text).
    public var altText: String?

    public init(chapterIndex: Int, tokenIndex: Int, href: String, altText: String? = nil) {
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
        self.href = href
        self.altText = altText
    }
}

/// Whether a preserved-line block is poetry/verse or code/preformatted
/// text (SPEC §5, issue #21).
public enum VerseKind: String, Codable, Equatable, Sendable {
    case verse
    case code
}

/// One preserved line inside a ``VerseBlockRef``: the token range
/// `[startToken, endToken)` in the chapter token stream.
public struct VerseLineSpan: Codable, Equatable, Sendable {
    public var startToken: Int
    public var endToken: Int

    public init(startToken: Int, endToken: Int) {
        self.startToken = startToken
        self.endToken = endToken
    }
}

/// A poetry/verse/code block detected by line structure (`<pre>`,
/// verse-classed containers, or `<br>`-broken lines) (SPEC §5,
/// issue #21). Lines are preserved for Full Page rendering and let
/// RSVP step line-by-line instead of reflowing to prose words.
public struct VerseBlockRef: Codable, Equatable, Sendable {
    public var chapterIndex: Int
    public var startTokenIndex: Int
    public var kind: VerseKind
    public var lines: [VerseLineSpan]

    public init(chapterIndex: Int, startTokenIndex: Int, kind: VerseKind, lines: [VerseLineSpan]) {
        self.chapterIndex = chapterIndex
        self.startTokenIndex = startTokenIndex
        self.kind = kind
        self.lines = lines
    }
}

/// A table-of-contents entry from the EPUB 3 nav document or the EPUB 2
/// NCX, in document order. `chapterIndex` is nil when the entry points at
/// a spine file that produced no chapter (cover, TOC page, …).
public struct TocEntry: Codable, Equatable, Sendable {
    public var title: String
    /// Resolved book-internal file path (fragment removed).
    public var href: String
    public var fragment: String?
    public var chapterIndex: Int?
    /// Nesting depth in the source nav/NCX list (0 = top level).
    public var depth: Int

    public init(title: String, href: String, fragment: String?, chapterIndex: Int?, depth: Int) {
        self.title = title
        self.href = href
        self.fragment = fragment
        self.chapterIndex = chapterIndex
        self.depth = depth
    }
}

/// One chapter = one spine XHTML document that produced at least one
/// token (SPEC §7.1 steps 2–3). Spine documents whose entire body is
/// cover art, a TOC list, or footnote definitions produce no chapter.
public struct EpubChapter: Codable, Equatable, Sendable {
    public var index: Int
    public var title: String
    /// Resolved book-internal path of the source spine document.
    public var href: String
    public var tokens: [Token]
    /// Reconstructed plain text: tokens joined by single spaces, with
    /// paragraph breaks as `"\n\n"`. `Token.characterOffset` indexes
    /// into this string (in Characters).
    public var text: String
    /// Resolved hrefs of `<img>` elements seen in this chapter, in order.
    public var imageHrefs: [String]
    /// Image placements with token insertion points (issue #19).
    public var imagePlacements: [ImagePlacement]
    /// Detected poetry/code blocks with line token ranges (issue #21).
    public var verseBlocks: [VerseBlockRef]

    public init(index: Int, title: String, href: String, tokens: [Token], text: String, imageHrefs: [String] = [], imagePlacements: [ImagePlacement] = [], verseBlocks: [VerseBlockRef] = []) {
        self.index = index
        self.title = title
        self.href = href
        self.tokens = tokens
        self.text = text
        self.imageHrefs = imageHrefs
        self.imagePlacements = imagePlacements
        self.verseBlocks = verseBlocks
    }
}

/// The result of a successful (possibly partial) import.
public struct EpubBook: Codable, Equatable, Sendable {
    public var metadata: EpubMetadata
    public var chapters: [EpubChapter]
    /// Footnote/endnote definitions, excluded from the token stream,
    /// anchored at their reference marker (SPEC §7.1 step 4).
    public var footnotes: [FootnoteRef]
    /// Skipped tables, in reading order (SPEC §5).
    public var tableRefs: [TableRef]
    /// Manifest images (metadata only; see `EpubImageRef`).
    public var images: [EpubImageRef]
    /// Cover image bytes when a cover was declared and readable.
    public var coverData: Data?
    /// TOC from nav/NCX when available; empty otherwise.
    public var toc: [TocEntry]
    /// Plain-language notes about anything skipped (SPEC §12 partial
    /// import): missing spine files, a damaged chapter, a missing cover,
    /// duplicate footnotes, … Empty for a clean import.
    public var warnings: [String]
    /// Full-text inverted index built from `chapters` at parse time
    /// (SPEC §7.1 step 6).
    public var fullTextIndex: FullTextIndex
    /// Bytes of images actually placed in chapter bodies, keyed by
    /// resolved href (issue #19). Manifest images never referenced from
    /// a chapter body stay metadata-only in `images`.
    public var imageDataByHref: [String: Data]

    public init(
        metadata: EpubMetadata,
        chapters: [EpubChapter],
        footnotes: [FootnoteRef] = [],
        tableRefs: [TableRef] = [],
        images: [EpubImageRef] = [],
        coverData: Data? = nil,
        toc: [TocEntry] = [],
        warnings: [String] = [],
        imageDataByHref: [String: Data] = [:]
    ) {
        self.metadata = metadata
        self.chapters = chapters
        self.footnotes = footnotes
        self.tableRefs = tableRefs
        self.images = images
        self.coverData = coverData
        self.toc = toc
        self.warnings = warnings
        self.imageDataByHref = imageDataByHref
        self.fullTextIndex = FullTextIndex(chapters: chapters)
    }

    /// Case-insensitive phrase/term search over the full-text index.
    /// See ``FullTextIndex/search(_:)``.
    public func search(_ query: String) -> [BookPosition] {
        fullTextIndex.search(query)
    }

    /// Href of the declared cover image, when the parse identified one
    /// (issue #27). Nil for books parsed before the flag existed and
    /// for books with no declared cover.
    public var declaredCoverHref: String? {
        images.first(where: { $0.isDeclaredCover })?.href
    }

    /// Bytes for a manifest image href already loaded by this parse
    /// (issue #27): placed chapter images from `imageDataByHref`, plus
    /// the declared cover from `coverData`. Returns nil for manifest
    /// images a full parse deliberately did not load (unplaced
    /// illustrations stay in the source file, §7.1 step 5) — use
    /// ``EpubParser/imageData(data:href:fileName:)`` /
    /// ``EpubImageArchive`` for those.
    public func imageData(forHref href: String) -> Data? {
        if let data = imageDataByHref[href] { return data }
        if let coverData, href == declaredCoverHref { return coverData }
        return nil
    }
}

/// A parsed book's manifest images plus on-demand bytes, opened from
/// the source EPUB without tokenising any chapter (issue #27, §7.5
/// cover picker). Holds the source archive, so one open serves a
/// whole picker grid instead of re-reading the file per image.
///
/// `images` are manifest references only (`altText` is nil — alt text
/// lives on `<img>` placements, which a full parse surfaces on
/// `EpubBook.images`); `data(forHref:)` inflates the named manifest
/// image on demand and throws the same plain-language `EpubError`s
/// as a full parse.
public struct EpubImageArchive: Sendable {
    /// Manifest images (`mediaType` starting with `image/`), in
    /// manifest order, hrefs resolved against the OPF directory.
    public let images: [EpubImageRef]

    let archive: ZipArchive

    init(images: [EpubImageRef], archive: ZipArchive) {
        self.images = images
        self.archive = archive
    }

    /// Bytes of the manifest image with this resolved `href` (as in
    /// `EpubImageRef.href`). Throws `EpubError.missingFile` when the
    /// href is not a manifest image of this book.
    public func data(forHref href: String) throws -> Data {
        let candidates = [href, EpubBookPath.resolve(baseDir: "", href: href)]
        guard candidates.contains(where: { wanted in images.contains { $0.href == wanted } }) else {
            throw EpubError.missingFile(file: archive.fileName, path: href)
        }
        let resolved = candidates.first { wanted in images.contains { $0.href == wanted } } ?? href
        return try archive.data(forBookPath: resolved)
    }
}
