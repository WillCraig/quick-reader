import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import OSLog

/// Library home (SPEC §3, §8): Currently Reading shelf first, then All Books,
/// cover grid / list toggle, and a title/author search filter.
/// Full-text search across all books arrives with ingestion/search workstreams.
struct LibraryView: View {
    @Query(sort: \Book.lastReadAt, order: .reverse) private var books: [Book]
    @State private var searchText = ""
    @State private var showsGrid = true
    @State private var showsSettings = false
    @Environment(\.modelContext) private var modelContext
    @State private var showsImporter = false
    @State private var isImporting = false
    @State private var importError: String?
    /// [a11y #36] §12 RTL import notice (plain message, not an error).
    @State private var importNotice: String?
    /// §11 duplicate behavior: "ask" (default) or "replace" (auto-replace).
    @AppStorage("duplicateBehavior") private var duplicateBehavior = "ask"

    /// Files waiting to enter the import pipeline (fileImporter,
    /// Open-in via `incomingURLs`, drag-and-drop). Drained one file at a
    /// time by `runImportQueue` (§7.4, #26/#34).
    @State private var importQueue: [URL] = []
    /// The single prompt currently on screen — partial-import (§12) or
    /// duplicate (§7.4). The import loop suspends on a continuation until
    /// the user answers, so prompts queue strictly one at a time: no
    /// sleep-and-hope race, no lost files, no stacked alerts (#34).
    @State private var pendingPrompt: PendingImportPrompt?
    @State private var promptBox = PromptContinuationBox()
    @State private var isDropTargeted = false
    /// Books known to the running batch (§7.4): seeded from the live
    /// `@Query` list at batch start and updated on every insert, so
    /// per-file duplicate checks always run against the current
    /// library — including files imported earlier in the same batch.
    @State private var batchKnownBooks: [Book] = []
    /// URLs handed in from "Open in Quick Reader" (Mail/Files/AirDrop,
    /// §7.4) via RootView's onOpenURL. Consumed on appear/change.
    @Binding var incomingURLs: [URL]

    init(incomingURLs: Binding<[URL]> = .constant([])) {
        _incomingURLs = incomingURLs
    }

    private struct PendingImportPrompt {
        var kind: Kind
        var prepared: PreparedBook

        enum Kind {
            /// Some chapters parsed, some were skipped (§12).
            case partial
            /// Hash or title/author matches an existing book (§7.4).
            case duplicate(existing: Book, existingIndex: Int, sameHash: Bool)
        }
    }

    enum PromptDecision {
        case replace
        case keepBoth
        case cancel
        case importWhatParsed
    }

    /// Picker types (§7.4): explicit UTIs matching the
    /// CFBundleDocumentTypes declaration — never the filename-extension
    /// lookup, whose `.data` fallback would silently degrade the
    /// picker to all-files. Fallbacks exist only if construction
    /// fails, and say so in the log.
    private var importContentTypes: [UTType] {
        var types: [UTType] = []
        if let epub = UTType("org.idpf.epub-container") {
            types.append(epub)
        } else {
            Logger.library.error("EPUB UTI org.idpf.epub-container unavailable; falling back to extension lookup")
            types.append(UTType(filenameExtension: "epub") ?? .data)
        }
        types.append(.pdf)
        // TXT/Markdown/HTML (SPEC §7.3, issue #48): explicit UTIs,
        // same no-`.data`-fallback rule as EPUB above.
        types.append(.plainText)
        if let markdown = UTType("net.daringfireball.markdown") {
            types.append(markdown)
        } else {
            Logger.library.error("Markdown UTI net.daringfireball.markdown unavailable; falling back to extension lookup")
            types.append(UTType(filenameExtension: "md") ?? .plainText)
        }
        types.append(.html)
        return types
    }

