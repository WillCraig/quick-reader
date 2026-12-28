import Foundation
import Testing
@testable import QuickReader

// MARK: - Issue #33: iCloud Drive book-file sync + local-only (SPEC §9, §11)
//
// The simulator has no iCloud account, so real ubiquity sync is NOT
// verified here (that leg is issue #40, on device). What IS pinned here:
// the pure location policy, local-only gating (global §11 gate + per-book
// flag), source/cache directory split, placeholder → downloaded state
// classification, copy-never-delete migration, storage accounting, and the
// §9 regenerable-cache rebuild through BookImporter with explicit local
// directories (the unchanged legacy behavior).

private func makeBookTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("QuickReaderBookStoreTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeFile(_ name: String, bytes: Int, in directory: URL) throws -> URL {
    let url = directory.appendingPathComponent(name)
    try Data(repeating: 0xAB, count: bytes).write(to: url)
    return url
}

private func makeStore(
    local: URL,
    iCloud: URL?,
    enabled: Bool,
    perBookLocalOnly: Bool = false
) -> BookFileStore {
    BookFileStore(
        localDirectory: local,
        iCloudDirectory: iCloud,
        iCloudEnabled: enabled,
        isLocalOnlyForBook: perBookLocalOnly
    )
}

/// Thread-safe stand-in for the blocking ubiquity lookup (#103).
private final class UbiquityLookupProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let directory: URL?
    private var callCount = 0
    private var sawOffMainThread = false

    init(directory: URL?) {
        self.directory = directory
    }

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return callCount
    }

    var resolvedOffMainThread: Bool {
        lock.lock()
        defer { lock.unlock() }
        return sawOffMainThread
    }

    func resolve() -> URL? {
        lock.lock()
        callCount += 1
        if !Thread.isMainThread { sawOffMainThread = true }
        lock.unlock()
        return directory
    }
}

// MARK: - Pure policy (SPEC §9/§11)

@Suite("Book storage policy (SPEC §9/§11, pure)")
struct BookStoragePolicyTests {
    @Test("iCloud on + ubiquity available -> source in iCloud Drive")
    func iCloudOnUsesDrive() {
        let d = BookStoragePolicy.decide(iCloudEnabled: true, isLocalOnlyForBook: false, ubiquityAvailable: true)
        #expect(d.sourceKind == .iCloudDrive)
        #expect(d.reason == .iCloudDrive)
        #expect(d.tokenCacheKind == .local)
    }

    @Test("§11 global gate off -> local, even with ubiquity available")
    func globalGateOffIsLocal() {
        let d = BookStoragePolicy.decide(iCloudEnabled: false, isLocalOnlyForBook: false, ubiquityAvailable: true)
        #expect(d.sourceKind == .local)
        #expect(d.reason == .globalLocalOnly)
    }

    @Test("Per-book local-only -> local, even with iCloud on")
    func perBookLocalOnlyIsLocal() {
        let d = BookStoragePolicy.decide(iCloudEnabled: true, isLocalOnlyForBook: true, ubiquityAvailable: true)
        #expect(d.sourceKind == .local)
        #expect(d.reason == .perBookLocalOnly)
    }

    @Test("Global gate wins over per-book flag in the reported reason")
    func globalGatePrecedence() {
        let d = BookStoragePolicy.decide(iCloudEnabled: false, isLocalOnlyForBook: true, ubiquityAvailable: true)
        #expect(d.sourceKind == .local)
        #expect(d.reason == .globalLocalOnly)
    }

    @Test("iCloud on but ubiquity unavailable (signed out/unprovisioned) -> local fallback")
    func unavailableFallsBackLocal() {
        let d = BookStoragePolicy.decide(iCloudEnabled: true, isLocalOnlyForBook: false, ubiquityAvailable: false)
        #expect(d.sourceKind == .local)
        #expect(d.reason == .iCloudUnavailableFallback)
    }

