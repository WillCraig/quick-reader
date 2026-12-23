import Foundation
import RsvpEngine
import PDFKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// PDF ingestion entry points (SPEC §7.2). Stateless; every call opens
/// its own `PDFDocument` from the supplied bytes/URL, so one call's
/// document is never shared across threads.
public enum PdfIngestor {

    // MARK: - Document opening

    /// A password-protected PDF opens in PDFKit as a locked document
    /// whose pages yield no text — without this check it would be
    /// misclassified as scanned/page-mode and render blank. Refuse it
    /// with a plain-language error instead (SPEC §12).
    static func checkNotLocked(_ document: PDFDocument) throws {
        guard !document.isLocked else {
            throw PdfIngestionError.passwordProtected
        }
    }

    static func openDocument(data: Data) throws -> PDFDocument {
        guard !data.isEmpty else {
            throw PdfIngestionError.corrupt(reason: "The file is empty.")
        }
        guard let document = PDFDocument(data: data) else {
            throw PdfIngestionError.corrupt(
                reason: "The file may be damaged, truncated, or not really a PDF.")
        }
        try checkNotLocked(document)
        return document
    }

    static func openDocument(url: URL) throws -> PDFDocument {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PdfIngestionError.corrupt(
                reason: "The file at \(url.lastPathComponent) couldn't be read.")
        }
        return try openDocument(data: data)
    }

    // MARK: - Classification (SPEC §7.2, text-density heuristic)

    /// Documented thresholds:
    ///  - a page "has text" with ≥ 20 embedded-text characters,
    ///  - Path A (reflow) requires ≥ 50% of pages to have text AND
    ///    ≥ 100 mean characters across those text pages,
    ///  - everything else is Path B (page mode / scanned).
    /// Title/blank pages are tolerated by judging only text-bearing pages
    /// for density and requiring only a majority of pages to have text.
    enum ClassificationThresholds {
        static let minimumCharactersForTextPage = 20
        static let minimumFractionOfPagesWithText = 0.5
        static let minimumMeanCharactersPerTextPage = 100.0
    }

    static func classify(document: PDFDocument) throws -> PdfClassification {
        try checkNotLocked(document)
        let pageCount = document.pageCount
        guard pageCount > 0 else { throw PdfIngestionError.emptyDocument }

        var characterCounts: [Int] = []
        characterCounts.reserveCapacity(pageCount)
        for index in 0..<pageCount {
            characterCounts.append(document.page(at: index)?.string?.count ?? 0)
        }
        return try classify(pageCharacterCounts: characterCounts)
    }

    /// Classification from per-page embedded-text character counts.
    /// Pure (no PDFKit) so the threshold math is unit-testable exactly.
    ///
    /// The density gate is the mean characters **across text pages**,
    /// summed over text pages only: characters on sub-threshold pages
    /// (a stray page number, a near-blank page) must not inflate it.
    static func classify(pageCharacterCounts: [Int]) throws -> PdfClassification {
        let pageCount = pageCharacterCounts.count
        guard pageCount > 0 else { throw PdfIngestionError.emptyDocument }

        var totalCharacters = 0
        var textPageCharacters = 0
        var textPageCount = 0
        for chars in pageCharacterCounts {
            totalCharacters += chars
            if chars >= ClassificationThresholds.minimumCharactersForTextPage {
                textPageCount += 1
                textPageCharacters += chars
            }
        }
        let fraction = Double(textPageCount) / Double(pageCount)
        let meanPerTextPage = textPageCount > 0
            ? Double(textPageCharacters) / Double(textPageCount) : 0
        let overallAverage = Double(totalCharacters) / Double(pageCount)

        let isReflow = fraction >= ClassificationThresholds.minimumFractionOfPagesWithText
            && meanPerTextPage >= ClassificationThresholds.minimumMeanCharactersPerTextPage
        let path: PdfPath = isReflow ? .reflow : .pageModeScanned
        let reason: String
        switch path {
        case .reflow:
            reason = "Born-digital text layer (avg \(Int(overallAverage.rounded())) chars/page) — reflow"
        case .pageModeScanned:
            if textPageCount == 0 {
                reason = "Scanned — no embedded text found (page view, OCR not run)"
            } else {
                reason = "Too little embedded text to reflow (avg \(Int(overallAverage.rounded())) chars/page) — page view, OCR not run"
            }
        }
        return PdfClassification(
            path: path,
            pageCount: pageCount,
            averageCharactersPerPage: overallAverage,
            fractionOfPagesWithText: fraction,
            reason: reason
        )
    }

    // MARK: - Public API: classify

    public static func classify(pdf: Data) throws -> PdfClassification {
        try classify(document: openDocument(data: pdf))
    }

    public static func classify(pdf: URL) throws -> PdfClassification {
        try classify(document: openDocument(url: pdf))
    }

    // MARK: - Public API: ingest (routes by classification)

    public static func ingest(pdf: Data, options: PdfReflowOptions = PdfReflowOptions()) throws -> PdfIngestResult {
        try ingest(document: openDocument(data: pdf), data: pdf, options: options)
    }

    public static func ingest(pdf: URL, options: PdfReflowOptions = PdfReflowOptions()) throws -> PdfIngestResult {
        let data = try readData(url: pdf)
        return try ingest(document: openDocument(data: data), data: data, options: options)
    }

    static func ingest(document: PDFDocument, data: Data, options: PdfReflowOptions) throws -> PdfIngestResult {
        let classification = try classify(document: document)
        switch classification.path {
        case .reflow:
            return .reflow(try reflow(document: document, classification: classification, options: options))
        case .pageModeScanned:
            return .pageMode(PdfPageModeResult(
                classification: classification,
                pageCount: classification.pageCount,
                bookSheetDescription: scannedBookSheetDescription(pageCount: classification.pageCount),
                pdfData: data
            ))
        }
    }

    static func readData(url: URL) throws -> Data {
        do {
            return try Data(contentsOf: url)
        } catch {
            throw PdfIngestionError.corrupt(
                reason: "The file at \(url.lastPathComponent) couldn't be read.")
        }
    }

    static func scannedBookSheetDescription(pageCount: Int) -> String {
        "Scanned · \(pageCount) page\(pageCount == 1 ? "" : "s") — page view, OCR not run"
    }

    static func reflowedBookSheetDescription(pageCount: Int, chapterCount: Int) -> String {
        "Reflowed · \(pageCount) page\(pageCount == 1 ? "" : "s") → \(chapterCount) chapter\(chapterCount == 1 ? "" : "s")"
    }

    // MARK: - Public API: Path A reflow

    public static func reflow(pdf: Data, options: PdfReflowOptions = PdfReflowOptions()) throws -> PdfReflowResult {
        let document = try openDocument(data: pdf)
        let classification = try classify(document: document)
        return try reflow(document: document, classification: classification, options: options)
    }

    public static func reflow(pdf: URL, options: PdfReflowOptions = PdfReflowOptions()) throws -> PdfReflowResult {
        let document = try openDocument(url: pdf)
        let classification = try classify(document: document)
        return try reflow(document: document, classification: classification, options: options)
    }

    static func reflow(
        document: PDFDocument,
        classification: PdfClassification,
        options: PdfReflowOptions
    ) throws -> PdfReflowResult {
        guard classification.path == .reflow else {
            throw PdfIngestionError.noTextLayer(
                reason: "Open it in page view, then tap “Make readable” to run OCR.")
        }
        var pages: [[ExtractedLine]] = []
        pages.reserveCapacity(document.pageCount)
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            pages.append(PdfLineExtractor.lines(
                for: page, pageIndex: index, extractEmphasis: options.extractEmphasis))
        }
        let stripped = PdfLineExtractor.strippingHeadersFooters(pages: pages, options: options)
        let ordered = stripped.map(PdfLineExtractor.readingOrder)
        return buildResult(
            document: document,
            classification: classification,
            orderedPages: ordered,
            isOCR: false,
            ocrPageConfidences: []
        )
    }

    // MARK: - Public API: Path B page mode

    public static func pageMode(pdf: Data) throws -> PdfPageModeResult {
        let document = try openDocument(data: pdf)
        let classification = try classify(document: document)
        return PdfPageModeResult(
            classification: classification,
            pageCount: classification.pageCount,
            bookSheetDescription: classification.path == .reflow
                ? classification.reason
                : scannedBookSheetDescription(pageCount: classification.pageCount),
            pdfData: pdf
        )
    }

    public static func pageMode(pdf: URL) throws -> PdfPageModeResult {
        try pageMode(pdf: readData(url: pdf))
    }

    /// Renders one page to a `CGImage` at `scale`× (points → pixels).
    /// White background, media box. For the Full Page reader (SPEC §5/§7.2).
    public static func renderPage(pdf: Data, pageIndex: Int, scale: CGFloat = 2) throws -> CGImage {
        try renderPage(document: openDocument(data: pdf), pageIndex: pageIndex, scale: scale)
    }

    public static func renderPage(pdf: URL, pageIndex: Int, scale: CGFloat = 2) throws -> CGImage {
        try renderPage(document: openDocument(url: pdf), pageIndex: pageIndex, scale: scale)
    }

    /// PNG/JPEG bytes for one rendered page.
    public static func renderPageData(
        pdf: Data,
        pageIndex: Int,
        scale: CGFloat = 2,
        format: PdfImageFormat = .png
    ) throws -> Data {
        let image = try renderPage(pdf: pdf, pageIndex: pageIndex, scale: scale)
        return try encode(image: image, format: format)
    }

    public static func renderPageData(
        pdf: URL,
        pageIndex: Int,
        scale: CGFloat = 2,
        format: PdfImageFormat = .png
    ) throws -> Data {
        let image = try renderPage(pdf: pdf, pageIndex: pageIndex, scale: scale)
        return try encode(image: image, format: format)
    }

    static func renderPage(document: PDFDocument, pageIndex: Int, scale: CGFloat) throws -> CGImage {
        guard pageIndex >= 0, pageIndex < document.pageCount else {
            throw PdfIngestionError.pageOutOfRange(index: pageIndex, pageCount: document.pageCount)
        }
        guard let page = document.page(at: pageIndex) else {
            throw PdfIngestionError.pageOutOfRange(index: pageIndex, pageCount: document.pageCount)
        }
        let rect = page.bounds(for: .mediaBox)
        let safeScale = max(scale, 0.1)
        let width = max(1, Int((rect.width * safeScale).rounded()))
        let height = max(1, Int((rect.height * safeScale).rounded()))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw PdfIngestionError.renderingFailed(reason: "The page image couldn't be created.")
        }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: safeScale, y: safeScale)
        context.translateBy(x: -rect.minX, y: -rect.minY)
        page.draw(with: .mediaBox, to: context)
        guard let image = context.makeImage() else {
            throw PdfIngestionError.renderingFailed(reason: "The page image couldn't be finished.")
        }
        return image
    }

    static func encode(image: CGImage, format: PdfImageFormat) throws -> Data {
        let data = NSMutableData()
        let type: CFString
        switch format {
        case .png: type = UTType.png.identifier as CFString
        case .jpeg: type = UTType.jpeg.identifier as CFString
        }
        guard let destination = CGImageDestinationCreateWithData(data, type, 1, nil) else {
            throw PdfIngestionError.renderingFailed(reason: "The page image couldn't be saved.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw PdfIngestionError.renderingFailed(reason: "The page image couldn't be saved.")
        }
        return data as Data
    }

    // MARK: - Chapters (outline, else single-chapter fallback)

    struct ChapterBoundary {
        var title: String?
        var startPageIndex: Int
    }

    /// Flattened PDF outline in document order. Pages before the first
    /// bookmark (if any) become an untitled opening chapter; with no
    /// outline at all, one untitled chapter covers the whole document.
    static func chapterBoundaries(document: PDFDocument) -> [ChapterBoundary] {
        var entries: [(title: String?, pageIndex: Int)] = []
        func visit(_ outline: PDFOutline) {
            for childIndex in 0..<outline.numberOfChildren {
                guard let child = outline.child(at: childIndex) else { continue }
                if let destination = child.destination, let page = destination.page {
                    let label = child.label?.trimmingCharacters(in: .whitespacesAndNewlines)
                    entries.append((label?.isEmpty == false ? label : nil, document.index(for: page)))
                }
                visit(child)
            }
        }
        if let root = document.outlineRoot {
            visit(root)
        }
        // Document order; first bookmark wins when two share a page.
        var seenPages = Set<Int>()
        var boundaries: [ChapterBoundary] = []
        for entry in entries.sorted(by: { $0.pageIndex < $1.pageIndex }) {
            guard entry.pageIndex >= 0, entry.pageIndex < document.pageCount,
                  !seenPages.contains(entry.pageIndex) else { continue }
            seenPages.insert(entry.pageIndex)
            boundaries.append(ChapterBoundary(title: entry.title, startPageIndex: entry.pageIndex))
        }
        if boundaries.isEmpty {
            return [ChapterBoundary(title: nil, startPageIndex: 0)]
        }
        if boundaries[0].startPageIndex > 0 {
            boundaries.insert(ChapterBoundary(title: nil, startPageIndex: 0), at: 0)
        }
        return boundaries
    }

    // MARK: - Result assembly (shared by reflow + OCR)

    /// Builds tokens/chapters/page-list from reading-ordered page lines.
    /// Used by both born-digital reflow and Vision OCR so the two paths
    /// produce identical token-stream shapes (SPEC §7.2: OCR "produces a
    /// Path-A stream").
    static func buildResult(
        document: PDFDocument,
        classification: PdfClassification,
        orderedPages: [[ExtractedLine]],
        isOCR: Bool,
        ocrPageConfidences: [Double]
    ) -> PdfReflowResult {
        let boundaries = chapterBoundaries(document: document)
        let pageCount = classification.pageCount

        var tokens: [Token] = []
        var pageList: [PdfPageListEntry] = []
        var chapterInfos: [PdfChapterInfo] = []

        for (chapterIndex, boundary) in boundaries.enumerated() {
            let endPage = chapterIndex + 1 < boundaries.count
                ? boundaries[chapterIndex + 1].startPageIndex - 1
                : pageCount - 1
            let chapterStartTokenCount = tokens.count
            var chapterSourceLength = 0 // chars so far, paragraphs joined "\n\n"
            var firstParagraphInChapter = true

            var page = boundary.startPageIndex
            while page <= endPage {
                let lines = page < orderedPages.count ? orderedPages[page] : []
                let paragraphs = PdfTokenizer.paragraphs(from: lines)
                var pageStartPosition: BookPosition?
                for paragraph in paragraphs {
                    let (joined, sourceLinePerCharacter) = PdfTokenizer.joinedText(forParagraph: paragraph)
                    let paragraphBase = firstParagraphInChapter ? 0 : chapterSourceLength + 2
                    firstParagraphInChapter = false
                    chapterSourceLength = paragraphBase + joined.count

                    let titleKey = boundary.title.map(ExtractedLine.normalize) ?? ""
                    var tokenRangeStart: Int? = nil
                    var tokenText = ""
                    func flushToken(endCharIndex: Int) {
                        guard let start = tokenRangeStart, !tokenText.isEmpty else { return }
                        let sourceLineIndex = start < sourceLinePerCharacter.count
                            ? sourceLinePerCharacter[start] : 0
                        let sourceLine = paragraph[sourceLineIndex]
                        let isLastTokenOfParagraph = endCharIndex >= joined.count
                            || joined[joined.index(joined.startIndex, offsetBy: endCharIndex)...].firstIndex(where: { !$0.isWhitespace }) == nil
                        let token = Token(
                            text: tokenText,
                            chapterIndex: chapterIndex,
                            tokenIndex: tokens.count - chapterStartTokenCount,
                            characterOffset: paragraphBase + start,
                            isParagraphStart: start == joined.firstIndex(where: { !$0.isWhitespace }).map {
                                joined.distance(from: joined.startIndex, to: $0)
                            },
                            isHeading: !titleKey.isEmpty
                                && ExtractedLine.normalize(sourceLine.text) == titleKey,
                            isItalic: sourceLine.isItalic,
                            isBold: sourceLine.isBold,
                            punctuationClass: PdfTokenizer.punctuationClass(
                                of: tokenText, isParagraphEnd: isLastTokenOfParagraph)
                        )
                        if pageStartPosition == nil {
                            pageStartPosition = BookPosition(
                                chapterIndex: chapterIndex, tokenIndex: token.tokenIndex)
                        }
                        tokens.append(token)
                        tokenRangeStart = nil
                        tokenText = ""
                    }
                    // Split joined text on whitespace, tracking char offsets.
                    let chars = Array(joined)
                    for (charIndex, ch) in chars.enumerated() {
                        if ch.isWhitespace {
                            flushToken(endCharIndex: charIndex)
                        } else {
                            if tokenRangeStart == nil { tokenRangeStart = charIndex }
                            tokenText.append(ch)
                        }
                    }
                    flushToken(endCharIndex: chars.count)
                }
                pageList.append(PdfPageListEntry(
                    pageIndex: page,
                    label: "Page \(page + 1)",
                    startPosition: pageStartPosition
                ))
                page += 1
            }
            chapterInfos.append(PdfChapterInfo(
                index: chapterIndex,
                title: boundary.title,
                startPageIndex: boundary.startPageIndex,
                endPageIndex: max(boundary.startPageIndex, endPage),
                tokenCount: tokens.count - chapterStartTokenCount
            ))
        }
        // Pages are appended chapter-by-chapter in ascending page order,
        // so pageList is already sorted; sort defensively anyway.
        pageList.sort { $0.pageIndex < $1.pageIndex }

        return PdfReflowResult(
            classification: classification,
            chapters: chapterInfos,
            tokens: tokens,
            pageList: pageList,
            isOCR: isOCR,
            ocrPageConfidences: ocrPageConfidences,
            // Intentional: PDF footnotes stay inline in the token stream
            // (PDFKit gives no reliable footnote boundaries — see
            // PdfReflowResult.footnotes). Never promise PDF popovers.
            footnotes: [],
            bookSheetDescription: isOCR
                ? "OCR · \(pageCount) page\(pageCount == 1 ? "" : "s") → \(chapterInfos.count) chapter\(chapterInfos.count == 1 ? "" : "s")"
                : reflowedBookSheetDescription(pageCount: pageCount, chapterCount: chapterInfos.count)
        )
    }
}
