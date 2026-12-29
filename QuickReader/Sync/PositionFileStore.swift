import Foundation
import RsvpEngine

// MARK: - Crash-safe local position file (SPEC §9, §4.6)
//
// "Position also written to a tiny local file on every pause — even a crash
// mid-chapter loses at most the words since the last pause." (SPEC §9)
// "batched writes every 5 s and on every pause/background" (SPEC §4.6)
//
// One small JSON file per book, written atomically: encode -> write a unique
// temp file in the same directory -> fsync the temp file (fdatasync via
// `FileHandle.synchronize()`) -> rename over the destination -> fsync the
// directory (best effort). A crash at any point leaves either the previous
// complete file or the new complete file, never a torn one. Loading is
// total: missing / corrupt / foreign-book / invalid content yields `nil`
// (caller falls back to the SwiftData position) and never destroys the file.
//
// Foundation only — no SwiftData / CloudKit — so it can be written on the
// pause path from any context and unit-tested against a temp directory.

/// The on-disk payload: one book's last position plus §9 conflict metadata.
public struct PersistedPosition: Codable, Equatable, Sendable {
    public var bookID: UUID
    /// Chapter index (SPEC §4.2 position model; named `chapter` in the brief).
    public var chapterIndex: Int
    /// Token index within the chapter (SPEC §4.2).
    public var tokenIndex: Int
    public var updatedAt: Date
    /// Seconds played in the session that wrote this position.
    public var sessionSeconds: Double
    /// Path B scanned-PDF page (#237). Optional so files written before
    /// this field still decode; `nil` means "no page recorded".
    public var pdfPageIndex: Int?

    public init(
        bookID: UUID,
        chapterIndex: Int,
        tokenIndex: Int,
        updatedAt: Date,
        sessionSeconds: Double,
        pdfPageIndex: Int? = nil
    ) {
        self.bookID = bookID
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
        self.updatedAt = updatedAt
        self.sessionSeconds = sessionSeconds
        self.pdfPageIndex = pdfPageIndex
    }

    public init(
        bookID: UUID,
        position: BookPosition,
        updatedAt: Date,
        sessionSeconds: Double,
        pdfPageIndex: Int? = nil
    ) {
        self.init(
            bookID: bookID,
            chapterIndex: position.chapterIndex,
            tokenIndex: position.tokenIndex,
            updatedAt: updatedAt,
            sessionSeconds: sessionSeconds,
            pdfPageIndex: pdfPageIndex
        )
    }

    public var position: BookPosition {
        BookPosition(chapterIndex: chapterIndex, tokenIndex: tokenIndex)
    }

    /// Maximum future clock skew tolerated in a persisted position. This
    /// file is written by this device, so a timestamp far in the future can
    /// only be corruption (or a tampered clock): such a snapshot would
    /// otherwise always win the §9 newest-timestamp fallback and yank the
    /// reader to wherever the corrupt position points. Five minutes absorbs
    /// ordinary clock drift / NTP steps without accepting nonsense.
    public static let maximumFutureClockSkew: TimeInterval = 5 * 60

    /// §4.2 positions are non-negative; session lengths are finite and
    /// non-negative; `updatedAt` must not be more than
    /// `maximumFutureClockSkew` ahead of `now`. Anything else on disk is
    /// treated as corrupt.
    public var isValid: Bool {
        isValid(asOf: Date())
    }

    public func isValid(asOf now: Date) -> Bool {
        chapterIndex >= 0
            && tokenIndex >= 0
            && (pdfPageIndex.map { $0 >= 0 } ?? true)
            && sessionSeconds.isFinite
            && sessionSeconds >= 0
            && updatedAt <= now.addingTimeInterval(Self.maximumFutureClockSkew)
    }

