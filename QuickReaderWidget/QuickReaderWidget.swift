import SwiftUI
import WidgetKit

// Resume Widget (SPEC §4.6 "Widget/Live Activity show book + progress;
// tapping resumes", §16 v1 frozen scope; issue #17).
//
// Static-content widget: the timeline carries the single snapshot the
// app last published to the App Group store (ResumeSnapshotStore, in
// the shared ResumeSnapshot.swift compiled into both targets). The app
// asks WidgetKit to reload timelines on pause/background position
// saves (ReaderView.savePosition hook), and the timeline policy below
// re-reads the store on WidgetKit's own schedule as a backstop. No
// network, no SwiftData in the extension — if no valid snapshot is
// visible (nothing read yet, or the App Group is not provisioned for
// this build), the widget shows its empty state honestly instead of
// inventing content.

struct ResumeEntry: TimelineEntry {
    let date: Date
    let snapshot: ResumeSnapshot?
}

struct ResumeProvider: TimelineProvider {
    func placeholder(in context: Context) -> ResumeEntry {
        ResumeEntry(date: Date(), snapshot: Self.sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (ResumeEntry) -> Void) {
        // Quicklook/gallery snapshot: sample so the picker looks right;
        // real timelines (below) only ever carry stored state.
        completion(ResumeEntry(date: Date(), snapshot: context.isPreview ? Self.sample : Self.current()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ResumeEntry>) -> Void) {
        let entry = ResumeEntry(date: Date(), snapshot: Self.current())
        // Backstop refresh; the app-driven reloadAllTimelines() on
        // pause is the primary update path (SPEC §4.6).
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }

    private static func current() -> ResumeSnapshot? {
        ResumeSnapshotStore.load(from: ResumeSnapshotStore.sharedDefaults())
    }

    private static var sample: ResumeSnapshot {
        ResumeSnapshot(
            bookID: UUID(uuidString: "00000000-0000-0000-0000-000000000001") ?? UUID(),
            bookTitle: "The Design of Everyday Things",
            author: "Don Norman",
            chapterIndex: 3,
            chapterTitle: "Knowledge in the Head and in the World",
            tokenIndex: 1_240,
            currentWord: "knowledge",
            progressFraction: 0.42,
            modeRaw: "rsvp"
        )
    }
}

struct ResumeWidgetView: View {
    let snapshot: ResumeSnapshot?

    var body: some View {
        Group {
            if let snapshot {
                content(for: snapshot)
            } else {
                emptyState
            }
        }
        .containerBackground(for: .widget) {
            Color(.systemBackground)
        }
        // Whole-widget tap: deep-link into the app at the exact
        // published position (SPEC §3 resume rule, §4.6). The bare
        // link (empty state) resumes the last book / opens Library.
        .widgetURL(resumeURL)
    }

    private var resumeURL: URL {
        if let snapshot, let url = ResumeDeepLink.url(for: snapshot) {
            return url
        }
        return URL(string: "\(ResumeDeepLink.scheme)://\(ResumeDeepLink.host)")!
    }

    private func content(for snapshot: ResumeSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Continue Reading", systemImage: "book.open")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            Text(snapshot.bookTitle)
                .font(.headline)
                .lineLimit(2)

            if let author = snapshot.author {
                Text(author)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Text(snapshot.chapterDisplayName)
                .font(.callout)
                .lineLimit(1)

            if let word = snapshot.currentWord {
                Text("\u{201C}\(word)\u{201D}")
                    .font(.callout.italic())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                ProgressView(value: snapshot.progressFraction)
                    .tint(.red)
                Text("\(snapshot.progressPercent)%")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(snapshot.progressPercent) percent read")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding()
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Quick Reader", systemImage: "books.vertical")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            Text("Import a book to begin")
                .font(.headline)
                .lineLimit(2)

            Spacer(minLength: 4)

            Text("Your place will appear here.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding()
    }
}

@main
struct QuickReaderWidgetBundle: WidgetBundle {
    var body: some Widget {
        QuickReaderResumeWidget()
    }
}

struct QuickReaderResumeWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "QuickReaderResumeWidget", provider: ResumeProvider()) { entry in
            ResumeWidgetView(snapshot: entry.snapshot)
        }
        .configurationDisplayName("Continue Reading")
        .description("Resume your last book at the exact word.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

#Preview(as: .systemSmall) {
    QuickReaderResumeWidget()
} timeline: {
    ResumeEntry(date: .now, snapshot: ResumeSnapshot(
        bookID: UUID(),
        bookTitle: "The Design of Everyday Things",
        author: "Don Norman",
        chapterIndex: 3,
        chapterTitle: "Knowledge in the Head and in the World",
        tokenIndex: 1_240,
        currentWord: "knowledge",
        progressFraction: 0.42,
        modeRaw: "rsvp"
    ))
    ResumeEntry(date: .now, snapshot: nil)
}
