import Foundation

// MARK: - Shared token contract (SPEC §4.2; coordinator unifies at merge)

/// Pacing-relevant trailing punctuation of a token (SPEC §4.3).
public enum PunctuationClass: String, Codable, Sendable, CaseIterable {
    case none
    case comma
    case semicolonColon
    case sentenceEnd
    case paragraphEnd
    case other
}

/// One word in a chapter's token stream. `text` keeps its attached punctuation
/// (SPEC §4.2: punctuation is never an orphan token); `punctuationClass`
/// carries the pacing signal separately.
public struct Token: Codable, Equatable, Sendable {
    public var text: String
    public var chapterIndex: Int
    public var tokenIndex: Int
    /// Character offset of this token in its chapter's joined source text
    /// (paragraphs joined with "\n\n"). Monotonic within a chapter.
    public var characterOffset: Int
    public var isParagraphStart: Bool
    public var isHeading: Bool
    public var isItalic: Bool
    public var isBold: Bool
    public var punctuationClass: PunctuationClass

    public init(
        text: String,
        chapterIndex: Int,
        tokenIndex: Int,
        characterOffset: Int,
        isParagraphStart: Bool,
        isHeading: Bool = false,
        isItalic: Bool = false,
        isBold: Bool = false,
        punctuationClass: PunctuationClass
    ) {
        self.text = text
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
        self.characterOffset = characterOffset
        self.isParagraphStart = isParagraphStart
        self.isHeading = isHeading
        self.isItalic = isItalic
        self.isBold = isBold
        self.punctuationClass = punctuationClass
    }
}

public struct FootnoteRef: Codable, Equatable, Sendable {
    public var id: String
    public var chapterIndex: Int
    public var text: String

    public init(id: String, chapterIndex: Int, text: String) {
        self.id = id
        self.chapterIndex = chapterIndex
        self.text = text
    }
}

/// The stored reading position (SPEC §4.2): chapter, then token within it.
public struct BookPosition: Codable, Equatable, Sendable, Comparable {
    public var chapterIndex: Int
    public var tokenIndex: Int

    public init(chapterIndex: Int, tokenIndex: Int) {
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
    }

    public static func < (lhs: BookPosition, rhs: BookPosition) -> Bool {
        if lhs.chapterIndex != rhs.chapterIndex {
            return lhs.chapterIndex < rhs.chapterIndex
        }
        return lhs.tokenIndex < rhs.tokenIndex
    }
}

// MARK: - PDF paths (SPEC §7.2)

/// Which ingestion path a PDF takes (SPEC §7.2, Path A / Path B).
public enum PdfPath: String, Codable, Sendable, CaseIterable {
    /// Path A — born-digital text layer, reflowed like an EPUB.
    case reflow
    /// Path B — scanned / fixed-layout. Page images only until the user
    /// explicitly runs OCR ("Make readable" — never automatic, SPEC §7.2).
    case pageModeScanned
}

/// Why a PDF was routed to its path, plus the numbers behind the decision.
/// `reason` is the plain-language line the Book Sheet can show verbatim
/// before a full ingest finishes.
public struct PdfClassification: Codable, Equatable, Sendable {
    public var path: PdfPath
    public var pageCount: Int
    /// Mean embedded-text characters across *all* pages (including blank ones).
    public var averageCharactersPerPage: Double
    /// Fraction of pages carrying at least `minimumCharactersForTextPage` chars.
    public var fractionOfPagesWithText: Double
    public var reason: String

    public init(
        path: PdfPath,
        pageCount: Int,
        averageCharactersPerPage: Double,
        fractionOfPagesWithText: Double,
        reason: String
    ) {
        self.path = path
        self.pageCount = pageCount
        self.averageCharactersPerPage = averageCharactersPerPage
        self.fractionOfPagesWithText = fractionOfPagesWithText
        self.reason = reason
    }
}

/// One chapter of a reflowed PDF. Chapter boundaries come from the PDF
/// outline when present; otherwise the whole document is one chapter and
/// `pageList` is the TOC (SPEC §7.2).
public struct PdfChapterInfo: Codable, Equatable, Sendable {
    public var index: Int
    /// Outline label, or nil for the fallback / pre-first-bookmark chapter.
    public var title: String?
    public var startPageIndex: Int
    /// Inclusive.
    public var endPageIndex: Int
    public var tokenCount: Int

