import Foundation
@_exported import RsvpEngine

// Canonical token contract (Token/PunctuationClass/FootnoteRef/BookPosition)
// lives in RsvpEngine (SPEC §4.2, unified in workstream E); this file
// keeps only PDF-specific types (SPEC §7.2).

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
/// (SPEC §7.2) — except footnotes, which stay inline (see `footnotes`).
/// Also the return type of the manual OCR entry point;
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
    /// Always empty from PDF ingestion: PDFKit gives no reliable
    /// footnote boundaries, so footnote text stays in the stream inline
    /// rather than being guessed at (unlike EPUB, where footnotes are
    /// extracted into popovers). Kept for contract parity — callers/UI
    /// must not promise PDF footnote popovers, because there are none.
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
    /// Bytes are not a readable PDF at all (truncated, wrong format).
    case corrupt(reason: String)
    /// The PDF is password-protected (`PDFDocument.isLocked`): it cannot
    /// be opened without the password, which Quick Reader does not ask for.
    case passwordProtected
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
        case .passwordProtected:
            return "This PDF is password-protected, so it can't be opened. Quick Reader can only open PDFs without a password — please remove the password first."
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
    /// Documented default: a header/footer must repeat on ≥60% of pages.
    public static let defaultHeaderFooterRepetitionThreshold = 0.6
    /// Documented default: top/bottom 12% of the page is the edge zone.
    public static let defaultEdgeFraction = 0.12
    /// Top and bottom zones meet at 0.5 and then classify every line as
    /// an edge, so valid fractions stay strictly below half the page.
    public static let maximumEdgeFraction = 0.5

    /// A line in the top/bottom edge zone repeated (by normalised text,
    /// digits wild-carded) on at least this fraction of pages is stripped
    /// as header/footer (SPEC §7.2). Clamped to `(0, 1]`; non-positive
    /// or non-finite values fall back to the default.
    public var headerFooterRepetitionThreshold: Double {
        didSet {
            headerFooterRepetitionThreshold = Self.clampedRepetitionThreshold(
                headerFooterRepetitionThreshold)
        }
    }
    /// Repetition stripping only applies at/above this many pages; on a
    /// 1–2 page document "repeated" is meaningless. Standalone page
    /// numbers are stripped regardless (edge lines only).
    public var headerFooterMinimumPages: Int
    /// Fraction of page height at the top and bottom treated as the
    /// header/footer edge zone. Clamped to `[0, 0.5)`; `>= 0.5` or
    /// non-finite values fall back to the default so body text is not
    /// treated as a header/footer.
    public var edgeFraction: Double {
        didSet { edgeFraction = Self.clampedEdgeFraction(edgeFraction) }
    }
    /// Best-effort bold/italic detection from PDFKit selection fonts.
    public var extractEmphasis: Bool

    public init(
        headerFooterRepetitionThreshold: Double = 0.6,
        headerFooterMinimumPages: Int = 3,
        edgeFraction: Double = 0.12,
        extractEmphasis: Bool = true
    ) {
        self.headerFooterRepetitionThreshold = Self.clampedRepetitionThreshold(
            headerFooterRepetitionThreshold)
        self.headerFooterMinimumPages = headerFooterMinimumPages
        self.edgeFraction = Self.clampedEdgeFraction(edgeFraction)
        self.extractEmphasis = extractEmphasis
    }

    /// Non-positive thresholds make `count/pages >= threshold` true for
    /// every counted edge line, which strips unique headers/footers.
    static func clampedRepetitionThreshold(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else {
            return defaultHeaderFooterRepetitionThreshold
        }
        return min(value, 1)
    }

    /// `edgeFraction >= 0.5` makes the top and bottom zones cover the
    /// whole page, so repetition stripping can delete body text.
    static func clampedEdgeFraction(_ value: Double) -> Double {
        guard value.isFinite else { return defaultEdgeFraction }
        if value < 0 { return 0 }
        if value >= maximumEdgeFraction { return defaultEdgeFraction }
        return value
    }
}

public struct PdfOCROptions: Sendable {
    /// Documented default render scale (≈220 dpi on US Letter).
    public static let defaultRenderScale: CGFloat = 3

    /// Vision `recognitionLanguages` (e.g. ["en-US", "fr-FR"]). Nil = Vision's default.
    public var recognitionLanguages: [String]?
    /// Points→pixels when rendering pages for OCR. 3× ≈ 220 dpi on a US Letter page.
    /// Non-finite or non-positive values fall back to the default.
    public var renderScale: CGFloat {
        didSet { renderScale = Self.clampedRenderScale(renderScale) }
    }

    public init(recognitionLanguages: [String]? = nil, renderScale: CGFloat = 3) {
        self.recognitionLanguages = recognitionLanguages
        self.renderScale = Self.clampedRenderScale(renderScale)
    }

    static func clampedRenderScale(_ value: CGFloat) -> CGFloat {
        guard value.isFinite, value > 0 else { return defaultRenderScale }
        return value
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
