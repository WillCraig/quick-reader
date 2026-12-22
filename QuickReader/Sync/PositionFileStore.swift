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

    public init(
        bookID: UUID,
        chapterIndex: Int,
        tokenIndex: Int,
        updatedAt: Date,
        sessionSeconds: Double
    ) {
        self.bookID = bookID
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
        self.updatedAt = updatedAt
        self.sessionSeconds = sessionSeconds
    }

    public init(
        bookID: UUID,
        position: BookPosition,
        updatedAt: Date,
        sessionSeconds: Double
    ) {
        self.init(
            bookID: bookID,
            chapterIndex: position.chapterIndex,
            tokenIndex: position.tokenIndex,
            updatedAt: updatedAt,
            sessionSeconds: sessionSeconds
        )
    }

    public var position: BookPosition {
        BookPosition(chapterIndex: chapterIndex, tokenIndex: tokenIndex)
    }

    /// §4.2 positions are non-negative; session lengths are finite and
    /// non-negative. Anything else on disk is treated as corrupt.
    public var isValid: Bool {
        chapterIndex >= 0
            && tokenIndex >= 0
            && sessionSeconds.isFinite
            && sessionSeconds >= 0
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
    /// fields). Never throws and never modifies the file.
    public func load(bookID: UUID) -> PersistedPosition? {
        lock.lock()
        defer { lock.unlock() }

        let url = fileURL(for: bookID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        guard let decoded = try? decoder.decode(PersistedPosition.self, from: data),
              decoded.bookID == bookID,
              decoded.isValid else {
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
// trailing write after `debounceInterval` (default 5 s); `flush` writes the
// latest pending position immediately and cancels the timer — call it on
// every pause/background (SPEC §9 "on every pause").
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
        pendingWorkItem?.cancel()
    }

    public var hasPendingWrite: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingPosition != nil
    }

    /// Record the latest position and (re)arm the debounce timer. Only the
    /// most recent scheduled position is written when the timer fires.
    public func schedule(_ position: PersistedPosition) {
        lock.lock()
        pendingPosition = position
        pendingWorkItem?.cancel()
        // The pending position is taken under the lock in `writePending`, so
        // a superseded timer either writes the latest position or nothing —
        // never a stale one after a newer `schedule`/`flush`.
        let item = DispatchWorkItem { [weak self] in
            self?.writePending()
        }
        pendingWorkItem = item
        lock.unlock()
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: item)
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
