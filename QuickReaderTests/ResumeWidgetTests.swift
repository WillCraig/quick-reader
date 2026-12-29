import Foundation
import Testing
@testable import QuickReader

// Resume Widget shared state + deep link (SPEC §4.6, §3 resume rule,
// §16 v1; issue #17). The snapshot store is exercised against a
// throwaway per-test UserDefaults suite — never the real App Group —
// and all fixtures are generated in code (no book bytes).

@Suite("Resume snapshot encode/decode (§4.6, #17)")
struct ResumeSnapshotTests {
    private var bookID: UUID { UUID(uuidString: "12345678-1234-1234-1234-1234567890AB")! }

    private func makeSnapshot() -> ResumeSnapshot {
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

    @Test("Snapshot JSON round-trips exactly")
    func roundTrip() throws {
        let snapshot = makeSnapshot()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .deferredToDate
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        let decoded = try decoder.decode(ResumeSnapshot.self, from: data)
        #expect(decoded == snapshot)
        #expect(decoded.progressPercent == 42)
        #expect(decoded.chapterDisplayName == "Chapter Four")
    }

    @Test("Store save/load round-trips through an isolated suite; clear removes it")
    func storeRoundTrip() throws {
        let suiteName = "QRResumeTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Nothing stored yet -> nil (widget empty state).
        #expect(ResumeSnapshotStore.load(from: defaults) == nil)

        let snapshot = makeSnapshot()
        #expect(ResumeSnapshotStore.save(snapshot, to: defaults))
        #expect(ResumeSnapshotStore.load(from: defaults) == snapshot)

        ResumeSnapshotStore.clear(in: defaults)
        #expect(ResumeSnapshotStore.load(from: defaults) == nil)
    }

    @Test("Unavailable suite (nil defaults) never traps and never fakes a snapshot")
    func unavailableSuite() {
        #expect(!ResumeSnapshotStore.save(makeSnapshot(), to: nil))
        #expect(ResumeSnapshotStore.load(from: nil) == nil)
        ResumeSnapshotStore.clear(in: nil) // must not crash
    }

    @Test("sharedDefaults is nil when the App Group container is unavailable (#101)")
    func sharedDefaultsFollowsAppGroupContainer() {
        let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ResumeSnapshotStore.appGroupIdentifier)
        if container == nil {
            // Unsigned / unentitled process: UserDefaults(suiteName:) can
            // still return a private suite, so the store must not treat
            // that as a live app↔widget channel.
            #expect(ResumeSnapshotStore.sharedDefaults() == nil)
            #expect(!ResumeSnapshotStore.save(
                makeSnapshot(), to: ResumeSnapshotStore.sharedDefaults()))
            #expect(ResumeSnapshotStore.load(
                from: ResumeSnapshotStore.sharedDefaults()) == nil)
        } else {
            #expect(ResumeSnapshotStore.sharedDefaults() != nil)
        }
    }

    @Test("Invalid snapshots are refused by save and rejected by load")
    func invalidRefused() throws {
        let suiteName = "QRResumeTests-\(UUID().uuidString)"
        // Require the suite (issue #152): a nil suite would make the
        // corrupt-bytes check below vacuous.
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let negativeChapter = ResumeSnapshot(
            bookID: bookID, bookTitle: "T", chapterIndex: -1, tokenIndex: 0, progressFraction: 0.5)
        #expect(!negativeChapter.isValid)
        #expect(!ResumeSnapshotStore.save(negativeChapter, to: defaults))
        #expect(ResumeSnapshotStore.load(from: defaults) == nil)

        let blankTitle = ResumeSnapshot(
            bookID: bookID, bookTitle: "   ", chapterIndex: 0, tokenIndex: 0, progressFraction: 0.5)
        #expect(!blankTitle.isValid)
        #expect(!ResumeSnapshotStore.save(blankTitle, to: defaults))

        // Corrupt bytes under the storage key load as nil, not a crash.
        defaults.set(Data("not json".utf8), forKey: ResumeSnapshotStore.storageKey)
        #expect(ResumeSnapshotStore.load(from: defaults) == nil)
    }

    @Test("Init clamps progress and sanitizes the current word to one word")
    func initNormalization() {
        #expect(ResumeSnapshot(
            bookID: bookID, bookTitle: "T", chapterIndex: 0, tokenIndex: 0,
            progressFraction: 1.7).progressFraction == 1)
        #expect(ResumeSnapshot(
            bookID: bookID, bookTitle: "T", chapterIndex: 0, tokenIndex: 0,
            progressFraction: -0.2).progressFraction == 0)
        #expect(ResumeSnapshot(
            bookID: bookID, bookTitle: "T", chapterIndex: 0, tokenIndex: 0,
            progressFraction: .nan).progressFraction == 0)

        let snapshot = ResumeSnapshot(
            bookID: bookID, bookTitle: "T", chapterIndex: 2, tokenIndex: 5,
            currentWord: "  hello   world again ", progressFraction: 0.1)
        #expect(snapshot.currentWord == "hello")
        #expect(snapshot.chapterDisplayName == "Chapter 3")

        #expect(ResumeSnapshot(
            bookID: bookID, bookTitle: "T", chapterIndex: 0, tokenIndex: 0,
            currentWord: "   ", progressFraction: 0).currentWord == nil)
    }
}