    @Test("Token caches are local in EVERY combination (§9 excluded from sync)")
    func cachesAlwaysLocal() {
        for enabled in [true, false] {
            for perBook in [true, false] {
                for available in [true, false] {
                    #expect(BookStoragePolicy.kind(
                        for: .tokenCache,
                        iCloudEnabled: enabled,
                        isLocalOnlyForBook: perBook,
                        ubiquityAvailable: available
                    ) == .local)
                }
            }
        }
    }

    @Test("Source kind via role API matches decide()")
    func sourceKindMatchesDecide() {
        #expect(BookStoragePolicy.kind(for: .source, iCloudEnabled: true, isLocalOnlyForBook: false, ubiquityAvailable: true) == .iCloudDrive)
        #expect(BookStoragePolicy.kind(for: .source, iCloudEnabled: true, isLocalOnlyForBook: false, ubiquityAvailable: false) == .local)
        #expect(BookStoragePolicy.kind(for: .source, iCloudEnabled: false, isLocalOnlyForBook: false, ubiquityAvailable: true) == .local)
    }

    @Test("§9 gate key is the existing SyncContainerPlan key (one gate, two names never)")
    func sharesGlobalGateKey() {
        #expect(SyncContainerPlan.iCloudEnabledDefaultsKey == "iCloudEnabled")
    }
}

// MARK: - Per-book local-only registry (§11)

@Suite("Per-book local-only registry (SPEC §11)")
struct BookLocalOnlyStoreTests {
    @Test("Round-trip: flag on/off per book, other books unaffected")
    func roundTrip() throws {
        let suite = "BookLocalOnlyTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = UUID()
        let b = UUID()
        #expect(!BookLocalOnlyStore.isLocalOnly(bookID: a, defaults: defaults))
        BookLocalOnlyStore.setLocalOnly(true, bookID: a, defaults: defaults)
        #expect(BookLocalOnlyStore.isLocalOnly(bookID: a, defaults: defaults))
        #expect(!BookLocalOnlyStore.isLocalOnly(bookID: b, defaults: defaults))
        BookLocalOnlyStore.setLocalOnly(false, bookID: a, defaults: defaults)
        #expect(!BookLocalOnlyStore.isLocalOnly(bookID: a, defaults: defaults))
        // Idempotent off.
        BookLocalOnlyStore.setLocalOnly(false, bookID: a, defaults: defaults)
        #expect(!BookLocalOnlyStore.isLocalOnly(bookID: a, defaults: defaults))
    }
}

// MARK: - Directory resolution & lookup

@Suite("BookFileStore locations (SPEC §9)")
struct BookFileStoreLocationTests {
    @Test("iCloud on: new sources target iCloud, caches always local")
    func iCloudOnSourceAndCacheDirectories() throws {
        let local = try makeBookTempDirectory()
        let iCloud = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: local); try? FileManager.default.removeItem(at: iCloud) }
        let store = makeStore(local: local, iCloud: iCloud, enabled: true)
        #expect(store.sourceDirectory == iCloud)
        #expect(store.cacheDirectory == local)
        #expect(store.sourceURL(forFileName: "b.epub") == iCloud.appendingPathComponent("b.epub"))
        #expect(store.cacheURL(forFileName: "b.tokens.json") == local.appendingPathComponent("b.tokens.json"))
    }

    @Test("Global off / per-book local-only / no ubiquity: sources target local")
    func gatedStoresTargetLocal() throws {
        let local = try makeBookTempDirectory()
        let iCloud = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: local); try? FileManager.default.removeItem(at: iCloud) }
        #expect(makeStore(local: local, iCloud: iCloud, enabled: false).sourceDirectory == local)
        #expect(makeStore(local: local, iCloud: iCloud, enabled: true, perBookLocalOnly: true).sourceDirectory == local)
        #expect(makeStore(local: local, iCloud: nil, enabled: true).sourceDirectory == local)
    }

    @Test("Existing source lookup: legacy local copy found when iCloud is preferred (migration source)")
    func findsLegacyLocalCopy() throws {
        let local = try makeBookTempDirectory()
        let iCloud = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: local); try? FileManager.default.removeItem(at: iCloud) }
        _ = try writeFile("legacy.epub", bytes: 10, in: local)
        let store = makeStore(local: local, iCloud: iCloud, enabled: true)
        #expect(store.existingSourceURL(forFileName: "legacy.epub") == local.appendingPathComponent("legacy.epub"))
    }

    @Test("Existing source lookup: iCloud copy preferred when both exist")
    func prefersiCloudCopyWhenBothExist() throws {
        let local = try makeBookTempDirectory()
        let iCloud = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: local); try? FileManager.default.removeItem(at: iCloud) }
        _ = try writeFile("both.epub", bytes: 10, in: local)
        _ = try writeFile("both.epub", bytes: 10, in: iCloud)
        let store = makeStore(local: local, iCloud: iCloud, enabled: true)
        #expect(store.existingSourceURL(forFileName: "both.epub") == iCloud.appendingPathComponent("both.epub"))
    }

    @Test("Missing source resolves to nil")
    func missingSourceIsNil() throws {
        let local = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let store = makeStore(local: local, iCloud: nil, enabled: false)
        #expect(store.existingSourceURL(forFileName: "nope.epub") == nil)
        #expect(store.downloadState(forFileName: "nope.epub") == .missing)
    }
}

