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
    /// #93: a failed SwiftData save on a user-initiated path (import
    /// insert, book removal) — surfaced instead of silently lost.
    @State private var saveErrorMessage: String?
    /// [a11y #36] §12 RTL import notice (plain message, not an error).
    @State private var importNotice: String?
    /// §11 duplicate behavior: "ask" (default) or "replace" (auto-replace).
    @AppStorage(SettingsKeys.duplicateBehavior) private var duplicateBehavior = SettingsDefaults.duplicateBehavior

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
    /// Book whose sheet is showing (cell taps + context-menu Details).
    @State private var detailBook: Book?
    /// Book opened straight into the reader (hero tap, Resume menu).
    @State private var resumeBook: Book?
    /// Book awaiting Remove confirmation (context menu).
    @State private var bookToRemove: Book?
    /// File currently importing, for the progress banner.
    @State private var importingFileName: String?
    @AppStorage(SettingsKeys.defaultWPM) private var defaultWPM = SettingsDefaults.defaultWPM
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
        libraryPresented
    }

    /// Empty / search-miss / shelf content. Split from the modifier
    /// chain so the compiler type-checks each piece on its own.
    private var libraryRoot: some View {
        Group {
            if books.isEmpty {
                emptyState
            } else if filteredBooks.isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else {
                content
            }
        }
    }

    private var libraryNavigation: some View {
        libraryRoot
            .navigationTitle("Library")
            .searchable(text: $searchText, prompt: "Search title or author")
            .safeAreaInset(edge: .top, spacing: 0) {
                if isImporting { importBanner }
            }
            .navigationDestination(item: $detailBook) { book in
                BookSheetView(book: book)
            }
            .fullScreenCover(item: $resumeBook) { book in
                ReaderView(book: book)
            }
    }

    private var libraryChrome: some View {
        libraryNavigation
            .confirmationDialog(
                "Remove this book?",
                isPresented: removeBookPresented,
                presenting: bookToRemove
            ) { book in
                Button("Remove", role: .destructive) { removeBook(book) }
                Button("Cancel", role: .cancel) {}
            } message: { book in
                Text("\u{201C}\(book.title)\u{201D} will disappear from your library (on every device via iCloud). Its files on this device are cleaned up.")
            }
            .toolbar {
                libraryToolbar
            }
            .sheet(isPresented: $showsSettings) {
                NavigationStack {
                    SettingsView()
                }
            }
    }

    private var libraryImportSurface: some View {
        libraryChrome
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
    }

    private var libraryPresented: some View {
        libraryImportSurface
            .alert("Import problem", isPresented: importErrorPresented) {
                Button("OK", role: .cancel) { importError = nil }
            } message: {
                Text(importError ?? "")
            }
            .alert("Couldn't save", isPresented: saveErrorPresented) {
                Button("OK", role: .cancel) { saveErrorMessage = nil }
            } message: {
                Text(saveErrorMessage ?? "")
            }
            // [a11y #36] §12: an RTL book imports fine and opens in Full Page;
            // say so plainly at import instead of failing or staying silent.
            .alert("Right-to-left book imported", isPresented: importNoticePresented) {
                Button("OK", role: .cancel) { importNotice = nil }
            } message: {
                Text(importNotice ?? "")
            }
            .alert(
                promptAlertTitle,
                isPresented: promptPresented,
                presenting: pendingPrompt
            ) { prompt in
                promptAlertActions(prompt)
            } message: { prompt in
                Text(promptMessage(prompt))
            }
    }

    private var removeBookPresented: Binding<Bool> {
        Binding(
            get: { bookToRemove != nil },
            set: { if !$0 { bookToRemove = nil } }
        )
    }

    private var importErrorPresented: Binding<Bool> {
        Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )
    }

    private var saveErrorPresented: Binding<Bool> {
        Binding(
            get: { saveErrorMessage != nil },
            set: { if !$0 { saveErrorMessage = nil } }
        )
    }

    private var importNoticePresented: Binding<Bool> {
        Binding(
            get: { importNotice != nil },
            set: { if !$0 { importNotice = nil } }
        )
    }

    private var promptPresented: Binding<Bool> {
        Binding(
            get: { pendingPrompt != nil },
            set: { if !$0 { resolvePrompt(.cancel) } }
        )
    }

    @ToolbarContentBuilder
    private var libraryToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            importToolbarButton
            layoutToggleButton
        }
        ToolbarItem(placement: .cancellationAction) {
            settingsToolbarButton
        }
    }

    private var importToolbarButton: some View {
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
    }

    private var layoutToggleButton: some View {
        Button {
            showsGrid.toggle()
        } label: {
            Label(showsGrid ? "List" : "Grid", systemImage: showsGrid ? "list.bullet" : "square.grid.2x2")
        }
        .accessibilityLabel(showsGrid ? "Show list view" : "Show grid view")
        .accessibilityValue(showsGrid ? "Grid view" : "List view")
        .accessibilityHint("Switch how your books are shown")
    }

    private var settingsToolbarButton: some View {
        Button {
            showsSettings = true
        } label: {
            Label("Settings", systemImage: "gearshape")
        }
        .accessibilityHint("Open app settings") // [a11y #36]
    }

    @ViewBuilder
    private func promptAlertActions(_ prompt: PendingImportPrompt) -> some View {
        switch prompt.kind {
        case .partial:
            Button("Import what parsed") { resolvePrompt(.importWhatParsed) }
            Button("Cancel", role: .cancel) { resolvePrompt(.cancel) }
        case .duplicate:
            Button("Replace (keep my place if the stream matches)") { resolvePrompt(.replace) }
            Button("Keep both") { resolvePrompt(.keepBoth) }
            Button("Cancel", role: .cancel) { resolvePrompt(.cancel) }
        }
    }

    private var importBanner: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text(importingFileName.map { "Importing \($0)…" } ?? "Importing…")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(importingFileName.map { "Importing \($0)" } ?? "Importing")
    }

    /// "Chapter 12 · 64% · ≈ 8 min left in chapter" for the hero card.
    private func heroSubtitle(_ book: Book) -> String {
        let position = book.bookPosition
        let chapters = (book.chapters ?? []).sorted { $0.chapterIndex < $1.chapterIndex }
        let chapterTitle = chapters.first { $0.chapterIndex == position.chapterIndex }?.title
            ?? "Chapter \(position.chapterIndex + 1)"
        var parts = [chapterTitle, "\(book.progressPercent)%"]
        if let record = chapters.first(where: { $0.chapterIndex == position.chapterIndex }) {
            let remaining = max(0, record.tokenCount - position.tokenIndex)
            parts.append("≈ \(ReadingTimeFormat.text(minutes: Double(remaining) / Double(max(1, defaultWPM)))) left in chapter")
        }
        return parts.joined(separator: " · ")
    }

    /// Reader-oriented book actions (long-press / right-click): resume
    /// first, details second, remove last.
    @ViewBuilder
    private func bookActions(_ book: Book) -> some View {
        Button { resumeBook = book } label: {
            Label(book.progressFraction > 0 ? "Resume" : "Start Reading", systemImage: "play.fill")
        }
        Button { detailBook = book } label: {
            Label("Book Details", systemImage: "info.circle")
        }
        Divider()
        Button(role: .destructive) { bookToRemove = book } label: {
            Label("Remove from Library", systemImage: "trash")
        }
    }

    @MainActor
    private func removeBook(_ book: Book) {
        // #95: one shared routine — record + source/cache/index in both
        // storage locations, position file, widget snapshot and
        // per-book defaults. On a failed save the deletion is rolled
        // back and the failure is shown (#93) instead of silently kept.
        if BookDeleter.delete(book, in: modelContext) {
            bookToRemove = nil
            purgeOrphanedBookFiles()
        } else {
            bookToRemove = nil
            saveErrorMessage = "“\(book.title)” couldn't be removed because your library changes couldn't be saved. Please try again."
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
            return String(localized: "\u{201C}\(prompt.prepared.title)\u{201D} was only partly readable. \(problems) Import what parsed (\(prompt.prepared.chapters.count) chapter\(prompt.prepared.chapters.count == 1 ? "" : "s")), or cancel?")
        case .duplicate(let existing, _, _):
            return String(localized: "\u{201C}\(prompt.prepared.title)\u{201D} looks like a book you already have (\(existing.title)). Replace it, keep both copies, or cancel.")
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
            importingFileName = url.lastPathComponent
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
                // replaces in place (annotations migrate; the reading
                // place is mapped into the new stream, #98).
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
        importingFileName = nil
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
        // #238: a same-file replace of an OCR'd scan must keep the OCR
        // stream so the deferred search index is built from real text.
        let ready: PreparedBook
        if let existing {
            ready = BookInserter.preparedPreservingOCRIfSameFile(prepared, replacing: existing)
        } else {
            ready = prepared
        }
        let book = BookInserter.insert(ready, into: modelContext, replacing: existing)
        // #93: BookInserter already logs a failed save; surface it here
        // too (still-unsaved changes = the save did not persist), so the
        // user learns the import may not survive a relaunch.
        if modelContext.hasChanges {
            saveErrorMessage = "“\(ready.title)” was imported, but your library changes couldn't be saved. It may disappear — please try importing again."
        }
        BookImporter.scheduleSearchIndexPersist(for: ready)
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
        // #94: sweep the local container AND the iCloud Drive location
        // (sources written while sync was on live there), not just local.
        let store = BookFileStore.makeDefault()
        _ = BookImporter.purgeOrphanedFiles(
            referencedFileNames: referenced,
            directories: store.sourceSearchDirectories + [store.cacheDirectory]
        )
    }

    /// The one-tap resume target: most-recently-read book (the @Query
    /// sort puts it first), shown only outside search.
    private var heroBook: Book? {
        searchText.isEmpty ? currentlyReading.first : nil
    }

    private var currentlyReadingShelf: [Book] {
        heroBook == nil ? currentlyReading : Array(currentlyReading.dropFirst())
    }

    /// Grid/list contents: the hero book is excluded (it already leads
    /// the screen) unless a search is running.
    private var libraryBooks: [Book] {
        guard let heroBook, searchText.isEmpty else { return filteredBooks }
        return filteredBooks.filter { $0.id != heroBook.id }
    }

    /// Continue-reading card: cover, where you are, one tap back into
    /// the exact word (ReaderView restores the saved position).
    @ViewBuilder
    private func heroCard(_ book: Book) -> some View {
        Button {
            resumeBook = book
        } label: {
            HStack(spacing: 14) {
                BookCoverThumbnail(book: book, width: 72)
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(book.title)
                        .font(.headline)
                        .lineLimit(1)
                    Text(book.author)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(heroSubtitle(book))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    ProgressView(value: book.progressFraction)
                        .tint(.accentColor)
                        .padding(.top, 2)
                }
                Spacer(minLength: 8)
                Image(systemName: "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(12)
                    .background(Color.accentColor, in: Circle())
                    .accessibilityHidden(true)
            }
            .padding(14)
            .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .contextMenu { bookActions(book) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(book.title), \(book.author), \(heroSubtitle(book))")
        .accessibilityHint("Resume reading at your saved place. Long-press for more actions")
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if let heroBook {
                    Section {
                        heroCard(heroBook)
                    } header: {
                        Text("Continue Reading")
                            .font(.title3.weight(.semibold))
                            .accessibilityAddTraits(.isHeader) // [a11y #36]
                    }
                }

                if !currentlyReadingShelf.isEmpty {
                    Section {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: 16) {
                                ForEach(currentlyReadingShelf) { book in
                                    Button { detailBook = book } label: {
                                        BookCoverCell(book: book, width: 130)
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu { bookActions(book) }
                                }
                            }
                        }
                    } header: {
                        Text("Currently Reading")
                            .font(.title3.weight(.semibold))
                            .accessibilityAddTraits(.isHeader) // [a11y #36]
                    }
                }

                if !libraryBooks.isEmpty {
                Section {
                    if showsGrid {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 16)], spacing: 20) {
                            ForEach(libraryBooks) { book in
                                Button { detailBook = book } label: {
                                    BookCoverCell(book: book)
                                }
                                .buttonStyle(.plain)
                                .contextMenu { bookActions(book) }
                            }
                        }
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(libraryBooks.enumerated()), id: \.element.id) { index, book in
                                if index > 0 { Divider() }
                                Button { detailBook = book } label: {
                                    BookListRow(book: book)
                                }
                                .buttonStyle(.plain)
                                .contextMenu { bookActions(book) }
                            }
                        }
                    }
                } header: {
                    Text("All Books")
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader) // [a11y #36]
                }
                }
            }
            .padding()
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No books yet", systemImage: "books.vertical")
        } description: {
            Text("Import a DRM-free EPUB, PDF, TXT, Markdown, or HTML file and it will appear here.")
        } actions: {
            Button("Import Book…") { showsImporter = true }
                .buttonStyle(.borderedProminent)
                .accessibilityHint("Choose an EPUB or PDF file to add to your library") // [a11y #36]
        }
    }
}

