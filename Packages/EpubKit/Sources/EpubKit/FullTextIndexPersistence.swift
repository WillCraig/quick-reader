import Foundation

// Persisted full-text index (issue #24, SPEC §7.1 step 6 + §9).
//
// The index file sits beside the per-book token cache, under a name
// derived from the token-cache file name, so no book record needs to
// store a second file name. Like the token cache it is a *regenerable*
// cache: excluded from sync, rebuilt per-device whenever it is missing,
// corrupt, or from an unsupported version (loaders return nil and the
// caller rebuilds from the token stream, then re-saves).
//
// Versioning: `version` is stamped on every save. A loader that decodes
// a file whose version is not `currentVersion` returns nil — never a
// half-understood index — so a future format change cannot silently
// serve stale postings. A bare legacy `FullTextIndex` JSON object
// (`{"entries": …}`, the pre-#24 in-memory shape) still decodes.

/// On-disk envelope for a persisted ``FullTextIndex``.
public struct FullTextIndexFile: Codable, Equatable, Sendable {
    /// Current on-disk format version. Bump on any incompatible change;
    /// older/newer files then load as nil and are rebuilt (§9).
    public static let currentVersion = 1

    public var version: Int
    /// Tokens examined when the index was built (including
    /// punctuation-only tokens that produced no posting).
    public var tokenCount: Int
    /// Chapters covered by the index.
    public var chapterCount: Int
    /// Normalised term → positions in reading order.
    public var entries: [String: [BookPosition]]

    public init(index: FullTextIndex, tokenCount: Int? = nil, chapterCount: Int? = nil) {
        self.version = Self.currentVersion
        self.tokenCount = tokenCount ?? index.postingCount
        self.chapterCount = chapterCount ?? Self.chapterCount(of: index)
        self.entries = index.entries
    }

    public init(version: Int, tokenCount: Int, chapterCount: Int, entries: [String: [BookPosition]]) {
        self.version = version
        self.tokenCount = tokenCount
        self.chapterCount = chapterCount
        self.entries = entries
    }

    public var index: FullTextIndex { FullTextIndex(entries: entries) }

    public var isCurrentVersion: Bool { version == Self.currentVersion }

    private static func chapterCount(of index: FullTextIndex) -> Int {
        let maxChapter = index.entries.values.flatMap { $0 }.map(\.chapterIndex).max()
        return (maxChapter ?? -1) + 1
    }
}

/// File IO for persisted full-text indexes (SPEC §9: beside the token
/// cache, regenerable, excluded from sync).
public enum FullTextIndexStore {
    /// Derives the index file name for a token-cache file name:
    /// `"<id>.tokens.json"` → `"<id>.searchindex.json"`.
    public static func fileName(forTokenCacheFileName fileName: String) -> String {
        var base = (fileName as NSString).deletingPathExtension
        if base.hasSuffix(".tokens") {
            base = String(base.dropLast(".tokens".count))
        }
        if base.isEmpty { base = "book" }
        return base + ".searchindex.json"
    }

    /// The index file URL sitting beside `tokenCacheFileName` in `directory`.
    public static func url(forTokenCacheFileName fileName: String, in directory: URL) -> URL {
        directory.appendingPathComponent(Self.fileName(forTokenCacheFileName: fileName))
    }

    public static func encode(_ file: FullTextIndexFile) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(file)
    }

    /// Decodes an index file. Returns nil for corrupt data and for any
    /// version other than ``FullTextIndexFile/currentVersion`` (the
    /// caller rebuilds from the token stream — §9 regenerable caches).
    /// A legacy bare ``FullTextIndex`` object still decodes.
    public static func decode(_ data: Data) -> FullTextIndexFile? {
        if let file = try? JSONDecoder().decode(FullTextIndexFile.self, from: data) {
            return file.isCurrentVersion ? file : nil
        }
        if let index = try? JSONDecoder().decode(FullTextIndex.self, from: data) {
            return FullTextIndexFile(index: index)
        }
        return nil
    }

    /// Writes `index` atomically to `url`, stamped with the current version.
    public static func save(
        _ index: FullTextIndex,
        tokenCount: Int? = nil,
        chapterCount: Int? = nil,
        to url: URL
    ) throws {
        let file = FullTextIndexFile(index: index, tokenCount: tokenCount, chapterCount: chapterCount)
        try encode(file).write(to: url, options: [.atomic])
    }

    /// Writes `index` beside `tokenCacheFileName` in `directory`.
    public static func save(
        _ index: FullTextIndex,
        tokenCount: Int? = nil,
        chapterCount: Int? = nil,
        tokenCacheFileName: String,
        in directory: URL
    ) throws {
        try save(index, tokenCount: tokenCount, chapterCount: chapterCount,
                 to: Self.url(forTokenCacheFileName: tokenCacheFileName, in: directory))
    }

    /// Loads the persisted index file at `url`, or nil when it is missing,
    /// corrupt, or from an unsupported version (rebuild it — §9).
    public static func load(from url: URL) -> FullTextIndexFile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decode(data)
    }

    /// Loads only the index itself from `url`.
    public static func loadIndex(from url: URL) -> FullTextIndex? {
        load(from: url)?.index
    }

    /// Loads the persisted index beside `tokenCacheFileName` in `directory`.
    public static func loadIndex(tokenCacheFileName: String, in directory: URL) -> FullTextIndex? {
        loadIndex(from: Self.url(forTokenCacheFileName: tokenCacheFileName, in: directory))
    }
}
