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
// inventing content. Empty-state copy distinguishes those two cases
// (#101).

struct ResumeEntry: TimelineEntry {
    let date: Date
    let snapshot: ResumeSnapshot?
    let emptyState: ResumeWidgetEmptyState
}

struct ResumeProvider: TimelineProvider {
    func placeholder(in context: Context) -> ResumeEntry {
        ResumeEntry(date: Date(), snapshot: Self.sample, emptyState: .noResumeData)
    }

    func getSnapshot(in context: Context, completion: @escaping (ResumeEntry) -> Void) {
        // Quicklook/gallery snapshot: sample so the picker looks right;
        // real timelines (below) only ever carry stored state.
        if context.isPreview {
            completion(ResumeEntry(date: Date(), snapshot: Self.sample, emptyState: .noResumeData))
        } else {
            completion(Self.current(date: Date()))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ResumeEntry>) -> Void) {
        let entry = Self.current(date: Date())
        // Backstop refresh; the app-driven reloadAllTimelines() on
        // pause is the primary update path (SPEC §4.6).
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }

    private static func current(date: Date) -> ResumeEntry {
        let defaults = ResumeSnapshotStore.sharedDefaults()
        return ResumeEntry(
            date: date,
            snapshot: ResumeSnapshotStore.load(from: defaults),
            emptyState: ResumeWidgetEmptyState.resolve(sharedDefaults: defaults)
        )
    }

    /// Single sample snapshot shared by the timeline provider
    /// (placeholder/gallery) and the `#Preview` below, so the two
    /// cannot drift apart (issue #162).
    static let sample = ResumeSnapshot(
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

struct ResumeWidgetView: View {
    let snapshot: ResumeSnapshot?
    var emptyState: ResumeWidgetEmptyState = .noResumeData

    var body: some View {
        Group {
            if let snapshot {
                content(for: snapshot)
            } else {
                emptyStateView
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

    private var resumeURL: URL? {
        // Built via URLComponents (ResumeDeepLink), never force-unwrapped
        // (issue #162): the bare link resumes the last book when there is
        // no snapshot; nil (no tap action) only if even that fails.
        if let snapshot, let url = ResumeDeepLink.url(for: snapshot) {
            return url
        }
        return ResumeDeepLink.url()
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

    private var emptyStateView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Quick Reader", systemImage: "books.vertical")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            Text(emptyState.title)
                .font(.headline)
                .lineLimit(2)

            Spacer(minLength: 4)

            Text(emptyState.message)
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
            ResumeWidgetView(snapshot: entry.snapshot, emptyState: entry.emptyState)
        }
        .configurationDisplayName("Continue Reading")
        .description("Resume your last book at the exact word.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

#Preview(as: .systemSmall) {
    QuickReaderResumeWidget()
} timeline: {
    ResumeEntry(date: .now, snapshot: ResumeProvider.sample, emptyState: .noResumeData)
    ResumeEntry(date: .now, snapshot: nil, emptyState: .noResumeData)
    ResumeEntry(date: .now, snapshot: nil, emptyState: .sharedStoreUnavailable)
}
