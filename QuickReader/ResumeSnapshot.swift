import Foundation

// MARK: - Resume Widget shared state (SPEC §4.6, §16 v1; issue #17)
//
// Foundation-only types compiled into BOTH the app target (via the
// `QuickReader/` source directory) and the widget extension target
// (listed explicitly in project.yml), so the app writer and the widget
// reader can never drift apart. No RsvpEngine import here on purpose:
// the widget stays light and the (chapter, token) position travels as
// plain integers, converted at the app boundary (ReaderView hook).

/// Small last-book snapshot the app publishes to the shared App Group
/// store on every position save, and the home-screen widget renders.
/// Deliberately tiny: it must be cheap enough to rewrite on the pause
/// path (SPEC §4.6 "updates on pause/background position saves").
public struct ResumeSnapshot: Codable, Equatable, Sendable {
    public var bookID: UUID
    public var bookTitle: String
    public var author: String?
    public var chapterIndex: Int
    public var chapterTitle: String?
    public var tokenIndex: Int
    /// The word at (chapterIndex, tokenIndex) when the reader had it
    /// loaded; `nil` when only the indices were known.
    public var currentWord: String?
    /// 0...1 fraction read, clamped on init (Book.progressFraction).
    public var progressFraction: Double
    /// ReaderMode raw value ("rsvp" / "fullPage" / "teleprompter") so a
    /// widget tap restores the last mode too (SPEC §3 resume rule).
    public var modeRaw: String?
    public var updatedAt: Date

    public init(
        bookID: UUID,
        bookTitle: String,
        author: String? = nil,
        chapterIndex: Int,
        chapterTitle: String? = nil,
        tokenIndex: Int,
        currentWord: String? = nil,
        progressFraction: Double,
        modeRaw: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.bookID = bookID
        self.bookTitle = bookTitle
        self.author = Self.nonEmpty(author)
        self.chapterIndex = chapterIndex
        self.chapterTitle = Self.nonEmpty(chapterTitle)
        self.tokenIndex = tokenIndex
        self.currentWord = Self.sanitizedWord(currentWord)
        if progressFraction.isFinite {
            self.progressFraction = min(1, max(0, progressFraction))
        } else {
            self.progressFraction = 0
        }
        self.modeRaw = Self.nonEmpty(modeRaw)
        self.updatedAt = updatedAt
    }

    /// Whole-percent progress for display (mirrors Book.progressPercent).
    public var progressPercent: Int {
        Int((progressFraction * 100).rounded())
    }

    /// Display label for the chapter: the chapter's own title when the
    /// reader knew it, else a 1-based "Chapter N".
    public var chapterDisplayName: String {
        chapterTitle ?? "Chapter \(chapterIndex + 1)"
    }

    /// §4.2 positions are non-negative and the widget must never render
    /// or deep-link from a corrupt snapshot.
    public var isValid: Bool {
        !bookTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && chapterIndex >= 0
            && tokenIndex >= 0
            && progressFraction.isFinite
            && (0...1).contains(progressFraction)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// One word only, bounded length: the snapshot is a widget payload,
    /// never a text carrier.
    private static func sanitizedWord(_ value: String?) -> String? {
        guard let value else { return nil }
        let first = value.split(whereSeparator: \.isWhitespace).first
        guard let first else { return nil }
        return String(first.prefix(40))
    }
}

/// App Group UserDefaults backing store for `ResumeSnapshot`.
///
/// The App Group (`group.com.willcraig.QuickReader`, entitled on both
/// targets — see the .entitlements files) is the ONLY channel between
/// app and widget: no network, no shared files (SPEC §4.6). If the
/// suite is unavailable (unsigned build, missing entitlement, or
/// provisioning has not landed), `sharedDefaults` returns nil, `save`
/// reports false and `load` returns nil, and the widget falls back to
/// its honest empty state — never faked.
///
/// `UserDefaults(suiteName:)` is not a reliable availability probe: it
/// can return a private suite and accept writes even when this process
/// is not entitled to the group (#101). Availability is therefore
/// gated on `containerURL(forSecurityApplicationGroupIdentifier:)`.
public enum ResumeSnapshotStore {
    public static let appGroupIdentifier = "group.com.willcraig.QuickReader"
    public static let storageKey = "quickreader.resumeSnapshot.v1"

    /// Shared App Group container, or nil when this process is not
    /// entitled to the group (unsigned simulator, missing capability).
    public static func appGroupContainerURL() -> URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier)
    }

    /// True only when this process can open the shared App Group container.
    public static func isSharedStoreAvailable() -> Bool {
        appGroupContainerURL() != nil
    }

    /// The shared suite, or nil when this process has no access to it.
    public static func sharedDefaults() -> UserDefaults? {
        guard isSharedStoreAvailable() else { return nil }
        return UserDefaults(suiteName: appGroupIdentifier)
    }

    /// Encode + store a valid snapshot. Returns false (writing nothing)
    /// for an invalid snapshot, an unavailable suite, an encode
    /// failure, or a write that cannot be read back — callers treat
    /// this as best-effort (the SwiftData / position-file stores remain
    /// the record of truth, SPEC §9).
    @discardableResult
    public static func save(_ snapshot: ResumeSnapshot, to defaults: UserDefaults?) -> Bool {
        guard snapshot.isValid, let defaults else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .deferredToDate
        guard let data = try? encoder.encode(snapshot) else { return false }
        defaults.set(data, forKey: storageKey)
        return defaults.data(forKey: storageKey) == data
    }

    /// Load the stored snapshot, or nil when there is none or it does
    /// not decode / fails validation. Never throws.
    public static func load(from defaults: UserDefaults?) -> ResumeSnapshot? {
        guard let defaults, let data = defaults.data(forKey: storageKey) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        guard let decoded = try? decoder.decode(ResumeSnapshot.self, from: data),
              decoded.isValid else {
            return nil
        }
        return decoded
    }

    public static func clear(in defaults: UserDefaults?) {
        defaults?.removeObject(forKey: storageKey)
    }
}

