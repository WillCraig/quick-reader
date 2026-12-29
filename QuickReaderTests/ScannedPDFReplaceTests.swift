import CoreGraphics
import Foundation
import SwiftData
import Testing
import RsvpEngine
@testable import QuickReader

// MARK: - Scanned PDF duplicate replace (#238)
//
// Re-importing a scanned PDF runs prepare → ingest → page mode with
// empty chapters. Replace used to copy that empty stream onto the new
// book, throw away an existing OCR cache, and collapse highlights to
// (0,0). These tests pin: same-file replace keeps OCR text and
// annotation positions; a different scan stays honest page mode
// without silently destroying annotations; superseded files are
// removed; last-book / widget resume still names a live book.

@Suite("Scanned PDF replace preserves OCR (#238)")
struct ScannedPDFReplaceTests {

    @Test("Replacing an OCR'd scan with the same file keeps OCR text and highlight position")
    @MainActor
    func sameFileReplaceKeepsOCRAndHighlight() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext

        let pdf = try makeScannedPDF(pageCount: 2, stamp: "scan-a")
        let sourceURL = env.incomingDirectory.appendingPathComponent("scan.pdf")
        try pdf.write(to: sourceURL)

        let imported = try await BookImporter().prepare(url: sourceURL, directory: env.booksDirectory)
        #expect(imported.isPdfPageMode)
        #expect(imported.chapters.isEmpty)
        let original = BookInserter.insert(imported, into: context)
        let ocr = try applyOCR(
            to: original,
            in: context,
            directory: env.booksDirectory,
            words: ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel"]
        )
        let highlight = Highlight(
            chapterIndex: 0, tokenIndex: 3, endTokenIndex: 5,
            text: "delta echo foxtrot", note: "keep me"
        )
        highlight.book = original
        original.highlights = [highlight]
        context.insert(highlight)
        let bookmark = Bookmark(chapterIndex: 0, tokenIndex: 3, label: "here")
        bookmark.book = original
        original.bookmarks = [bookmark]
        context.insert(bookmark)
        original.position = PositionRecord(chapterIndex: 0, tokenIndex: 4, pdfPageIndex: 1)
        original.progressFraction = 0.5
        try context.save()

        let replacement = try await BookImporter().prepare(url: sourceURL, directory: env.booksDirectory)
        #expect(replacement.isPdfPageMode)
        #expect(replacement.fileHash == original.fileHash)
        #expect(replacement.sourceFileName != original.sourceFileName)

        let replaced = BookInserter.insert(
            replacement, into: context, replacing: original,
            directory: env.booksDirectory, defaults: env.defaults, resumeDefaults: env.defaults
        )

        #expect(!replaced.isPdfPageMode)
        #expect(replaced.isOCR)
        #expect(replaced.wordCount == ocr.wordCount)
        #expect(replaced.chapterCount == 1)
        #expect(replaced.bookPosition == BookPosition(chapterIndex: 0, tokenIndex: 4))
        #expect(replaced.position?.pdfPageIndex == 1)

