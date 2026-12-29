import Foundation
import RsvpEngine
import SwiftData
import Testing
@testable import QuickReader

// MARK: - Helpers

private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

private func snap(
    chapter: Int,
    token: Int,
    at offset: TimeInterval,
    sessionSeconds: Double
) -> PositionSnapshot {
    PositionSnapshot(
        position: BookPosition(chapterIndex: chapter, tokenIndex: token),
        updatedAt: baseDate.addingTimeInterval(offset),
        lastSessionSeconds: sessionSeconds
    )
}

private func makeTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("QuickReaderSyncTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// Waits until `queue` has drained past `interval` (issue #156).
///
/// Enqueues a continuation probe on the writer's own serial queue with a
/// deadline after the debounce deadline. The writer enqueues its timer
/// synchronously inside `schedule(_:)` with the earlier deadline, so on
/// a serial queue the probe can only run after the pending write (or, for
/// a cancelled timer, after its deadline has passed with nothing to run).
/// Replaces fixed `Task.sleep` polling in the batched-writer tests.
private func awaitWriterQueueDrain(_ queue: DispatchQueue, after interval: TimeInterval) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        queue.asyncAfter(deadline: .now() + interval) {
            continuation.resume()
        }
    }
}

private struct StubBuilderError: Error {}

// MARK: - SPEC §9 conflict rule

@Suite("Position conflict rule (SPEC §9)")
struct PositionConflictTests {
    @Test("Threshold is the SPEC §9 30 seconds")
    func thresholdIsThirtySeconds() {
        #expect(PositionConflictResolver.minimumSessionSecondsForFurtherPosition == 30)
    }

    @Test("(a) Further + newer + session >= 30s -> further wins (rule path)")
    func furtherNewerLongSessionWins() {
        // Local is further (ch 2) and newer, long session. Remote is nearer,
        // older, even though its own session was longer.
        let local = snap(chapter: 2, token: 10, at: 100, sessionSeconds: 45)
        let remote = snap(chapter: 1, token: 9_999, at: 0, sessionSeconds: 3_600)
        let r = PositionConflictResolver.resolve(local: local, remote: remote)
        #expect(r.winnerSide == .local)
        #expect(r.winningSnapshot == local)
        #expect(r.reason == .furtherNewerAndSessionAtLeast30Seconds)
    }

    @Test("(a) mirrored: further entry on the remote side wins")
    func furtherNewerLongSessionWinsRemote() {
        let local = snap(chapter: 1, token: 9_999, at: 0, sessionSeconds: 3_600)
        let remote = snap(chapter: 2, token: 10, at: 100, sessionSeconds: 45)
        let r = PositionConflictResolver.resolve(local: local, remote: remote)
        #expect(r.winnerSide == .remote)
        #expect(r.winningSnapshot == remote)
        #expect(r.reason == .furtherNewerAndSessionAtLeast30Seconds)
    }

    @Test("Boundary: session of exactly 30s qualifies for the rule path")
    func exactlyThirtySecondsQualifies() {
        let local = snap(chapter: 5, token: 0, at: 10, sessionSeconds: 30)
        let remote = snap(chapter: 0, token: 0, at: 0, sessionSeconds: 0)
        let r = PositionConflictResolver.resolve(local: local, remote: remote)
        #expect(r.winningSnapshot == local)
        #expect(r.reason == .furtherNewerAndSessionAtLeast30Seconds)
    }

    @Test("(c') Further + newer + session < 30s -> nearer wins (SPEC §9 clarified, issue #16)")
    func furtherNewerShortSessionNearWins() {
        // Case (c′) as decided in SPEC §9 / issue #16: the ≥30s clause fails,
        // so the nearer (existing) position wins even though the further
        // entry carries the newest timestamp. This pins the reading that
        // gives the clause teeth (anti-accidental-open, §9).
        for seconds in [29.9, 10.0, 0.0] {
            let local = snap(chapter: 2, token: 10, at: 100, sessionSeconds: seconds)
            let remote = snap(chapter: 1, token: 20, at: 0, sessionSeconds: 3_600)
            let r = PositionConflictResolver.resolve(local: local, remote: remote)
            #expect(r.winnerSide == .remote)
            #expect(r.winningSnapshot == remote)
            #expect(r.reason == .nearerWinsFurtherNewerButSessionUnder30Seconds)
        }
        // Mirrored: further entry on the remote side still loses.
        let nearLocal = snap(chapter: 1, token: 20, at: 0, sessionSeconds: 3_600)
        let farRemoteShort = snap(chapter: 2, token: 10, at: 100, sessionSeconds: 10)
        let mirrored = PositionConflictResolver.resolve(local: nearLocal, remote: farRemoteShort)
        #expect(mirrored.winnerSide == .local)
        #expect(mirrored.winningSnapshot == nearLocal)
        #expect(mirrored.reason == .nearerWinsFurtherNewerButSessionUnder30Seconds)
    }

