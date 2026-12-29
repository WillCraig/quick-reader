import CoreGraphics
import CoreText
import Foundation
import PdfIngestion
import SwiftData
import Testing
@testable import QuickReader

// Issue #234: rebuilding caches after OCR must not leave a scanned PDF as
// an empty non-page-mode reader. Token caches never sync, so Settings
// rebuild and ReaderView missing-cache recovery both re-parse the source.
// Fixtures are generated at test time (image-only PDF, original prose);
// no PDF bytes are committed.

@Suite("OCR cache rebuild does not wipe scanned PDFs (#234)")
struct OCRRebuildWipeTests {
    private let fixtureText = "The lighthouse keeper lit the lamp before dawn."

    @Test("Generated image-only PDF imports as page mode with no tokens")
    func generatedScanImportsAsPageMode() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let prepared = try await importScan(into: env)
        #expect(prepared.format == .pdf)
        #expect(prepared.isPdfPageMode)
        #expect(!prepared.isOCR)
        #expect(prepared.wordCount == 0)
        #expect(prepared.chapters.isEmpty)

        let classification = try PdfIngestor.classify(pdf: env.pdfData)
        #expect(classification.path == .pageModeScanned)
        #expect(classification.fractionOfPagesWithText == 0)
    }

    @Test("Rebuild of a never-OCR'd scan stays page mode and does not OCR silently")
    func neverOCRScanRebuildStaysPageMode() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let imported = try await importScan(into: env)
        try FileManager.default.removeItem(
            at: env.directory.appendingPathComponent(imported.tokenCacheFileName)
        )

        let rebuilt = try await BookImporter().rebuild(
            sourceFileName: imported.sourceFileName,
            directory: env.directory,
            previouslyOCR: false
        )
        #expect(rebuilt.isPdfPageMode)
        #expect(!rebuilt.isOCR)
        #expect(rebuilt.wordCount == 0)
        #expect(rebuilt.chapters.isEmpty)
    }

    @Test("Rebuild of an OCR'd scan regenerates readable OCR text from the source")
    func ocrScanRebuildRegeneratesText() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let imported = try await importScan(into: env)
        let ocr = try await BookImporter().makeReadable(
            sourceFileName: imported.sourceFileName, directory: env.directory
        )
        #expect(ocr.isOCR)
        #expect(!ocr.isPdfPageMode)
        #expect(ocr.wordCount > 0)
        #expect(ocrTokensContainFixtureWords(ocr))

        try FileManager.default.removeItem(
            at: env.directory.appendingPathComponent(ocr.tokenCacheFileName)
        )

        let rebuilt = try await BookImporter().rebuild(
            sourceFileName: imported.sourceFileName,
            directory: env.directory,
            previouslyOCR: true
        )
        #expect(rebuilt.isOCR)
        #expect(!rebuilt.isPdfPageMode)
        #expect(rebuilt.wordCount > 0)
        #expect(ocrTokensContainFixtureWords(rebuilt))
        let cache = try #require(
            TokenCacheStore.load(fileName: rebuilt.tokenCacheFileName, directory: env.directory)
        )
        #expect(!cache.chapters.isEmpty)
        #expect(cache.chapters.contains { !$0.isEmpty })
    }

    @Test("Settings rebuild after OCR keeps the book readable")
    @MainActor
    func settingsRebuildAfterOCRKeepsBookReadable() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }

        let book = try await insertOCRScan(into: container.mainContext, env: env)
        #expect(book.isOCR)
        #expect(!book.isPdfPageMode)
        #expect(book.wordCount > 0)

        // Settings → Rebuild token caches: drop the local OCR cache the
        // same way a full rebuild replaces every cache from source.
        if let cacheName = book.tokenCacheFileName {
            BookImporter.removeTokenCacheFiles(
                tokenCacheFileName: cacheName, directory: env.directory
            )
        }

        _ = try await BookCacheRebuild.rebuildAndApply(book: book, directory: env.directory)
        try container.mainContext.save()

        try assertBookRemainsReadable(book, directory: env.directory)
    }

    @Test("ReaderView missing-cache recovery after OCR keeps the book readable")
    @MainActor
    func readerMissingCacheRecoveryAfterOCRKeepsBookReadable() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }

        let book = try await insertOCRScan(into: container.mainContext, env: env)
        if let cacheName = book.tokenCacheFileName {
            BookImporter.removeTokenCacheFiles(
                tokenCacheFileName: cacheName, directory: env.directory
            )
        }
        #expect(TokenCacheStore.load(fileName: book.tokenCacheFileName, directory: env.directory) == nil)

        // ReaderView.loadBook skips rebuild only while page mode is still
        // true. After OCR the flag is false, so a missing cache rebuilds.
        #expect(!book.isPdfPageMode)
        _ = try await BookCacheRebuild.rebuildAndApply(book: book, directory: env.directory)
        try container.mainContext.save()

        try assertBookRemainsReadable(book, directory: env.directory)
    }

    @Test("Second device: OCR Book record with no local cache recovers readable text or page mode")
    @MainActor
    func secondDeviceOCRRecordWithoutCacheRecovers() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }

        let imported = try await importScan(into: env)
        let ocr = try await BookImporter().makeReadable(
            sourceFileName: imported.sourceFileName, directory: env.directory
        )
        // Simulate the first device after Make readable, then drop every
        // local cache file. The synced Book record still says OCR / not
        // page mode; token caches never sync.
        BookImporter.removeTokenCacheFiles(
            tokenCacheFileName: imported.tokenCacheFileName, directory: env.directory
        )
        BookImporter.removeTokenCacheFiles(
            tokenCacheFileName: ocr.tokenCacheFileName, directory: env.directory
        )

        let book = Book(title: imported.title, author: imported.author, format: .pdf)
        book.sourceFileName = imported.sourceFileName
        book.tokenCacheFileName = ocr.tokenCacheFileName
        book.fileHash = imported.fileHash
        book.isOCR = true
        book.isPdfPageMode = false
        book.pdfPageCount = imported.pdfPageCount
        book.wordCount = ocr.wordCount
        book.chapterCount = ocr.chapters.count
        book.ingestionDescription = ocr.ingestionDescription
        container.mainContext.insert(book)
        try container.mainContext.save()

        #expect(book.isOCR)
        #expect(!book.isPdfPageMode)
        #expect(TokenCacheStore.load(fileName: book.tokenCacheFileName, directory: env.directory) == nil)
        #expect(
            FileManager.default.fileExists(
                atPath: env.directory.appendingPathComponent(imported.sourceFileName).path
            )
        )

        _ = try await BookCacheRebuild.rebuildAndApply(book: book, directory: env.directory)
        try container.mainContext.save()

        try assertBookRemainsReadable(book, directory: env.directory)
    }

    @Test("Empty OCR cache after a wipe is treated as missing and recovered")
    @MainActor
    func emptyCacheAfterWipeIsRecovered() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }

        let book = try await insertOCRScan(into: container.mainContext, env: env)
        // Reproduce the pre-fix wipe: point the OCR book at an empty
        // page-mode cache and leave isPdfPageMode false / isOCR true.
        let wiped = try await BookImporter().rebuild(
            sourceFileName: book.sourceFileName ?? "",
            directory: env.directory,
            previouslyOCR: false
        )
        #expect(wiped.isPdfPageMode)
        #expect(wiped.wordCount == 0)
        book.tokenCacheFileName = wiped.tokenCacheFileName
        book.syncChapterRecords(from: wiped)
        try container.mainContext.save()

        let emptyCache = TokenCacheStore.load(
            fileName: book.tokenCacheFileName, directory: env.directory
        )
        #expect(emptyCache?.chapters.allSatisfy(\.isEmpty) ?? true)
        #expect(!book.isPdfPageMode)
        #expect(book.isOCR)

        _ = try await BookCacheRebuild.rebuildAndApply(book: book, directory: env.directory)
        try container.mainContext.save()
        try assertBookRemainsReadable(book, directory: env.directory)
    }

    // MARK: - Helpers

    private struct Environment {
        var directory: URL
        var pdfURL: URL
        var pdfData: Data

        func cleanup() {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeEnvironment() throws -> Environment {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickReaderOCRRebuild-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pdfData = try makeImageOnlyScannedPDF(text: fixtureText)
        let pdfURL = directory.appendingPathComponent("scanned-fixture.pdf")
        try pdfData.write(to: pdfURL)
        return Environment(directory: directory, pdfURL: pdfURL, pdfData: pdfData)
    }

    private func importScan(into env: Environment) async throws -> PreparedBook {
        try await BookImporter().prepare(url: env.pdfURL, directory: env.directory)
    }

    @MainActor
    private func insertOCRScan(into context: ModelContext, env: Environment) async throws -> Book {
        let imported = try await importScan(into: env)
        let book = BookInserter.insert(imported, into: context)
        let ocr = try await BookImporter().makeReadable(
            sourceFileName: imported.sourceFileName, directory: env.directory
        )
        book.isPdfPageMode = false
        book.isOCR = true
        book.ingestionDescription = ocr.ingestionDescription
        let previous = book.tokenCacheFileName
        book.tokenCacheFileName = ocr.tokenCacheFileName
        book.syncChapterRecords(from: ocr)
        try context.save()
        if previous != ocr.tokenCacheFileName {
            BookImporter.removeTokenCacheFiles(
                tokenCacheFileName: previous, directory: env.directory
            )
        }
        #expect(ocrTokensContainFixtureWords(ocr))
        return book
    }

    @MainActor
    private func assertBookRemainsReadable(_ book: Book, directory: URL) throws {
        if book.isPdfPageMode {
            // Honest fallback: page view is back, so Make readable is shown.
            #expect(!book.isOCR)
            return
        }
        #expect(book.isOCR)
        let cache = try #require(
            TokenCacheStore.load(fileName: book.tokenCacheFileName, directory: directory)
        )
        let tokens = cache.chapters.flatMap { $0 }
        #expect(!tokens.isEmpty, "OCR book opened as a text reader with an empty stream")
        #expect(book.wordCount > 0)
        #expect(book.chapterCount > 0)
        let joined = tokens.map(\.text).joined(separator: " ").lowercased()
        #expect(joined.contains("lighthouse") || joined.contains("keeper") || joined.contains("lamp"))
    }

    private func ocrTokensContainFixtureWords(_ prepared: PreparedBook) -> Bool {
        let joined = prepared.chapters.flatMap(\.tokens).map(\.text).joined(separator: " ").lowercased()
        return joined.contains("lighthouse") || joined.contains("keeper") || joined.contains("lamp")
    }

    /// Image-only PDF generated in memory: render original fixture prose to
    /// a bitmap and embed that image as the sole page content. No text layer.
    private func makeImageOnlyScannedPDF(text: String) throws -> Data {
        let pageWidth: CGFloat = 612
        let pageHeight: CGFloat = 792
        let scale: CGFloat = 3
        let pixelWidth = Int((pageWidth * scale).rounded())
        let pixelHeight = Int((pageHeight * scale).rounded())
        guard let bitmap = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw FixtureError.couldNotCreateBitmap
        }
        bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        bitmap.scaleBy(x: scale, y: scale)
        bitmap.setFillColor(CGColor(gray: 0, alpha: 1))
        let font = CTFontCreateWithName("Times-Roman" as CFString, 28, nil)
        let attr = NSAttributedString(string: text, attributes: [.font: font as Any])
        let line = CTLineCreateWithAttributedString(attr as CFAttributedString)
        bitmap.textPosition = CGPoint(x: 72, y: pageHeight - 120)
        CTLineDraw(line, bitmap)
        guard let image = bitmap.makeImage() else {
            throw FixtureError.couldNotFinishBitmap
        }

        let pdfURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickReaderOCRFixture-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: pdfURL) }
        var mediaBox = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
        guard let consumer = CGDataConsumer(url: pdfURL as CFURL),
              let pdf = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw FixtureError.couldNotCreatePDF
        }
        pdf.beginPDFPage(nil)
        pdf.draw(image, in: mediaBox)
        pdf.endPDFPage()
        pdf.closePDF()
        return try Data(contentsOf: pdfURL)
    }

    private enum FixtureError: Error {
        case couldNotCreateBitmap
        case couldNotFinishBitmap
        case couldNotCreatePDF
    }
}