        let cache = try #require(
            TokenCacheStore.load(fileName: replaced.tokenCacheFileName, directory: env.booksDirectory)
        )
        #expect(cache.chapters.count == 1)
        #expect(cache.chapters.first?.map(\.text) == ocr.words)
        #expect(cache.chapters.first?.dropFirst(3).first?.text == "delta")

        let highlights = try context.fetch(FetchDescriptor<Highlight>())
        #expect(highlights.count == 1)
        #expect(highlights.first?.book?.id == replaced.id)
        #expect(highlights.first?.chapterIndex == 0)
        #expect(highlights.first?.tokenIndex == 3)
        #expect(highlights.first?.endTokenIndex == 5)
        #expect(highlights.first?.text == "delta echo foxtrot")

        let bookmarks = try context.fetch(FetchDescriptor<Bookmark>())
        #expect(bookmarks.count == 1)
        #expect(bookmarks.first?.book?.id == replaced.id)
        #expect(bookmarks.first?.chapterIndex == 0)
        #expect(bookmarks.first?.tokenIndex == 3)

        #expect(try context.fetch(FetchDescriptor<Book>()).count == 1)
    }

    @Test("Replacing an OCR'd scan with a different scan stays page mode and keeps annotation indices")
    @MainActor
    func differentScanReplaceKeepsAnnotationIndices() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext

        let firstURL = env.incomingDirectory.appendingPathComponent("scan-a.pdf")
        try makeScannedPDF(pageCount: 2, stamp: "scan-a").write(to: firstURL)
        let imported = try await BookImporter().prepare(url: firstURL, directory: env.booksDirectory)
        let original = BookInserter.insert(imported, into: context)
        _ = try applyOCR(
            to: original,
            in: context,
            directory: env.booksDirectory,
            words: ["one", "two", "three", "four", "five", "six"]
        )
        let highlight = Highlight(
            chapterIndex: 0, tokenIndex: 2, endTokenIndex: 4,
            text: "three four five", note: nil
        )
        highlight.book = original
        original.highlights = [highlight]
        context.insert(highlight)
        original.position = PositionRecord(chapterIndex: 0, tokenIndex: 2, pdfPageIndex: 1)
        try context.save()
        let originalHash = original.fileHash

        let secondURL = env.incomingDirectory.appendingPathComponent("scan-b.pdf")
        try makeScannedPDF(pageCount: 3, stamp: "scan-b").write(to: secondURL)
        let replacement = try await BookImporter().prepare(url: secondURL, directory: env.booksDirectory)
        #expect(replacement.isPdfPageMode)
        #expect(replacement.fileHash != originalHash)

        let replaced = BookInserter.insert(
            replacement, into: context, replacing: original,
            directory: env.booksDirectory, defaults: env.defaults, resumeDefaults: env.defaults
        )

        #expect(replaced.isPdfPageMode)
        #expect(!replaced.isOCR)
        #expect(replaced.wordCount == 0)
        #expect(replaced.pdfPageCount == 3)

        let highlights = try context.fetch(FetchDescriptor<Highlight>())
        #expect(highlights.count == 1)
        #expect(highlights.first?.book?.id == replaced.id)
        #expect(highlights.first?.chapterIndex == 0)
        #expect(highlights.first?.tokenIndex == 2)
        #expect(highlights.first?.endTokenIndex == 4)
        #expect(highlights.first?.text == "three four five")
        #expect(replaced.bookPosition == BookPosition(chapterIndex: 0, tokenIndex: 2))
        #expect(replaced.position?.pdfPageIndex == 1)
    }

    @Test("Successful replace deletes superseded source and cache files")
    @MainActor
    func replaceCleansSupersededFiles() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext

        let sourceURL = env.incomingDirectory.appendingPathComponent("scan.pdf")
        try makeScannedPDF(pageCount: 1, stamp: "cleanup").write(to: sourceURL)
        let imported = try await BookImporter().prepare(url: sourceURL, directory: env.booksDirectory)
        let original = BookInserter.insert(imported, into: context)
        let ocr = try applyOCR(
            to: original,
            in: context,
            directory: env.booksDirectory,
            words: ["keep", "these", "words", "alive"]
        )
        let oldSource = try #require(original.sourceFileName)
        let oldCache = ocr.cacheFileName
        #expect(fileExists(oldSource, in: env.booksDirectory))
        #expect(fileExists(oldCache, in: env.booksDirectory))

        let replacement = try await BookImporter().prepare(url: sourceURL, directory: env.booksDirectory)
        let newSource = replacement.sourceFileName
        let replaced = BookInserter.insert(
            replacement, into: context, replacing: original,
            directory: env.booksDirectory, defaults: env.defaults, resumeDefaults: env.defaults
        )
        let newCache = try #require(replaced.tokenCacheFileName)

        #expect(fileExists(newSource, in: env.booksDirectory))
        #expect(fileExists(newCache, in: env.booksDirectory))
        #expect(!fileExists(oldSource, in: env.booksDirectory))
        #expect(!fileExists(oldCache, in: env.booksDirectory))
        if replacement.tokenCacheFileName != newCache {
            #expect(!fileExists(replacement.tokenCacheFileName, in: env.booksDirectory))
        }
    }

    @Test("Replace rewrites lastBookID and the widget snapshot onto the new book")
    @MainActor
    func replaceRewritesResumePointers() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext

        let sourceURL = env.incomingDirectory.appendingPathComponent("scan.pdf")
        try makeScannedPDF(pageCount: 1, stamp: "resume").write(to: sourceURL)
        let imported = try await BookImporter().prepare(url: sourceURL, directory: env.booksDirectory)
        let original = BookInserter.insert(imported, into: context)
        _ = try applyOCR(
            to: original,
            in: context,
            directory: env.booksDirectory,
            words: ["resume", "word", "stream", "here"]
        )
        original.position = PositionRecord(chapterIndex: 0, tokenIndex: 2)
        original.progressFraction = 0.5
        try context.save()

        env.defaults.set(original.id.uuidString, forKey: SettingsKeys.lastBookID)
        let snapshot = ResumeSnapshot(
            bookID: original.id,
            bookTitle: original.title,
            chapterIndex: 0,
            tokenIndex: 2,
            progressFraction: 0.5
        )
        #expect(ResumeSnapshotStore.save(snapshot, to: env.defaults))

        let replacement = try await BookImporter().prepare(url: sourceURL, directory: env.booksDirectory)
        let replaced = BookInserter.insert(
            replacement, into: context, replacing: original,
            directory: env.booksDirectory, defaults: env.defaults, resumeDefaults: env.defaults
        )

        #expect(env.defaults.string(forKey: SettingsKeys.lastBookID) == replaced.id.uuidString)
        let rewritten = try #require(ResumeSnapshotStore.load(from: env.defaults))
        #expect(rewritten.bookID == replaced.id)
        #expect(rewritten.bookID != original.id)
        let books = try context.fetch(FetchDescriptor<Book>())
        #expect(books.map(\.id) == [replaced.id])
        #expect(LaunchResumeBook.resolve(
            lastBookID: env.defaults.string(forKey: SettingsKeys.lastBookID) ?? "",
            books: books,
            positionsNewestFirst: []
        )?.id == replaced.id)
    }

    // MARK: Helpers

    private struct Environment {
        var rootDirectory: URL
        var incomingDirectory: URL
        var booksDirectory: URL
        var defaults: UserDefaults
        var suiteName: String

        func cleanup() {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: rootDirectory)
        }
    }

    private struct OCRState {
        var cacheFileName: String
        var words: [String]
        var wordCount: Int { words.count }
    }

    private func makeEnvironment() throws -> Environment {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("QRScannedPDFReplace-\(UUID().uuidString)", isDirectory: true)
        let incoming = root.appendingPathComponent("incoming", isDirectory: true)
        let books = root.appendingPathComponent("books", isDirectory: true)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
        let suiteName = "qr-scanned-pdf-replace-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return Environment(
            rootDirectory: root,
            incomingDirectory: incoming,
            booksDirectory: books,
            defaults: defaults,
            suiteName: suiteName
        )
    }

    /// Image-free PDF bytes generated at test time. Empty pages classify
    /// as Path B scanned (no text layer), matching PdfIngestion fixtures.
    private func makeScannedPDF(pageCount: Int, stamp: String) throws -> Data {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("qr-scan-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw ImporterError.unreadable("Could not create a scanned PDF fixture.")
        }
        for page in 0..<pageCount {
            ctx.beginPDFPage(nil)
            // Unique stamp so two fixtures never share a file hash.
            let mark = "\(stamp)-\(page)"
            if let data = mark.data(using: .utf8) {
                ctx.addDocumentMetadata(data as CFData)
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return try Data(contentsOf: url)
    }

    /// Puts a page-mode import into the post-"Make readable" state
    /// without running Vision: writes an OCR token cache and updates
    /// the book the same way ReaderView.makeReadable does.
    @MainActor
    private func applyOCR(
        to book: Book,
        in context: ModelContext,
        directory: URL,
        words: [String]
    ) throws -> OCRState {
        let tokens = words.enumerated().map { index, word in
            Token(text: word, chapterIndex: 0, tokenIndex: index)
        }
        let cacheName = UUID().uuidString + ".tokens.json"
        TokenCacheStore.save(
            TokenCacheFile(chapters: [tokens], chapterTitles: ["OCR Chapter"]),
            fileName: cacheName,
            directory: directory
        )
        let previousCache = book.tokenCacheFileName
        book.isPdfPageMode = false
        book.isOCR = true
        book.ingestionDescription = "OCR · \(book.pdfPageCount) pages → 1 chapter"
        book.tokenCacheFileName = cacheName
        book.wordCount = tokens.count
        book.chapterCount = 1
        book.chapters = [
            ChapterInfoRecord(chapterIndex: 0, title: "OCR Chapter", tokenCount: tokens.count)
        ]
        book.position = PositionRecord(chapterIndex: 0, tokenIndex: 0)
        try context.save()
        if let previousCache, previousCache != cacheName {
            BookImporter.removeTokenCacheFiles(tokenCacheFileName: previousCache, directory: directory)
        }
        return OCRState(cacheFileName: cacheName, words: words)
    }

    private func fileExists(_ name: String, in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
    }
}
