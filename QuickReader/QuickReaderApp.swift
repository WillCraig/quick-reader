import SwiftUI
import RsvpEngine
import SwiftData
import os

private let launchLogger = Logger(subsystem: "com.willcraig.QuickReader", category: "launch")

/// App entry (SPEC §2, §3, §15): SwiftUI shell, window-size adaptive.
///
/// SPEC §2 defines three iPad window shapes — Strip (~90–220 pt tall, RSVP
/// only), Half (RSVP + peek/text), Full (Library / full page) — and the UI
/// adapts to the window, not the device. The scaffold implements the coarsest
/// honest version: a short window shows the reader placeholder (strip) with
/// the latest saved position; anything taller shows the Library. The real
/// strip renderer, resize pause/resume, and last-mode restore (SPEC §2–§3)
/// land with workstream E.
@main
struct QuickReaderApp: App {
    /// SwiftData container per SPEC §9 (workstream F): CloudKit mirroring
    /// (`iCloud.com.willcraig.QuickReader`, via entitlements) when the §11
    /// iCloud gate is on, local-only otherwise, in-memory for previews/tests.
    /// CloudKit creation failure falls back to local-only; see
    /// `SyncContainerPlan` / `ModelContainerFactory` and SYNC.md.
    /// Nil only when even the last-resort in-memory store failed to
    /// build (#90): `body` then shows a launch-error screen instead of
    /// trapping — a store failure must never crash launch.
    let modelContainer: ModelContainer?

    init() {
        // --- fonts-themes #30 delimited hook: imported fonts ---
        // Re-register user-imported fonts (process scope) from the
        // Fonts directory so picker choices survive relaunch (§10).
        _ = ImportedFontStore.registerAllImportedFonts()
        // --- End fonts-themes #30 delimited hook ---
        // #103: warm the ubiquity container off the main thread. Launch
        // must not wait on `url(forUbiquityContainerIdentifier:)`.
        BookFileStore.prefetchUbiquityContainer()
        modelContainer = Self.resolveLaunchContainer()
    }

    /// Launch container resolution (#90): primary launch store, then
    /// the last-resort in-memory store (previews/tests path), else nil
    /// after logging both errors. Builders are injectable so the
    /// double-failure path is testable without breaking the real store.
    static func resolveLaunchContainer(
        makePrimary: () throws -> ModelContainer = { try ModelContainerFactory.makeForLaunch().container },
        makeFallback: () throws -> ModelContainer = { try QuickReaderModelContainer.make(inMemoryOnly: true) }
    ) -> ModelContainer? {
        do {
            return try makePrimary()
        } catch {
            launchLogger.error("Launch container failed, trying in-memory fallback: \(error.localizedDescription, privacy: .public)")
            do {
                return try makeFallback()
            } catch {
                launchLogger.error("In-memory fallback container also failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            if let modelContainer {
                RootView()
                    .modelContainer(modelContainer)
            } else {
                // #90: surface the launch failure instead of crashing.
                ContentUnavailableView(
                    "Couldn't open your library",
                    systemImage: "exclamationmark.triangle",
                    description: Text("Quick Reader couldn't create its local store. Relaunch the app; if this keeps happening, reinstall it — your book files are not affected.")
                )
            }
        }
    }
}

/// Root window destination (#115). Strip shape used to ignore Library
/// entirely, so the placeholder's Back to Library button had nowhere
/// to go. `stripShowsLibrary` is the in-session result of that tap.
enum RootWindowDestination: Equatable {
    case library
    case resumedReader
    case stripReader
    case stripPlaceholder
}

/// Last-book selection `RootView` uses on launch (§3 resume rule).
enum LaunchResumeBook {
    static func resolve(
        lastBookID: String,
        books: [Book],
        positionsNewestFirst: [PositionRecord]
    ) -> Book? {
        if !lastBookID.isEmpty, let uuid = UUID(uuidString: lastBookID),
           let match = books.first(where: { $0.id == uuid }) {
            return match
        }
        // Fall back to the book owning the most recently updated position.
        if let position = positionsNewestFirst.first {
            return books.first(where: { $0.id == position.book?.id })
        }
        return books.first
    }
}

enum RootWindowRouting {
    /// State flags after "Open in Quick Reader" hands us a file. Setting
    /// `stripShowsLibrary` too makes strip routing mount LibraryView so
    /// the queued import is visible instead of staying behind the strip
    /// reader/placeholder (#245).
    struct FileOpenFlags: Equatable {
        var returnedToLibrary: Bool
        var stripShowsLibrary: Bool
    }

    static func fileOpenFlags() -> FileOpenFlags {
        FileOpenFlags(returnedToLibrary: true, stripShowsLibrary: true)
    }