    public init(
        index: Int,
        title: String?,
        startPageIndex: Int,
        endPageIndex: Int,
        tokenCount: Int
    ) {
        self.index = index
        self.title = title
        self.startPageIndex = startPageIndex
        self.endPageIndex = endPageIndex
        self.tokenCount = tokenCount
    }
}

/// One entry of the fallback page-list TOC: where each page's tokens start.
public struct PdfPageListEntry: Codable, Equatable, Sendable {
    public var pageIndex: Int
    /// "Page N" (1-based) — the label the TOC shows.
    public var label: String
    /// First token of this page, or nil if the page contributed no tokens.
    public var startPosition: BookPosition?

    public init(pageIndex: Int, label: String, startPosition: BookPosition?) {
        self.pageIndex = pageIndex
        self.label = label
        self.startPosition = startPosition
    }
}

/// Path A result: a token stream that behaves exactly like an EPUB's
/// (SPEC §7.2). Also the return type of the manual OCR entry point;
/// OCR results have `isOCR == true` and per-page mean confidences.
public struct PdfReflowResult: Codable, Equatable, Sendable {
    public var classification: PdfClassification
    public var chapters: [PdfChapterInfo]
    /// Flat token stream across all chapters, in reading order.
    /// Each token carries its own `chapterIndex` / `tokenIndex`.
    public var tokens: [Token]
    /// Page-list TOC (always populated; the chapter TOC when an outline exists).
    public var pageList: [PdfPageListEntry]
    /// True when produced by Vision OCR via `makeReadable` (SPEC §7.2:
    /// badged "OCR", never silent).
    public var isOCR: Bool
    /// Per-page mean Vision confidence (0...1), one entry per source page.
    /// Empty for born-digital reflow. OCR-only pages with no text record 0.
    public var ocrPageConfidences: [Double]
    /// Always empty from PDF ingestion today: PDFKit gives no reliable
    /// footnote boundaries, so footnote text stays in the stream inline
    /// rather than being guessed at. Kept for contract parity.
    public var footnotes: [FootnoteRef]
    /// SPEC §7.2 Book Sheet line, e.g. "Reflowed · 212 pages → 38 chapters".
    public var bookSheetDescription: String

    public init(
        classification: PdfClassification,
        chapters: [PdfChapterInfo],
        tokens: [Token],
        pageList: [PdfPageListEntry],
        isOCR: Bool,
        ocrPageConfidences: [Double] = [],
        footnotes: [FootnoteRef] = [],
        bookSheetDescription: String
    ) {
        self.classification = classification
        self.chapters = chapters
        self.tokens = tokens
        self.pageList = pageList
        self.isOCR = isOCR
        self.ocrPageConfidences = ocrPageConfidences
        self.footnotes = footnotes
        self.bookSheetDescription = bookSheetDescription
    }

    public var wordCount: Int { tokens.count }

    public func tokens(inChapter chapterIndex: Int) -> [Token] {
        tokens.filter { $0.chapterIndex == chapterIndex }
    }
}

/// The OCR entry point's result — same shape as born-digital reflow,
/// distinguished by `isOCR` / `ocrPageConfidences`.
public typealias PdfOCRResult = PdfReflowResult

/// Path B result (SPEC §7.2): page count + source data for rendering.
/// No tokens exist until the user runs OCR.
public struct PdfPageModeResult: Codable, Equatable, Sendable {
    public var classification: PdfClassification
    public var pageCount: Int
    /// SPEC §7.2 Book Sheet line, e.g. "Scanned · 212 pages — page view, OCR not run".
    public var bookSheetDescription: String
    /// The original PDF bytes, kept so the caller can render pages and
    /// later pass the same data to `makeReadable(pdf:options:)`.
    public var pdfData: Data

    public init(
        classification: PdfClassification,
        pageCount: Int,
        bookSheetDescription: String,
        pdfData: Data
    ) {
        self.classification = classification
        self.pageCount = pageCount
        self.bookSheetDescription = bookSheetDescription
        self.pdfData = pdfData
    }
}

