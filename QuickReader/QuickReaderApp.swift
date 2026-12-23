import SwiftUI
import RsvpEngine
import SwiftData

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
    let modelContainer: ModelContainer

    init() {
        // --- fonts-themes #30 delimited hook: imported fonts ---
        // Re-register user-imported fonts (process scope) from the
        // Fonts directory so picker choices survive relaunch (§10).
        _ = ImportedFontStore.registerAllImportedFonts()
        // --- End fonts-themes #30 delimited hook ---
        do {
            modelContainer = try ModelContainerFactory.makeForLaunch().container
        } catch {
            // Last-resort in-memory store so the shell still launches (previews/tests path).
            modelContainer = try! QuickReaderModelContainer.make(inMemoryOnly: true)
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .modelContainer(modelContainer)
        }
    }
}

private struct RootView: View {
    @Query(sort: \PositionRecord.updatedAt, order: .reverse) private var positions: [PositionRecord]
    @Query(sort: \Book.lastReadAt, order: .reverse) private var books: [Book]
    @AppStorage("lastBookID") private var lastBookID = ""
    @AppStorage("returnedToLibrary") private var returnedToLibrary = true
    /// EPUB/PDF files handed to us by "Open in Quick Reader" (Mail /
    /// Files / AirDrop, SPEC §7.4 #26), forwarded to LibraryView which
    /// owns the import queue. Held here so a file that arrives while
    /// the strip/reader is showing imports once Library appears.
    @State private var pendingIncomingURLs: [URL] = []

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
        book.tokenCacheFileName = prepared.tokenCacheFileName
        book.wordCount = prepared.wordCount
        book.chapterCount = prepared.chapters.count
        book.chapters = prepared.chapters.enumerated().map {
            ChapterInfoRecord(chapterIndex: $0.offset, title: $0.element.title, tokenCount: $0.element.tokens.count)
        }
        book.position = PositionRecord(chapterIndex: 0, tokenIndex: 0)
        try? modelContext.save()
    }
    // --- End steering RUN 2 (#6) delimited block ---

    private var lastBook: Book? {
        if !lastBookID.isEmpty, let uuid = UUID(uuidString: lastBookID),
           let match = books.first(where: { $0.id == uuid }) {
            return match
        }
        // Fall back to the book owning the most recently updated position.
        if let position = positions.first {
            return books.first(where: { $0.id == position.book?.id })
        }
        return books.first
    }

    var body: some View {
        GeometryReader { proxy in
            if proxy.size.height < 260 {
                // Strip shape (§2): RSVP only, minimal chrome.
                if let book = lastBook, !book.isPdfPageMode {
                    ReaderView(book: book)
                } else if let book = lastBook, book.isPdfPageMode {
                    // Steering RUN 2 (#6): only the page-mode branch gets OCR.
                    ReaderPlaceholderView(
                        bookTitle: book.title,
                        position: book.bookPosition,
                        onMakeReadable: { Task { await makeReadableFromStrip(book) } }
                    )
                } else {
                    ReaderPlaceholderView(
                        bookTitle: lastBook?.title ?? "No book open",
                        position: lastBook?.bookPosition ?? BookPosition(chapterIndex: 0, tokenIndex: 0)
                    )
                }
            } else if !returnedToLibrary, let book = lastBook {
                // Resume rule (§3): relaunch returns to last book/mode unless
                // the user explicitly went to Library last session.
                NavigationStack {
                    ReaderView(book: book)
                }
            } else {
                NavigationStack {
                    LibraryView(incomingURLs: $pendingIncomingURLs)
                }
            }
        }
        // "Open in Quick Reader" from Mail/Files/AirDrop (§7.4, #26):
        // CFBundleDocumentTypes in project.yml routes those files here.
        // Switch to Library so the import (and any duplicate prompt)
        // is visible; multiple files queue in arrival order.
        .onOpenURL { url in
            guard ImportRouteURLs.isBookURL(url) else { return }
            pendingIncomingURLs.append(url)
            returnedToLibrary = true
        }
    }
}