    static func destination(
        windowHeight: CGFloat,
        returnedToLibrary: Bool,
        stripShowsLibrary: Bool,
        hasLastBook: Bool,
        lastBookIsPdfPageMode: Bool
    ) -> RootWindowDestination {
        if windowHeight < StripLayout.maxHeight {
            // Strip launch still opens the last book / placeholder even
            // when the persisted resume flag says Library. Only an
            // explicit Back to Library tap (`stripShowsLibrary`) leaves
            // the strip surface.
            if stripShowsLibrary {
                return .library
            }
            if hasLastBook && !lastBookIsPdfPageMode {
                return .stripReader
            }
            return .stripPlaceholder
        }
        if !returnedToLibrary && hasLastBook {
            return .resumedReader
        }
        return .library
    }
}

private struct RootView: View {
    @Query(sort: \PositionRecord.updatedAt, order: .reverse) private var positions: [PositionRecord]
    @Query(sort: \Book.lastReadAt, order: .reverse) private var books: [Book]
    @AppStorage(SettingsKeys.lastBookID) private var lastBookID = SettingsDefaults.lastBookID
    @AppStorage(SettingsKeys.returnedToLibrary) private var returnedToLibrary = SettingsDefaults.returnedToLibrary
    /// In-session strip Back to Library (#115). Distinct from the
    /// persisted resume flag so a strip launch still opens the last book.
    @State private var stripShowsLibrary = false
    /// EPUB/PDF files handed to us by "Open in Quick Reader" (Mail /
    /// Files / AirDrop, SPEC §7.4 #26), forwarded to LibraryView which
    /// owns the import queue. Held here so a file that arrives while
    /// the strip/reader is showing imports once Library appears.
    @State private var pendingIncomingURLs: [URL] = []

    // --- Resume Widget (#17) delimited block: widget deep link (§4.6) ---
    /// Exact-position resume request from a `quickreader://resume` tap,
    /// handed to ReaderView as a one-shot initial position. Cleared by
    /// the epoch task in `body` (and harmlessly redundant with the
    /// SwiftData position update in `handleResumeLink`), so it can
    /// never resurrect a stale position on a later open.
    @State private var pendingResumeRequest: ResumeDeepLinkRequest?
    @State private var pendingResumeEpoch = 0

    private func resumePosition(for book: Book) -> BookPosition? {
        guard let pendingResumeRequest,
              pendingResumeRequest.bookID == book.id,
              let resume = pendingResumeRequest.resumePosition else { return nil }
        return BookPosition(chapterIndex: resume.chapterIndex, tokenIndex: resume.tokenIndex)
    }

    /// Widget tap (§3 resume rule): point the resume branch at the
    /// linked book, persist the exact linked position as the book's
    /// SwiftData position (so even the §9 restore resolver lands
    /// there), and hand ReaderView the same position as a one-shot
    /// override. A bare link (no book) just applies the §3 rule.
    private func handleResumeLink(_ request: ResumeDeepLinkRequest) {
        if let bookID = request.bookID {
            lastBookID = bookID.uuidString
            if let chapterIndex = request.chapterIndex,
               let tokenIndex = request.tokenIndex,
               let book = books.first(where: { $0.id == bookID }) {
                let record = book.position ?? PositionRecord(chapterIndex: 0, tokenIndex: 0)
                if book.position == nil { book.position = record }
                record.chapterIndex = chapterIndex
                record.tokenIndex = tokenIndex
                record.updatedAt = Date()
                modelContext.saveOrLog("save resume-widget position")
            }
        }
        returnedToLibrary = false
        stripShowsLibrary = false
        pendingResumeRequest = request
        pendingResumeEpoch &+= 1
    }
    // --- End Resume Widget (#17) delimited block ---

    // --- Steering RUN 2 (#6) delimited block: strip-window "Make readable" ---
    @Environment(\.modelContext) private var modelContext
    @State private var isMakingReadableInStrip = false

    /// Mirrors ReaderView.makeReadable(): BookImporter OCR + book refresh.
    private func makeReadableFromStrip(_ book: Book) async {
        guard !isMakingReadableInStrip, let source = book.sourceFileName else { return }
        isMakingReadableInStrip = true
        defer { isMakingReadableInStrip = false }
        guard let prepared = try? await BookImporter().makeReadable(sourceFileName: source) else { return }
        book.isPdfPageMode = false
        book.isOCR = true
        book.ingestionDescription = prepared.ingestionDescription
        // #96: delete the superseded cache (+ index) once the new
        // record has saved, like ReaderView.makeReadable().
        let previousTokenCacheFileName = book.tokenCacheFileName
        book.tokenCacheFileName = prepared.tokenCacheFileName
        book.syncChapterRecords(from: prepared)
        book.position = PositionRecord(chapterIndex: 0, tokenIndex: 0)
        if modelContext.saveOrLog("save OCR text from strip"),
           previousTokenCacheFileName != prepared.tokenCacheFileName {
            BookImporter.removeTokenCacheFiles(
                tokenCacheFileName: previousTokenCacheFileName)
        }
        BookImporter.scheduleSearchIndexPersist(for: prepared)
    }
    // --- End steering RUN 2 (#6) delimited block ---

