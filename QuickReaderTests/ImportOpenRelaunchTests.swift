import Foundation
import RsvpEngine
import SwiftData
import Testing
@testable import QuickReader

// Issue #155: import → persisted book → open, and kill/relaunch resume.
// The system file picker cannot be driven reliably from tests, so these
// integration tests skip UIKit and still go through the same production
// seams the app uses: ImportRouteURLs → BookImporter.prepare →
// BookInserter.insert → TokenCacheStore.load (ReaderView open) →
// PositionRestorePolicy + LaunchResumeBook + RootWindowRouting.
// Kill/relaunch here means persist a mid-book position, drop the
// in-memory container, and reconstruct from the same on-disk store.
// Device timing from issue #38 / SPEC §17 is out of scope.

@Suite("Import → open and kill/relaunch resume (#155)")
struct ImportOpenRelaunchTests {
    private let fullWindowHeight = StripLayout.maxHeight
    private let midChapterIndex = 1
    private let midTokenIndex = 4
    private let savedMode = ReaderMode.teleprompter

    @Test("Importing a generated book persists it and opening loads the cache at the start")
    @MainActor
    func importThenOpenLoadsPersistedBookAtStart() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let source = env.incomingDirectory.appendingPathComponent("resume-fixture.epub")
        try makeTwoChapterEPUB().write(to: source)
        let routed = ImportRouteURLs.bookURLs(from: [source])
        #expect(routed == [source])

        let prepared = try await BookImporter().prepare(url: routed[0], directory: env.booksDirectory)
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext
        let book = BookInserter.insert(prepared, into: context)
        try context.save()

        let fetched = try #require(try context.fetch(FetchDescriptor<Book>()).first)
        #expect(fetched.id == book.id)
        #expect(fetched.title == "Generated Resume Fixture")
        #expect(fetched.author == "Test Author")
        #expect(fetched.sourceFileName == prepared.sourceFileName)
        #expect(fetched.tokenCacheFileName == prepared.tokenCacheFileName)