// MARK: - Placeholder / download state (§9 download-on-demand)

@Suite("Ubiquity placeholder & download state (SPEC §9)")
struct UbiquityDownloadStateTests {
    @Test("Placeholder naming helpers round-trip")
    func placeholderNaming() {
        #expect(UbiquityPlaceholder.placeholderFileName(forFileName: "book.epub") == ".book.epub.icloud")
        #expect(UbiquityPlaceholder.isPlaceholder(fileName: ".book.epub.icloud"))
        #expect(!UbiquityPlaceholder.isPlaceholder(fileName: "book.epub"))
        #expect(UbiquityPlaceholder.realFileName(fromPlaceholderFileName: ".book.epub.icloud") == "book.epub")
        #expect(UbiquityPlaceholder.realFileName(fromPlaceholderFileName: "book.epub") == nil)
    }

    @Test("Pure classify: real file / placeholder / missing")
    func classifyPure() {
        #expect(UbiquityDownloadState.classify(realFileExists: true, placeholderExists: false, status: nil) == .downloaded)
        #expect(UbiquityDownloadState.classify(realFileExists: true, placeholderExists: false, status: .downloaded) == .downloaded)
        #expect(UbiquityDownloadState.classify(realFileExists: true, placeholderExists: false, status: .current) == .downloaded)
        #expect(UbiquityDownloadState.classify(realFileExists: false, placeholderExists: false, status: .notDownloaded) == .missing)
        #expect(UbiquityDownloadState.classify(realFileExists: false, placeholderExists: true, status: nil) == .notDownloaded)
        #expect(UbiquityDownloadState.from(status: .notDownloaded) == .notDownloaded)
        #expect(UbiquityDownloadState.from(status: nil) == .downloaded)
    }

