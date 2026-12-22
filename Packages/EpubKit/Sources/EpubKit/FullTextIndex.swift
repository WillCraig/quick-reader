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
}
