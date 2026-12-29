import Foundation
import WidgetKit

// Testable snapshot/timeline policy for ResumeProvider (#155).
// WidgetKit's TimelineProviderContext has no public initializer, so
// getSnapshot/getTimeline delegate here and unit tests call this helper
// with an explicit preview flag, date, and UserDefaults suite.

enum ResumeProviderPolicy {
    /// Backstop refresh; the app-driven reloadAllTimelines() on pause
    /// is the primary update path (SPEC §4.6).
    static let refreshIntervalMinutes = 15

    /// Gallery/placeholder sample. ResumeProvider.sample forwards here
    /// so the provider, previews, and tests cannot drift (#162).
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

    static func snapshot(isPreview: Bool, date: Date, defaults: UserDefaults?) -> ResumeEntry {
        // Quicklook/gallery snapshot: sample so the picker looks right;
        // real timelines only ever carry stored state.
        if isPreview {
            return ResumeEntry(date: date, snapshot: sample, emptyState: .noResumeData)
        }
        return current(date: date, defaults: defaults)
    }

    static func timeline(date: Date, defaults: UserDefaults?) -> Timeline<ResumeEntry> {
        let entry = current(date: date, defaults: defaults)
        return Timeline(entries: [entry], policy: .after(nextRefresh(after: date)))
    }

    static func nextRefresh(after date: Date) -> Date {
        Calendar.current.date(byAdding: .minute, value: refreshIntervalMinutes, to: date)
            ?? date.addingTimeInterval(TimeInterval(refreshIntervalMinutes * 60))
    }

    static func current(date: Date, defaults: UserDefaults?) -> ResumeEntry {
        ResumeEntry(
            date: date,
            snapshot: ResumeSnapshotStore.load(from: defaults),
            emptyState: ResumeWidgetEmptyState.resolve(sharedDefaults: defaults)
        )
    }
}