    @Test("Placeholder-only book in iCloud resolves to the real URL with .notDownloaded state")
    func placeholderOnlyResolvesToRealURL() throws {
        let local = try makeBookTempDirectory()
        let iCloud = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: local); try? FileManager.default.removeItem(at: iCloud) }
        _ = try writeFile(".ph.epub.icloud", bytes: 12, in: iCloud)
        let store = makeStore(local: local, iCloud: iCloud, enabled: true)
        let real = iCloud.appendingPathComponent("ph.epub")
        #expect(store.existingSourceURL(forFileName: "ph.epub") == real)
        #expect(store.downloadState(at: real) == .notDownloaded)
        #expect(store.downloadState(forFileName: "ph.epub") == .notDownloaded)
    }

    @Test("Downloaded local file reports .downloaded; ensure returns immediately")
    func localFileIsDownloaded() async throws {
        let local = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let url = try writeFile("here.epub", bytes: 5, in: local)
        let store = makeStore(local: local, iCloud: nil, enabled: false)
        #expect(store.downloadState(at: url) == .downloaded)
        let state = await store.ensureDownloaded(at: url, timeout: 2, pollInterval: 0.05)
        #expect(state == .downloaded)
    }

    @Test("ensureDownloaded on a placeholder times out as .notDownloaded (no crash in simulator)")
    func placeholderEnsureTimesOut() async throws {
        let local = try makeBookTempDirectory()
        let iCloud = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: local); try? FileManager.default.removeItem(at: iCloud) }
        _ = try writeFile(".ph.epub.icloud", bytes: 12, in: iCloud)
        let store = makeStore(local: local, iCloud: iCloud, enabled: true)
        let state = await store.ensureDownloaded(
            at: iCloud.appendingPathComponent("ph.epub"), timeout: 0.3, pollInterval: 0.05
        )
        #expect(state == .notDownloaded)
    }
}

// MARK: - Migration (copy, never delete the only copy)

@Suite("Book source migration to iCloud Drive (SPEC §9)")
struct BookFileMigrationTests {
    @Test("Legacy local source migrates by copy; local original kept, bytes identical")
    func migratesByCopyKeepingOriginal() throws {
        let local = try makeBookTempDirectory()
        let iCloud = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: local); try? FileManager.default.removeItem(at: iCloud) }
        let original = try writeFile("old.epub", bytes: 321, in: local)
        let store = makeStore(local: local, iCloud: iCloud, enabled: true)
        let dest = iCloud.appendingPathComponent("old.epub")
        #expect(store.migrateSourceIfNeeded(forFileName: "old.epub") == .migrated(to: dest))
        #expect(FileManager.default.fileExists(atPath: dest.path))
        #expect(try Data(contentsOf: dest) == Data(contentsOf: original))
        #expect(FileManager.default.fileExists(atPath: original.path)) // never delete the only copy
    }

    @Test("Already-synced source is not overwritten")
    func doesNotOverwriteSyncedCopy() throws {
        let local = try makeBookTempDirectory()
        let iCloud = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: local); try? FileManager.default.removeItem(at: iCloud) }
        _ = try writeFile("b.epub", bytes: 10, in: local)
        let synced = try writeFile("b.epub", bytes: 999, in: iCloud)
        let store = makeStore(local: local, iCloud: iCloud, enabled: true)
        #expect(store.migrateSourceIfNeeded(forFileName: "b.epub") == .alreadyPresent(at: synced))
        #expect(try Data(contentsOf: synced).count == 999)
    }

    @Test("Local-only gates stop migration entirely (global off, per-book, no ubiquity)")
    func gatesStopMigration() throws {
        let local = try makeBookTempDirectory()
        let iCloud = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: local); try? FileManager.default.removeItem(at: iCloud) }
        _ = try writeFile("g.epub", bytes: 10, in: local)
        #expect(makeStore(local: local, iCloud: iCloud, enabled: false)
            .migrateSourceIfNeeded(forFileName: "g.epub") == .notNeededLocalOnly)
        #expect(makeStore(local: local, iCloud: iCloud, enabled: true, perBookLocalOnly: true)
            .migrateSourceIfNeeded(forFileName: "g.epub") == .notNeededLocalOnly)
        #expect(makeStore(local: local, iCloud: nil, enabled: true)
            .migrateSourceIfNeeded(forFileName: "g.epub") == .notNeededLocalOnly)
        #expect(!FileManager.default.fileExists(atPath: iCloud.appendingPathComponent("g.epub").path))
    }

    @Test("Missing source reports .sourceMissing")
    func missingSource() throws {
        let local = try makeBookTempDirectory()
        let iCloud = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: local); try? FileManager.default.removeItem(at: iCloud) }
        let store = makeStore(local: local, iCloud: iCloud, enabled: true)
        #expect(store.migrateSourceIfNeeded(forFileName: "ghost.epub") == .sourceMissing)
    }
}