    @Test("(b) Further + older -> newer (nearer) wins regardless of seconds")
    func furtherOlderNearNewerWins() {
        // Even a very long session behind the further position does not save
        // it: it is not newer, so the fallback gives the win to the nearer
        // entry's newer timestamp.
        let local = snap(chapter: 8, token: 0, at: 0, sessionSeconds: 7_200)
        let remote = snap(chapter: 1, token: 5, at: 50, sessionSeconds: 0)
        let r = PositionConflictResolver.resolve(local: local, remote: remote)
        #expect(r.winnerSide == .remote)
        #expect(r.winningSnapshot == remote)
        #expect(r.reason == .newestTimestampWins)
    }

    @Test("(b) mirrored: local nearer-but-newer beats remote further-but-older")
    func furtherOlderNearNewerWinsMirrored() {
        let local = snap(chapter: 0, token: 1, at: 50, sessionSeconds: 3)
        let remote = snap(chapter: 9, token: 0, at: 0, sessionSeconds: 45)
        let r = PositionConflictResolver.resolve(local: local, remote: remote)
        #expect(r.winnerSide == .local)
        #expect(r.winningSnapshot == local)
    }

    @Test("Equal positions: newer timestamp's metadata wins (both sides)")
    func equalPositionsNewerTimestampWins() {
        let a = snap(chapter: 3, token: 42, at: 100, sessionSeconds: 5)
        let b = snap(chapter: 3, token: 42, at: 0, sessionSeconds: 9_999)
        let r1 = PositionConflictResolver.resolve(local: a, remote: b)
        #expect(r1.winningSnapshot == a)
        #expect(r1.reason == .newestTimestampWins)
        let r2 = PositionConflictResolver.resolve(local: b, remote: a)
        #expect(r2.winningSnapshot == a)
        #expect(r2.winnerSide == .remote)
    }

    @Test("Equal positions and timestamps: larger session length wins")
    func equalEverythingExceptSessionLargerSessionWins() {
        let a = snap(chapter: 3, token: 42, at: 0, sessionSeconds: 12)
        let b = snap(chapter: 3, token: 42, at: 0, sessionSeconds: 7)
        #expect(PositionConflictResolver.resolve(local: a, remote: b).winningSnapshot == a)
        #expect(PositionConflictResolver.resolve(local: b, remote: a).winningSnapshot == a)
    }

    @Test("Complete tie: local (first argument) wins deterministically")
    func completeTiePrefersLocal() {
        let a = snap(chapter: 3, token: 42, at: 0, sessionSeconds: 12)
        let r = PositionConflictResolver.resolve(local: a, remote: a)
        #expect(r.winnerSide == .local)
        #expect(r.reason == .completeTiePrefersLocal)
    }

    @Test("Equal timestamps, unequal positions: further wins the tie")
    func equalTimestampsPreferFurther() {
        let near = snap(chapter: 1, token: 0, at: 0, sessionSeconds: 3_600)
        let far = snap(chapter: 2, token: 0, at: 0, sessionSeconds: 1)
        let r = PositionConflictResolver.resolve(local: near, remote: far)
        #expect(r.winnerSide == .remote)
        #expect(r.winningSnapshot == far)
        #expect(r.reason == .equalTimestampsPreferFurtherPosition)
    }

    @Test("Chapter index dominates token index for 'further'")
    func chapterDominatesToken() {
        // (1, 0) is further than (0, 99999), even with a token index smaller
        // by five orders of magnitude.
        let far = snap(chapter: 1, token: 0, at: 100, sessionSeconds: 45)
        let near = snap(chapter: 0, token: 99_999, at: 0, sessionSeconds: 3_600)
        #expect(PositionConflictResolver.resolve(local: far, remote: near).winningSnapshot == far)
        // And when the (1,0) entry is older, nearer-but-newer wins instead.
        let farOlder = snap(chapter: 1, token: 0, at: 0, sessionSeconds: 45)
        let nearNewer = snap(chapter: 0, token: 99_999, at: 100, sessionSeconds: 3_600)
        #expect(PositionConflictResolver.resolve(local: farOlder, remote: nearNewer).winningSnapshot == nearNewer)
    }

    @Test("NaN session length counts as below threshold / smallest")
    func nanSessionSeconds() {
        // Further + newer + NaN: rule path fails (>= comparison is false),
        // so case (c′) applies and the nearer position wins.
        let far = snap(chapter: 4, token: 0, at: 100, sessionSeconds: .nan)
        let near = snap(chapter: 1, token: 0, at: 0, sessionSeconds: 3_600)
        let r = PositionConflictResolver.resolve(local: far, remote: near)
        #expect(r.winnerSide == .remote)
        #expect(r.winningSnapshot == near)
        #expect(r.reason == .nearerWinsFurtherNewerButSessionUnder30Seconds)
        // Equal position/timestamp: a real session length beats NaN.
        let withSeconds = snap(chapter: 4, token: 0, at: 0, sessionSeconds: 10)
        let withNaN = snap(chapter: 4, token: 0, at: 0, sessionSeconds: .nan)
        #expect(PositionConflictResolver.resolve(local: withNaN, remote: withSeconds).winningSnapshot == withSeconds)
    }

