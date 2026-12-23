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
        let writer = BatchedPositionWriter(
            store: store,
            debounceInterval: 0.05,
            queue: DispatchQueue(label: "SyncTests.batched")
        )
        let bookID = UUID()
        writer.schedule(payload(bookID: bookID, chapter: 0, token: 1))
        let latest = payload(bookID: bookID, chapter: 5, token: 500)
        writer.schedule(latest)
        var loaded: PersistedPosition?
        for _ in 0..<200 {
            loaded = store.load(bookID: bookID)
            if loaded == latest { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(loaded == latest)
    }

    @Test("flush() cancels the timer: no stale rewrite afterwards")
    func batchedFlushCancelsTimer() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PositionFileStore(directory: dir)
        let writer = BatchedPositionWriter(
            store: store,
            debounceInterval: 0.05,
            queue: DispatchQueue(label: "SyncTests.batchedFlush")
        )
        let bookID = UUID()
        writer.schedule(payload(bookID: bookID, chapter: 1, token: 10))
        #expect(writer.flush() == true)
        #expect(store.load(bookID: bookID)?.tokenIndex == 10)
        // A later direct write must survive past the old debounce deadline:
        // if flush had not cancelled the timer, the stale pending position
        // would be rewritten here.
        let replacement = payload(bookID: bookID, chapter: 9, token: 777)
        try store.save(replacement)
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(store.load(bookID: bookID) == replacement)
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
        let made = try ModelContainerFactory.make(plan: SyncContainerPlan(kind: .cloudKitWithLocalFallback)) {
            cloudCalls.increment()
            return try QuickReaderModelContainer.make(inMemoryOnly: true)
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
        let made = try ModelContainerFactory.make(plan: SyncContainerPlan(kind: .cloudKitWithLocalFallback)) {
            cloudCalls.increment()
            throw StubBuilderError()
        } makeLocalContainer: {
            localCalls.increment()
            return try QuickReaderModelContainer.make(inMemoryOnly: true)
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
    }

    @Test("Factory: local-only plan never attempts CloudKit")
    func factoryLocalPlanSkipsCloud() throws {
        let cloudCalls = Counter()
        let made = try ModelContainerFactory.make(plan: SyncContainerPlan(kind: .localOnly)) {
            cloudCalls.increment()
            throw StubBuilderError()
        } makeLocalContainer: {
            try QuickReaderModelContainer.make(inMemoryOnly: true)
        } makeInMemoryContainer: {
            throw StubBuilderError()
        }
        #expect(made.effectiveKind == .localOnly)
        #expect(cloudCalls.value == 0)
    }

    @Test("Factory: in-memory plan only builds the in-memory container")
    func factoryInMemoryPlan() throws {
        let inMemoryCalls = Counter()
        let made = try ModelContainerFactory.make(plan: SyncContainerPlan(kind: .inMemory)) {
            throw StubBuilderError()
        } makeLocalContainer: {
            throw StubBuilderError()
        } makeInMemoryContainer: {
            inMemoryCalls.increment()
            return try QuickReaderModelContainer.make(inMemoryOnly: true)
        }
        #expect(made.effectiveKind == .inMemory)
        #expect(inMemoryCalls.value == 1)
    }
}