// MARK: - Default resolution gating + storage accounting (§11 Data)

@Suite("BookFileStore.makeDefault gating & usage (SPEC §9/§11)")
struct BookFileStoreDefaultAndUsageTests {
    @Test("makeDefault respects the persisted §11 gate; ubiquity dir retained for read fallback")
    func makeDefaultGating() throws {
        let iCloud = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: iCloud) }
        let suite = "BookFileStoreDefaultTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Absent key -> false (scaffold default), matching SyncContainerPlan.
        let off = BookFileStore.makeDefault(defaults: defaults, ubiquityBooksDirectory: { iCloud })
        #expect(off.decision.reason == .globalLocalOnly)
        #expect(off.sourceDirectory == off.localDirectory)
        #expect(off.iCloudDirectory == iCloud) // read fallback still searches it
        #expect(off.cacheDirectory == off.localDirectory)

        defaults.set(true, forKey: SyncContainerPlan.iCloudEnabledDefaultsKey)
        let on = BookFileStore.makeDefault(defaults: defaults, ubiquityBooksDirectory: { iCloud })
        #expect(on.sourceDirectory == iCloud)

        let unavailable = BookFileStore.makeDefault(defaults: defaults, ubiquityBooksDirectory: { nil })
        #expect(unavailable.decision.reason == .iCloudUnavailableFallback)
        #expect(unavailable.sourceDirectory == unavailable.localDirectory)
    }

    /// #103: constructing the default store (the launch / first-frame
    /// path) must not run the blocking ubiquity lookup. Local directory
    /// access stays available before that lookup; the first iCloud
    /// directory read resolves once, off the main thread, and caches.
    @Test("makeDefault defers the ubiquity lookup until first iCloud directory use")
    @MainActor
    func makeDefaultDefersUbiquityLookup() throws {
        let iCloud = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: iCloud) }
        let suite = "BookFileStoreDeferTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SyncContainerPlan.iCloudEnabledDefaultsKey)

        let probe = UbiquityLookupProbe(directory: iCloud)
        let store = BookFileStore.makeDefault(
            defaults: defaults,
            ubiquityBooksDirectory: { probe.resolve() }
        )

        #expect(probe.calls == 0)
        #expect(store.cacheDirectory == store.localDirectory)
        #expect(probe.calls == 0)

        #expect(store.iCloudDirectory == iCloud)
        #expect(probe.calls == 1)
        #expect(probe.resolvedOffMainThread)
        #expect(store.sourceDirectory == iCloud)
        #expect(store.iCloudDirectory == iCloud)
        #expect(probe.calls == 1)
    }

    @Test("local file access works when the deferred ubiquity lookup is unavailable")
    @MainActor
    func localAccessWhenUbiquityUnavailable() throws {
        let suite = "BookFileStoreLocalFallbackTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SyncContainerPlan.iCloudEnabledDefaultsKey)

        let probe = UbiquityLookupProbe(directory: nil)
        let store = BookFileStore.makeDefault(
            defaults: defaults,
            ubiquityBooksDirectory: { probe.resolve() }
        )

        #expect(probe.calls == 0)
        #expect(FileManager.default.fileExists(atPath: store.localDirectory.path))
        #expect(store.cacheDirectory == store.localDirectory)
        #expect(probe.calls == 0)

        #expect(store.iCloudDirectory == nil)
        #expect(probe.calls == 1)
        #expect(store.decision.reason == .iCloudUnavailableFallback)
        #expect(store.sourceDirectory == store.localDirectory)
        #expect(store.existingSourceURL(forFileName: "missing.epub") == nil)
    }

    @Test("diskUsageBytes sums sources (both locations) + local caches, once each; placeholders/missing count 0")
    func diskUsage() throws {
        let local = try makeBookTempDirectory()
        let iCloud = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: local); try? FileManager.default.removeItem(at: iCloud) }
        _ = try writeFile("a.epub", bytes: 100, in: local)
        _ = try writeFile("b.epub", bytes: 60, in: iCloud)
        _ = try writeFile(".c.epub.icloud", bytes: 12, in: iCloud)
        _ = try writeFile("a.tokens.json", bytes: 40, in: local)
        let store = makeStore(local: local, iCloud: iCloud, enabled: true)
        let total = store.diskUsageBytes(
            sourceFileNames: ["a.epub", "b.epub", "c.epub", "missing.epub", "a.epub"],
            tokenCacheFileNames: ["a.tokens.json", "missing.tokens.json"]
        )
        #expect(total == 200)
    }
}