/// Widget empty-state copy. Distinguishes "nothing published yet" from
/// "the App Group channel is unavailable" so a dead store cannot look
/// like an empty library (#101).
public enum ResumeWidgetEmptyState: Equatable, Sendable {
    case noResumeData
    case sharedStoreUnavailable

    public var title: String {
        switch self {
        case .noResumeData:
            return "Import a book to begin"
        case .sharedStoreUnavailable:
            return "Can't show your last book"
        }
    }

    public var message: String {
        switch self {
        case .noResumeData:
            return "Your place will appear here."
        case .sharedStoreUnavailable:
            return "Open Quick Reader after the shared widget store is available."
        }
    }

    /// `sharedDefaults == nil` means the App Group suite is unavailable.
    public static func resolve(sharedDefaults: UserDefaults?) -> Self {
        sharedDefaults == nil ? .sharedStoreUnavailable : .noResumeData
    }
}

// MARK: - Deep link (SPEC §3 resume rule, §4.6)

/// Parsed `quickreader://resume` link. All fields optional: the bare
/// link (empty-widget tap) simply resumes the last book per §3.
public struct ResumeDeepLinkRequest: Equatable, Sendable {
    public var bookID: UUID?
    public var chapterIndex: Int?
    public var tokenIndex: Int?
    /// ReaderMode raw value if carried by the link and recognized.
    public var modeRaw: String?

    public init(
        bookID: UUID? = nil,
        chapterIndex: Int? = nil,
        tokenIndex: Int? = nil,
        modeRaw: String? = nil
    ) {
        self.bookID = bookID
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
        self.modeRaw = modeRaw
    }

    /// Exact (chapter, token) position when both halves are present.
    public var resumePosition: (chapterIndex: Int, tokenIndex: Int)? {
        guard let chapterIndex, let tokenIndex else { return nil }
        return (chapterIndex, tokenIndex)
    }
}

/// `quickreader://resume?book=<uuid>&chapter=<int>&token=<int>&mode=<raw>`
/// — built by the widget, parsed by QuickReaderApp's `onOpenURL`
/// (alongside, never instead of, the §7.4 file-open handling).
public enum ResumeDeepLink {
    public static let scheme = "quickreader"
    public static let host = "resume"

    /// Mode raw values the app's ReaderMode understands (ReaderView).
    public static let knownModeRaws: Set<String> = ["rsvp", "fullPage", "teleprompter"]

    public static func url(for snapshot: ResumeSnapshot) -> URL? {
        url(
            bookID: snapshot.bookID,
            chapterIndex: snapshot.chapterIndex,
            tokenIndex: snapshot.tokenIndex,
            modeRaw: snapshot.modeRaw
        )
    }

    public static func url(
        bookID: UUID? = nil,
        chapterIndex: Int? = nil,
        tokenIndex: Int? = nil,
        modeRaw: String? = nil
    ) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        var query: [URLQueryItem] = []
        if let bookID { query.append(URLQueryItem(name: "book", value: bookID.uuidString)) }
        if let chapterIndex {
            guard chapterIndex >= 0 else { return nil }
            query.append(URLQueryItem(name: "chapter", value: String(chapterIndex)))
        }
        if let tokenIndex {
            guard tokenIndex >= 0 else { return nil }
            query.append(URLQueryItem(name: "token", value: String(tokenIndex)))
        }
        if let modeRaw, knownModeRaws.contains(modeRaw) {
            query.append(URLQueryItem(name: "mode", value: modeRaw))
        }
        if !query.isEmpty { components.queryItems = query }
        return components.url
    }

    /// Parse a resume link. Returns nil for anything that is not a
    /// well-formed `quickreader://resume` URL — including file URLs
    /// (the §7.4 import path), other schemes/hosts, a non-UUID `book`,
    /// or a negative/non-integer `chapter`/`token`. Unknown query
    /// items are ignored; an unrecognized `mode` is dropped, not fatal.
    public static func parse(_ url: URL) -> ResumeDeepLinkRequest? {
        guard url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == host else {
            return nil
        }
        var request = ResumeDeepLinkRequest()
        for item in url.queryItems ?? [] {
            switch item.name {
            case "book":
                guard let value = item.value, let uuid = UUID(uuidString: value) else { return nil }
                request.bookID = uuid
            case "chapter":
                guard let value = item.value, let chapter = Int(value), chapter >= 0 else { return nil }
                request.chapterIndex = chapter
            case "token":
                guard let value = item.value, let token = Int(value), token >= 0 else { return nil }
                request.tokenIndex = token
            case "mode":
                if let value = item.value, knownModeRaws.contains(value) {
                    request.modeRaw = value
                }
            default:
                continue
            }
        }
        return request
    }
}

private extension URL {
    var queryItems: [URLQueryItem]? {
        URLComponents(url: self, resolvingAgainstBaseURL: false)?.queryItems
    }
}
