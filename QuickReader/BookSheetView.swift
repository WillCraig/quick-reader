import SwiftUI
import UIKit
import SwiftData

/// Book Sheet (SPEC §3): cover, author, progress, chapters, highlights,
/// per-book settings, Start / Resume into the reader.
/// Reader itself is a stub (workstream E); TOC/highlights/settings detail
/// sheets land with their workstreams.
struct BookSheetView: View {
    let book: Book
    @State private var showsReader = false
    @State private var showsPerBookSettings = false

    var body: some View {
        List {
            if let coverData = book.coverData, let uiImage = UIImage(data: coverData) {
                Section {
                    Image(uiImage: uiImage)
                        .resizable().scaledToFit()
                        .frame(maxHeight: 260)
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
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
            }

            Section {
                Button {
                    showsReader = true
                } label: {
                    Label(book.progressFraction > 0 ? "Resume" : "Start Reading", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            // Per-book settings (§3/§10–§11, #29): additive hook into the
            // sheet UI owned here; the sheet itself is PerBookSettingsView.
            Section("Reading Settings") {
                Button {
                    showsPerBookSettings = true
                } label: {
                    Label("Per-book settings…", systemImage: "slider.horizontal.3")
                }
            }

            Section("Chapters") {
                if (book.chapters ?? []).isEmpty {
                    Text("No chapter list yet — TOC arrives with ingestion (SPEC §7).")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach((book.chapters ?? []).sorted { $0.chapterIndex < $1.chapterIndex }, id: \.id) { chapter in
                        HStack {
                            Text(chapter.title).lineLimit(1)
                            Spacer()
                            Text("\(chapter.tokenCount.formatted()) words")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("Highlights & Notes") {
                if (book.highlights ?? []).isEmpty {
                    Text("No highlights yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(book.highlights ?? [], id: \.id) { highlight in
                        Text(highlight.text).lineLimit(2)
                    }
                }
            }
        }
        .navigationTitle("Book")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $showsReader) {
            ReaderView(book: book)
        }
        .sheet(isPresented: $showsPerBookSettings) {
            NavigationStack {
                PerBookSettingsView(book: book)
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