// MARK: - Importer integration: §9 regenerable caches, canonical source

@Suite("Importer source/cache split & rebuild (SPEC §9)")
struct ImporterRebuildTests {
    @Test("prepare writes source+cache explicitly; rebuild after cache loss preserves source name, writes no duplicate source")
    func prepareAndRebuildKeepsSource() async throws {
        let dir = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("input.epub")
        try makeMinimalEPUB().write(to: input)

        let importer = BookImporter()
        let prepared = try await importer.prepare(url: input, directory: dir)
        let sourceURL = dir.appendingPathComponent(prepared.sourceFileName)
        let cacheURL = dir.appendingPathComponent(prepared.tokenCacheFileName)
        #expect(FileManager.default.fileExists(atPath: sourceURL.path))
        #expect(FileManager.default.fileExists(atPath: cacheURL.path))
        #expect(TokenCacheStore.load(fileName: prepared.tokenCacheFileName, directory: dir) != nil)

        // Simulate the second-device state: record + source synced, cache absent.
        try FileManager.default.removeItem(at: cacheURL)
        #expect(TokenCacheStore.load(fileName: prepared.tokenCacheFileName, directory: dir) == nil)

        let rebuilt = try await importer.rebuild(sourceFileName: prepared.sourceFileName, directory: dir)
        #expect(rebuilt.sourceFileName == prepared.sourceFileName) // canonical source preserved
        #expect(rebuilt.fileHash == prepared.fileHash)
        #expect(rebuilt.wordCount == prepared.wordCount)
        #expect(TokenCacheStore.load(fileName: rebuilt.tokenCacheFileName, directory: dir) != nil)
        // No duplicate source copy was written by the rebuild. The #24
        // search index is NOT written by prepare/rebuild anymore: the
        // caller schedules it after insert (scheduleSearchIndexPersist),
        // so neither a discarded import nor a slow index build can
        // delay or resurrect files here.
        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(contents.contains(prepared.sourceFileName))
        #expect(contents.filter { $0 != "input.epub" && !$0.hasSuffix(".searchindex.json") }.count == 2) // 1 source + 1 rebuilt cache
        #expect(contents.filter { $0.hasSuffix(".searchindex.json") }.count == 0)
    }

    @Test("Load-fail → source present → rebuild → load-ok (steering 2 item 7, Reader load path seam)")
    func loadFailRebuildLoadOk() async throws {
        let dir = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("input.epub")
        try makeMinimalEPUB().write(to: input)
        let importer = BookImporter()
        let prepared = try await importer.prepare(url: input, directory: dir)

        // Simulate the second-device state behind item 7: cache absent
        // (never synced, §9), source present. Reader's load path is
        // TokenCacheStore.load → nil, source present, rebuild, proceed.
        try FileManager.default.removeItem(at: dir.appendingPathComponent(prepared.tokenCacheFileName))
        #expect(TokenCacheStore.load(fileName: prepared.tokenCacheFileName, directory: dir) == nil)
        let store = BookFileStore(localDirectory: dir, iCloudDirectory: nil, iCloudEnabled: false)
        let present = store.existingSourceURL(forFileName: prepared.sourceFileName)
        #expect(present == dir.appendingPathComponent(prepared.sourceFileName))
        // And when the source itself is absent, the seam reports nil —
        // the condition Reader maps to "isn't on this device yet".
        #expect(store.existingSourceURL(forFileName: "ghost.epub") == nil)

        let rebuilt = try await importer.rebuild(sourceFileName: prepared.sourceFileName, directory: dir)
        let loaded = TokenCacheStore.load(fileName: rebuilt.tokenCacheFileName, directory: dir)
        #expect(loaded != nil)
        #expect(loaded?.chapters.flatMap { $0 }.count == prepared.wordCount)
    }