    private var filteredBooks: [Book] {
        guard !searchText.isEmpty else { return books }
        return books.filter {
            $0.title.localizedCaseInsensitiveContains(searchText)
                || $0.author.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var currentlyReading: [Book] {
        filteredBooks.filter { $0.shelf == .currentlyReading }
    }

    var body: some View {
        Group {
            if books.isEmpty {
                emptyState
            } else if filteredBooks.isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else {
                content
            }
        }
        .navigationTitle("Library")
        .searchable(text: $searchText, prompt: "Search title or author")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showsImporter = true
                } label: {
                    if isImporting {
                        ProgressView()
                    } else {
                        Label("Import", systemImage: "plus")
                    }
                }
                .disabled(isImporting)
                // [a11y #36] Explicit label: the importing state swaps the
                // label for a bare ProgressView, which VoiceOver cannot name.
                .accessibilityLabel(isImporting ? "Importing books" : "Import book")
                .accessibilityHint("Choose EPUB or PDF files to add to your library")

                Button {
                    showsGrid.toggle()
                } label: {
                    Label(showsGrid ? "List" : "Grid", systemImage: showsGrid ? "list.bullet" : "square.grid.2x2")
                }
                .accessibilityLabel(showsGrid ? "Show list view" : "Show grid view")
                .accessibilityValue(showsGrid ? "Grid view" : "List view")
                .accessibilityHint("Switch how your books are shown")
            }
            ToolbarItem(placement: .cancellationAction) {
                Button {
                    showsSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .accessibilityHint("Open app settings") // [a11y #36]
            }
        }
        .sheet(isPresented: $showsSettings) {
            NavigationStack {
                SettingsView()
            }
        }
        .fileImporter(
            isPresented: $showsImporter,
            allowedContentTypes: importContentTypes,
            allowsMultipleSelection: true
        ) { result in
            handleImportResult(result)
        }
        .onAppear {
            purgeOrphanedBookFiles()
            consumeIncomingURLs()
        }
        .onChange(of: incomingURLs) {
            consumeIncomingURLs()
        }
        // Drag-and-drop onto Library (§7.4, iPad): file URLs from Files
        // or another app enter the same import queue as the picker.
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        .background(isDropTargeted ? Color.accentColor.opacity(0.08) : Color.clear)
        .alert("Import problem", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) { importError = nil }
        } message: {
            Text(importError ?? "")
        }
        // [a11y #36] §12: an RTL book imports fine and opens in Full Page;
        // say so plainly at import instead of failing or staying silent.
        .alert("Right-to-left book imported", isPresented: Binding(
            get: { importNotice != nil },
            set: { if !$0 { importNotice = nil } }
        )) {
            Button("OK", role: .cancel) { importNotice = nil }
        } message: {
            Text(importNotice ?? "")
        }
        .alert(
            promptAlertTitle,
            isPresented: Binding(
                get: { pendingPrompt != nil },
                set: { if !$0 { resolvePrompt(.cancel) } }
            ),
            presenting: pendingPrompt
        ) { prompt in
            switch prompt.kind {
            case .partial:
                Button("Import what parsed") { resolvePrompt(.importWhatParsed) }
                Button("Cancel", role: .cancel) { resolvePrompt(.cancel) }
            case .duplicate:
                Button("Replace (keep my place if the stream matches)") { resolvePrompt(.replace) }
                Button("Keep both") { resolvePrompt(.keepBoth) }
                Button("Cancel", role: .cancel) { resolvePrompt(.cancel) }
            }
        } message: { prompt in
            Text(promptMessage(prompt))
        }
    }

    private var promptAlertTitle: String {
        switch pendingPrompt?.kind {
        case .partial: "Part of this book could be read"
        case .duplicate: "Duplicate book"
        case nil: "Import"
        }
    }

    private func promptMessage(_ prompt: PendingImportPrompt) -> String {
        switch prompt.kind {
        case .partial:
            let problems = prompt.prepared.warnings.joined(separator: " ")
            return "\u{201C}\(prompt.prepared.title)\u{201D} was only partly readable. \(problems) Import what parsed (\(prompt.prepared.chapters.count) chapter\(prompt.prepared.chapters.count == 1 ? "" : "s")), or cancel? (SPEC \u{00A7}12)"
        case .duplicate(let existing, _, _):
            return "\u{201C}\(prompt.prepared.title)\u{201D} looks like a book you already have (\(existing.title)). Replace it, keep both copies, or cancel (SPEC \u{00A7}7.4)."
        }
    }

    /// Import flow (§7.1/§7.2/§7.4): prepare on the background actor,
    /// offer a partial import when chapters were skipped (§12), then
    /// duplicate-check (hash, then title/author) against the evolving
    /// batch, then insert on main. Every file is processed exactly once;
    /// failures are collected and reported together at the end instead
    /// of overwriting each other.
    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            importError = error.localizedDescription
        case .success(let urls):
            beginImport(urls: urls)
        }
    }

    /// Queues URLs (any route) and starts the drain loop if idle.
    /// Safe to call while a batch is running: URLs append to the queue
    /// and the running loop picks them up.
    @MainActor
    private func beginImport(urls: [URL]) {
        let bookURLs = ImportRouteURLs.bookURLs(from: urls)
        guard !bookURLs.isEmpty else { return }
        importQueue.append(contentsOf: bookURLs)
        guard !isImporting else { return }
        isImporting = true
        batchKnownBooks = books
        Task { @MainActor in
            await runImportQueue()
        }
    }

    @MainActor
    private func runImportQueue() async {
        var errors: [String] = []
        var rtlImported = false // [a11y #36] §12 RTL notice, set at each insert
        while !importQueue.isEmpty {
            let url = importQueue.removeFirst()
            let prepared: PreparedBook
            do {
                prepared = try await BookImporter().prepare(url: url)
            } catch {
                // One bad file never loses the rest of the batch (§12).
                errors.append(error.localizedDescription)
                continue
            }

            if prepared.isPartialImport {
                let decision = await askPrompt(kind: .partial, prepared: prepared)
                guard decision == .importWhatParsed else {
                    await BookImporter().discard(prepared)
                    continue
                }
            }

            // Re-check duplicates against the LIVE batch library for
            // this file: identities rebuilt from batchKnownBooks
            // (updated on every insert above), never a batch-start
            // snapshot — so the same file twice in one multi-select
            // prompts on the second pass instead of importing twice (#34).
            let planner = ImportBatchPlanner(existing: batchKnownBooks.map {
                ExistingBookIdentity(hash: $0.fileHash, title: $0.title, author: $0.author)
            })
            let candidate = ImportCandidateIdentity(prepared: prepared)
            let decision = planner.decision(for: candidate)
            switch decision {
            case .none:
                let book = insertAndScheduleIndex(prepared)
                batchKnownBooks.append(book)
                if prepared.isRTLLanguage { rtlImported = true } // [a11y #36]
            case .duplicate(let index, let sameHash):
                guard batchKnownBooks.indices.contains(index) else {
                    // Planner/library drift (should not happen): import as
                    // new rather than lose the file.
                    let book = insertAndScheduleIndex(prepared)
                    batchKnownBooks.append(book)
                    if prepared.isRTLLanguage { rtlImported = true } // [a11y #36]
                    continue
                }
                let existing = batchKnownBooks[index]
                // §11 duplicate behavior "replace" skips the prompt and
                // replaces in place (place kept when the stream matches).
                if duplicateBehavior == "replace" {
                    let book = insertAndScheduleIndex(prepared, replacing: existing)
                    batchKnownBooks[index] = book
                    if prepared.isRTLLanguage { rtlImported = true } // [a11y #36]
                    continue
                }
                let choice = await askPrompt(
                    kind: .duplicate(existing: existing, existingIndex: index, sameHash: sameHash),
                    prepared: prepared
                )
                switch choice {
                case .replace:
                    let book = insertAndScheduleIndex(prepared, replacing: existing)
                    batchKnownBooks[index] = book
                    if prepared.isRTLLanguage { rtlImported = true } // [a11y #36]
                case .keepBoth:
                    let book = insertAndScheduleIndex(prepared)
                    batchKnownBooks.append(book)
                case .cancel, .importWhatParsed:
                    await BookImporter().discard(prepared)
                }
            }
        }
        isImporting = false
        if rtlImported {
            // [a11y #36] RTL notice wins the single post-batch alert slot;
            // any per-file errors ride along in the same message.
            importNotice = BookLanguagePolicy.rtlNotice
                + (errors.isEmpty ? "" : "\n\n" + errors.joined(separator: "\n\n"))
        } else if !errors.isEmpty {
            importError = errors.joined(separator: "\n\n")
        }
    }

    /// Inserts a prepared book and kicks off its deferred search-index
    /// build (§7.1 step 6 / #24): the book opens immediately; indexing
    /// lands in the background and search falls back to the token
    /// stream until then. Discarded imports never reach here, so a
    /// cancelled prompt can't resurrect files after cleanup.
    @MainActor
    private func insertAndScheduleIndex(_ prepared: PreparedBook, replacing existing: Book? = nil) -> Book {
        let book = BookInserter.insert(prepared, into: modelContext, replacing: existing)
        BookImporter.scheduleSearchIndexPersist(for: prepared)
        return book
    }

    /// Shows one prompt and suspends the import loop until the user
    /// answers — prompts for a multi-file batch resolve strictly
    /// sequentially, in file order, with no timing hacks (#34).
    @MainActor
    private func askPrompt(kind: PendingImportPrompt.Kind, prepared: PreparedBook) async -> PromptDecision {
        await withCheckedContinuation { (continuation: CheckedContinuation<PromptDecision, Never>) in
            pendingPrompt = PendingImportPrompt(kind: kind, prepared: prepared)
            promptBox.continuation = continuation
        }
    }

    @MainActor
    private func resolvePrompt(_ decision: PromptDecision) {
        let continuation = promptBox.continuation
        promptBox.continuation = nil
        pendingPrompt = nil
        continuation?.resume(returning: decision)
    }

    /// "Open in Quick Reader" URLs forwarded by RootView (§7.4).
    @MainActor
    private func consumeIncomingURLs() {
        guard !incomingURLs.isEmpty else { return }
        let urls = incomingURLs
        incomingURLs = []
        beginImport(urls: urls)
    }

    /// Drag-and-drop (§7.4): resolve each provider to a file URL, then
    /// queue the books. Returns true when a drop was accepted at all.
    /// NSItemProvider load completions run off the main actor and the
    /// providers are not Sendable, so collection happens through a
    /// lock-boxed DispatchGroup and the import starts on main.
    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        let group = DispatchGroup()
        let box = DroppedURLsBox()
        for provider in providers {
            group.enter()
            provider.loadObject(ofClass: URL.self) { object, _ in
                if let url = object as? URL {
                    box.append(url)
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            self.isDropTargeted = false
            let urls = box.urls
            guard !urls.isEmpty else { return }
            self.beginImport(urls: urls)
        }
        return true
    }

    /// Sweeps container files no Book record references (orphans from
    /// crashes/cancelled imports, §12). Never runs mid-import, when a
    /// prepared-but-not-yet-inserted file would look unreferenced.
    @MainActor
    private func purgeOrphanedBookFiles() {
        guard !isImporting, pendingPrompt == nil else { return }
        let referenced = Set(books.flatMap { book -> [String] in
            var names = [book.sourceFileName, book.tokenCacheFileName].compactMap { $0 }
            // Live books' persisted search indexes (§9) are referenced
            // too, or the orphan sweep would delete them.
            if let cacheName = book.tokenCacheFileName {
                names.append(BookImporter.searchIndexFileName(forTokenCacheFileName: cacheName))
            }
            return names
        })
        _ = BookImporter.purgeOrphanedFiles(referencedFileNames: referenced)
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if !currentlyReading.isEmpty {
                    Section {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: 16) {
                                ForEach(currentlyReading) { book in
                                    NavigationLink(value: book) {
                                        BookCoverCell(book: book, width: 130)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    } header: {
                        Text("Currently Reading")
                            .font(.title3.weight(.semibold))
                            .accessibilityAddTraits(.isHeader) // [a11y #36]
                    }
                }

                Section {
                    if showsGrid {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 16)], spacing: 20) {
                            ForEach(filteredBooks) { book in
                                NavigationLink(value: book) {
                                    BookCoverCell(book: book)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(filteredBooks.enumerated()), id: \.element.id) { index, book in
                                if index > 0 { Divider() }
                                NavigationLink(value: book) {
                                    BookListRow(book: book)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                } header: {
                    Text("All Books")
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader) // [a11y #36]
                }
            }
            .padding()
        }
        .navigationDestination(for: Book.self) { book in
            BookSheetView(book: book)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No books yet", systemImage: "books.vertical")
        } description: {
            Text("Import a DRM-free EPUB, PDF, TXT, Markdown, or HTML file (SPEC §7) and it will appear here.")
        } actions: {
            Button("Import Book…") { showsImporter = true }
                .buttonStyle(.borderedProminent)
                .accessibilityHint("Choose an EPUB or PDF file to add to your library") // [a11y #36]
        }
    }
}

// MARK: - Cells

struct BookCoverCell: View {
    let book: Book
    var width: CGFloat = 120

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(coverGradient)
                    .frame(width: width, height: width * 1.4)
                    .overlay {
                        VStack(spacing: 4) {
                            Image(systemName: "book.closed.fill")
                                .font(.title2)
                            Text(book.title)
                                .font(.caption.weight(.semibold))
                                .multilineTextAlignment(.center)
                                .lineLimit(3)
                                .padding(.horizontal, 6)
                            Text(book.author)
                                .font(.caption2)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                        }
                        .foregroundStyle(.white.opacity(0.92))
                    }

                Text(book.format.badgeText + (book.isOCR ? " · OCR" : ""))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(6)
            }
            .frame(width: width)

            ProgressView(value: book.progressFraction)
                .tint(.accentColor)
            Text("\(book.progressPercent)%")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(width: width)
        // [a11y #36] One combined element (never fragmented cover texts);
        // label now carries format/OCR too, hint names the destination.
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(book.title), \(book.author), \(book.format.badgeText)\(book.isOCR ? ", OCR" : ""), \(book.progressPercent) percent read")
        .accessibilityHint("Opens book details")
    }

    private var coverGradient: LinearGradient {
        let hues: [Double] = [0.58, 0.08, 0.38, 0.85, 0.45, 0.02]
        var seed = 0
        for scalar in book.title.unicodeScalars { seed += Int(scalar.value) }
        let hue = hues[abs(seed) % hues.count]
        return LinearGradient(
            colors: [
                Color(hue: hue, saturation: 0.55, brightness: 0.45),
                Color(hue: hue, saturation: 0.65, brightness: 0.28),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

struct BookListRow: View {
    let book: Book

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 6)
                .fill(.secondary.opacity(0.15))
                .frame(width: 36, height: 50)
                .overlay { Image(systemName: "book.closed") }

            VStack(alignment: .leading, spacing: 2) {
                Text(book.title).font(.body.weight(.medium)).lineLimit(1)
                Text(book.author).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                Text("\(book.progressPercent)% · \(book.format.badgeText)\(book.isOCR ? " · OCR" : "")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        // [a11y #36] Combine the fragmented row texts into one element,
        // mirroring BookCoverCell's label.
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(book.title), \(book.author), \(book.format.badgeText)\(book.isOCR ? ", OCR" : ""), \(book.progressPercent) percent read")
        .accessibilityHint("Opens book details")
    }
}

#if DEBUG
@MainActor
private func previewContainer() -> ModelContainer {
    PreviewSample.makeContainer()
}

#Preview {
    NavigationStack {
        LibraryView()
    }
    .modelContainer(previewContainer())
}
#endif

/// Holds the import loop's suspended prompt continuation so alert
/// buttons (on the main actor) can resume it exactly once (§7.4, #34).
@MainActor
private final class PromptContinuationBox {
    var continuation: CheckedContinuation<LibraryView.PromptDecision, Never>?
}

private extension Logger {
    static let library = Logger(subsystem: "com.willcraig.QuickReader", category: "library")
}

/// Thread-safe scratch box for URLs resolved by concurrent
/// NSItemProvider load completions during a drop (§7.4).
private final class DroppedURLsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ url: URL) {
        lock.lock()
        storage.append(url)
        lock.unlock()
    }
}