    /// Clamp this position into a book whose per-chapter token counts are
    /// `counts` (index = chapter, value = token count of that chapter).
    ///
    /// Choice (documented per review): **clamp, don't reject.** A chapter
    /// index beyond the book clamps to the last chapter and a token index
    /// beyond that chapter clamps to its last token — the same normalization
    /// `RsvpCursor` already applies to any restored position — while the
    /// snapshot's timestamp/session metadata survives for the §9 resolver.
    /// Rejecting instead would silently discard an otherwise recoverable
    /// crash-recovery position (e.g. after a re-import that shortened the
    /// book). Returns `nil` only when there is nothing sane to clamp into:
    /// `counts` is empty, or the clamped chapter's count is negative. An
    /// empty target chapter clamps its token to 0; the
    /// reader's cursor normalization later maps it to the nearest non-empty
    /// chapter. Callers must apply this BEFORE the position reaches
    /// `PositionConflictResolver`, so a corrupt out-of-range index cannot
    /// win by appearing "further" than any real position.
    public func clamped(toChapterTokenCounts counts: [Int]) -> PersistedPosition? {
        guard !counts.isEmpty else { return nil }
        let chapter = min(max(chapterIndex, 0), counts.count - 1)
        let tokenCount = counts[chapter]
        guard tokenCount >= 0 else { return nil }
        let token = tokenCount > 0 ? min(max(tokenIndex, 0), tokenCount - 1) : 0
        return PersistedPosition(
            bookID: bookID,
            chapterIndex: chapter,
            tokenIndex: token,
            updatedAt: updatedAt,
            sessionSeconds: sessionSeconds,
            pdfPageIndex: pdfPageIndex
        )
    }

    /// §9 conflict input derived from this payload.
    public var snapshot: PositionSnapshot {
        PositionSnapshot(
            position: position,
            updatedAt: updatedAt,
            lastSessionSeconds: sessionSeconds
        )
    }
}

public enum PositionFileStoreError: Error, Equatable, Sendable {
    case invalidPosition
    case encodingFailed
    case ioFailure(String)
}

public final class PositionFileStore: @unchecked Sendable {
    public let directory: URL

    private let lock = NSLock()
    private let fileManager: FileManager

    public init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    /// Application Support / QuickReader / Positions (created on first save).
    public convenience init() {
        self.init(directory: Self.defaultDirectory())
    }

    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("QuickReader", isDirectory: true)
            .appendingPathComponent("Positions", isDirectory: true)
    }

    public func fileURL(for bookID: UUID) -> URL {
        directory.appendingPathComponent("position-\(bookID.uuidString).json")
    }

    /// Atomically persist `position`. Throws only on invalid input or a real
    /// I/O failure; callers on the pause path may ignore the error (the
    /// SwiftData position remains the fallback).
    public func save(_ position: PersistedPosition) throws {
        guard position.isValid else { throw PositionFileStoreError.invalidPosition }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .deferredToDate
        let data: Data
        do {
            data = try encoder.encode(position)
        } catch {
            throw PositionFileStoreError.encodingFailed
        }

        lock.lock()
        defer { lock.unlock() }

        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw PositionFileStoreError.ioFailure(error.localizedDescription)
        }

        let destination = fileURL(for: position.bookID)
        // Unique temp file in the SAME directory, so the rename below stays
        // on one volume and is atomic.
        let temporary = directory.appendingPathComponent(
            ".\(destination.lastPathComponent).tmp-\(UUID().uuidString)"
        )
        do {
            // Write + fdatasync before the rename, so the renamed-to file is
            // durable, not just present.
            guard fileManager.createFile(atPath: temporary.path, contents: nil) else {
                throw PositionFileStoreError.ioFailure("could not create temp file")
            }
            let handle = try FileHandle(forWritingTo: temporary)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
            } catch {
                try? handle.close()
                throw error
            }
            try handle.close()

            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try fileManager.moveItem(at: temporary, to: destination)
            }
            fsyncDirectory()
        } catch let error as PositionFileStoreError {
            try? fileManager.removeItem(at: temporary)
            throw error
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw PositionFileStoreError.ioFailure(error.localizedDescription)
        }
    }

    /// Load the persisted position for `bookID`, or `nil` if there is none or
    /// it cannot be trusted (corrupt, truncated, another book's file, invalid
    /// fields, or `updatedAt` more than `PersistedPosition.maximumFutureClockSkew`
    /// in the future relative to `now`). Never throws and never modifies
    /// the file.
    public func load(bookID: UUID, now: Date = Date()) -> PersistedPosition? {
        lock.lock()
        defer { lock.unlock() }

        let url = fileURL(for: bookID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        guard let decoded = try? decoder.decode(PersistedPosition.self, from: data),
              decoded.bookID == bookID,
              decoded.isValid(asOf: now) else {
            return nil
        }
        return decoded
    }

    /// Best-effort removal (e.g. book deleted). Missing file is not an error.
    public func remove(bookID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        try? fileManager.removeItem(at: fileURL(for: bookID))
    }

    /// Make the rename itself durable. Best effort: directory fsync is not
    /// available through Foundation on every platform, and failure here only
    /// weakens crash durability, never correctness of the visible file.
    private func fsyncDirectory() {
        guard let handle = try? FileHandle(forReadingFrom: directory) else { return }
        try? handle.synchronize()
        try? handle.close()
    }
}