    @Test("rebuild of a missing source throws a plain-language ImporterError")
    func rebuildMissingSourceThrows() async throws {
        let dir = try makeBookTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            _ = try await BookImporter().rebuild(sourceFileName: "ghost.epub", directory: dir)
            Issue.record("expected rebuild to throw for a missing source")
        } catch is ImporterError {
            // expected
        }
    }
}

// MARK: - Minimal EPUB fixture (STORE zip, built in code; no real book bytes)

private func makeMinimalEPUB() -> Data {
    let container = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
    let opf = """
    <?xml version="1.0" encoding="UTF-8"?>
    <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="book-id" version="3.0">
    <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="book-id">urn:uuid:storage-test</dc:identifier><dc:title>Storage Test Book</dc:title><dc:creator>Test Author</dc:creator><dc:language>en</dc:language></metadata>
    <manifest><item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/></manifest>
    <spine><itemref idref="ch1"/></spine>
    </package>
    """
    let chapter = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>Chapter One</title></head><body><h1>Chapter One</h1><p>Hello storage world today.</p></body></html>"
    return makeStoreZip(files: [
        ("mimetype", Data("application/epub+zip".utf8)),
        ("META-INF/container.xml", Data(container.utf8)),
        ("OEBPS/content.opf", Data(opf.utf8)),
        ("OEBPS/chapter1.xhtml", Data(chapter.utf8)),
    ])
}

private func makeStoreZip(files: [(name: String, data: Data)]) -> Data {
    var out: [UInt8] = []
    struct Central { var name: [UInt8]; var crc: UInt32; var size: UInt32; var localOffset: UInt32 }
    var centrals: [Central] = []
    func put16(_ v: UInt16) { out.append(UInt8(v & 0xFF)); out.append(UInt8((v >> 8) & 0xFF)) }
    func put32(_ v: UInt32) { for s in [0, 8, 16, 24] { out.append(UInt8((v >> UInt32(s)) & 0xFF)) } }
    for file in files {
        let nameBytes = [UInt8](file.name.utf8)
        let crc = storeCRC32(file.data)
        let localOffset = UInt32(out.count)
        put32(0x0403_4B50); put16(20); put16(0x0800); put16(0); put16(0); put16(0)
        put32(crc); put32(UInt32(file.data.count)); put32(UInt32(file.data.count))
        put16(UInt16(nameBytes.count)); put16(0)
        out.append(contentsOf: nameBytes)
        out.append(contentsOf: file.data)
        centrals.append(Central(name: nameBytes, crc: crc, size: UInt32(file.data.count), localOffset: localOffset))
    }
    let centralStart = UInt32(out.count)
    for c in centrals {
        put32(0x0201_4B50); put16(20); put16(20); put16(0x0800); put16(0); put16(0); put16(0)
        put32(c.crc); put32(c.size); put32(c.size)
        put16(UInt16(c.name.count)); put16(0); put16(0); put16(0); put16(0); put32(0); put32(c.localOffset)
        out.append(contentsOf: c.name)
    }
    let centralSize = UInt32(out.count) - centralStart
    put32(0x0605_4B50); put16(0); put16(0); put16(UInt16(centrals.count)); put16(UInt16(centrals.count))
    put32(centralSize); put32(centralStart); put16(0)
    return Data(out)
}

private func storeCRC32(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in data {
        crc ^= UInt32(byte)
        for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) != 0 ? 0xEDB8_8320 : 0) }
    }
    return crc ^ 0xFFFF_FFFF
}
