import Foundation

// MARK: - Book file locations (SPEC §9, §11; issue #33)
//
// Where a book's two on-disk artifacts live:
//
//  - **Source file** (original EPUB/PDF, immutable after import): in the app's
//    iCloud Drive (ubiquity) container when iCloud is on, so the book is
//    available on the second device (§9). Falls back to the local app
//    container when iCloud is off, the book is marked local-only (§11), or
//    iCloud is unavailable/signed out — books keep working locally in every
//    case. The existing `SyncContainerPlan` gate (`iCloudEnabled` key) is the
//    global switch; it is never consulted twice under a different name.
//  - **Token cache** (regenerable JSON): ALWAYS the local container, never
//    synced (§9: "caches are regenerable and excluded from sync (rebuilt per
//    device)"). `BookImporter.rebuild` regenerates it from the canonical
//    source when missing on a device.
//
// Existing installs are preserved: the local directory is exactly the legacy
// `BookImporter.containerDirectory()` (Application
// Support/QuickReaderBooks), so pre-#33 sources and caches are found in
// place. Migration to iCloud Drive is copy-if-missing, opportunistic, and
// never deletes the local copy — the only copy is never destroyed before a
// verified synced copy exists (see `migrateSourceIfNeeded`).
//
// Real ubiquity sync cannot be exercised in the simulator (no iCloud
// account); everything here is layered so the *decisions* are pure and
// unit-tested, and only the deferred ubiquity resolver touches
// `FileManager` ubiquity APIs. `makeDefault` itself does not call
// `url(forUbiquityContainerIdentifier:)` — that API can block for
// seconds on first use and must not run on the launch/main path
// (#103). Device verification of the sync leg is issue #40. See SYNC.md.

public enum BookStorageKind: String, Codable, Sendable {
    case local
    case iCloudDrive

    public var syncsViaICloudDrive: Bool { self == .iCloudDrive }
}

public enum BookFileRole: String, Codable, Sendable {
    case source
    case tokenCache
}

public enum BookStorageReason: String, Codable, Sendable {
    /// iCloud on, book not local-only, ubiquity container available.
    case iCloudDrive
    /// §11 global "iCloud sync" toggle off (`SyncContainerPlan` gate).
    case globalLocalOnly
    /// §11 per-book local-only flag on.
    case perBookLocalOnly
    /// iCloud on but no ubiquity container/account — local fallback.
    case iCloudUnavailableFallback
}

public struct BookStorageDecision: Equatable, Sendable {
    public var sourceKind: BookStorageKind
    public var reason: BookStorageReason

    public init(sourceKind: BookStorageKind, reason: BookStorageReason) {
        self.sourceKind = sourceKind
        self.reason = reason
    }

    /// Token caches never sync (§9), whatever the source decision is.
    public var tokenCacheKind: BookStorageKind { .local }
}

/// Pure location policy (SPEC §9/§11). No FileManager, no UserDefaults —
/// callers supply the three inputs, which is what makes the gating
/// unit-testable without an iCloud account.
public enum BookStoragePolicy {
    public static func decide(
        iCloudEnabled: Bool,
        isLocalOnlyForBook: Bool,
        ubiquityAvailable: Bool
    ) -> BookStorageDecision {
        if !iCloudEnabled {
            return BookStorageDecision(sourceKind: .local, reason: .globalLocalOnly)
        }
        if isLocalOnlyForBook {
            return BookStorageDecision(sourceKind: .local, reason: .perBookLocalOnly)
        }
        guard ubiquityAvailable else {
            return BookStorageDecision(sourceKind: .local, reason: .iCloudUnavailableFallback)
        }
        return BookStorageDecision(sourceKind: .iCloudDrive, reason: .iCloudDrive)
    }

