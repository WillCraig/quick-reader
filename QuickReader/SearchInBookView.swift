import EpubKit
import Foundation
import OSLog
import RsvpEngine
import SwiftUI

// Search-in-book over the persisted full-text index (issue #24,
// SPEC §5 "results list with context, tap jumps — in either mode",
// §7.1 step 6, §9 regenerable caches).
//
// LAZY LOADING (§14: token strings are paged, the index is not held
// beyond need): nothing here runs at launch or import-finish. The index
// file beside the token cache is decoded only when this view appears,
// inside a detached task; the decoded index lives in @State for the
// sheet's lifetime and is released on dismiss. Snippets are built from
// the token-cache chapters (already loaded by the reader, or loaded
// here on presentation). If the persisted index is missing or stale
// (a pre-#24 import), it is rebuilt from those chapters and re-saved
// best-effort — the §9 regenerable-cache rule.
//
// PRESENTATION HOOKS (one line each, coordinator-owned files):
//   BookSheetView (metadata owner): add a Search row/button that sets
//     a @State showsSearch flag, then:
//       .sheet(isPresented: $showsSearch) {
//           SearchInBookView(book: book) { pos in showsReader = true /* + jump */ }
//       }
//   ReaderView: wired in the #24 hook — top-bar magnifier presents this
//     sheet, and `onJump` sets the shared (chapter, token) position, so
//     a tap lands in RSVP and Full Page alike (§4.2/§5).

/// One search-in-book result: exact §4.2 position, chapter name, and a
/// snippet of surrounding token text.
public struct SearchInBookHit: Identifiable, Equatable, Sendable {
    public var position: BookPosition
    public var chapterTitle: String
    public var snippet: String
    public var isPhraseMatch: Bool

    public var id: BookPosition { position }

    public init(position: BookPosition, chapterTitle: String, snippet: String, isPhraseMatch: Bool) {
        self.position = position
        self.chapterTitle = chapterTitle
        self.snippet = snippet
        self.isPhraseMatch = isPhraseMatch
    }

    /// Builds ranked hits (phrase matches first — see
    /// `FullTextIndex.rankedSearch`) with snippet context from
    /// `chapters`. Pure: testable without rendering the view.
    public static func make(
        index: FullTextIndex?,
        chapters: [[Token]],
        chapterTitles: [String],
        query: String,
        limit: Int = 100,
        snippetRadius: Int = 6
    ) -> [SearchInBookHit] {
        guard let index else { return [] }
        return index.rankedSearch(query, limit: limit).map { hit in
            SearchInBookHit(
                position: hit.position,
                chapterTitle: chapterTitle(forChapter: hit.position.chapterIndex, in: chapterTitles),
                snippet: SearchInBookSnippet.snippet(chapters: chapters, position: hit.position, radius: snippetRadius),
                isPhraseMatch: hit.isPhraseMatch
            )
        }
    }

    static func chapterTitle(forChapter chapterIndex: Int, in chapterTitles: [String]) -> String {
        chapterTitles.indices.contains(chapterIndex)
            ? chapterTitles[chapterIndex]
            : "Chapter \(chapterIndex + 1)"
    }
}

/// Snippet context around a hit, from the token stream itself.
public enum SearchInBookSnippet {
    /// Up to `radius` tokens either side of the hit, space-joined, with a
    /// leading/trailing "…" when the chapter continues past the window.
    /// Returns "" for out-of-range positions (stale index vs chapters).
    public static func snippet(chapters: [[Token]], position: BookPosition, radius: Int = 6) -> String {
        guard chapters.indices.contains(position.chapterIndex) else { return "" }
        let chapter = chapters[position.chapterIndex]
        guard chapter.indices.contains(position.tokenIndex) else { return "" }
        let lower = max(0, position.tokenIndex - max(0, radius))
        let upper = min(chapter.count, position.tokenIndex + max(0, radius) + 1)
        var text = chapter[lower..<upper].map(\.text).joined(separator: " ")
        if lower > 0 { text = "…" + text }
        if upper < chapter.count { text += "…" }
        return text
    }
}

/// Minimal search-in-book sheet: a search field plus a ranked results
/// list with context. Tapping a result jumps (via `onJump`) to that
/// exact (chapter, token) position and dismisses.
public struct SearchInBookView: View {
    public var chapterTitles: [String]
    public var tokenCacheFileName: String?
    /// Scanned Path B PDFs have no token stream until OCR (§7.2), so
    /// search is honestly unavailable rather than silently empty.
    public var isPdfPageMode: Bool
    /// Chapters the presenter already holds (the reader); nil loads the
    /// token cache lazily on presentation (Book Sheet path).
    public var preloadedChapters: [[Token]]?
    public var directory: URL
    public var onJump: (BookPosition) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var chapters: [[Token]] = []
    @State private var index: FullTextIndex?
    @State private var isLoading = true
    /// Cached ranked hits for `hitsForQuery` (#121). Body reads this
    /// instead of rebuilding snippets on every evaluation.
    @State private var hits: [SearchInBookHit] = []
    @State private var hitsForQuery: String?
    @State private var searchScheduler = DebouncedSearchScheduler<[SearchInBookHit]>()

