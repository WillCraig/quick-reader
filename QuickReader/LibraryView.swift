import SwiftUI
import SwiftData

/// Library home (SPEC §3, §8): Currently Reading shelf first, then All Books,
/// cover grid / list toggle, and a title/author search filter.
/// Full-text search across all books arrives with ingestion/search workstreams.
struct LibraryView: View {
    @Query(sort: \Book.lastReadAt, order: .reverse) private var books: [Book]
    @State private var searchText = ""
    @State private var showsGrid = true
    @State private var showsSettings = false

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
            Text("Import a DRM-free EPUB or PDF (SPEC §7) and it will appear here.\nIngestion lands in a later workstream.")
        } actions: {
            Button("Import Book…") {}
                .buttonStyle(.borderedProminent)
                .disabled(true)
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