    @Test("Symmetry: swapping local/remote keeps the same winning snapshot")
    func resolveIsSymmetric() {
        let pairs: [(PositionSnapshot, PositionSnapshot)] = [
            (snap(chapter: 2, token: 10, at: 100, sessionSeconds: 45),
             snap(chapter: 1, token: 9_999, at: 0, sessionSeconds: 3_600)),
            (snap(chapter: 2, token: 10, at: 100, sessionSeconds: 5),
             snap(chapter: 1, token: 9_999, at: 0, sessionSeconds: 3_600)),
            (snap(chapter: 8, token: 0, at: 0, sessionSeconds: 7_200),
             snap(chapter: 1, token: 5, at: 50, sessionSeconds: 0)),
            (snap(chapter: 3, token: 42, at: 100, sessionSeconds: 5),
             snap(chapter: 3, token: 42, at: 0, sessionSeconds: 9_999)),
            (snap(chapter: 1, token: 0, at: 0, sessionSeconds: 3_600),
             snap(chapter: 2, token: 0, at: 0, sessionSeconds: 1)),
        ]
        for (a, b) in pairs {
            let forward = PositionConflictResolver.resolve(local: a, remote: b)
            let swapped = PositionConflictResolver.resolve(local: b, remote: a)
            #expect(forward.winningSnapshot == swapped.winningSnapshot)
            #expect(forward.losingSnapshot == swapped.losingSnapshot)
            #expect(swapped.winnerSide == forward.winnerSide.other)
        }
    }
}

// MARK: - Crash-safe position file (SPEC §9, §4.6)

@Suite("PositionFileStore (SPEC §9 crash-safe file, §4.6 batching)")
struct PositionFileStoreTests {
    private func payload(bookID: UUID = UUID(), chapter: Int = 2, token: Int = 1_240) -> PersistedPosition {
        PersistedPosition(
            bookID: bookID,
            chapterIndex: chapter,
            tokenIndex: token,
            updatedAt: baseDate.addingTimeInterval(0.25),
            sessionSeconds: 123.5
        )
    }