    public static func kind(
        for role: BookFileRole,
        iCloudEnabled: Bool,
        isLocalOnlyForBook: Bool,
        ubiquityAvailable: Bool
    ) -> BookStorageKind {
        switch role {
        case .tokenCache:
            return .local // §9: regenerable, excluded from sync — always.
        case .source:
            return decide(
                iCloudEnabled: iCloudEnabled,
                isLocalOnlyForBook: isLocalOnlyForBook,
                ubiquityAvailable: ubiquityAvailable
            ).sourceKind
        }
    }
}

/// §11 per-book "local-only" flags, keyed by book UUID in UserDefaults.
///
/// Device-local by construction (it lives next to the other launch-time
/// gates read from UserDefaults, cf. `SyncContainerPlan`). NOTE for the
/// coordinator: a synced per-book field on `Book`/`BookSettings` would be
/// the cross-device home for this flag; until that lands, the flag stops
/// *this* device from writing/syncing the file, and the resolver below
/// takes it as a plain input so wiring a model field later is a one-line
/// change at the call site (`TokenCacheStore.sourceURL` already reads the
/// registry). Import-time location uses only the global gate, because a
/// book cannot be flagged before it exists.
public enum BookLocalOnlyStore {
    public static let defaultsKey = "localOnlyBookIDs"

    public static func isLocalOnly(
        bookID: UUID,
        defaults: UserDefaults = .standard
    ) -> Bool {
        defaults.stringArray(forKey: defaultsKey)?.contains(bookID.uuidString) ?? false
    }

    public static func setLocalOnly(
        _ localOnly: Bool,
        bookID: UUID,
        defaults: UserDefaults = .standard
    ) {
        var ids = defaults.stringArray(forKey: defaultsKey) ?? []
        ids.removeAll { $0 == bookID.uuidString }
        if localOnly { ids.append(bookID.uuidString) }
        defaults.set(ids, forKey: defaultsKey)
    }

    /// Drops a book's registry entry (book deleted — #95). Removing an
    /// unregistered id is a no-op.
    public static func remove(bookID: UUID, defaults: UserDefaults = .standard) {
        setLocalOnly(false, bookID: bookID, defaults: defaults)
    }
}

// MARK: - Ubiquity download state (placeholder → downloaded, §9)

public enum UbiquityDownloadState: Equatable, Sendable {
    case downloaded
    case downloading
    case notDownloaded
    case missing

    /// Maps Foundation's status (nil for non-ubiquitous/unknown) — anything
    /// that is not explicitly downloading/not-downloaded is treated as
    /// usable, matching a plain local file.
    public static func from(status: URLUbiquitousItemDownloadingStatus?) -> UbiquityDownloadState {
        guard let status else { return .downloaded }
        // Foundation exposes only .notDownloaded / .downloaded / .current
        // here (no "downloading" — that value belongs to NSMetadataQuery);
        // everything but notDownloaded is a readable local file. The
        // `.downloading` case above is for metadata-query-driven callers.
        if status == .notDownloaded { return .notDownloaded }
        return .downloaded
    }

    /// Pure classification from the three facts a caller can gather.
    public static func classify(
        realFileExists: Bool,
        placeholderExists: Bool,
        status: URLUbiquitousItemDownloadingStatus?
    ) -> UbiquityDownloadState {
        if realFileExists { return from(status: status) }
        if placeholderExists { return .notDownloaded }
        return .missing
    }
}

/// Placeholder files in a ubiquity container appear next to where the real
/// file will land, named `.<realFileName>.icloud`.
public enum UbiquityPlaceholder {
    public static func placeholderFileName(forFileName fileName: String) -> String {
        ".\(fileName).icloud"
    }

    public static func isPlaceholder(fileName: String) -> Bool {
        fileName.hasSuffix(".icloud")
    }

    /// Inverse of `placeholderFileName`; nil for non-placeholder names.
    public static func realFileName(fromPlaceholderFileName fileName: String) -> String? {
        guard isPlaceholder(fileName: fileName) else { return nil }
        let stripped = String(fileName.dropLast(".icloud".count))
        return stripped.hasPrefix(".") ? String(stripped.dropFirst()) : stripped
    }
}