@Suite("Resume deep link (§3, §4.6, #17)")
struct ResumeDeepLinkTests {
    private var bookID: UUID { UUID(uuidString: "12345678-1234-1234-1234-1234567890AB")! }

    @Test("Widget URL for a snapshot parses back to the exact position")
    func snapshotURLRoundTrip() throws {
        let snapshot = ResumeSnapshot(
            bookID: bookID, bookTitle: "T", chapterIndex: 3, tokenIndex: 1_240,
            progressFraction: 0.42, modeRaw: "fullPage")
        let url = try #require(ResumeDeepLink.url(for: snapshot))
        #expect(url.scheme == "quickreader")
        #expect(url.host == "resume")

        let parsed = try #require(ResumeDeepLink.parse(url))
        #expect(parsed.bookID == bookID)
        #expect(parsed.chapterIndex == 3)
        #expect(parsed.tokenIndex == 1_240)
        #expect(parsed.modeRaw == "fullPage")
        #expect(parsed.resumePosition?.chapterIndex == 3)
        #expect(parsed.resumePosition?.tokenIndex == 1_240)
    }

    @Test("Bare quickreader://resume parses to an empty resume request")
    func bareLink() throws {
        let url = try #require(URL(string: "quickreader://resume"))
        let parsed = try #require(ResumeDeepLink.parse(url))
        #expect(parsed == ResumeDeepLinkRequest())
        #expect(parsed.resumePosition == nil)
    }

    @Test("Bare builder (widget empty-state fallback) emits quickreader://resume with no query (#162)")
    func bareBuilder() throws {
        let url = try #require(ResumeDeepLink.url())
        #expect(url.absoluteString == "quickreader://resume")
        let parsed = try #require(ResumeDeepLink.parse(url))
        #expect(parsed == ResumeDeepLinkRequest())
    }

    @Test("Partial links keep only the halves they carry; unknown items and modes are dropped")
    func partialLink() throws {
        let url = try #require(URL(string: "quickreader://resume?chapter=7&mode=bogus&unknown=1"))
        let parsed = try #require(ResumeDeepLink.parse(url))
        #expect(parsed.chapterIndex == 7)
        #expect(parsed.tokenIndex == nil)
        #expect(parsed.bookID == nil)
        #expect(parsed.modeRaw == nil)
        #expect(parsed.resumePosition == nil)
    }

    @Test("Malformed resume links are rejected, never partially applied")
    func malformedRejected() throws {
        for string in [
            "quickreader://resume?chapter=-1",
            "quickreader://resume?token=abc",
            "quickreader://resume?book=not-a-uuid",
            "quickreader://other?chapter=1",
            "https://resume?chapter=1",
        ] {
            let url = try #require(URL(string: string))
            #expect(ResumeDeepLink.parse(url) == nil, "\(string) should be rejected")
        }
    }

    @Test("File URLs and other schemes are never resume links (the §7.4 import path stays separate)")
    func filesAreNotResumeLinks() throws {
        #expect(ResumeDeepLink.parse(URL(fileURLWithPath: "/tmp/novel.epub")) == nil)
        let epubURL = try #require(URL(string: "quickreader://resume.epub"))
        #expect(ResumeDeepLink.parse(epubURL) == nil)
    }

    @Test("Builder refuses negative indices instead of emitting a link the parser would reject")
    func builderValidation() {
        #expect(ResumeDeepLink.url(chapterIndex: -1) == nil)
        #expect(ResumeDeepLink.url(tokenIndex: -5) == nil)
        #expect(ResumeDeepLink.url(chapterIndex: 0, tokenIndex: 0) != nil)
    }
}

@Suite("Resume widget empty state (#101)")
struct ResumeWidgetEmptyStateTests {
    @Test("Unavailable shared store uses honest copy, not the no-books copy")
    func unavailableStoreCopy() {
        let empty = ResumeWidgetEmptyState.resolve(sharedDefaults: nil)
        #expect(empty == .sharedStoreUnavailable)
        #expect(empty.title == "Can't show your last book")
        #expect(empty.message == "Open Quick Reader after the shared widget store is available.")
        #expect(empty.title != ResumeWidgetEmptyState.noResumeData.title)
        #expect(empty.message != ResumeWidgetEmptyState.noResumeData.message)
    }

    @Test("Available store with no snapshot keeps the import-a-book copy")
    func noSnapshotCopy() throws {
        let suiteName = "QRResumeEmpty-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let empty = ResumeWidgetEmptyState.resolve(sharedDefaults: defaults)
        #expect(empty == .noResumeData)
        #expect(empty.title == "Import a book to begin")
        #expect(empty.message == "Your place will appear here.")
    }
}