    @Test("Round-trip: save then load returns the identical payload")
    func roundTrip() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let value = payload()
        try store.save(value)
        #expect(store.load(bookID: value.bookID) == value)
        #expect(value.position == BookPosition(chapterIndex: 2, tokenIndex: 1_240))
        #expect(value.snapshot == PositionSnapshot(
            position: value.position,
            updatedAt: value.updatedAt,
            lastSessionSeconds: value.sessionSeconds
        ))
    }

    @Test("Missing file loads as nil")
    func missingFileLoadsNil() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        #expect(store.load(bookID: UUID()) == nil)
    }

    @Test("Corrupt (non-JSON) file loads as nil and is left untouched")
    func corruptFileLoadsNil() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let bookID = UUID()
        let garbage = Data("this is not json".utf8)
        try garbage.write(to: store.fileURL(for: bookID))
        #expect(store.load(bookID: bookID) == nil)
        #expect(try Data(contentsOf: store.fileURL(for: bookID)) == garbage)
    }

    @Test("Truncated JSON loads as nil")
    func truncatedFileLoadsNil() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let value = payload()
        try store.save(value)
        let url = store.fileURL(for: value.bookID)
        let data = try Data(contentsOf: url)
        try data.prefix(data.count / 2).write(to: url)
        #expect(store.load(bookID: value.bookID) == nil)
    }

    @Test("Another book's file does not satisfy a load (bookID mismatch)")
    func foreignBookFileLoadsNil() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let value = payload()
        try store.save(value)
        let otherBook = UUID()
        try Data(contentsOf: store.fileURL(for: value.bookID)).write(to: store.fileURL(for: otherBook))
        #expect(store.load(bookID: otherBook) == nil)
        #expect(store.load(bookID: value.bookID) == value)
    }

    @Test("Invalid fields on disk (negative chapter) load as nil")
    func invalidFieldsOnDiskLoadNil() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let bad = PersistedPosition(
            bookID: UUID(), chapterIndex: -1, tokenIndex: 0,
            updatedAt: baseDate, sessionSeconds: 10
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .deferredToDate
        try encoder.encode(bad).write(to: store.fileURL(for: bad.bookID))
        #expect(store.load(bookID: bad.bookID) == nil)
    }

    @Test("Saving an invalid position throws and creates no file")
    func saveInvalidThrows() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let bad = PersistedPosition(
            bookID: UUID(), chapterIndex: 0, tokenIndex: -5,
            updatedAt: baseDate, sessionSeconds: 10
        )
        #expect(throws: PositionFileStoreError.self) { try store.save(bad) }
        #expect(store.load(bookID: bad.bookID) == nil)
        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(entries.isEmpty)
    }

    @Test("Overwrite keeps only the latest value and leaves no temp files")
    func overwriteLeavesNoTempFiles() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let bookID = UUID()
        try store.save(payload(bookID: bookID, chapter: 0, token: 1))
        let latest = payload(bookID: bookID, chapter: 7, token: 9_001)
        try store.save(latest)
        #expect(store.load(bookID: bookID) == latest)
        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(entries == [store.fileURL(for: bookID).lastPathComponent])
    }

    @Test("Crash litter: a stray temp file is ignored on load")
    func strayTempFileIgnored() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let value = payload()
        try store.save(value)
        // Simulates a crash mid-write from an earlier save attempt.
        let litter = dir.appendingPathComponent(".position-\(value.bookID.uuidString).json.tmp-deadbeef")
        try Data("partial".utf8).write(to: litter)
        #expect(store.load(bookID: value.bookID) == value)
    }

    @Test("Remove deletes the file and is idempotent")
    func removeIsIdempotent() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let value = payload()
        try store.save(value)
        store.remove(bookID: value.bookID)
        #expect(store.load(bookID: value.bookID) == nil)
        store.remove(bookID: value.bookID) // no throw, no crash
        #expect(store.load(bookID: value.bookID) == nil)
    }

    // MARK: Batched writer (§4.6)

    @Test("flush() writes immediately, clears pending, and reports success")
    func batchedFlushWritesImmediately() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let writer = BatchedPositionWriter(store: store, debounceInterval: 60)
        let value = payload()
        writer.schedule(value)
        #expect(writer.hasPendingWrite)
        #expect(writer.flush() == true)
        #expect(!writer.hasPendingWrite)
        #expect(store.load(bookID: value.bookID) == value)
        #expect(writer.flush() == false) // nothing pending
    }

    @Test("Debounce coalesces rapid schedules into the latest write")
    func batchedDebounceCoalesces() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let queue = DispatchQueue(label: "SyncTests.batched")
        let writer = BatchedPositionWriter(
            store: store,
            debounceInterval: 0.05,
            queue: queue
        )
        let bookID = UUID()
        writer.schedule(payload(bookID: bookID, chapter: 0, token: 1))
        let latest = payload(bookID: bookID, chapter: 5, token: 500)
        writer.schedule(latest)
        // Signaled from the writer queue (issue #156), not slept/pollled:
        // the probe runs after the coalesced write on this serial queue.
        await awaitWriterQueueDrain(queue, after: 0.1)
        #expect(!writer.hasPendingWrite)
        #expect(store.load(bookID: bookID) == latest)
    }

    @Test("flush() cancels the timer: no stale rewrite afterwards")
    func batchedFlushCancelsTimer() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let queue = DispatchQueue(label: "SyncTests.batchedFlush")
        let writer = BatchedPositionWriter(
            store: store,
            debounceInterval: 0.05,
            queue: queue
        )
        let bookID = UUID()
        writer.schedule(payload(bookID: bookID, chapter: 1, token: 10))
        #expect(writer.flush() == true)
        #expect(!writer.hasPendingWrite)
        #expect(store.load(bookID: bookID)?.tokenIndex == 10)
        // A later direct write must survive past the old debounce deadline:
        // if flush had not cancelled the timer, the stale pending position
        // would be rewritten here. Signaled from the writer queue (issue
        // #156): an uncancelled timer block (earlier deadline, enqueued
        // first) would run before this probe on the serial queue.
        let replacement = payload(bookID: bookID, chapter: 9, token: 777)
        try store.save(replacement)
        await awaitWriterQueueDrain(queue, after: 0.12)
        #expect(store.load(bookID: bookID) == replacement)
    }

    @Test("deinit flushes the pending position instead of dropping it (issue #97)")
    func batchedDeinitFlushesPending() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let bookID = UUID()
        // Long debounce: the timer cannot fire before release, so only
        // the deinit flush can persist the position.
        var writer: BatchedPositionWriter? = BatchedPositionWriter(store: store, debounceInterval: 60)
        writer?.schedule(payload(bookID: bookID, chapter: 1, token: 10))
        let latest = payload(bookID: bookID, chapter: 3, token: 300)
        writer?.schedule(latest)
        #expect(writer?.hasPendingWrite == true)
        writer = nil // release without an explicit flush
        #expect(store.load(bookID: bookID) == latest)
    }
}

// MARK: - Container plan & factory fallback (SPEC §9)

