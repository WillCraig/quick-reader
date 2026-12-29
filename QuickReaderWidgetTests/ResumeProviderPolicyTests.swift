import Foundation
import Testing
import WidgetKit

// ResumeProvider snapshot/timeline policy (#155). WidgetKit's
// TimelineProviderContext has no public initializer, and the widget
// .appex cannot be linked into a unit-test bundle, so this target
// compiles ResumeProviderPolicy and drives the helper that
// getSnapshot/getTimeline call. Isolated UserDefaults suites stand
// in for the App Group store.

@Suite("Resume provider snapshot and timeline policy (#155)")
struct ResumeProviderPolicyTests {
    private var bookID: UUID { UUID(uuidString: "12345678-1234-1234-1234-1234567890AB")! }
    private let frozenDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeStoredSnapshot() -> ResumeSnapshot {
        ResumeSnapshot(
            bookID: bookID,
            bookTitle: "Generated Fixture",
            author: "Test Author",
            chapterIndex: 3,
            chapterTitle: "Chapter Four",
            tokenIndex: 1_240,
            currentWord: "knowledge",
            progressFraction: 0.42,
            modeRaw: "rsvp",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    private func makeSuite() throws -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "QRResumeProvider-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        return (defaults, suiteName)
    }

    @Test("Preview snapshot uses the sample even when the store has a different book")
    func previewSnapshotUsesSample() throws {
        let suite = try makeSuite()
        defer { suite.defaults.removePersistentDomain(forName: suite.suiteName) }

        let stored = makeStoredSnapshot()
        #expect(ResumeSnapshotStore.save(stored, to: suite.defaults))

        let entry = ResumeProviderPolicy.snapshot(
            isPreview: true, date: frozenDate, defaults: suite.defaults)

        #expect(entry.date == frozenDate)
        #expect(entry.snapshot == ResumeProviderPolicy.sample)
        #expect(entry.snapshot != stored)
        #expect(entry.emptyState == .noResumeData)
    }

    @Test("Non-preview snapshot reads the stored snapshot")
    func nonPreviewSnapshotReadsStoredState() throws {
        let suite = try makeSuite()
        defer { suite.defaults.removePersistentDomain(forName: suite.suiteName) }

        let stored = makeStoredSnapshot()
        #expect(ResumeSnapshotStore.save(stored, to: suite.defaults))

        let entry = ResumeProviderPolicy.snapshot(
            isPreview: false, date: frozenDate, defaults: suite.defaults)

        #expect(entry.date == frozenDate)
        #expect(entry.snapshot == stored)
        #expect(entry.snapshot != ResumeProviderPolicy.sample)
        #expect(entry.emptyState == .noResumeData)
    }

    @Test("Empty available store stays honest: no snapshot, import-a-book empty state")
    func emptyAvailableStoreStaysHonest() throws {
        let suite = try makeSuite()
        defer { suite.defaults.removePersistentDomain(forName: suite.suiteName) }

        let preview = ResumeProviderPolicy.snapshot(
            isPreview: true, date: frozenDate, defaults: suite.defaults)
        #expect(preview.snapshot == ResumeProviderPolicy.sample)

        let live = ResumeProviderPolicy.snapshot(
            isPreview: false, date: frozenDate, defaults: suite.defaults)
        #expect(live.snapshot == nil)
        #expect(live.emptyState == .noResumeData)
        #expect(live.emptyState.title == "Import a book to begin")
        #expect(live.emptyState.message == "Your place will appear here.")
    }

    @Test("Unavailable store stays honest: no snapshot, store-unavailable empty state")
    func unavailableStoreStaysHonest() {
        let live = ResumeProviderPolicy.snapshot(
            isPreview: false, date: frozenDate, defaults: nil)
        #expect(live.snapshot == nil)
        #expect(live.emptyState == .sharedStoreUnavailable)
        #expect(live.emptyState.title == "Can't show your last book")
        #expect(live.emptyState.message == "Open Quick Reader after the shared widget store is available.")
        #expect(live.snapshot != ResumeProviderPolicy.sample)
    }

    @Test("Timeline has one stored-state entry and a future refresh")
    func timelineHasOneEntryAndFutureRefresh() throws {
        let suite = try makeSuite()
        defer { suite.defaults.removePersistentDomain(forName: suite.suiteName) }

        let stored = makeStoredSnapshot()
        #expect(ResumeSnapshotStore.save(stored, to: suite.defaults))

        let timeline = ResumeProviderPolicy.timeline(date: frozenDate, defaults: suite.defaults)
        let nextRefresh = ResumeProviderPolicy.nextRefresh(after: frozenDate)

        #expect(timeline.entries.count == 1)
        let entry = try #require(timeline.entries.first)
        #expect(entry.date == frozenDate)
        #expect(entry.snapshot == stored)
        #expect(entry.snapshot != ResumeProviderPolicy.sample)
        #expect(nextRefresh > frozenDate)
        #expect(nextRefresh.timeIntervalSince(frozenDate) == TimeInterval(ResumeProviderPolicy.refreshIntervalMinutes * 60))
        #expect(timeline.policy == .after(nextRefresh))
    }

    @Test("Empty-store timeline keeps one honest empty entry and a future refresh")
    func emptyTimelineStaysHonest() throws {
        let suite = try makeSuite()
        defer { suite.defaults.removePersistentDomain(forName: suite.suiteName) }

        let timeline = ResumeProviderPolicy.timeline(date: frozenDate, defaults: suite.defaults)
        let nextRefresh = ResumeProviderPolicy.nextRefresh(after: frozenDate)

        #expect(timeline.entries.count == 1)
        let entry = try #require(timeline.entries.first)
        #expect(entry.snapshot == nil)
        #expect(entry.emptyState == .noResumeData)
        #expect(nextRefresh > frozenDate)
        #expect(timeline.policy == .after(nextRefresh))
    }

    @Test("Unavailable-store timeline keeps one honest empty entry and a future refresh")
    func unavailableTimelineStaysHonest() throws {
        let timeline = ResumeProviderPolicy.timeline(date: frozenDate, defaults: nil)
        let nextRefresh = ResumeProviderPolicy.nextRefresh(after: frozenDate)

        #expect(timeline.entries.count == 1)
        let entry = try #require(timeline.entries.first)
        #expect(entry.snapshot == nil)
        #expect(entry.emptyState == .sharedStoreUnavailable)
        #expect(nextRefresh > frozenDate)
        #expect(timeline.policy == .after(nextRefresh))
    }
}
