import SwiftUI
import SwiftData
import UniformTypeIdentifiers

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
    @State private var pendingDuplicate: PendingDuplicate?
    /// §11 duplicate behavior: "ask" (default) or "replace" (auto-replace).
    @AppStorage("duplicateBehavior") private var duplicateBehavior = "ask"

    private struct PendingDuplicate {
        var prepared: PreparedBook
        var existing: Book
        var sameHash: Bool
    }

    private var importContentTypes: [UTType] {
        [UTType(filenameExtension: "epub") ?? .data, UTType(filenameExtension: "pdf") ?? .data]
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

                Button {
                    showsGrid.toggle()
                } label: {
                    Label(showsGrid ? "List" : "Grid", systemImage: showsGrid ? "list.bullet" : "square.grid.2x2")
                }
            }
            ToolbarItem(placement: .cancellationAction) {
                Button {
                    showsSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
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
        .alert("Import problem", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) { importError = nil }
        } message: {
            Text(importError ?? "")
        }
        .alert(
            "Duplicate book",
            isPresented: Binding(
                get: { pendingDuplicate != nil },
                set: { if !$0 { pendingDuplicate = nil } }
            ),
            presenting: pendingDuplicate
        ) { pending in
            Button("Replace (keep my place if the stream matches)") {
                BookInserter.insert(pending.prepared, into: modelContext, replacing: pending.existing)
                pendingDuplicate = nil
            }
            Button("Keep both") {
                BookInserter.insert(pending.prepared, into: modelContext)
                pendingDuplicate = nil
            }
            Button("Cancel", role: .cancel) { pendingDuplicate = nil }
        } message: { pending in
            Text("\u{201C}\(pending.prepared.title)\u{201D} looks like a book you already have (\(pending.existing.title)). Replace it, keep both copies, or cancel (SPEC \u{00A7}7.4).")
        }
    }

    /// Import flow (§7.1/§7.2/§7.4): prepare on the background actor, then
    /// duplicate-check (hash, then title/author), then insert on main.
    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            importError = error.localizedDescription
        case .success(let urls):
            guard !urls.isEmpty else { return }
            isImporting = true
            Task {
                defer { isImporting = false }
                for url in urls {
                    do {
                        let prepared = try await BookImporter().prepare(url: url)
                        let identities = books.map {
                            ExistingBookIdentity(hash: $0.fileHash, title: $0.title, author: $0.author)
                        }
                        switch DuplicateDetector.decide(
                            existing: identities,
                            candidateHash: prepared.fileHash,
                            candidateTitle: prepared.title,
                            candidateAuthor: prepared.author
                        ) {
                        case .none:
                            BookInserter.insert(prepared, into: modelContext)
                        case .duplicate(let index, let sameHash):
                            // §11 duplicate behavior "replace" skips the prompt
                            // entirely and replaces in place (place kept when
                            // the stream matches, per BookInserter).
                            if duplicateBehavior == "replace", books.indices.contains(index) {
                                BookInserter.insert(prepared, into: modelContext, replacing: books[index])
                                continue
                            }
                            // Surface one duplicate at a time; remaining files in
                            // a multi-select still import after this resolves is
                            // out of scope for this pass — the alert choice applies
                            // to this file, then the loop continues.
                            if books.indices.contains(index) {
                                pendingDuplicate = PendingDuplicate(prepared: prepared, existing: books[index], sameHash: sameHash)
                                // Give the user a moment with the alert; if they
                                // cancel, the prepared files are simply orphaned
                                // in the container (regenerable, §9).
                                try? await Task.sleep(for: .seconds(0.5))
                            } else {
                                BookInserter.insert(prepared, into: modelContext)
                            }
                        }
                    } catch {
                        importError = error.localizedDescription
                    }
                }
            }
        }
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
            Text("Import a DRM-free EPUB or PDF (SPEC §7) and it will appear here.")
        } actions: {
            Button("Import Book…") { showsImporter = true }
                .buttonStyle(.borderedProminent)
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
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(book.title), \(book.author), \(book.progressPercent) percent read")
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