    private var lastBook: Book? {
        LaunchResumeBook.resolve(
            lastBookID: lastBookID,
            books: books,
            positionsNewestFirst: positions
        )
    }

    private func returnToLibraryFromStrip() {
        returnedToLibrary = true
        stripShowsLibrary = true
    }

    private var libraryStack: some View {
        NavigationStack {
            LibraryView(incomingURLs: $pendingIncomingURLs)
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let destination = RootWindowRouting.destination(
                windowHeight: proxy.size.height,
                returnedToLibrary: returnedToLibrary,
                stripShowsLibrary: stripShowsLibrary,
                hasLastBook: lastBook != nil,
                lastBookIsPdfPageMode: lastBook?.isPdfPageMode ?? false
            )
            Group {
                switch destination {
                case .stripReader:
                    if let book = lastBook {
                        // --- Resume Widget (#17) delimited: exact-position override ---
                        ReaderView(book: book, resumePosition: resumePosition(for: book), resumeModeRaw: pendingResumeRequest?.modeRaw)
                    } else {
                        libraryStack
                    }
                case .stripPlaceholder:
                    if let book = lastBook, book.isPdfPageMode {
                        // Steering RUN 2 (#6): only the page-mode branch gets OCR.
                        ReaderPlaceholderView(
                            bookTitle: book.title,
                            position: book.bookPosition,
                            onMakeReadable: { Task { await makeReadableFromStrip(book) } },
                            onBackToLibrary: returnToLibraryFromStrip
                        )
                    } else {
                        ReaderPlaceholderView(
                            bookTitle: lastBook?.title ?? "No book open",
                            position: lastBook?.bookPosition ?? BookPosition(chapterIndex: 0, tokenIndex: 0),
                            onBackToLibrary: returnToLibraryFromStrip
                        )
                    }
                case .resumedReader:
                    if let book = lastBook {
                        // Resume rule (§3): relaunch returns to last book/mode unless
                        // the user explicitly went to Library last session.
                        NavigationStack {
                            // --- Resume Widget (#17) delimited: exact-position override ---
                            ReaderView(book: book, resumePosition: resumePosition(for: book), resumeModeRaw: pendingResumeRequest?.modeRaw)
                        }
                    } else {
                        libraryStack
                    }
                case .library:
                    libraryStack
                }
            }
            // §2/§4.6: the window size, measured outside every NavigationStack,
            // for the reader's window-shape + resize-pause decisions (its own
            // toolbar collapsing must never look like a window resize).
            .environment(\.qrWindowSize, proxy.size)
            .onChange(of: proxy.size.height < StripLayout.maxHeight) { _, isStrip in
                if !isStrip {
                    stripShowsLibrary = false
                }
            }
        }
        // "Open in Quick Reader" from Mail/Files/AirDrop (§7.4, #26):
        // CFBundleDocumentTypes in project.yml routes those files here.
        // Switch to Library so the import (and any duplicate prompt)
        // is visible; multiple files queue in arrival order.
        .onOpenURL { url in
            // --- Resume Widget (#17) delimited block: widget tap resumes
            // the last book/word (§4.6). Checked first; file URLs never
            // parse as resume links (ResumeDeepLink.parse), so the §7.4
            // import handling below is unchanged. ---
            if let request = ResumeDeepLink.parse(url) {
                handleResumeLink(request)
                return
            }
            // --- End Resume Widget (#17) delimited block ---
            guard ImportRouteURLs.isBookURL(url) else { return }
            pendingIncomingURLs.append(url)
            let flags = RootWindowRouting.fileOpenFlags()
            returnedToLibrary = flags.returnedToLibrary
            stripShowsLibrary = flags.stripShowsLibrary
        }
        // --- Resume Widget (#17) delimited: expire the one-shot resume
        // request shortly after a tap (ReaderView also consumes its
        // copy on first load, and handleResumeLink already persisted
        // the position, so expiry can never lose the place). ---
        .task(id: pendingResumeEpoch) {
            guard pendingResumeEpoch > 0, pendingResumeRequest != nil else { return }
            try? await Task.sleep(for: .seconds(2.5))
            pendingResumeRequest = nil
        }
        // --- End Resume Widget (#17) delimited block ---
    }
}
