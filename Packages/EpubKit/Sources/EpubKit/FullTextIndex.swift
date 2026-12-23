import Foundation
import RsvpEngine

/// Simple in-memory inverted index over the token stream (SPEC §7.1
/// step 6): normalised term → every position it occurs at.
///
/// Normalisation: lower-cased, with leading/trailing non-alphanumeric
/// characters trimmed (`Harbor.` → `harbor`, `“return,”` → `return`).
/// Interior punctuation is kept (`1,000.50`, `don't`).
public struct FullTextIndex: Codable, Equatable, Sendable {
    /// Normalised term → positions in reading order.
    public private(set) var entries: [String: [BookPosition]]

    public init(entries: [String: [BookPosition]] = [:]) {
        self.entries = entries
    }

    public init(chapters: [EpubChapter]) {
        var entries: [String: [BookPosition]] = [:]
        for chapter in chapters {
            for token in chapter.tokens {
                guard let term = Self.normalisedTerm(token.text) else { continue }
                entries[term, default: []].append(
                    BookPosition(chapterIndex: token.chapterIndex, tokenIndex: token.tokenIndex))
            }
        }
        self.entries = entries
    }

    /// Normalises one token/term for indexing. Returns nil for tokens with
    /// no alphanumeric content (pure punctuation).
    public static func normalisedTerm(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while let first = text.first, !first.isLetter && !first.isNumber {
            text.removeFirst()
        }
        while let last = text.last, !last.isLetter && !last.isNumber {
            text.removeLast()
        }
        return text.isEmpty ? nil : text
    }

    /// Number of distinct indexed terms.
    public var termCount: Int { entries.count }

    public func contains(term: String) -> Bool {
        guard let normalized = Self.normalisedTerm(term) else { return false }
        return entries[normalized] != nil
    }

    /// All positions of one term (punctuation/case-insensitive).
    public func positions(ofTerm term: String) -> [BookPosition] {
        guard let normalized = Self.normalisedTerm(term) else { return [] }
        return entries[normalized] ?? []
    }

    /// Searches the index.
    ///
    /// * A single term returns every position it occurs at.
    /// * Multiple whitespace-separated terms are treated as a **phrase**:
    ///   positions of the first term immediately followed, in the same
    ///   chapter, by consecutive tokens matching the remaining terms.
    ///
    /// Empty or whitespace-only queries return `[]`.
    public func search(_ query: String) -> [BookPosition] {
        let terms = query.split(whereSeparator: { $0.isWhitespace })
            .compactMap { Self.normalisedTerm(String($0)) }
        guard let first = terms.first else { return [] }
        let starts = entries[first] ?? []
        guard terms.count > 1 else { return starts }

        let positionSets: [Set<BookPosition>] = terms.dropFirst().map { Set(entries[$0] ?? []) }
        return starts.filter { start in
            for (offset, set) in positionSets.enumerated() {
                let needed = BookPosition(
                    chapterIndex: start.chapterIndex,
                    tokenIndex: start.tokenIndex + offset + 1)
                if !set.contains(needed) { return false }
            }
            return true
        }
    }

    // MARK: - Generic token-stream builders (#24, additive)

    /// Builds an index from a per-chapter token cache (`[[Token]]`, the
    /// shape `TokenCacheFile.chapters` stores on disk — SPEC §9). The
    /// array's own coordinates are the truth here: chapter = outer index,
    /// token = inner index, regardless of the `chapterIndex` stamped on
    /// each cached `Token`.
    public init(tokenChapters: [[Token]]) {
        var entries: [String: [BookPosition]] = [:]
        for (chapterIndex, chapter) in tokenChapters.enumerated() {
            for (tokenIndex, token) in chapter.enumerated() {
                guard let term = Self.normalisedTerm(token.text) else { continue }
                entries[term, default: []].append(
                    BookPosition(chapterIndex: chapterIndex, tokenIndex: tokenIndex))
            }
        }
        self.entries = entries
    }

    /// Builds an index from a flat token stream whose tokens already carry
    /// their own §4.2 positions (e.g. a PDF reflow stream, SPEC §7.2 Path A:
    /// `PdfReflowResult.tokens`). Tokens are assumed in reading order.
    public init(tokens: [Token]) {
        var entries: [String: [BookPosition]] = [:]
        for token in tokens {
            guard let term = Self.normalisedTerm(token.text) else { continue }
            entries[term, default: []].append(
                BookPosition(chapterIndex: token.chapterIndex, tokenIndex: token.tokenIndex))
        }
        self.entries = entries
    }

    /// Total postings across all terms (tokens with alphanumeric content).
    public var postingCount: Int {
        entries.values.reduce(0) { $0 + $1.count }
    }

    // MARK: - Ranked search (#24, additive)

    /// One ranked search result: an exact §4.2 position plus how it matched.
    public struct RankedHit: Codable, Equatable, Sendable {
        public var position: BookPosition
        /// True for consecutive-token phrase matches (and every single-term
        /// hit); false for scattered all-terms-in-chapter matches.
        public var isPhraseMatch: Bool
        /// Query terms this hit accounts for (all of them, by construction).
        public var matchedTermCount: Int

        public init(position: BookPosition, isPhraseMatch: Bool, matchedTermCount: Int) {
            self.position = position
            self.isPhraseMatch = isPhraseMatch
            self.matchedTermCount = matchedTermCount
        }
    }

    /// Ranked search for search-in-book (SPEC §5, §7.1 step 6):
    ///
    /// 1. **Phrase hits first** — consecutive tokens matching the query
    ///    terms in order (same set as ``search(_:)`` for multi-term queries).
    /// 2. **Scattered hits next** — positions of the first term whose
    ///    chapter also contains every other query term (not necessarily
    ///    consecutive).
    ///
    /// Within each tier, hits are in reading order. `limit` truncates
    /// *after* ranking, so phrase hits are never crowded out by scattered
    /// ones. Empty queries return `[]`.
    public func rankedSearch(_ query: String, limit: Int = 200) -> [RankedHit] {
        let terms = query.split(whereSeparator: { $0.isWhitespace })
            .compactMap { Self.normalisedTerm(String($0)) }
        guard let first = terms.first else { return [] }
        let capped = max(0, limit)

        if terms.count == 1 {
            return (entries[first] ?? []).prefix(capped).map {
                RankedHit(position: $0, isPhraseMatch: true, matchedTermCount: 1)
            }
        }

        let phrasePositions = search(query)
        let phraseSet = Set(phrasePositions)
        let chapterSets: [Set<Int>] = terms.dropFirst().map { term in
            Set((entries[term] ?? []).map(\.chapterIndex))
        }

        var hits: [RankedHit] = phrasePositions.map {
            RankedHit(position: $0, isPhraseMatch: true, matchedTermCount: terms.count)
        }
        for start in entries[first] ?? [] where !phraseSet.contains(start) {
            if chapterSets.allSatisfy({ $0.contains(start.chapterIndex) }) {
                hits.append(RankedHit(position: start, isPhraseMatch: false, matchedTermCount: terms.count))
            }
        }
        return Array(hits.prefix(capped))
    }
}
