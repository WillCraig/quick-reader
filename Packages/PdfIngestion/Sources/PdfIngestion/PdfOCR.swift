import Foundation
import PDFKit
import CoreGraphics
import Vision

extension PdfIngestor {

    // MARK: - Manual OCR (SPEC §7.2 Path B → "Make readable")

    /// Runs Vision OCR over every page of a PDF and returns a Path-A
    /// reflow result badged `isOCR == true` with per-page confidences.
    ///
    /// **UI contract (SPEC §7.2): OCR is a user action, never automatic.**
    /// The app must call this only from an explicit user tap ("Make
    /// readable" on the Book Sheet) — never during import, never silently
    /// in the background, and the resulting book must be badged "OCR".
    public static func makeReadable(
        pdf: Data,
        options: PdfOCROptions = PdfOCROptions()
    ) async throws -> PdfReflowResult {
        try await Task.detached(priority: .userInitiated) {
            try makeReadableSync(pdfData: pdf, options: options)
        }.value
    }

    public static func makeReadable(
        pdf: URL,
        options: PdfOCROptions = PdfOCROptions()
    ) async throws -> PdfReflowResult {
        let data = try readData(url: pdf)
        return try await makeReadable(pdf: data, options: options)
    }

    /// Synchronous core of `makeReadable`. Pages are rendered at
    /// `options.renderScale`, OCR'd with Vision (.accurate + language
    /// correction), then fed through the *same* header/footer stripping,
    /// reading-order, paragraph and token assembly as born-digital reflow.
    static func makeReadableSync(pdfData: Data, options: PdfOCROptions) throws -> PdfReflowResult {
        let document = try openDocument(data: pdfData)
        let classification = try classify(document: document)

        var ocrPages: [[ExtractedLine]] = []
        var confidences: [Double] = []
        ocrPages.reserveCapacity(document.pageCount)
        confidences.reserveCapacity(document.pageCount)
        for pageIndex in 0..<document.pageCount {
            let image = try renderPage(
                document: document, pageIndex: pageIndex, scale: options.renderScale)
            let page = try ocrSync(pageImage: image, options: options)
            confidences.append(page.result.meanConfidence)
            var pageLines = page.lines
            for index in pageLines.indices { pageLines[index].pageIndex = pageIndex }
            ocrPages.append(pageLines)
        }
        let stripped = PdfLineExtractor.strippingHeadersFooters(
            pages: ocrPages, options: PdfReflowOptions())
        let ordered = stripped.map(PdfLineExtractor.readingOrder)
        return buildResult(
            document: document,
            classification: classification,
            orderedPages: ordered,
            isOCR: true,
            ocrPageConfidences: confidences
        )
    }

    // MARK: - Per-page OCR

    /// OCRs one page image. Public so the UI can offer per-page OCR
    /// previews/confidences before committing to a full `makeReadable`.
    public static func ocr(
        pageImage: CGImage,
        options: PdfOCROptions = PdfOCROptions()
    ) async throws -> PdfOCRPageResult {
        try await Task.detached(priority: .userInitiated) {
            try ocrSync(pageImage: pageImage, options: options).result
        }.value
    }

    struct OCRPageInternal {
        var lines: [ExtractedLine]
        var result: PdfOCRPageResult
    }

    static func ocrSync(pageImage: CGImage, options: PdfOCROptions) throws -> OCRPageInternal {
        let observations = try recognizeText(in: pageImage, options: options)
        // Reading order: y-desc (Vision bbox origin is bottom-left, y up),
        // then x-asc within the same band. Lines within ~1.5% of image
        // height are treated as the same band for x-ordering purposes
        // by virtue of the y-sort key being the line centre.
        let sorted = observations.sorted { a, b in
            if abs(a.boundingBox.midY - b.boundingBox.midY) > 0.015 {
                return a.boundingBox.midY > b.boundingBox.midY
            }
            return a.boundingBox.minX < b.boundingBox.minX
        }
        var lines: [ExtractedLine] = []
        var confidences: [Float] = []
        for observation in sorted {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let text = PdfLineExtractor.collapseWhitespace(candidate.string)
            guard !text.isEmpty else { continue }
            confidences.append(candidate.confidence)
            // Scale normalised Vision coords into 1000×1000 page space so
            // the shared line machinery (gutter/edge heuristics) applies.
            let box = observation.boundingBox
            let bounds = CGRect(
                x: box.minX * 1000,
                y: box.minY * 1000,
                width: max(box.width * 1000, 1),
                height: max(box.height * 1000, 1)
            )
            lines.append(ExtractedLine(
                text: text,
                bounds: bounds,
                pageRect: CGRect(x: 0, y: 0, width: 1000, height: 1000),
                pageIndex: 0, // rewritten by caller per page
                isBold: false,
                isItalic: false,
                hasReliableBounds: true
            ))
        }
        let mean = confidences.isEmpty
            ? 0.0
            : Double(confidences.reduce(0, +) / Float(confidences.count))
        let result = PdfOCRPageResult(
            text: lines.map(\.text).joined(separator: "\n"),
            lines: lines.map(\.text),
            confidences: confidences,
            meanConfidence: mean
        )
        return OCRPageInternal(lines: lines, result: result)
    }

    private static func recognizeText(
        in image: CGImage,
        options: PdfOCROptions
    ) throws -> [VNRecognizedTextObservation] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if let languages = options.recognitionLanguages {
            request.recognitionLanguages = languages
        }
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw PdfIngestionError.ocrFailed(
                reason: "Vision couldn't read this page (\(error.localizedDescription)).")
        }
        return request.results ?? []
    }
}