        let cache = try #require(
            TokenCacheStore.load(fileName: fetched.tokenCacheFileName, directory: env.booksDirectory)
        )
        #expect(cache.chapters.count == 2)
        #expect(fetched.wordCount == cache.chapters.reduce(0) { $0 + $1.count })
        #expect(fetched.wordCount > 0)
        #expect(FileManager.default.fileExists(
            atPath: env.booksDirectory.appendingPathComponent(prepared.sourceFileName).path
        ))
        #expect(FileManager.default.fileExists(
            atPath: env.booksDirectory.appendingPathComponent(prepared.tokenCacheFileName).path
        ))

        // Reader open path: load the cache and restore the saved start position.
        let start = restoredPosition(book: fetched, cache: cache, file: nil)
        #expect(start == BookPosition(chapterIndex: 0, tokenIndex: 0))
        #expect(!cache.chapters[0][0].text.isEmpty)

        // Fresh import has not been opened yet: launch stays on Library
        // (`returnedToLibrary` defaults true).
        #expect(env.defaults.object(forKey: SettingsKeys.returnedToLibrary) == nil)
        let destination = RootWindowRouting.destination(
            windowHeight: fullWindowHeight,
            returnedToLibrary: SettingsDefaults.returnedToLibrary,
            stripShowsLibrary: false,
            hasLastBook: true,
            lastBookIsPdfPageMode: fetched.isPdfPageMode
        )
        #expect(destination == .library)
    }

    @Test("Kill/relaunch reconstructs the same imported book, mid-book word, and mode")
    @MainActor
    func killRelaunchRestoresImportedBookWordAndMode() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let persisted = try await persistMidBookSession(env: env)
        defer { TestStore.removeStore(at: persisted.storeURL) }
        let relaunched = try reconstruct(from: persisted, env: env)

        #expect(relaunched.bookID == persisted.bookID)
        #expect(relaunched.title == "Generated Resume Fixture")
        #expect(relaunched.destination == .resumedReader)
        #expect(relaunched.position == persisted.position)
        #expect(relaunched.word == persisted.word)
        #expect(relaunched.mode == savedMode)
    }

    @Test("Relaunch after returning to Library stays on Library even with a saved mid-book position")
    @MainActor
    func relaunchAfterReturningToLibraryShowsLibrary() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let persisted = try await persistMidBookSession(env: env)
        defer { TestStore.removeStore(at: persisted.storeURL) }
        env.defaults.set(true, forKey: SettingsKeys.returnedToLibrary)

        let relaunched = try reconstruct(from: persisted, env: env)
        #expect(relaunched.bookID == persisted.bookID)
        #expect(relaunched.destination == .library)
        #expect(relaunched.position == persisted.position)
        #expect(relaunched.mode == savedMode)
    }

    @Test("LaunchResumeBook prefers lastBookID, then the newest position, then the first book")
    @MainActor
    func launchResumeBookSelectionMatchesRootView() throws {
        let (container, storeURL) = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: storeURL) }
        let context = container.mainContext

        let older = Book(title: "Older", author: "A")
        older.lastReadAt = Date(timeIntervalSince1970: 10)
        older.position = PositionRecord(chapterIndex: 0, tokenIndex: 1)
        older.position?.updatedAt = Date(timeIntervalSince1970: 10)
        let newer = Book(title: "Newer", author: "B")
        newer.lastReadAt = Date(timeIntervalSince1970: 20)
        newer.position = PositionRecord(chapterIndex: 0, tokenIndex: 2)
        newer.position?.updatedAt = Date(timeIntervalSince1970: 20)
        context.insert(older)
        context.insert(newer)
        try context.save()

        let books = [newer, older]
        let positions = [newer.position, older.position].compactMap { $0 }

        #expect(LaunchResumeBook.resolve(
            lastBookID: older.id.uuidString,
            books: books,
            positionsNewestFirst: positions
        )?.id == older.id)
        #expect(LaunchResumeBook.resolve(
            lastBookID: "",
            books: books,
            positionsNewestFirst: positions
        )?.id == newer.id)
        #expect(LaunchResumeBook.resolve(
            lastBookID: "",
            books: books,
            positionsNewestFirst: []
        )?.id == newer.id)
        #expect(LaunchResumeBook.resolve(
            lastBookID: UUID().uuidString,
            books: books,
            positionsNewestFirst: positions
        )?.id == newer.id)
    }

    // MARK: - Session helpers

    private struct Environment {
        var rootDirectory: URL
        var incomingDirectory: URL
        var booksDirectory: URL
        var positionsDirectory: URL
        var defaults: UserDefaults
        var suiteName: String

        func cleanup() {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: rootDirectory)
        }
    }

    private struct PersistedSession {
        var storeURL: URL
        var bookID: UUID
        var cacheFileName: String
        var position: BookPosition
        var word: String
    }

    private struct RelaunchedSession {
        var bookID: UUID
        var title: String
        var destination: RootWindowDestination
        var position: BookPosition
        var word: String
        var mode: ReaderMode
    }

    private func makeEnvironment() throws -> Environment {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("QRImportOpenRelaunch-\(UUID().uuidString)", isDirectory: true)
        let incoming = root.appendingPathComponent("incoming", isDirectory: true)
        let books = root.appendingPathComponent("books", isDirectory: true)
        let positions = root.appendingPathComponent("positions", isDirectory: true)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: books, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: positions, withIntermediateDirectories: true)

        let suiteName = "qr-import-open-relaunch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return Environment(
            rootDirectory: root,
            incomingDirectory: incoming,
            booksDirectory: books,
            positionsDirectory: positions,
            defaults: defaults,
            suiteName: suiteName
        )
    }

    /// Import, open, move to a mid-book word, and persist the same
    /// stores `ReaderView.savePosition` / `loadBook` write: SwiftData
    /// position, crash-safe position file, lastBookID, lastReaderMode,
    /// and returnedToLibrary = false. The in-memory container is dropped
    /// on return so reconstruct must reopen the on-disk store.
    @MainActor
    private func persistMidBookSession(env: Environment) async throws -> PersistedSession {
        let source = env.incomingDirectory.appendingPathComponent("resume-fixture.epub")
        try makeTwoChapterEPUB().write(to: source)
        let routed = ImportRouteURLs.bookURLs(from: [source])
        #expect(routed == [source])
        let prepared = try await BookImporter().prepare(url: routed[0], directory: env.booksDirectory)

        let (container, storeURL) = try TestStore.makeContainer()
        var persisted = false
        defer {
            if !persisted { TestStore.removeStore(at: storeURL) }
        }
        let context = container.mainContext
        let book = BookInserter.insert(prepared, into: context)

        let cache = try #require(
            TokenCacheStore.load(fileName: book.tokenCacheFileName, directory: env.booksDirectory)
        )
        try #require(cache.chapters.indices.contains(midChapterIndex))
        try #require(cache.chapters[midChapterIndex].indices.contains(midTokenIndex))
        let position = BookPosition(chapterIndex: midChapterIndex, tokenIndex: midTokenIndex)
        let word = cache.chapters[midChapterIndex][midTokenIndex].text
        #expect(!word.isEmpty)

        let record = book.position ?? PositionRecord(chapterIndex: 0, tokenIndex: 0)
        if book.position == nil { book.position = record }
        record.chapterIndex = position.chapterIndex
        record.tokenIndex = position.tokenIndex
        record.updatedAt = Date()
        record.lastSessionSeconds = 45
        book.lastReadAt = Date()
        book.shelf = .currentlyReading
        try context.save()

        let positionStore = PositionFileStore(directory: env.positionsDirectory)
        try positionStore.save(PersistedPosition(
            bookID: book.id,
            position: position,
            updatedAt: record.updatedAt,
            sessionSeconds: record.lastSessionSeconds
        ))

        env.defaults.set(book.id.uuidString, forKey: SettingsKeys.lastBookID)
        env.defaults.set(savedMode.rawValue, forKey: SettingsKeys.lastReaderMode)
        env.defaults.set(false, forKey: SettingsKeys.returnedToLibrary)

        persisted = true
        return PersistedSession(
            storeURL: storeURL,
            bookID: book.id,
            cacheFileName: try #require(book.tokenCacheFileName),
            position: position,
            word: word
        )
    }

    @MainActor
    private func reconstruct(from persisted: PersistedSession, env: Environment) throws -> RelaunchedSession {
        let schema = QuickReaderModelContainer.schema
        let configuration = ModelConfiguration(
            schema: schema, url: persisted.storeURL, cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = container.mainContext

        let books = try context.fetch(FetchDescriptor<Book>(
            sortBy: [SortDescriptor(\.lastReadAt, order: .reverse)]
        ))
        let positions = try context.fetch(FetchDescriptor<PositionRecord>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        ))
        let lastBookID = env.defaults.string(forKey: SettingsKeys.lastBookID) ?? SettingsDefaults.lastBookID
        let lastBook = try #require(LaunchResumeBook.resolve(
            lastBookID: lastBookID,
            books: books,
            positionsNewestFirst: positions
        ))

        let returnedToLibrary = env.defaults.object(forKey: SettingsKeys.returnedToLibrary) as? Bool
            ?? SettingsDefaults.returnedToLibrary
        let destination = RootWindowRouting.destination(
            windowHeight: fullWindowHeight,
            returnedToLibrary: returnedToLibrary,
            stripShowsLibrary: false,
            hasLastBook: true,
            lastBookIsPdfPageMode: lastBook.isPdfPageMode
        )

        let cache = try #require(
            TokenCacheStore.load(fileName: persisted.cacheFileName, directory: env.booksDirectory)
        )
        let filePosition = PositionFileStore(directory: env.positionsDirectory).load(bookID: lastBook.id)
        let restored = restoredPosition(book: lastBook, cache: cache, file: filePosition)
        try #require(cache.chapters.indices.contains(restored.chapterIndex))
        try #require(cache.chapters[restored.chapterIndex].indices.contains(restored.tokenIndex))
        let word = cache.chapters[restored.chapterIndex][restored.tokenIndex].text

        let storedMode = env.defaults.string(forKey: SettingsKeys.lastReaderMode)
            ?? env.defaults.string(forKey: SettingsKeys.defaultReadingMode)
            ?? SettingsDefaults.defaultReadingMode
        let mode = ReaderMode(storageValue: storedMode)

        return RelaunchedSession(
            bookID: lastBook.id,
            title: lastBook.title,
            destination: destination,
            position: restored,
            word: word,
            mode: mode
        )
    }

    /// Same inputs `ReaderView.apply(cache:)` feeds `PositionRestorePolicy`.
    private func restoredPosition(
        book: Book,
        cache: TokenCacheFile,
        file: PersistedPosition?
    ) -> BookPosition {
        let stored = book.position.map {
            PositionSnapshot(
                position: $0.bookPosition,
                updatedAt: $0.updatedAt,
                lastSessionSeconds: $0.lastSessionSeconds
            )
        }
        return PositionRestorePolicy.resolvedPosition(
            stored: stored,
            file: file,
            chapterTokenCounts: cache.chapters.map(\.count)
        ) ?? book.bookPosition
    }

    /// Two-chapter STORE EPUB generated in code — no committed book bytes.
    private func makeTwoChapterEPUB() -> Data {
        let container = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Generated Resume Fixture</dc:title><dc:creator>Test Author</dc:creator><dc:language>en</dc:language></metadata>
        <manifest>
        <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
        <item id="ch2" href="chapter2.xhtml" media-type="application/xhtml+xml"/>
        </manifest>
        <spine><itemref idref="ch1"/><itemref idref="ch2"/></spine>
        </package>
        """
        let chapter1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter One</title></head><body>
        <h1>Chapter One</h1>
        <p>Alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu.</p>
        </body></html>
        """
        let chapter2 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter Two</title></head><body>
        <h1>Chapter Two</h1>
        <p>Nu xi omicron pi rho sigma tau upsilon phi chi psi omega extra words here.</p>
        </body></html>
        """
        return StoreZipFixture.makeStoreZip(files: [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(container.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/chapter1.xhtml", Data(chapter1.utf8)),
            ("OEBPS/chapter2.xhtml", Data(chapter2.utf8)),
        ])
    }
}