/// `ingest` returns whichever path the classification chose.
public enum PdfIngestResult: Sendable {
    case reflow(PdfReflowResult)
    case pageMode(PdfPageModeResult)

    public var classification: PdfClassification {
        switch self {
        case .reflow(let result): return result.classification
        case .pageMode(let result): return result.classification
        }
    }
}

// MARK: - Errors (SPEC §12: plain language, naming the problem)

public enum PdfIngestionError: Error, Equatable, Sendable {
    /// Bytes are not a readable PDF at all (truncated, wrong format, locked).
    case corrupt(reason: String)
    /// A structurally valid PDF with no pages.
    case emptyDocument
    /// `reflow` was asked for on a scanned PDF. The fix is Path B + OCR.
    case noTextLayer(reason: String)
    case pageOutOfRange(index: Int, pageCount: Int)
    /// Vision OCR could not process a page image.
    case ocrFailed(reason: String)
    /// Page rendering to an image failed.
    case renderingFailed(reason: String)

    public var plainLanguageMessage: String {
        switch self {
        case .corrupt(let reason):
            return "This PDF can't be opened. \(reason)"
        case .emptyDocument:
            return "This PDF has no pages in it."
        case .noTextLayer(let reason):
            return "This PDF has no readable text layer. \(reason)"
        case .pageOutOfRange(let index, let pageCount):
            return "Page \(index + 1) doesn't exist — this PDF has \(pageCount) page\(pageCount == 1 ? "" : "s")."
        case .ocrFailed(let reason):
            return "Reading this page as text didn't work. \(reason)"
        case .renderingFailed(let reason):
            return "This page couldn't be drawn. \(reason)"
        }
    }
}

extension PdfIngestionError: LocalizedError {
    public var errorDescription: String? { plainLanguageMessage }
}

// MARK: - Options

public struct PdfReflowOptions: Sendable {
    /// A line in the top/bottom edge zone repeated (by normalised text,
    /// digits wild-carded) on at least this fraction of pages is stripped
    /// as header/footer (SPEC §7.2).
    public var headerFooterRepetitionThreshold: Double
    /// Repetition stripping only applies at/above this many pages; on a
    /// 1–2 page document "repeated" is meaningless. Standalone page
    /// numbers are stripped regardless (edge lines only).
    public var headerFooterMinimumPages: Int
    /// Fraction of page height at the top and bottom treated as the
    /// header/footer edge zone.
    public var edgeFraction: Double
    /// Best-effort bold/italic detection from PDFKit selection fonts.
    public var extractEmphasis: Bool

    public init(
        headerFooterRepetitionThreshold: Double = 0.6,
        headerFooterMinimumPages: Int = 3,
        edgeFraction: Double = 0.12,
        extractEmphasis: Bool = true
    ) {
        self.headerFooterRepetitionThreshold = headerFooterRepetitionThreshold
        self.headerFooterMinimumPages = headerFooterMinimumPages
        self.edgeFraction = edgeFraction
        self.extractEmphasis = extractEmphasis
    }
}

public struct PdfOCROptions: Sendable {
    /// Vision `recognitionLanguages` (e.g. ["en-US", "fr-FR"]). Nil = Vision's default.
    public var recognitionLanguages: [String]?
    /// Points→pixels when rendering pages for OCR. 3× ≈ 220 dpi on a US Letter page.
    public var renderScale: CGFloat

    public init(recognitionLanguages: [String]? = nil, renderScale: CGFloat = 3) {
        self.recognitionLanguages = recognitionLanguages
        self.renderScale = renderScale
    }
}

/// Wordless rendering formats for Path B page images.
public enum PdfImageFormat: String, Sendable, CaseIterable {
    case png
    case jpeg
}

/// Result of OCR-ing one page image.
public struct PdfOCRPageResult: Sendable, Equatable {
    /// Recognised lines in reading order (top to bottom), joined by "\n".
    public var text: String
    public var lines: [String]
    /// Per-line Vision confidence (0...1), parallel to `lines`.
    public var confidences: [Float]
    public var meanConfidence: Double

    public init(text: String, lines: [String], confidences: [Float], meanConfidence: Double) {
        self.text = text
        self.lines = lines
        self.confidences = confidences
        self.meanConfidence = meanConfidence
    }
}