@Suite("Sync container plan & factory (SPEC §9)")
struct ModelContainerFactoryTests {
    @Test("In-memory (previews/tests) wins over the iCloud gate")
    func planInMemoryWins() {
        #expect(SyncContainerPlan.decide(inMemoryOnly: true, iCloudEnabled: true).kind == .inMemory)
        #expect(SyncContainerPlan.decide(inMemoryOnly: true, iCloudEnabled: false).kind == .inMemory)
    }

    @Test("iCloud off -> local-only plan")
    func planLocalOnlyWhenICloudOff() {
        #expect(SyncContainerPlan.decide(inMemoryOnly: false, iCloudEnabled: false).kind == .localOnly)
    }

    @Test("iCloud on -> CloudKit-with-local-fallback plan, identifier pinned")
    func planCloudWhenICloudOn() {
        #expect(SyncContainerPlan.decide(inMemoryOnly: false, iCloudEnabled: true).kind == .cloudKitWithLocalFallback)
        #expect(SyncContainerPlan.cloudKitContainerIdentifier == "iCloud.com.willcraig.QuickReader")
        #expect(SyncContainerPlan.iCloudEnabledDefaultsKey == "iCloudEnabled")
    }

    @Test("Factory: CloudKit success reports the CloudKit effective kind")
    @MainActor
    func factoryCloudSuccess() throws {
        let cloudCalls = Counter()
        var storeURLs: [URL] = []
        defer { storeURLs.forEach { TestStore.removeStore(at: $0) } }
        let made = try ModelContainerFactory.make(plan: SyncContainerPlan(kind: .cloudKitWithLocalFallback)) {
            cloudCalls.increment()
            let made = try TestStore.makeContainer()
            storeURLs.append(made.storeURL)
            return made.container
        } makeLocalContainer: {
            throw StubBuilderError()
        } makeInMemoryContainer: {
            throw StubBuilderError()
        }
        #expect(made.effectiveKind == .cloudKitWithLocalFallback)
        #expect(cloudCalls.value == 1)
    }

