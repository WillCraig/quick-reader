import SwiftUI
import UIKit
import SwiftData
import RsvpEngine
@preconcurrency import EpubKit

/// Book Sheet (SPEC §3): cover, author, progress, chapters, highlights,
/// per-book settings, Start / Resume into the reader.
/// Reader itself is a stub (workstream E); TOC/highlights/settings detail
/// sheets land with their workstreams.
struct BookSheetView: View {
    let book: Book
    @Environment(\.modelContext) private var modelContext
    @State private var showsReader = false
    @State private var showsPerBookSettings = false

    // #27/#28 additive state (metadata editor, create + edit annotation sheets).
    @State private var showsMetadataEditor = false
    // #27 remainder additive state (cover-from-book-images picker).
    @State private var showsCoverPicker = false
    @State private var showsCreateHighlight = false
    @State private var showsCreateBookmark = false
    @State private var editingHighlight: Highlight?
    @State private var editingBookmark: Bookmark?
    /// #93: failed saves on user-initiated paths (navigate, delete,
    /// note/label/cover edits) are shown instead of silently lost.
    @State private var saveErrorMessage: String?

    var body: some View {
        List {
            if let coverData = book.coverData, let uiImage = UIImage(data: coverData) {
                Section {
                    Image(uiImage: uiImage)
                        .resizable().scaledToFit()
                        .frame(maxHeight: 260)
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .accessibilityLabel("Cover of \(book.title)") // [a11y #36]
                }
                .listRowSeparator(.hidden)
            }
            // #27 remainder (additive): cover from book images, §7.5.
            // EPUB only — PDF books keep the photo path (Edit Details).
            if CoverImagePickerLogic.showsBookImagePicker(format: book.format) {
                Section {
                    Button {
                        showsCoverPicker = true
                    } label: {
                        Label("Choose from book images", systemImage: "photo.stack")
                    }
                    .accessibilityLabel("Choose a cover from images in this book")
                } header: {
                    Text("Cover")
                } footer: {
                    Text("Uses an image already inside the book. The book file itself is not changed.")
                }
            }
            if book.isPdfPageMode {
                Section("Scanned PDF") {
                    Text(book.ingestionDescription ?? "Scanned — page view, OCR not run")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text("RSVP is unavailable until OCR runs. Open the book and tap “Make readable” — OCR is manual only.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if let description = book.ingestionDescription {
                Section {
                    Text(description).font(.caption).foregroundStyle(.secondary)
                }
            }
            // [a11y #36] §12 RTL line: import succeeded, book opens in
            // Full Page, RSVP RTL is a later version — said plainly here.
            if BookLanguagePolicy.isRTLLanguage(book.language) {
                Section("Right-to-left language") {
                    Text(BookLanguagePolicy.rtlNotice)
                        .font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityElement(children: .combine)
                }
            }
            Section {
                HStack(alignment: .top, spacing: 16) {
                    if book.coverData == nil {
                        BookCoverThumbnail(book: book, width: 64)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(book.title).font(.title3.weight(.semibold))
                        Text(book.author).foregroundStyle(.secondary)
                        if let seriesName = book.seriesName {
                            Text(seriesName + (book.seriesIndex.map { " · Book \($0)" } ?? ""))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        if let language = book.language, !language.isEmpty {
                            Text(language)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text("\(book.format.badgeText)\(book.isOCR ? " · OCR" : "")")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.15), in: Capsule())
                        if let lastReadAt = book.lastReadAt {
                            Text("Last read \(lastReadAt, style: .relative)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                // [a11y #36] Combine the fragmented header texts (placeholder
                // cover + title/author/series/language/badge/last-read)
                // into one element with a single spoken label.
                .accessibilityElement(children: .combine)
                .accessibilityLabel(bookHeaderLabel)
                .listRowSeparator(.hidden)
            }

            Section {
                Button {
                    showsReader = true
                } label: {
                    Label(book.progressFraction > 0 ? "Resume" : "Start Reading", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityHint(book.progressFraction > 0 ? "Opens the reader at your saved place" : "Opens the reader at the beginning") // [a11y #36]
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            Section("Progress") {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: book.progressFraction)
                    Text("\(book.progressPercent)% · \(book.chapterCount) chapters · \(book.wordCount.formatted()) words")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("Chapter \(book.bookPosition.chapterIndex + 1), word \(book.bookPosition.tokenIndex + 1)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                // [a11y #36] Progress bar + two stat lines as one element.
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(book.progressPercent) percent read, \(book.chapterCount) chapters, \(book.wordCount.formatted()) words. Chapter \(book.bookPosition.chapterIndex + 1), word \(book.bookPosition.tokenIndex + 1)")
            }

            // Per-book settings (§3/§10–§11, #29): additive hook; the
            // sheet itself is PerBookSettingsView.
            Section("Reading Settings") {
                Button {
                    showsPerBookSettings = true
                } label: {
                    Label("Per-book settings…", systemImage: "slider.horizontal.3")
                }
                .accessibilityHint("Speed, chunk size, fonts and themes for this book only") // [a11y #36]
            }

            Section("Chapters") {
                if (book.chapters ?? []).isEmpty {
                    Text("No chapter list was found for this book.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach((book.chapters ?? []).sorted { $0.chapterIndex < $1.chapterIndex }, id: \.id) { chapter in
                        // Steering: tap a chapter to open the reader at its
                        // first token (same saved-position jump as #28 rows).
                        Button {
                            navigate(to: BookPosition(chapterIndex: chapter.chapterIndex, tokenIndex: 0))
                        } label: {
                            HStack {
                                Text(chapter.title).lineLimit(1)
                                Spacer()
                                Text("\(chapter.tokenCount.formatted()) words")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        // [a11y #36] Title + word count as one combined row.
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(chapter.title), \(chapter.tokenCount.formatted()) words")
                        .accessibilityHint("Opens the reader at the start of this chapter")
                    }
                }
            }

            // #28: highlights grouped by chapter; tap jumps to the exact
            // (chapterIndex, tokenIndex) via the saved position (§4.2/§5).
            if highlightGroups.isEmpty {
                Section("Highlights & Notes") {
                    Text("No highlights yet.")
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(highlightGroups) { group in
                    Section("Highlights · \(group.chapterTitle)") {
                        ForEach(group.items, id: \.id) { highlight in
                            highlightRow(highlight)
                        }
                    }
                }
            }

            if bookmarkGroups.isEmpty {
                Section("Bookmarks") {
                    Text("No bookmarks yet.")
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(bookmarkGroups) { group in
                    Section("Bookmarks · \(group.chapterTitle)") {
                        ForEach(group.items, id: \.id) { bookmark in
                            bookmarkRow(bookmark)
                        }
                    }
                }
            }

            Section {
                Button {
                    showsCreateHighlight = true
                } label: {
                    Label("Highlight current sentence", systemImage: "highlighter")
                }
                .accessibilityHint("Highlights the sentence at your saved place") // [a11y #36]
                Button {
                    showsCreateBookmark = true
                } label: {
                    Label("Bookmark here", systemImage: "bookmark")
                }
                .accessibilityHint("Bookmarks your saved place") // [a11y #36]
                if book.isPdfPageMode {
                    Text("Highlights and bookmarks need readable text — tap “Make readable” in the book first.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(book.isPdfPageMode)
        }
        .navigationTitle("Book")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Couldn't save", isPresented: Binding(
            get: { saveErrorMessage != nil },
            set: { if !$0 { saveErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { saveErrorMessage = nil }
        } message: {
            Text(saveErrorMessage ?? "")
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Edit") { showsMetadataEditor = true }
                    .accessibilityLabel("Edit book details")
            }
        }
        .fullScreenCover(isPresented: $showsReader) {
            ReaderView(book: book)
        }
        .sheet(isPresented: $showsPerBookSettings) {
            NavigationStack {
                PerBookSettingsView(book: book)
            }
        }
        // #27/#28 additive sheets.
        .sheet(isPresented: $showsMetadataEditor) {
            BookMetadataEditorView(book: book)
        }
        // #27 remainder additive sheet: sets the cover immediately
        // (downscaled like the #61 photo path), then saves (§7.5/§9).
        .sheet(isPresented: $showsCoverPicker) {
            BookCoverImagePickerView(book: book) { preparedCoverData in
                book.coverData = preparedCoverData
                return modelContext.saveOrLog("save cover from book images")
            }
        }
        .sheet(isPresented: $showsCreateHighlight) {
            CreateHighlightView(book: book)
        }
        .sheet(isPresented: $showsCreateBookmark) {
            CreateBookmarkView(book: book)
        }
        .sheet(item: $editingHighlight) { highlight in
            NoteEditorView(
                title: "Highlight Note",
                prompt: "Saved with the highlight and synced. Empty clears the note.",
                initialText: highlight.note ?? ""
            ) { newNote in
                highlight.note = newNote
                return modelContext.saveOrLog("save highlight note")
            }
        }
        .sheet(item: $editingBookmark) { bookmark in
            NoteEditorView(
                title: "Bookmark Label",
                prompt: "Saved with the bookmark and synced. Empty clears the label.",
                initialText: bookmark.label ?? ""
            ) { newLabel in
                bookmark.label = newLabel
                return modelContext.saveOrLog("save bookmark label")
            }
        }
    }

    // MARK: - #27/#28 annotation helpers (additive)

    private var highlightGroups: [ChapterAnnotationGroup<Highlight>] {
        AnnotationGrouping.groupHighlights(book.highlights ?? []) { chapterTitle(for: $0) }
    }

    private var bookmarkGroups: [ChapterAnnotationGroup<Bookmark>] {
        AnnotationGrouping.groupBookmarks(book.bookmarks ?? []) { chapterTitle(for: $0) }
    }

    /// [a11y #36] Single spoken label for the combined header block.
    private var bookHeaderLabel: String {
        var parts = [book.title, book.author]
        if let seriesName = book.seriesName {
            parts.append(seriesName + (book.seriesIndex.map { " · Book \($0)" } ?? ""))
        }
        if let language = book.language, !language.isEmpty { parts.append(language) }
        parts.append("\(book.format.badgeText)\(book.isOCR ? " · OCR" : "")")
        parts.append("\(book.progressPercent) percent read")
        return parts.joined(separator: ", ")
    }

    private func highlightAccessibilityLabel(_ highlight: Highlight) -> String {
        var label = "\(highlight.text), word \(highlight.tokenIndex + 1)"
        if let note = highlight.note, !note.isEmpty { label += ". Note: \(note)" }
        return label
    }

    private func chapterTitle(for chapterIndex: Int) -> String {
        (book.chapters ?? []).first { $0.chapterIndex == chapterIndex }?.title
            ?? "Chapter \(chapterIndex + 1)"
    }

    /// §4.2/§5 exact jump: save the target as the book position, then open
    /// the reader — ReaderView initializes from `bookPosition`, so RSVP and
    /// Full Page both land on the exact token.
    private func navigate(to position: BookPosition) {
        if BookSheetJump.persist(to: position, book: book, context: modelContext) {
            showsReader = true
        } else {
            saveErrorMessage = "Your place couldn't be saved, so the reader wasn't opened. Please try again."
        }
    }

    private func deleteHighlight(_ highlight: Highlight) {
        modelContext.delete(highlight)
        if !modelContext.saveOrLog("delete highlight") {
            modelContext.rollback()
            saveErrorMessage = "The highlight couldn't be deleted because your changes couldn't be saved. Please try again."
        }
    }

    private func deleteBookmark(_ bookmark: Bookmark) {
        modelContext.delete(bookmark)
        if !modelContext.saveOrLog("delete bookmark") {
            modelContext.rollback()
            saveErrorMessage = "The bookmark couldn't be deleted because your changes couldn't be saved. Please try again."
        }
    }

    @ViewBuilder
    private func highlightRow(_ highlight: Highlight) -> some View {
        Button {
            navigate(to: highlight.targetPosition)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(highlight.text).lineLimit(2)
                Text("Word \(highlight.tokenIndex + 1)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let note = highlight.note, !note.isEmpty {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .buttonStyle(.plain)
        // [a11y #36] Fragmented text/note lines combined into one row.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(highlightAccessibilityLabel(highlight))
        .accessibilityHint("Opens the reader at this highlight. Swipe for note and delete options")
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) { deleteHighlight(highlight) } label: {
                Label("Delete", systemImage: "trash")
            }
            .accessibilityLabel("Delete highlight") // [a11y #36] unambiguous in a list of rows
            Button { editingHighlight = highlight } label: {
                Label("Note", systemImage: "note.text")
            }
            .accessibilityLabel(highlight.note == nil ? "Add note to highlight" : "Edit highlight note") // [a11y #36]
            .tint(.blue)
        }
        .contextMenu {
            Button { navigate(to: highlight.targetPosition) } label: {
                Label("Go to highlight", systemImage: "arrow.right.circle")
            }
            Button { editingHighlight = highlight } label: {
                Label(highlight.note == nil ? "Add note" : "Edit note", systemImage: "note.text")
            }
            Button(role: .destructive) { deleteHighlight(highlight) } label: {
                Label("Delete highlight", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func bookmarkRow(_ bookmark: Bookmark) -> some View {
        Button {
            navigate(to: bookmark.targetPosition)
        } label: {
            HStack {
                Image(systemName: "bookmark.fill")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bookmark.label ?? "Bookmark")
                        .lineLimit(1)
                    Text("Word \(bookmark.tokenIndex + 1)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
        // [a11y #36] Fragmented label/word lines combined into one row.
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(bookmark.label ?? "Bookmark"), word \(bookmark.tokenIndex + 1)")
        .accessibilityHint("Opens the reader at this bookmark. Swipe for label and delete options")
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) { deleteBookmark(bookmark) } label: {
                Label("Delete", systemImage: "trash")
            }
            .accessibilityLabel("Delete bookmark") // [a11y #36]
            Button { editingBookmark = bookmark } label: {
                Label("Label", systemImage: "tag")
            }
            .accessibilityLabel(bookmark.label == nil ? "Add label to bookmark" : "Edit bookmark label") // [a11y #36]
            .tint(.blue)
        }
        .contextMenu {
            Button { navigate(to: bookmark.targetPosition) } label: {
                Label("Go to bookmark", systemImage: "arrow.right.circle")
            }
            Button { editingBookmark = bookmark } label: {
                Label(bookmark.label == nil ? "Add label" : "Edit label", systemImage: "tag")
            }
            Button(role: .destructive) { deleteBookmark(bookmark) } label: {
                Label("Delete bookmark", systemImage: "trash")
            }
        }
    }
}

// MARK: - Book Sheet jump persistence (#235, SPEC §9)
//
// `ReaderView.apply(cache:)` re-resolves the SwiftData position against
// the crash-safe file. A jump that writes only the store looks like a
// further-but-newer short session, so case (c′) restores the nearer
// file and undoes the jump. Persist the explicit navigation to both
// stores the restore path reads; real cross-device/crash conflicts
// still go through `PositionConflictResolver` unchanged.

enum BookSheetJump {
    /// Write `position` to the SwiftData record and the crash-safe
    /// file. Returns false when either write fails so the caller can
    /// keep the reader closed instead of opening onto a stale restore.
    static func persist(
        to position: BookPosition,
        book: Book,
        context: ModelContext,
        fileStore: PositionFileStore = PositionFileStore(),
        now: Date = Date()
    ) -> Bool {
        let record = book.position ?? PositionRecord(chapterIndex: 0, tokenIndex: 0)
        if book.position == nil { book.position = record }
        record.chapterIndex = position.chapterIndex
        record.tokenIndex = position.tokenIndex
        record.updatedAt = now
        guard context.saveOrLog("save jump target") else { return false }
        do {
            try fileStore.save(PersistedPosition(
                bookID: book.id,
                position: position,
                updatedAt: record.updatedAt,
                sessionSeconds: record.lastSessionSeconds
            ))
            return true
        } catch {
            return false
        }
    }
}

// MARK: - #27 remainder: cover from book images (§7.5, additive)
//
// EPUB-only: PDF books have no internal image manifest to pick from
// and keep the photo-cover path in Edit Details. The picker re-opens
// the source file through `TokenCacheStore.sourceURL(for:)` and lists
// manifest images via EpubKit's lightweight archive API — the book is
// NOT re-imported (no tokenisation, no SwiftData rewrite beyond the
// cover itself). The chosen image goes through the same
// `CoverImagePreparer` downscale as the #61 photo path before it
// lands in `Book.coverData`.

/// Pure picker rules (visibility, labels, ordering, cover prep) so
/// they can be unit-tested without driving views.
enum CoverImagePickerLogic {
    /// The book-images entry point exists only for EPUB books.
    static func showsBookImagePicker(format: BookFormat) -> Bool {
        format == .epub
    }

    /// Cell label: the image's alt text when it has one, else its
    /// file name (`diagram.png`), else the full href.
    static func displayLabel(for ref: EpubImageRef) -> String {
        if let alt = ref.altText?.trimmingCharacters(in: .whitespacesAndNewlines), !alt.isEmpty {
            return alt
        }
        let fileName = (ref.href as NSString).lastPathComponent
        return fileName.isEmpty ? ref.href : fileName
    }

    /// Declared cover first, then manifest order (stable).
    static func sortedForDisplay(_ refs: [EpubImageRef]) -> [EpubImageRef] {
        refs.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.isDeclaredCover != rhs.element.isDeclaredCover {
                    return lhs.element.isDeclaredCover
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// Downscales raw image bytes for `Book.coverData`, exactly like
    /// the photo-picker path (≤1200px JPEG; nil when undecodable).
    static func preparedCoverData(from imageData: Data) -> Data? {
        CoverImagePreparer.jpegData(from: imageData)
    }
}

/// Grid of the book's own images; tapping one applies it as the cover
/// via `onPick` (already downscaled) and dismisses. Used from the
/// Book Sheet Cover section (applies immediately) and from Edit
/// Details (stages the cover until Save, like the photo path).
struct BookCoverImagePickerView: View {
    let book: Book
    /// Returns whether the pick was accepted/saved; the picker only
    /// dismisses on success (#93), so a failed save stays visible.
    var onPick: (Data) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var archive: EpubImageArchive?
    @State private var loadErrorMessage: String?
    @State private var thumbnails: [String: Data] = [:]
    @State private var applyingHref: String?
    @State private var applyFailed = false

    private var sortedRefs: [EpubImageRef] {
        CoverImagePickerLogic.sortedForDisplay(archive?.images ?? [])
    }

    var body: some View {
        NavigationStack {
            Group {
                if let loadErrorMessage {
                    ContentUnavailableView(
                        "Couldn't open the book images",
                        systemImage: "photo.slash",
                        description: Text(loadErrorMessage))
                } else if let archive {
                    if sortedRefs.isEmpty {
                        ContentUnavailableView(
                            "No images in this book",
                            systemImage: "photo",
                            description: Text("This EPUB declares no images to choose from."))
                    } else {
                        ScrollView {
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 96), spacing: 12)],
                                spacing: 16
                            ) {
                                ForEach(sortedRefs, id: \.href) { ref in
                                    coverCell(ref)
                                }
                            }
                            .padding()
                        }
                        .disabled(applyingHref != nil)
                    }
                } else {
                    ProgressView("Opening book images…")
                }
            }
            .navigationTitle("Choose a Cover")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task {
                await openArchive()
            }
            .alert("Couldn't read that image", isPresented: $applyFailed) {
                Button("OK", role: .cancel) {}
            }
        }
    }

    private func coverCell(_ ref: EpubImageRef) -> some View {
        Button {
            apply(ref)
        } label: {
            VStack(spacing: 6) {
                thumbnail(for: ref)
                Text(CoverImagePickerLogic.displayLabel(for: ref))
                    .font(.caption2)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                if ref.isDeclaredCover {
                    Label("Declared cover", systemImage: "bookmark.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if applyingHref == ref.href {
                    ProgressView()
                }
            }
            .frame(minHeight: 132)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Use \(CoverImagePickerLogic.displayLabel(for: ref)) as the cover")
        .task(id: ref.href) {
            await loadThumbnail(for: ref)
        }
    }

    @ViewBuilder
    private func thumbnail(for ref: EpubImageRef) -> some View {
        if let data = thumbnails[ref.href], let uiImage = UIImage(data: data) {
            Image(uiImage: uiImage)
                .resizable().scaledToFit()
                .frame(height: 90)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            RoundedRectangle(cornerRadius: 8)
                .fill(.secondary.opacity(0.15))
                .frame(height: 90)
                .overlay {
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                }
        }
    }

    /// Opens the source EPUB's image archive (metadata/images only —
    /// no re-import). Plain-language failures per §12; a source that
    /// isn't on this device yet says so instead of a parser error.
    private func openArchive() async {
        guard archive == nil, loadErrorMessage == nil else { return }
        guard let url = TokenCacheStore.sourceURL(for: book) else {
            loadErrorMessage = "The book file isn't available on this device yet, so its images can't be listed. Download the book, then try again."
            return
        }
        let result = await Task.detached(priority: .userInitiated) {
            Result<EpubImageArchive, Error> { try EpubParser.imageArchive(url: url) }
        }.value
        switch result {
        case .success(let opened):
            archive = opened
        case .failure(let error):
            if let epubError = error as? EpubError {
                loadErrorMessage = epubError.message
            } else {
                loadErrorMessage = "The book images couldn't be read (\(error.localizedDescription))."
            }
        }
    }

    private func loadThumbnail(for ref: EpubImageRef) async {
        guard let archive, thumbnails[ref.href] == nil else { return }
        // Inflate off the main thread; downscale (UIKit) back here.
        // Display-size prep only — the full ≤1200px prep is on select.
        let thumb = await Task.detached(priority: .utility) { () -> Data? in
            guard let data = try? archive.data(forHref: ref.href) else { return nil }
            return data
        }.value.flatMap { CoverImagePreparer.jpegData(from: $0, maxDimension: 400) }
        guard let thumb, !Task.isCancelled else { return }
        thumbnails[ref.href] = thumb
    }

    private func apply(_ ref: EpubImageRef) {
        guard let archive, applyingHref == nil else { return }
        applyingHref = ref.href
        Task {
            // Inflate off the main thread; prep (UIKit) + apply here.
            let data = await Task.detached(priority: .userInitiated) {
                try? archive.data(forHref: ref.href)
            }.value
            applyingHref = nil
            if let data, let prepared = CoverImagePickerLogic.preparedCoverData(from: data) {
                if onPick(prepared) {
                    dismiss()
                } else {
                    applyFailed = true
                }
            } else {
                applyFailed = true
            }
        }
    }
}

#if DEBUG
private struct BookSheetPreview: View {
    @Query(sort: \Book.title) private var books: [Book]

    var body: some View {
        NavigationStack {
            if let book = books.first {
                BookSheetView(book: book)
            } else {
                Text("No preview books")
            }
        }
    }
}

#Preview {
    BookSheetPreview()
        .modelContainer(PreviewSample.makeContainer())
}
#endif
