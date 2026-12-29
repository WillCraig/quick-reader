import CoreGraphics
import Foundation
import SwiftData
import Testing
@testable import QuickReader

// Issue #237: Path B scanned PDFs must restore the last viewed page after
// leave / kill / relaunch. Page index is stored separately from
// (chapterIndex, tokenIndex) so OCR/text resume is not poisoned if the
// book later becomes readable. PDF bytes are generated in the test.

@Suite("Scanned PDF page save/restore (#237)")
struct PdfPagePositionTests {
    private let midPageIndex = 4
    private let pageCount = 6

    @Test("A never-opened scanned PDF restores page 1")
    func neverOpenedScanDefaultsToFirstPage() {
        #expect(
            PdfPagePositionPolicy.restoredPageIndex(
                storedPageIndex: nil,
                storedUpdatedAt: nil,
                file: nil,
                pageCount: pageCount
            ) == 0
        )
        #expect(PdfPagePositionPolicy.clamped(pageIndex: 0, pageCount: pageCount) == 0)
    }

    @Test("Restored pages clamp to the book's page count")
    func restoredPageClampsToPageCount() {
        #expect(PdfPagePositionPolicy.clamped(pageIndex: 99, pageCount: pageCount) == pageCount - 1)
        #expect(PdfPagePositionPolicy.clamped(pageIndex: -3, pageCount: pageCount) == 0)
        #expect(PdfPagePositionPolicy.clamped(pageIndex: 2, pageCount: 0) == 0)
        #expect(
            PdfPagePositionPolicy.restoredPageIndex(
                storedPageIndex: 99,
                storedUpdatedAt: Date(timeIntervalSince1970: 10),
                file: nil,
                pageCount: pageCount
            ) == pageCount - 1
        )
    }

    @Test("Saving a mid-document page keeps tokenIndex at the text-resume start")
    @MainActor
    func saveDoesNotOverloadTokenIndex() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }

        let book = try await insertGeneratedScan(into: container.mainContext, env: env)
        try PdfPagePositionStore.save(
            book: book,
            pageIndex: midPageIndex,
            context: container.mainContext,
            fileStore: env.positionStore
        )

        #expect(book.position?.pdfPageIndex == midPageIndex)
        #expect(book.position?.chapterIndex == 0)
        #expect(book.position?.tokenIndex == 0)
        let file = try #require(env.positionStore.load(bookID: book.id))
        #expect(file.pdfPageIndex == midPageIndex)
        #expect(file.chapterIndex == 0)
        #expect(file.tokenIndex == 0)
    }

    @Test("Kill/relaunch restores a mid-document scanned page from SwiftData and the crash-safe file")
    @MainActor
    func killRelaunchRestoresMidDocumentPage() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let persisted = try await persistMidPageSession(env: env)
        defer { TestStore.removeStore(at: persisted.storeURL) }

        let restored = try reconstructPage(from: persisted, env: env)
        #expect(restored.bookID == persisted.bookID)
        #expect(restored.isPdfPageMode)
        #expect(restored.pageCount == pageCount)
        #expect(restored.pageIndex == midPageIndex)
        #expect(restored.tokenIndex == 0)
        #expect(restored.chapterIndex == 0)
    }

    @Test("Crash-safe file wins when it is newer than the SwiftData page")
    @MainActor
    func crashSafeFileRestoresNewerPage() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }

        let book = try await insertGeneratedScan(into: container.mainContext, env: env)
        let record = PositionRecord(chapterIndex: 0, tokenIndex: 0)
        record.pdfPageIndex = 1
        record.updatedAt = Date(timeIntervalSince1970: 10)
        book.position = record
        try container.mainContext.save()

        try env.positionStore.save(PersistedPosition(
            bookID: book.id,
            chapterIndex: 0,
            tokenIndex: 0,
            updatedAt: Date(timeIntervalSince1970: 20),
            sessionSeconds: 0,
            pdfPageIndex: midPageIndex
        ))

        #expect(
            PdfPagePositionStore.restoredPageIndex(book: book, fileStore: env.positionStore)
                == midPageIndex
        )
    }

    @Test("Old position files without a page field still load and default to page 1")
    func legacyPositionFileWithoutPageStillLoads() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QRPdfPageLegacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PositionFileStore(directory: dir)
        let bookID = UUID()
        let legacy = PersistedPosition(
            bookID: bookID,
            chapterIndex: 0,
            tokenIndex: 0,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            sessionSeconds: 0
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .deferredToDate
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(legacy).write(to: store.fileURL(for: bookID))

        let loaded = try #require(store.load(bookID: bookID))
        #expect(loaded.pdfPageIndex == nil)
        #expect(
            PdfPagePositionPolicy.restoredPageIndex(
                storedPageIndex: nil,
                storedUpdatedAt: nil,
                file: loaded,
                pageCount: pageCount
            ) == 0
        )
    }

    // MARK: - Session helpers

    private struct Environment {
        var rootDirectory: URL
        var booksDirectory: URL
        var positionStore: PositionFileStore

        func cleanup() {
            try? FileManager.default.removeItem(at: rootDirectory)
        }
    }

    private struct PersistedPageSession {
        var storeURL: URL
        var bookID: UUID
    }

    private struct RestoredPageSession {
        var bookID: UUID
        var isPdfPageMode: Bool
        var pageCount: Int
        var pageIndex: Int
        var chapterIndex: Int
        var tokenIndex: Int
    }

    private func makeEnvironment() throws -> Environment {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("QRPdfPagePosition-\(UUID().uuidString)", isDirectory: true)
        let books = root.appendingPathComponent("books", isDirectory: true)
        let positions = root.appendingPathComponent("positions", isDirectory: true)
        try FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: positions, withIntermediateDirectories: true)
        return Environment(
            rootDirectory: root,
            booksDirectory: books,
            positionStore: PositionFileStore(directory: positions)
        )
    }

    @MainActor
    private func persistMidPageSession(env: Environment) async throws -> PersistedPageSession {
        let (container, storeURL) = try TestStore.makeContainer()
        var persisted = false
        defer {
            if !persisted { TestStore.removeStore(at: storeURL) }
        }
        let book = try await insertGeneratedScan(into: container.mainContext, env: env)
        #expect(book.pdfPageCount == pageCount)
        #expect(
            PdfPagePositionStore.restoredPageIndex(book: book, fileStore: env.positionStore) == 0
        )

        try PdfPagePositionStore.save(
            book: book,
            pageIndex: midPageIndex,
            context: container.mainContext,
            fileStore: env.positionStore
        )
        persisted = true
        return PersistedPageSession(storeURL: storeURL, bookID: book.id)
    }

    @MainActor
    private func reconstructPage(
        from persisted: PersistedPageSession,
        env: Environment
    ) throws -> RestoredPageSession {
        let schema = QuickReaderModelContainer.schema
        let configuration = ModelConfiguration(
            schema: schema, url: persisted.storeURL, cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let books = try container.mainContext.fetch(FetchDescriptor<Book>())
        let book = try #require(books.first { $0.id == persisted.bookID })
        return RestoredPageSession(
            bookID: book.id,
            isPdfPageMode: book.isPdfPageMode,
            pageCount: book.pdfPageCount,
            pageIndex: PdfPagePositionStore.restoredPageIndex(
                book: book,
                fileStore: env.positionStore
            ),
            chapterIndex: book.bookPosition.chapterIndex,
            tokenIndex: book.bookPosition.tokenIndex
        )
    }

    @MainActor
    private func insertGeneratedScan(into context: ModelContext, env: Environment) async throws -> Book {
        let source = env.rootDirectory.appendingPathComponent("scanned-\(UUID().uuidString).pdf")
        try makeBlankPDF(pageCount: pageCount).write(to: source)
        let prepared = try await BookImporter().prepare(url: source, directory: env.booksDirectory)
        #expect(prepared.isPdfPageMode)
        #expect(prepared.pdfPageCount == pageCount)
        let book = BookInserter.insert(prepared, into: context)
        try context.save()
        return book
    }

    /// Image-only PDF generated at test time — no committed fixture bytes.
    private func makeBlankPDF(pageCount: Int) throws -> Data {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PdfPagePositionFixture-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        for _ in 0..<pageCount {
            ctx.beginPDFPage(nil)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return try Data(contentsOf: url)
    }
}