    @Test("Factory: CloudKit creation failure falls back to a usable local container")
    @MainActor
    func factoryCloudFailureFallsBackToLocal() throws {
        let cloudCalls = Counter()
        let localCalls = Counter()
        var storeURLs: [URL] = []
        defer { storeURLs.forEach { TestStore.removeStore(at: $0) } }
        let made = try ModelContainerFactory.make(plan: SyncContainerPlan(kind: .cloudKitWithLocalFallback)) {
            cloudCalls.increment()
            throw StubBuilderError()
        } makeLocalContainer: {
            localCalls.increment()
            let made = try TestStore.makeContainer()
            storeURLs.append(made.storeURL)
            return made.container
        } makeInMemoryContainer: {
            throw StubBuilderError()
        }
        #expect(made.effectiveKind == .localOnly)
        #expect(cloudCalls.value == 1)
        #expect(localCalls.value == 1)
        // The fallback container really works.
        let context = made.container.mainContext
        context.insert(Book(title: "Fallback Book", author: "Tester"))
        try context.save()
        #expect(try context.fetchCount(FetchDescriptor<Book>()) == 1)
        // #102: a failed CloudKit build reports local-only fallback.
        let plan = SyncContainerPlan(kind: .cloudKitWithLocalFallback)
        #expect(
            EffectiveSyncState.display(plan: plan, effectiveKind: made.effectiveKind)
                == .localOnlyAfterCloudKitFallback
        )
        let caption = EffectiveSyncState.settingsCaption(
            for: .localOnlyAfterCloudKitFallback
        )
        #expect(caption.localizedCaseInsensitiveContains("local only"))
        #expect(!caption.localizedCaseInsensitiveContains("syncing with iCloud"))
    }

    @Test("Settings: CloudKit success reports syncing with iCloud (#102)")
    func settingsShowsSyncingWhenCloudKitBuilt() {
        let display = EffectiveSyncState.display(
            plan: SyncContainerPlan(kind: .cloudKitWithLocalFallback),
            effectiveKind: .cloudKitWithLocalFallback
        )
        #expect(display == .syncingWithICloud)
        #expect(
            EffectiveSyncState.settingsCaption(for: display)
                .localizedCaseInsensitiveContains("syncing with iCloud")
        )
    }

    @Test("Settings: iCloud off is local-only by choice, not a CloudKit fallback (#102)")
    func settingsShowsLocalOnlyWhenICloudOff() {
        let display = EffectiveSyncState.display(
            plan: SyncContainerPlan(kind: .localOnly),
            effectiveKind: .localOnly
        )
        #expect(display == .localOnly)
        let caption = EffectiveSyncState.settingsCaption(for: display)
        #expect(caption.localizedCaseInsensitiveContains("local only"))
        #expect(!caption.localizedCaseInsensitiveContains("could not start"))
    }

    @Test("Launch state records CloudKit fallback so Settings can read it (#102)")
    func recordedFallbackIsReadableBySettings() throws {
        let suite = "qr-sync-state-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        EffectiveSyncState.record(
            plan: SyncContainerPlan(kind: .cloudKitWithLocalFallback),
            effectiveKind: .localOnly,
            defaults: defaults
        )
        let recorded = try #require(EffectiveSyncState.current(defaults: defaults))
        #expect(recorded == .localOnlyAfterCloudKitFallback)
        #expect(
            EffectiveSyncState.settingsCaption(for: recorded)
                .localizedCaseInsensitiveContains("local only")
        )
    }

    @Test("Factory: local-only plan never attempts CloudKit")
    func factoryLocalPlanSkipsCloud() throws {
        let cloudCalls = Counter()
        var storeURLs: [URL] = []
        defer { storeURLs.forEach { TestStore.removeStore(at: $0) } }
        let made = try ModelContainerFactory.make(plan: SyncContainerPlan(kind: .localOnly)) {
            cloudCalls.increment()
            throw StubBuilderError()
        } makeLocalContainer: {
            let made = try TestStore.makeContainer()
            storeURLs.append(made.storeURL)
            return made.container
        } makeInMemoryContainer: {
            throw StubBuilderError()
        }
        #expect(made.effectiveKind == .localOnly)
        #expect(cloudCalls.value == 0)
    }

    @Test("Factory: in-memory plan only builds the in-memory container")
    func factoryInMemoryPlan() throws {
        let inMemoryCalls = Counter()
        var storeURLs: [URL] = []
        defer { storeURLs.forEach { TestStore.removeStore(at: $0) } }
        let made = try ModelContainerFactory.make(plan: SyncContainerPlan(kind: .inMemory)) {
            throw StubBuilderError()
        } makeLocalContainer: {
            throw StubBuilderError()
        } makeInMemoryContainer: {
            inMemoryCalls.increment()
            let made = try TestStore.makeContainer()
            storeURLs.append(made.storeURL)
            return made.container
        }
        #expect(made.effectiveKind == .inMemory)
        #expect(inMemoryCalls.value == 1)
    }

    // #90: launch resolution must never trap — primary failure falls
    // back, and double failure resolves to nil (the app's launch-error
    // screen) instead of the old force-try crash.
    @Test("Launch: primary failure falls back to the in-memory container")
    @MainActor
    func launchPrimaryFailureFallsBack() throws {
        let made = try TestStore.makeContainer()
        defer { TestStore.removeStore(at: made.storeURL) }
        let resolved = QuickReaderApp.resolveLaunchContainer(
            makePrimary: { throw StubBuilderError() },
            makeFallback: { made.container }
        )
        #expect(resolved === made.container)
    }

    @Test("Launch: double failure resolves to nil, no crash (#90)")
    func launchDoubleFailureIsNil() {
        let resolved = QuickReaderApp.resolveLaunchContainer(
            makePrimary: { throw StubBuilderError() },
            makeFallback: { throw StubBuilderError() }
        )
        #expect(resolved == nil)
    }
}

// MARK: - Restore-path wiring (SPEC §9 resolver on book-open, §4.6 periodic)
//
// Pins the pure `PositionRestorePolicy` seam `ReaderView` actually calls:
// file-vs-store resolution goes through `PositionConflictResolver`, the
// file candidate is future-dated-rejected and both candidates are clamped
// to the book's chapter/token counts before resolving, periodic saves gate
// at 5 s, and the reader's write path (schedule convenience + flush)
// round-trips through `BatchedPositionWriter`/`PositionFileStore`.

@Suite("Position restore wiring (SPEC §9/§4.6)")
struct PositionRestoreWiringTests {
    private let counts = [100, 100, 100]

    private func filePayload(
        chapter: Int,
        token: Int,
        at offset: TimeInterval,
        sessionSeconds: Double
    ) -> PersistedPosition {
        PersistedPosition(
            bookID: UUID(),
            chapterIndex: chapter,
            tokenIndex: token,
            updatedAt: baseDate.addingTimeInterval(offset),
            sessionSeconds: sessionSeconds
        )
    }

    private func storedSnapshot(
        chapter: Int,
        token: Int,
        at offset: TimeInterval,
        sessionSeconds: Double
    ) -> PositionSnapshot {
        snap(chapter: chapter, token: token, at: offset, sessionSeconds: sessionSeconds)
    }

    private func restore(
        stored: PositionSnapshot?,
        file: PersistedPosition?,
        counts: [Int]? = nil,
        now: Date = baseDate
    ) -> BookPosition? {
        PositionRestorePolicy.resolvedPosition(
            stored: stored,
            file: file,
            chapterTokenCounts: counts ?? self.counts,
            now: now
        )
    }

