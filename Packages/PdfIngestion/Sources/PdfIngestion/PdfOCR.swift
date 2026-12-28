import CryptoKit
import Foundation
import PDFKit
import CoreGraphics
import Vision

/// Single-flight registry for OCR jobs, keyed by job identity (#88).
///
/// Registering a new job under a key cancels the prior in-flight job with
/// the *same* key, so a second "Make readable" tap on the same book can
/// never run a duplicate full-book OCR alongside the first — while OCR of
/// a different book is left alone. Lock-protected (not actor-isolated) so
/// cancellation can be delivered synchronously from a
/// `withTaskCancellationHandler` closure. Internal plumbing only.
final class PdfOCRJobRegistry<Result: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [String: (id: UUID, task: Task<Result, Error>)] = [:]

    /// Stores `task` as the current job for `key`, cancelling any prior
    /// job registered under the same key.
    func register(key: String, id: UUID, task: Task<Result, Error>) {
        lock.lock()
        let prior = jobs[key]?.task
        jobs[key] = (id: id, task: task)
        lock.unlock()
        prior?.cancel()
    }

    /// Cancels the job for `key` if it is the one identified by `id`.
    func cancel(key: String, id: UUID) {
        lock.lock()
        let task = jobs[key]?.id == id ? jobs[key]?.task : nil
        lock.unlock()
        task?.cancel()
    }

    /// Clears the job for `key` if it is the one identified by `id`.
    func finish(key: String, id: UUID) {
        lock.lock()
        if jobs[key]?.id == id { jobs[key] = nil }
        lock.unlock()
    }

    func isRegistered(key: String, id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return jobs[key]?.id == id
    }
}

enum PdfOCRJobRegistryHolder {
    /// Whole-book OCR jobs, keyed by a digest of the PDF bytes (#88).
    static let bookJobs = PdfOCRJobRegistry<PdfReflowResult>()
}

extension PdfIngestor {

    // MARK: - Cancellable, single-flight task plumbing (#88)