/// Real cover art when the book has any, else a generated title/author
/// placeholder (SPEC §7.1 step 5). Shared by the hero card, grid cells,
/// list rows and the Book Sheet header.
struct BookCoverThumbnail: View {
    let book: Book
    var width: CGFloat
    var cornerRadius: CGFloat = 8

    var body: some View {
        Group {
            if let coverData = book.coverData, let uiImage = UIImage(data: coverData) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [
                            Color(hue: hue, saturation: 0.55, brightness: 0.45),
                            Color(hue: hue, saturation: 0.65, brightness: 0.28),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing)
                    VStack(spacing: 4) {
                        Image(systemName: "book.closed.fill")
                            .font(.title2)
                        Text(book.title)
                            .font(.caption.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                        Text(book.author)
                            .font(.caption2)
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(6)
                }
            }
        }
        .frame(width: width, height: width * 1.4)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }

    private var hue: Double {
        let hues: [Double] = [0.58, 0.08, 0.38, 0.85, 0.45, 0.02]
        var seed = 0
        for scalar in book.title.unicodeScalars { seed += Int(scalar.value) }
        return hues[abs(seed) % hues.count]
    }
}

struct BookCoverCell: View {
    let book: Book
    var width: CGFloat = 120

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            BookCoverThumbnail(book: book, width: width)
                .overlay(alignment: .bottomLeading) {
                    Text(book.format.badgeText + (book.isOCR ? " · OCR" : ""))
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(6)
                }
                .shadow(color: .black.opacity(0.18), radius: 4, y: 2)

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
        .accessibilityHint("Opens book details. Long-press for Resume and more actions")
    }
}

struct BookListRow: View {
    let book: Book

    var body: some View {
        HStack(spacing: 12) {
            BookCoverThumbnail(book: book, width: 36, cornerRadius: 4)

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
        .accessibilityHint("Opens book details. Long-press for Resume and more actions")
    }
}

// MARK: - Cells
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