    @Test("(a) Restore path: further + newer + session >= 30s file position wins over stored")
    func restoreCaseAFileWins() {
        let file = filePayload(chapter: 2, token: 10, at: 100, sessionSeconds: 45)
        let stored = storedSnapshot(chapter: 1, token: 50, at: 0, sessionSeconds: 3_600)
        #expect(restore(stored: stored, file: file) == BookPosition(chapterIndex: 2, tokenIndex: 10))
    }

    @Test("(b) Restore path: further but older file loses to newer stored position")
    func restoreCaseBStoredWins() {
        let file = filePayload(chapter: 2, token: 10, at: 0, sessionSeconds: 7_200)
        let stored = storedSnapshot(chapter: 1, token: 5, at: 50, sessionSeconds: 0)
        #expect(restore(stored: stored, file: file) == BookPosition(chapterIndex: 1, tokenIndex: 5))
    }

    @Test("(c) inputs on restore path: policy output equals the resolver's output for the same inputs")
    func restoreCaseCInputsFollowResolver() {
        // Case (c)/(c') inputs: file is further + newer but its session is
        // < 30 s. The policy must not reimplement the rule — it must return
        // exactly what PositionConflictResolver decides for these inputs,
        // today (literal reading) and after the (c') flip lands in the
        // resolver (nearer wins). Pinning the delegation, not one outcome,
        // is what makes this wiring test survive the flip unchanged.
        let file = filePayload(chapter: 2, token: 10, at: 100, sessionSeconds: 10)
        let stored = storedSnapshot(chapter: 1, token: 20, at: 0, sessionSeconds: 3_600)
        let resolverWinner = PositionConflictResolver.resolve(
            local: file.snapshot,
            remote: stored
        ).winningSnapshot.position
        #expect(restore(stored: stored, file: file) == resolverWinner)
    }

    @Test("Restore path: only-file and only-stored candidates win unopposed; neither yields nil")
    func restoreSingleCandidates() {
        let file = filePayload(chapter: 1, token: 33, at: 10, sessionSeconds: 5)
        #expect(restore(stored: nil, file: file) == BookPosition(chapterIndex: 1, tokenIndex: 33))

        let stored = storedSnapshot(chapter: 0, token: 7, at: 10, sessionSeconds: 5)
        #expect(restore(stored: stored, file: nil) == BookPosition(chapterIndex: 0, tokenIndex: 7))

        #expect(restore(stored: nil, file: nil) == nil)
        #expect(restore(stored: stored, file: file, counts: []) == nil)
    }

    @Test("Future-dated file snapshot is rejected on the restore path (stored wins instead)")
    func futureDatedFileRejectedInRestore() {
        // Far-future timestamp + further position + long session would win
        // every §9 branch if it reached the resolver; it must not reach it.
        let file = filePayload(chapter: 2, token: 99, at: 3_600, sessionSeconds: 7_200)
        let stored = storedSnapshot(chapter: 0, token: 0, at: 0, sessionSeconds: 0)
        #expect(file.isValid(asOf: baseDate) == false)
        #expect(restore(stored: stored, file: file) == BookPosition(chapterIndex: 0, tokenIndex: 0))
        // With no stored fallback, a future-dated file alone restores nothing.
        #expect(restore(stored: nil, file: file) == nil)
    }

    @Test("Future-skew boundary: now + 5 min is valid, beyond it is not; save and load enforce it")
    func futureSkewBoundaryAndEnforcement() throws {
        let skew = PersistedPosition.maximumFutureClockSkew
        #expect(skew == 300)
        let atBoundary = filePayload(chapter: 0, token: 0, at: skew, sessionSeconds: 1)
        let pastBoundary = filePayload(chapter: 0, token: 0, at: skew + 1, sessionSeconds: 1)
        #expect(atBoundary.isValid(asOf: baseDate))
        #expect(!pastBoundary.isValid(asOf: baseDate))

        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)

        // save() refuses to write a far-future position (real `now`).
        let future = PersistedPosition(
            bookID: UUID(), chapterIndex: 0, tokenIndex: 0,
            updatedAt: Date().addingTimeInterval(3_600), sessionSeconds: 10
        )
        #expect(throws: PositionFileStoreError.self) { try store.save(future) }

