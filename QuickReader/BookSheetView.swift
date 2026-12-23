import SwiftUI
import UIKit
import SwiftData
import RsvpEngine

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
    @State private var showsCreateHighlight = false
    @State private var showsCreateBookmark = false
    @State private var editingHighlight: Highlight?
    @State private var editingBookmark: Bookmark?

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
            if book.isPdfPageMode {
                Section("Scanned PDF") {
                    Text(book.ingestionDescription ?? "Scanned — page view, OCR not run")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Text("RSVP is unavailable until OCR runs. Open the book and tap “Make readable” — OCR is manual only (SPEC §7.2).")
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
                    RoundedRectangle(cornerRadius: 10)
                        .fill(.secondary.opacity(0.15))
                        .frame(width: 96, height: 134)
                        .overlay {
                            VStack(spacing: 6) {
                                Image(systemName: "book.closed.fill")
                                    .font(.title2)
                                Text(book.title)
                                    .font(.caption.weight(.semibold))
                                    .multilineTextAlignment(.center)
                                    .lineLimit(3)
                                    .padding(.horizontal, 6)
                            }
                            .foregroundStyle(.secondary)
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
                    Text("No chapter list yet — TOC arrives with ingestion (SPEC §7).")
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
                    Text("Highlights and bookmarks need a readable text stream — tap “Make readable” in the book first (SPEC §7.2).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(book.isPdfPageMode)
        }
        .navigationTitle("Book")
        .navigationBarTitleDisplayMode(.inline)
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
        .sheet(isPresented: $showsCreateHighlight) {
            CreateHighlightView(book: book)
        }
        .sheet(isPresented: $showsCreateBookmark) {
            CreateBookmarkView(book: book)
        }
        .sheet(item: $editingHighlight) { highlight in
            NoteEditorView(
                title: "Highlight Note",
                prompt: "Saved with the highlight and synced (§9). Empty clears the note.",
                initialText: highlight.note ?? ""
            ) { newNote in
                highlight.note = newNote
                try? modelContext.save()
            }
        }
        .sheet(item: $editingBookmark) { bookmark in
            NoteEditorView(
                title: "Bookmark Label",
                prompt: "Saved with the bookmark and synced (§9). Empty clears the label.",
                initialText: bookmark.label ?? ""
            ) { newLabel in
                bookmark.label = newLabel
                try? modelContext.save()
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
        let record = book.position ?? PositionRecord(chapterIndex: 0, tokenIndex: 0)
        if book.position == nil { book.position = record }
        record.chapterIndex = position.chapterIndex
        record.tokenIndex = position.tokenIndex
        record.updatedAt = Date()
        try? modelContext.save()
        showsReader = true
    }

    private func deleteHighlight(_ highlight: Highlight) {
        modelContext.delete(highlight)
        try? modelContext.save()
    }

    private func deleteBookmark(_ bookmark: Bookmark) {
        modelContext.delete(bookmark)
        try? modelContext.save()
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
