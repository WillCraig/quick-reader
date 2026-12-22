import SwiftUI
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

    var body: some View {
        GeometryReader { proxy in
            if proxy.size.height < 260 {
                // Strip shape (§2): RSVP only, minimal chrome. Stub until E.
                let latest = positions.first
                ReaderPlaceholderView(
                    bookTitle: books.first?.title ?? "No book open",
                    position: latest?.bookPosition ?? BookPosition(chapterIndex: 0, tokenIndex: 0)
                )
            } else {
                NavigationStack {
                    LibraryView()
                }
            }
        }
    }
}