// MARK: - Batched writes (SPEC §4.6)
//
// "every word advance is cheap to persist; batched writes every 5 s and on
// every pause/background". `schedule` coalesces rapid advances into one
// trailing write at the end of a `debounceInterval` (default 5 s) window;
// `flush` writes the latest pending position immediately and cancels the
// timer — call it on every pause/background (SPEC §9 "on every pause").
public final class BatchedPositionWriter: @unchecked Sendable {
    public let store: PositionFileStore
    public let debounceInterval: TimeInterval

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var pendingPosition: PersistedPosition?
    private var pendingWorkItem: DispatchWorkItem?

    public init(
        store: PositionFileStore,
        debounceInterval: TimeInterval = 5,
        queue: DispatchQueue = DispatchQueue(
            label: "com.willcraig.QuickReader.position-writes",
            qos: .utility
        )
    ) {
        self.store = store
        self.debounceInterval = max(0, debounceInterval)
        self.queue = queue
    }

    deinit {
        // Issue #97: flush a still-pending position instead of dropping
        // it when the writer is released before a flush (the last batch
        // window would otherwise be lost). Safe from any thread:
        // `pendingPosition` is guarded by `lock` (not queue-confined),
        // `flush()` releases `lock` before `store.save` — the same
        // ordering as the pause path — and it cancels the timer, while
        // the timer block's weak capture (plus its strong temporary
        // while running) means no concurrent write can race this.
        _ = flush()
    }

