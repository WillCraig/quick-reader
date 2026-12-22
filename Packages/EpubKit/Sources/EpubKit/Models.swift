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
public struct EpubImageRef: Codable, Equatable, Sendable {
    public var id: String
    /// Book-internal path resolved against the OPF directory.
    public var href: String
    public var mediaType: String

    public init(id: String, href: String, mediaType: String) {
        self.id = id
        self.href = href
        self.mediaType = mediaType
    }
}

/// One table encountered in the body (SPEC §5: tables render as tables in
/// Full Page; in RSVP they are skipped with a tappable "Table — view"
/// card). `tokenIndex` is the insertion point: the index of the first
/// token after the table.
public struct TableRef: Codable, Equatable, Sendable {
    public var chapterIndex: Int
    public var tokenIndex: Int

    public init(chapterIndex: Int, tokenIndex: Int) {
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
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

    public init(index: Int, title: String, href: String, tokens: [Token], text: String, imageHrefs: [String] = []) {
        self.index = index
        self.title = title
        self.href = href
        self.tokens = tokens
        self.text = text
        self.imageHrefs = imageHrefs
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

    public init(
        metadata: EpubMetadata,
        chapters: [EpubChapter],
        footnotes: [FootnoteRef] = [],
        tableRefs: [TableRef] = [],
        images: [EpubImageRef] = [],
        coverData: Data? = nil,
        toc: [TocEntry] = [],
        warnings: [String] = []
    ) {
        self.metadata = metadata
        self.chapters = chapters
        self.footnotes = footnotes
        self.tableRefs = tableRefs
        self.images = images
        self.coverData = coverData
        self.toc = toc
        self.warnings = warnings
        self.fullTextIndex = FullTextIndex(chapters: chapters)
    }

    /// Case-insensitive phrase/term search over the full-text index.
    /// See ``FullTextIndex/search(_:)``.
    public func search(_ query: String) -> [BookPosition] {
        fullTextIndex.search(query)
    }
}
