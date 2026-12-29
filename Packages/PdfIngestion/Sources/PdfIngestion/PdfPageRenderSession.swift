import CoreGraphics
import Foundation
import PDFKit

/// Opens a PDF once and renders many pages from that document (#122).
///
/// The one-shot `PdfIngestor.renderPage` / `renderPageData` APIs still
/// open a fresh document on every call. Use this session when showing
/// sequential pages of the same book so PDFKit parses the file only once.
///
/// PDFKit documents are not safe to use from more than one thread at a
/// time. This actor is the session's serial access rule: every open and
/// render runs on the actor, so callers may share one session across
/// tasks without touching the underlying `PDFDocument`.
public actor PdfPageRenderSession {
    private let document: PDFDocument

    /// Page count of the opened document.
    public var pageCount: Int { document.pageCount }

    public init(pdf data: Data) throws {
        document = try PdfIngestor.openDocument(data: data)
    }

    public init(pdf url: URL) throws {
        document = try PdfIngestor.openDocument(url: url)
    }

    /// Renders one page to a `CGImage` at `scale`× (points → pixels).
    /// Same validation and error behaviour as `PdfIngestor.renderPage`.
    public func renderPage(pageIndex: Int, scale: CGFloat = 2) throws -> CGImage {
        try PdfIngestor.renderPage(document: document, pageIndex: pageIndex, scale: scale)
    }

    /// PNG/JPEG bytes for one rendered page.
    public func renderPageData(
        pageIndex: Int,
        scale: CGFloat = 2,
        format: PdfImageFormat = .png
    ) throws -> Data {
        let image = try renderPage(pageIndex: pageIndex, scale: scale)
        return try PdfIngestor.encode(image: image, format: format)
    }
}