    public var hasPendingWrite: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingPosition != nil
    }

    /// Record the latest position, arming the batch window if none is open.
    /// Only the most recent scheduled position is written when the window
    /// closes.
    ///
    /// The window is **not** re-armed by later schedules inside it: the
    /// first schedule opens a `debounceInterval` window and subsequent
    /// schedules only replace the pending position. Classic trailing
    /// debounce (re-arm on every schedule) could starve forever under
    /// continuous playback — each new schedule cancels the timer that was
    /// about to fire — which would defeat the SPEC §4.6 periodic-save
    /// guarantee this writer exists to provide. Windowed batching still
    /// coalesces rapid advances into the latest write (one write per
    /// window), and `flush()` remains the immediate pause/background path.
    public func schedule(_ position: PersistedPosition) {
        lock.lock()
        pendingPosition = position
        guard pendingWorkItem == nil else {
            // Window already open: the pending position above is what the
            // armed timer will write when it fires (taken under the lock in
            // `writePending`), so no stale position can be written after a
            // newer `schedule`/`flush`.
            lock.unlock()
            return
        }
        let item = DispatchWorkItem { [weak self] in
            self?.writePending()
        }
        pendingWorkItem = item
        lock.unlock()
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: item)
    }

    /// Convenience used by the reader's write path: build the
    /// `PersistedPosition` for the current book position and schedule it.
    public func schedule(
        bookID: UUID,
        position: BookPosition,
        updatedAt: Date = Date(),
        sessionSeconds: Double,
        pdfPageIndex: Int? = nil
    ) {
        schedule(PersistedPosition(
            bookID: bookID,
            position: position,
            updatedAt: updatedAt,
            sessionSeconds: sessionSeconds,
            pdfPageIndex: pdfPageIndex
        ))
    }

    /// Write the pending position now (pause/background path, SPEC §4.6/§9)
    /// and cancel the debounce timer. Returns true when a position was
    /// written; false when nothing was pending or the write failed (the
    /// SwiftData position remains the fallback in that case).
    @discardableResult
    public func flush() -> Bool {
        lock.lock()
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        lock.unlock()
        return writePending()
    }

    private func writePending() -> Bool {
        lock.lock()
        let position = pendingPosition
        pendingPosition = nil
        pendingWorkItem = nil
        lock.unlock()
        guard let position else { return false }
        do {
            try store.save(position)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Restore policy (SPEC §9, §4.6)
//
// The pure seam between the crash-safe file, the SwiftData/CloudKit store of
// record, and `PositionConflictResolver`. `ReaderView` calls
// `resolvedPosition` on the book-open path and `shouldSavePeriodic` from
// its per-frame advance; keeping both here makes the exact app behavior
// unit-testable without SwiftData.
public enum PositionRestorePolicy {
    /// SPEC §4.6: "batched writes every 5 s and on every pause/background".
    public static let periodicSaveInterval: TimeInterval = 5

    /// Whether enough playback time has elapsed since the last periodic
    /// save to warrant scheduling the next batched file write.
    public static func shouldSavePeriodic(elapsedSinceLastSave elapsed: TimeInterval) -> Bool {
        elapsed >= periodicSaveInterval
    }

    /// Resolve the position a reader should open at, given the two copies
    /// that exist at book-open time:
    ///
    /// - `stored`: the SwiftData `PositionRecord` snapshot (store of
    ///   record; may itself carry a CloudKit-merged position from another
    ///   device). Its timestamp/session play the `remote` side below.
    /// - `file`: the crash-safe local file payload, if `PositionFileStore`
    ///   loaded one. It plays the `local` side — the resolver is symmetric
    ///   except on a complete tie, where positions are equal anyway, so
    ///   this orientation cannot change the restored position.
    ///
    /// Both candidates are clamped into `chapterTokenCounts` BEFORE the
    /// resolver sees them (see `PersistedPosition.clamped(...)`), so a
    /// corrupt out-of-range index cannot win by looking "further" than any
    /// real position; the stored candidate's indices are clamped for the
    /// same reason (e.g. after a re-import shortened the book), while its
    /// timestamp/session metadata is trusted as written. The file candidate
    /// additionally must pass `isValid(asOf:)` — in particular a
    /// far-future `updatedAt` (beyond `maximumFutureClockSkew`) is rejected
    /// outright, because a file written by this device has no cross-device
    /// clock excuse. With only one candidate, that candidate (clamped)
    /// wins; with neither, `nil` (caller keeps its current/start position).
    public static func resolvedPosition(
        stored: PositionSnapshot?,
        file: PersistedPosition?,
        chapterTokenCounts: [Int],
        now: Date = Date()
    ) -> BookPosition? {
        let fileSnapshot = file.flatMap { candidate -> PositionSnapshot? in
            guard candidate.isValid(asOf: now) else { return nil }
            return candidate.clamped(toChapterTokenCounts: chapterTokenCounts)?.snapshot
        }
        let storedSnapshot = stored.flatMap { candidate -> PositionSnapshot? in
            guard let clamped = clampedPosition(
                candidate.position,
                toChapterTokenCounts: chapterTokenCounts
            ) else { return nil }
            return PositionSnapshot(
                position: clamped,
                updatedAt: candidate.updatedAt,
                lastSessionSeconds: candidate.lastSessionSeconds
            )
        }

        switch (fileSnapshot, storedSnapshot) {
        case (nil, nil):
            return nil
        case let (file?, nil):
            return file.position
        case let (nil, stored?):
            return stored.position
        case let (file?, stored?):
            return PositionConflictResolver.resolve(local: file, remote: stored).winningSnapshot.position
        }
    }

    private static func clampedPosition(
        _ position: BookPosition,
        toChapterTokenCounts counts: [Int]
    ) -> BookPosition? {
        // Reuse the PersistedPosition clamp so file and stored candidates
        // are normalized by exactly the same rules. Timestamp/session are
        // placeholders here; the caller keeps the stored snapshot's own.
        PersistedPosition(
            bookID: UUID(),
            position: position,
            updatedAt: Date(timeIntervalSince1970: 0),
            sessionSeconds: 0
        ).clamped(toChapterTokenCounts: counts)?.position
    }
}