    public init(
        chapterTitles: [String],
        tokenCacheFileName: String?,
        isPdfPageMode: Bool,
        preloadedChapters: [[Token]]? = nil,
        directory: URL = BookImporter.containerDirectory(),
        onJump: @escaping (BookPosition) -> Void
    ) {
        self.chapterTitles = chapterTitles
        self.tokenCacheFileName = tokenCacheFileName
        self.isPdfPageMode = isPdfPageMode
        self.preloadedChapters = preloadedChapters
        self.directory = directory
        self.onJump = onJump
    }

    /// Book Sheet presentation: titles come from the book's chapter
    /// records; chapters + index load lazily from disk on appear.
    public init(book: Book, onJump: @escaping (BookPosition) -> Void) {
        let titles = (book.chapters ?? [])
            .sorted { $0.chapterIndex < $1.chapterIndex }
            .map(\.title)
        self.init(chapterTitles: titles,
                  tokenCacheFileName: book.tokenCacheFileName,
                  isPdfPageMode: book.isPdfPageMode,
                  onJump: onJump)
    }

    private var hasSearchableText: Bool {
        chapters.contains { !$0.isEmpty }
    }

    /// Honest unavailable states (SPEC §7.2 / §12): nil means searchable.
    static func unavailableMessage(isPdfPageMode: Bool, hasSearchableText: Bool) -> String? {
        if isPdfPageMode {
            return "Search isn't available for scanned page-mode books. Run “Make readable” (OCR) to create searchable text."
        }
        if !hasSearchableText {
            return "This book has no searchable text yet."
        }
        return nil
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    TextField("Search in book", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.search)
                        .onSubmit { scheduleHitSearch(query, immediate: true) }
                    if !query.isEmpty {
                        Button("Clear") { query = "" }
                            .font(.subheadline)
                    }
                }
                .padding()

                if isLoading {
                    ProgressView("Loading index…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let message = Self.unavailableMessage(isPdfPageMode: isPdfPageMode,
                                                                  hasSearchableText: hasSearchableText) {
                    ContentUnavailableView {
                        Label("Search in Book", systemImage: "magnifyingglass")
                    } description: {
                        Text(message)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView {
                        Label("Search this book", systemImage: "magnifyingglass")
                    } description: {
                        Text("Type a word or phrase. Exact phrase matches rank first.")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if hits.isEmpty {
                    if hitsForQuery == query {
                        ContentUnavailableView {
                            Label("No matches", systemImage: "text.magnifyingglass")
                        } description: {
                            Text("Nothing in this book matches “\(query)”.")
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Color.clear
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    List {
                        Section("\(hits.count) result\(hits.count == 1 ? "" : "s")") {
                            ForEach(hits) { hit in
                                Button {
                                    onJump(hit.position)
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(hit.chapterTitle)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        Text(hit.snippet)
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(3)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Search in Book")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await load() }
            .onChange(of: query) { _, newValue in
                scheduleHitSearch(newValue)
            }
            .onDisappear { searchScheduler.cancel() }
        }
    }

    /// Debounced ranked search (#121). Empty queries clear immediately;
    /// identical queries reuse the cached hit list.
    private func scheduleHitSearch(_ raw: String, immediate: Bool = false) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchScheduler.cancel()
            hits = []
            hitsForQuery = raw
            return
        }
        guard !isLoading else { return }
        let indexSnapshot = index
        let chaptersSnapshot = chapters
        let titles = chapterTitles
        searchScheduler.schedule(query: raw, immediate: immediate, perform: {
            SearchInBookHit.make(
                index: indexSnapshot,
                chapters: chaptersSnapshot,
                chapterTitles: titles,
                query: raw
            )
        }, apply: { newHits in
            hits = newHits
            hitsForQuery = raw
        })
    }

    /// Lazy load at presentation time (see file header): chapters, then
    /// the persisted index beside the token cache — rebuilt and re-saved
    /// when missing/stale. Page-mode books short-circuit before any IO.
    private func load() async {
        if isPdfPageMode {
            isLoading = false
            return
        }
        let fileName = tokenCacheFileName
        let dir = directory
        let preloaded = preloadedChapters
        let result = await Task.detached(priority: .userInitiated) { () -> (chapters: [[Token]], index: FullTextIndex?) in
            let loadedChapters = preloaded
                ?? fileName.flatMap { TokenCacheStore.load(fileName: $0, directory: dir)?.chapters }
                ?? []
            guard loadedChapters.contains(where: { !$0.isEmpty }) else { return ([], nil) }
            if let fileName,
               let persisted = BookImporter.loadSearchIndex(tokenCacheFileName: fileName, directory: dir) {
                return (loadedChapters, persisted)
            }
            let built = FullTextIndex(tokenChapters: loadedChapters)
            if let fileName {
                // Opportunistic re-save of the rebuilt (§9 regenerable) index.
                // Logged, not swallowed (#93): search still works from the
                // in-memory index, but a failing write is diagnosable.
                do {
                    try FullTextIndexStore.save(built, tokenCacheFileName: fileName, in: dir)
                } catch {
                    Logger.searchIndex.error("Search index re-save failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            return (loadedChapters, built)
        }.value
        chapters = result.chapters
        index = result.index
        isLoading = false
        searchScheduler.invalidateCache()
        scheduleHitSearch(query, immediate: true)
    }
}

private extension Logger {
    static let searchIndex = Logger(subsystem: "com.willcraig.QuickReader", category: "search-index")
}