        // A far-future payload already on disk loads as nil (injected `now`).
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .deferredToDate
        try encoder.encode(future).write(to: store.fileURL(for: future.bookID))
        #expect(store.load(bookID: future.bookID, now: future.updatedAt.addingTimeInterval(-3_600)) == nil)
    }

    @Test("Out-of-range indices are clamped before the resolver sees them")
    func outOfRangeClampedPreResolve() {
        let shortCounts = [10, 20, 30]

        // Direct clamp: chapter past the end -> last chapter, token past
        // the end -> last token of that chapter; metadata preserved.
        let wild = PersistedPosition(
            bookID: UUID(), chapterIndex: 99, tokenIndex: 99_999,
            updatedAt: baseDate, sessionSeconds: 42
        )
        let clamped = wild.clamped(toChapterTokenCounts: shortCounts)
        #expect(clamped?.chapterIndex == 2)
        #expect(clamped?.tokenIndex == 29)
        #expect(clamped?.updatedAt == wild.updatedAt)
        #expect(clamped?.sessionSeconds == wild.sessionSeconds)
        #expect(clamped?.position == BookPosition(chapterIndex: 2, tokenIndex: 29))

        // Negative indices clamp to the start (defensive; load rejects
        // them earlier, but the helper itself must never emit negatives).
        let negative = PersistedPosition(
            bookID: UUID(), chapterIndex: -3, tokenIndex: -2,
            updatedAt: baseDate, sessionSeconds: 0
        )
        #expect(negative.clamped(toChapterTokenCounts: shortCounts)?.position
            == BookPosition(chapterIndex: 0, tokenIndex: 0))
        #expect(wild.clamped(toChapterTokenCounts: []) == nil)

        // Through the restore path: an unclamped (99, 99_999) would beat
        // the stored (2, 28) as "further" and restore one past the end of
        // the book; clamped to (2, 29) it still wins (further + newer +
        // >= 30 s) but at the real last token.
        let file = filePayload(chapter: 99, token: 99_999, at: 100, sessionSeconds: 45)
        let stored = storedSnapshot(chapter: 2, token: 28, at: 0, sessionSeconds: 0)
        #expect(restore(stored: stored, file: file, counts: shortCounts)
            == BookPosition(chapterIndex: 2, tokenIndex: 29))

        // Stored candidates are clamped too (e.g. book re-imported shorter).
        let storedWild = storedSnapshot(chapter: 99, token: 99_999, at: 0, sessionSeconds: 0)
        #expect(restore(stored: storedWild, file: nil, counts: shortCounts)
            == BookPosition(chapterIndex: 2, tokenIndex: 29))
    }

    @Test("Periodic-save cadence gates at SPEC §4.6 5 seconds")
    func periodicCadenceGating() {
        #expect(PositionRestorePolicy.periodicSaveInterval == 5)
        #expect(!PositionRestorePolicy.shouldSavePeriodic(elapsedSinceLastSave: 0))
        #expect(!PositionRestorePolicy.shouldSavePeriodic(elapsedSinceLastSave: 4.99))
        #expect(PositionRestorePolicy.shouldSavePeriodic(elapsedSinceLastSave: 5.0))
        #expect(PositionRestorePolicy.shouldSavePeriodic(elapsedSinceLastSave: 12))
        #expect(!PositionRestorePolicy.shouldSavePeriodic(elapsedSinceLastSave: -1))
    }

    @Test("App write path round-trip: reader schedule + flush persists through BatchedPositionWriter")
    func appWritePathRoundTrip() throws {
        // Mirrors ReaderView.persistPositionToFile(flush: true): the
        // convenience schedule ReaderView calls, then flush(), then the
        // §9 file must hold exactly that position for the book.
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let writer = BatchedPositionWriter(store: store, debounceInterval: 60)
        let bookID = UUID()
        let writtenAt = baseDate.addingTimeInterval(123)

        writer.schedule(
            bookID: bookID,
            position: BookPosition(chapterIndex: 1, tokenIndex: 42),
            updatedAt: writtenAt,
            sessionSeconds: 37.5
        )
        #expect(writer.flush() == true)
        #expect(store.load(bookID: bookID) == PersistedPosition(
            bookID: bookID,
            chapterIndex: 1,
            tokenIndex: 42,
            updatedAt: writtenAt,
            sessionSeconds: 37.5
        ))
    }

    @Test("Batched writer writes again in a later batch window after the first fires")
    func batchedWriterSecondWindow() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let queue = DispatchQueue(label: "SyncTests.batchedSecondWindow")
        let writer = BatchedPositionWriter(
            store: store,
            debounceInterval: 0.05,
            queue: queue
        )
        let bookID = UUID()
        // Queue-signaled waits (issue #156) replace sleep polling: each
        // probe runs after that window's write on the serial queue.
        writer.schedule(payloadForWindow(bookID: bookID, token: 1))
        await awaitWriterQueueDrain(queue, after: 0.1)
        #expect(!writer.hasPendingWrite)
        #expect(store.load(bookID: bookID)?.tokenIndex == 1)

        writer.schedule(payloadForWindow(bookID: bookID, token: 2))
        await awaitWriterQueueDrain(queue, after: 0.1)
        #expect(!writer.hasPendingWrite)
        #expect(store.load(bookID: bookID)?.tokenIndex == 2)
    }

    private func payloadForWindow(bookID: UUID, token: Int) -> PersistedPosition {
        PersistedPosition(
            bookID: bookID, chapterIndex: 0, tokenIndex: token,
            updatedAt: baseDate, sessionSeconds: 1
        )
    }
}