// MARK: - BookFileStore

/// Resolved on-disk locations for one device/book context. Construct with
/// explicit directories in tests; use `makeDefault` in the app.
public struct BookFileStore: Sendable {
    /// Legacy local directory (Application Support/QuickReaderBooks):
    /// every pre-#33 source and cache, and every token cache forever.
    public var localDirectory: URL
    /// Ubiquity container `Documents/Books`, when an iCloud container is
    /// reachable at all (even if gated local-only — it stays in the read
    /// search path so previously synced books remain openable after the
    /// toggle is turned off). Nil when iCloud is unavailable/signed out.
    /// For stores from `makeDefault`, the first read resolves the
    /// container off the main thread and caches the result (#103).
    public var iCloudDirectory: URL? {
        switch iCloudDirectorySource {
        case .explicit(let url):
            return url
        case .deferred(let resolver):
            return resolver.url()
        }
    }
    public var iCloudEnabled: Bool
    public var isLocalOnlyForBook: Bool

    private let iCloudDirectorySource: ICloudDirectorySource

    public init(
        localDirectory: URL,
        iCloudDirectory: URL?,
        iCloudEnabled: Bool,
        isLocalOnlyForBook: Bool = false
    ) {
        self.localDirectory = localDirectory
        self.iCloudDirectorySource = .explicit(iCloudDirectory)
        self.iCloudEnabled = iCloudEnabled
        self.isLocalOnlyForBook = isLocalOnlyForBook
    }

    fileprivate init(
        localDirectory: URL,
        deferredICloudDirectory: UbiquityBooksDirectoryResolver,
        iCloudEnabled: Bool,
        isLocalOnlyForBook: Bool
    ) {
        self.localDirectory = localDirectory
        self.iCloudDirectorySource = .deferred(deferredICloudDirectory)
        self.iCloudEnabled = iCloudEnabled
        self.isLocalOnlyForBook = isLocalOnlyForBook
    }

    public var decision: BookStorageDecision {
        BookStoragePolicy.decide(
            iCloudEnabled: iCloudEnabled,
            isLocalOnlyForBook: isLocalOnlyForBook,
            ubiquityAvailable: iCloudDirectory != nil
        )
    }

    /// Write target for new source files. Existing files are *found* via
    /// `existingSourceURL` regardless of this.
    public var sourceDirectory: URL {
        switch decision.sourceKind {
        case .iCloudDrive:
            return iCloudDirectory ?? localDirectory
        case .local:
            return localDirectory
        }
    }

    /// Token caches: always local (§9). Reading this never touches ubiquity.
    public var cacheDirectory: URL { localDirectory }

    /// Directories searched for an existing source, best first: the write
    /// target, then local, then the ubiquity folder (deduped by path).
    public var sourceSearchDirectories: [URL] {
        var seen = Set<String>()
        return ([sourceDirectory, localDirectory, iCloudDirectory].compactMap { $0 })
            .filter { seen.insert($0.path).inserted }
    }

    public func sourceURL(forFileName fileName: String) -> URL {
        sourceDirectory.appendingPathComponent(fileName)
    }

    public func cacheURL(forFileName fileName: String) -> URL {
        cacheDirectory.appendingPathComponent(fileName)
    }

    public func placeholderURL(forFileName fileName: String, in directory: URL) -> URL {
        directory.appendingPathComponent(UbiquityPlaceholder.placeholderFileName(forFileName: fileName))
    }