    /// Runs synchronous OCR work on a child task whose cancellation is
    /// explicitly propagated from the caller.
    ///
    /// `Task.detached` (the old code) inherits neither the caller's
    /// cancellation nor its task-locals, so leaving the sheet never stopped
    /// a multi-minute OCR. Here the child is a plain unstructured `Task`
    /// (inherits priority/task-locals from the caller) wrapped in
    /// `withTaskCancellationHandler`: parent cancellation cancels the
    /// child, which checks `Task.checkCancellation()` per page.
    /// Registering also cancels (dedupes) any prior job under `jobKey`
    /// in that registry; the default key is unique per call (no dedupe).
    static func runOCRTask<Result: Sendable>(
        registry: PdfOCRJobRegistry<Result>,
        jobKey: String = UUID().uuidString,
        work: @escaping @Sendable () throws -> Result
    ) async throws -> Result {
        let jobID = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let task = Task(priority: .userInitiated) {
                try Task.checkCancellation()
                return try work()
            }
            registry.register(key: jobKey, id: jobID, task: task)
            do {
                // The handler may have fired before registration; honour a
                // cancellation that landed in that window explicitly.
                if Task.isCancelled { registry.cancel(key: jobKey, id: jobID) }
                try Task.checkCancellation()
                let result = try await task.value
                registry.finish(key: jobKey, id: jobID)
                return result
            } catch {
                registry.finish(key: jobKey, id: jobID)
                throw error
            }
        } onCancel: {
            registry.cancel(key: jobKey, id: jobID)
        }
    }

    /// Identity of a whole-book OCR job: a SHA-256 digest of the PDF bytes,
    /// so re-tapping "Make readable" on the same file dedupes/cancels the
    /// prior run while a different book's OCR is unaffected (#88).
    static func makeReadableJobKey(pdfData: Data) -> String {
        SHA256.hash(data: pdfData).map { String(format: "%02x", $0) }
            .joined()
    }

    // MARK: - Manual OCR (SPEC §7.2 Path B → "Make readable")

    /// Runs Vision OCR over every page of a PDF and returns a Path-A
    /// reflow result badged `isOCR == true` with per-page confidences.
    ///
    /// **UI contract (SPEC §7.2): OCR is a user action, never automatic.**
    /// The app must call this only from an explicit user tap ("Make
    /// readable" on the Book Sheet) — never during import, never silently
    /// in the background, and the resulting book must be badged "OCR".
    ///
    /// Cancellation/dedupe (#88): cancelling the calling task cancels the
    /// OCR (checked per page), and starting OCR again for the same PDF
    /// cancels the prior in-flight run via `PdfOCRJobRegistryHolder.bookJobs`
    /// (keyed by a digest of the bytes), so the same book is never OCR'd
    /// twice at once.
    public static func makeReadable(
        pdf: Data,
        options: PdfOCROptions = PdfOCROptions()
    ) async throws -> PdfReflowResult {
        try await runOCRTask(
            registry: PdfOCRJobRegistryHolder.bookJobs,
            jobKey: makeReadableJobKey(pdfData: pdf)
        ) {
            try makeReadableSync(pdfData: pdf, options: options)
        }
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
    ///
    /// Per-page failures (#140) no longer discard the whole book: the page
    /// contributes an empty slot (confidence 0, alignment preserved) and
    /// is reported in the result's book-sheet description. Only when
    /// *every* page fails is there nothing to return, and that throws
    /// `.ocrFailed` listing the failed pages. Cancellation is never
    /// swallowed as a per-page failure — it always propagates.
    static func makeReadableSync(pdfData: Data, options: PdfOCROptions) throws -> PdfReflowResult {
        try Task.checkCancellation()
        let document = try openDocument(data: pdfData)
        let classification = try classify(document: document)

        let collection = try collectOCRPages(pageCount: document.pageCount) { pageIndex in
            let image = try renderPage(
                document: document, pageIndex: pageIndex, scale: options.renderScale)
            let page = try ocrSync(pageImage: image, options: options)
            return (lines: page.lines, confidence: page.result.meanConfidence)
        }

        guard collection.failedPageIndices.count < document.pageCount else {
            let pages = collection.failedPageIndices.map { "page \($0 + 1)" }
                .joined(separator: ", ")
            throw PdfIngestionError.ocrFailed(
                reason: "None of this book's pages could be read (\(pages)).")
        }

        let stripped = PdfLineExtractor.strippingHeadersFooters(
            pages: collection.pages, options: PdfReflowOptions())
        let ordered = stripped.map(PdfLineExtractor.readingOrder)
        var result = buildResult(
            document: document,
            classification: classification,
            orderedPages: ordered,
            isOCR: true,
            ocrPageConfidences: collection.confidences
        )
        if !collection.failedPageIndices.isEmpty {
            let count = collection.failedPageIndices.count
            result.bookSheetDescription +=
                " · \(count) page\(count == 1 ? "" : "s") couldn't be read"
        }
        return result
    }

    /// Outcome of OCR-ing every page with per-page failure isolation (#140).
    struct OCRPageCollection {
        /// One entry per source page, in page order; failed pages are `[]`.
        var pages: [[ExtractedLine]]
        /// One confidence per source page; failed pages record 0.
        var confidences: [Double]
        /// 0-based indices of pages whose render/OCR threw.
        var failedPageIndices: [Int]
    }

    /// Runs `ocrPage` for each page index, isolating failures per page.
    /// Cancellation always propagates (checked before each page and never
    /// caught as a page failure); any other throw records that page as
    /// failed (empty lines, confidence 0) and the loop continues, so one
    /// bad page cannot discard OCR work for the rest of the book.
    /// Pure orchestration (the per-page closure is injected) so the
    /// isolation/alignment rules are unit-testable without Vision.
    static func collectOCRPages(
        pageCount: Int,
        ocrPage: (Int) throws -> (lines: [ExtractedLine], confidence: Double)
    ) throws -> OCRPageCollection {
        var pages: [[ExtractedLine]] = []
        var confidences: [Double] = []
        var failedPageIndices: [Int] = []
        guard pageCount > 0 else {
            return OCRPageCollection(pages: pages, confidences: confidences,
                                     failedPageIndices: failedPageIndices)
        }
        pages.reserveCapacity(pageCount)
        confidences.reserveCapacity(pageCount)
        for pageIndex in 0..<pageCount {
            try Task.checkCancellation()
            do {
                let page = try ocrPage(pageIndex)
                var lines = page.lines
                for index in lines.indices { lines[index].pageIndex = pageIndex }
                pages.append(lines)
                confidences.append(page.confidence)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                failedPageIndices.append(pageIndex)
                pages.append([])
                confidences.append(0)
            }
        }
        return OCRPageCollection(pages: pages, confidences: confidences,
                                 failedPageIndices: failedPageIndices)
    }

    // MARK: - Per-page OCR

    /// OCRs one page image. Public so the UI can offer per-page OCR
    /// previews/confidences before committing to a full `makeReadable`.
    /// Cancellation of the caller propagates to the OCR promptly (#88);
    /// single-page previews are not deduped against each other.
    public static func ocr(
        pageImage: CGImage,
        options: PdfOCROptions = PdfOCROptions()
    ) async throws -> PdfOCRPageResult {
        try await runOCRTask(registry: PdfOCRJobRegistry<PdfOCRPageResult>()) {
            try ocrSync(pageImage: pageImage, options: options).result
        }
    }

    struct OCRPageInternal {
        var lines: [ExtractedLine]
        var result: PdfOCRPageResult
    }

    // MARK: Reading order for Vision observations (#140)

    /// Height (in normalised image coordinates) of one y-band.
    static let ocrYBandHeight: Double = 0.015

    /// Quantises a normalised `midY` into a y-band index. Bucketing first
    /// (instead of a tolerance comparator) is what makes the ordering a
    /// strict weak ordering: band comparison is a total preorder, unlike
    /// "within ε ⇒ compare x", which is not transitive for close baselines.
    static func ocrYBand(midY: Double) -> Int {
        guard midY.isFinite else { return 0 }
        let scaled = (midY / ocrYBandHeight).rounded(.down)
        if scaled >= Double(Int.max) { return Int.max }
        if scaled < Double(Int.min) { return Int.min }
        return Int(scaled)
    }

    /// Reading order for OCR lines: y-band descending (Vision's bbox origin
    /// is bottom-left, y up), then `minX` ascending within the band, with
    /// `midY` descending and finally the original position as tiebreaks —
    /// a strict weak ordering, deterministic even for near-identical keys.
    /// Non-finite keys are sanitised to 0 so the comparator remains valid.
    static func ocrReadingOrder<T>(
        _ items: [T],
        midY: (T) -> Double,
        minX: (T) -> Double
    ) -> [T] {
        func sanitised(_ value: Double) -> Double { value.isFinite ? value : 0 }
        return items.enumerated()
            .sorted { lhs, rhs in
                let leftBand = ocrYBand(midY: sanitised(midY(lhs.element)))
                let rightBand = ocrYBand(midY: sanitised(midY(rhs.element)))
                if leftBand != rightBand { return leftBand > rightBand }
                let leftX = sanitised(minX(lhs.element))
                let rightX = sanitised(minX(rhs.element))
                if leftX != rightX { return leftX < rightX }
                let leftY = sanitised(midY(lhs.element))
                let rightY = sanitised(midY(rhs.element))
                if leftY != rightY { return leftY > rightY }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    static func ocrSync(pageImage: CGImage, options: PdfOCROptions) throws -> OCRPageInternal {
        try Task.checkCancellation()
        let observations = try recognizeText(in: pageImage, options: options)
        let sorted = ocrReadingOrder(
            observations,
            midY: { Double($0.boundingBox.midY) },
            minX: { Double($0.boundingBox.minX) })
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