    /// Finds an existing source file across locations. Returns the *real*
    /// URL even when only an iCloud placeholder exists (so callers can ask
    /// for the download); nil when the book is nowhere on this device.
    /// Source files are immutable after import, so any found copy is the
    /// canonical copy — there is no content conflict to resolve (§9);
    /// caches are the regenerable side and are rebuilt from this file.
    public func existingSourceURL(
        forFileName fileName: String,
        fileManager: FileManager = .default
    ) -> URL? {
        for directory in sourceSearchDirectories {
            let candidate = directory.appendingPathComponent(fileName)
            if fileManager.fileExists(atPath: candidate.path) { return candidate }
        }
        if let iCloudDirectory,
           fileManager.fileExists(atPath: placeholderURL(forFileName: fileName, in: iCloudDirectory).path) {
            return iCloudDirectory.appendingPathComponent(fileName)
        }
        return nil
    }

    public func downloadState(
        at url: URL,
        fileManager: FileManager = .default
    ) -> UbiquityDownloadState {
        let realExists = fileManager.fileExists(atPath: url.path)
        let placeholder = url.deletingLastPathComponent()
            .appendingPathComponent(UbiquityPlaceholder.placeholderFileName(forFileName: url.lastPathComponent))
        let placeholderExists = fileManager.fileExists(atPath: placeholder.path)
        var status: URLUbiquitousItemDownloadingStatus?
        if realExists {
            status = try? url.resourceValues(
                forKeys: [.ubiquitousItemDownloadingStatusKey]
            ).ubiquitousItemDownloadingStatus
        }
        return UbiquityDownloadState.classify(
            realFileExists: realExists,
            placeholderExists: placeholderExists,
            status: status
        )
    }

    public func downloadState(
        forFileName fileName: String,
        fileManager: FileManager = .default
    ) -> UbiquityDownloadState {
        guard let url = existingSourceURL(forFileName: fileName, fileManager: fileManager) else {
            return .missing
        }
        return downloadState(at: url, fileManager: fileManager)
    }

    /// Kicks an on-demand download if the file is a placeholder; returns the
    /// state observed (before the download necessarily finishes).
    @discardableResult
    public func startDownloadingSource(
        forFileName fileName: String,
        fileManager: FileManager = .default
    ) -> UbiquityDownloadState {
        guard let url = existingSourceURL(forFileName: fileName, fileManager: fileManager) else {
            return .missing
        }
        return startDownloadingIfNeeded(at: url, fileManager: fileManager)
    }

    @discardableResult
    public func startDownloadingIfNeeded(
        at url: URL,
        fileManager: FileManager = .default
    ) -> UbiquityDownloadState {
        let state = downloadState(at: url, fileManager: fileManager)
        if state == .notDownloaded || state == .downloading {
            try? fileManager.startDownloadingUbiquitousItem(at: url)
        }
        return state
    }

    /// Placeholder → downloaded, gracefully: starts the download and polls
    /// until the real file lands or the timeout expires. Local files return
    /// `.downloaded` immediately. Callers treat a non-downloaded result as
    /// "not yet available" (see `BookImporter.rebuild`'s plain-language
    /// error) rather than trying to parse a placeholder.
    public func ensureDownloaded(
        at url: URL,
        fileManager: FileManager = .default,
        timeout: TimeInterval = 60,
        pollInterval: TimeInterval = 0.5
    ) async -> UbiquityDownloadState {
        var state = startDownloadingIfNeeded(at: url, fileManager: fileManager)
        let deadline = Date().addingTimeInterval(timeout)
        while state == .notDownloaded || state == .downloading {
            if Date() >= deadline { return state }
            try? await Task.sleep(nanoseconds: UInt64(max(0, pollInterval) * 1_000_000_000))
            state = downloadState(at: url, fileManager: fileManager)
            if state == .notDownloaded {
                _ = startDownloadingIfNeeded(at: url, fileManager: fileManager)
            }
        }
        return state
    }

    // MARK: Migration (existing local installs → iCloud Drive, §9)

    public enum MigrationResult: Equatable, Sendable {
        /// Copied local → iCloud Drive and size-verified. The local copy is
        /// deliberately left in place (never delete the only copy).
        case migrated(to: URL)
        case alreadyPresent(at: URL)
        /// Global gate off, per-book local-only, or no ubiquity container:
        /// nothing to migrate *to* on this device right now.
        case notNeededLocalOnly
        case sourceMissing
    }

    /// Opportunistic copy of an existing local source into the ubiquity
    /// container when policy says new sources belong there. Never
    /// overwrites an existing synced file (sources are immutable, so an
    /// existing destination is the canonical copy) and never deletes the
    /// local original — a later cleanup can remove it once the synced copy
    /// is confirmed on the second device (issue #40's leg).
    @discardableResult
    public func migrateSourceIfNeeded(
        forFileName fileName: String,
        fileManager: FileManager = .default
    ) -> MigrationResult {
        guard decision.sourceKind == .iCloudDrive, let iCloudDirectory else {
            return .notNeededLocalOnly
        }
        let destination = iCloudDirectory.appendingPathComponent(fileName)
        if fileManager.fileExists(atPath: destination.path) {
            return .alreadyPresent(at: destination)
        }
        guard let source = existingSourceURL(forFileName: fileName, fileManager: fileManager) else {
            return .sourceMissing
        }
        guard downloadState(at: source, fileManager: fileManager) == .downloaded else {
            // Only a placeholder exists: nothing readable to copy from here.
            return .notNeededLocalOnly
        }
        do {
            try fileManager.createDirectory(
                at: iCloudDirectory, withIntermediateDirectories: true
            )
            try fileManager.copyItem(at: source, to: destination)
            let copiedSize = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
            let sourceSize = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -2
            guard copiedSize == sourceSize, copiedSize >= 0 else {
                try? fileManager.removeItem(at: destination)
                return .notNeededLocalOnly
            }
            return .migrated(to: destination)
        } catch {
            return .notNeededLocalOnly
        }
    }

    // MARK: Storage accounting (§11 Data → "storage used")

    /// Bytes used by the given source + token-cache files on this device,
    /// counting each physical file once. Placeholders count 0 (no local
    /// bytes yet). Missing files count 0. Feeds the Settings Data figure
    /// (Settings UI itself is another slice's file).
    public func diskUsageBytes(
        sourceFileNames: [String],
        tokenCacheFileNames: [String],
        fileManager: FileManager = .default
    ) -> Int64 {
        var urls = Set<URL>()
        for name in sourceFileNames {
            if let existing = existingSourceURL(forFileName: name, fileManager: fileManager) {
                urls.insert(existing)
            }
        }
        for name in tokenCacheFileNames {
            urls.insert(cacheURL(forFileName: name))
            // #124/#248: embedded-image bytes live in a sidecar directory
            // beside the cache JSON, so count its files too.
            urls.insert(cacheDirectory.appendingPathComponent(
                TokenCacheStore.imageSidecarDirectoryName(forTokenCacheFileName: name),
                isDirectory: true
            ))
        }
        var total: Int64 = 0
        for url in urls {
            total += bytesUsed(at: url, fileManager: fileManager)
        }
        return total
    }

    /// Bytes for one file, or every regular file under a directory
    /// (token-cache image sidecars). Missing paths and iCloud
    /// placeholders (the real URL does not exist yet) count 0.
    private func bytesUsed(at url: URL, fileManager: FileManager) -> Int64 {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        if !isDirectory.boolValue {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return Int64(size)
        }
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else { return 0 }
        var total: Int64 = 0
        for case let child as URL in enumerator {
            guard let values = try? child.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey]
            ), values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    // MARK: Default resolution (the only ubiquity-touching code)

    /// The legacy local directory — byte-for-byte the path
    /// `BookImporter.containerDirectory()` has always used.
    public static func localDirectory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = base.appendingPathComponent("QuickReaderBooks", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Starts ubiquity-container resolution on a background queue.
    /// Safe to call from launch/`init`; does not block the caller (#103).
    public static func prefetchUbiquityContainer() {
        UbiquityBooksDirectoryResolver.shared.prefetch()
    }

    /// Builds a store for the current device. Does **not** call
    /// `url(forUbiquityContainerIdentifier:)` — that lookup is deferred
    /// until the first iCloud directory read, runs off the main thread,
    /// and is cached (#103). Local directory access never waits on it.
    /// `ubiquityBooksDirectory` is injectable for tests; pass nil to use
    /// the real FileManager resolution.
    public static func makeDefault(
        iCloudEnabled: Bool? = nil,
        isLocalOnlyForBook: Bool = false,
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default,
        ubiquityBooksDirectory: (() -> URL?)? = nil
    ) -> BookFileStore {
        let enabled = iCloudEnabled
            ?? defaults.bool(forKey: SyncContainerPlan.iCloudEnabledDefaultsKey)
        let local = localDirectory(fileManager: fileManager)
        return BookFileStore(
            localDirectory: local,
            deferredICloudDirectory: ubiquityResolver(
                fileManager: fileManager,
                injected: ubiquityBooksDirectory
            ),
            iCloudEnabled: enabled,
            isLocalOnlyForBook: isLocalOnlyForBook
        )
    }

    private static func ubiquityResolver(
        fileManager: FileManager,
        injected: (() -> URL?)?
    ) -> UbiquityBooksDirectoryResolver {
        if let injected {
            return UbiquityBooksDirectoryResolver(resolve: injected)
        }
        if fileManager === FileManager.default {
            return .shared
        }
        return UbiquityBooksDirectoryResolver {
            resolveUbiquityBooksDirectory(fileManager: fileManager)
        }
    }

    /// `Documents/Books` inside the ubiquity container, or nil when iCloud
    /// is unavailable (signed out, no container, directory uncreatable).
    /// Callers must invoke this off the main thread (#103).
    fileprivate static func resolveUbiquityBooksDirectory(
        fileManager: FileManager
    ) -> URL? {
        guard fileManager.ubiquityIdentityToken != nil,
              let container = fileManager.url(
                  forUbiquityContainerIdentifier: SyncContainerPlan.cloudKitContainerIdentifier
              )
        else { return nil }
        let dir = container
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("Books", isDirectory: true)
        do {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        } catch {
            return nil
        }
    }
}

// MARK: - Deferred ubiquity resolution (#103)

private enum ICloudDirectorySource: Sendable {
    case explicit(URL?)
    case deferred(UbiquityBooksDirectoryResolver)
}

/// Resolves the ubiquity books directory once, off the main thread, and
/// caches the result (including nil). Apple documents that
/// `url(forUbiquityContainerIdentifier:)` can block and must not run on
/// the main thread.
private final class ResolvedURLBox: @unchecked Sendable {
    var url: URL?
}

private final class UbiquityBooksDirectoryResolver: @unchecked Sendable {
    static let shared = UbiquityBooksDirectoryResolver {
        BookFileStore.resolveUbiquityBooksDirectory(fileManager: .default)
    }

    private static let queueKey = DispatchSpecificKey<UInt8>()

    private let queue = DispatchQueue(
        label: "com.willcraig.QuickReader.ubiquityBooksDirectory"
    )
    private let resolve: () -> URL?
    private var cached: URL??

    init(resolve: @escaping () -> URL?) {
        self.resolve = resolve
        queue.setSpecific(key: Self.queueKey, value: 1)
    }

    func prefetch() {
        queue.async { _ = self.resolveOnQueue() }
    }

    func url() -> URL? {
        // `queue.sync` may run the block on the calling thread, including
        // the main thread. Always hop with async + wait so the ubiquity
        // lookup cannot execute on main (#103).
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            return resolveOnQueue()
        }
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResolvedURLBox()
        queue.async {
            box.url = self.resolveOnQueue()
            semaphore.signal()
        }
        semaphore.wait()
        return box.url
    }

    private func resolveOnQueue() -> URL? {
        if let cached { return cached }
        let value = resolve()
        cached = .some(value)
        return value
    }
}
