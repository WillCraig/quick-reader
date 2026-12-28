import Foundation

/// Value-semantics cursor over a token stream (`[[Token]]`, one array per
/// chapter) keyed by `BookPosition` (SPEC §4.2). All movement is clamped:
/// it never runs past the first/last token, and it skips empty chapters.
/// Chapter jumps land on the first token of the target chapter
/// (`previousChapter` goes to the *previous* chapter even mid-chapter —
/// use `go(to:)` to land mid-chapter). The exception is the backward
/// empty-chapter fallback (no later non-empty chapter): it lands on
/// the *last* token of the previous non-empty chapter, matching
/// `go(to:)`/`normalizedPosition` and `retreat()` — moving backward
/// reaches the end of the previous chapter first. See `goToChapter(_:)`.
public struct RsvpCursor: Equatable, Sendable {
    public let chapters: [[Token]]
    public private(set) var position: BookPosition
    /// Preferred chunk size for `advanceByChunk()`; normalized to 1...3 on
    /// init and on use, so direct mutation is safe.
    public var chunkSize: Int
    public let totalTokenCount: Int

    public init(
        chapters: [[Token]],
        position: BookPosition = BookPosition(),
        chunkSize: Int = 1
    ) {
        self.chapters = chapters
        self.chunkSize = Chunker.normalizedChunkSize(chunkSize)
        self.totalTokenCount = chapters.reduce(0) { $0 + $1.count }
        self.position = Self.normalizedPosition(position, in: chapters)
    }

    // MARK: - State

    public var isEmpty: Bool { totalTokenCount == 0 }

    public var currentToken: Token? {
        guard chapters.indices.contains(position.chapterIndex),
              chapters[position.chapterIndex].indices.contains(position.tokenIndex)
        else { return nil }
        return chapters[position.chapterIndex][position.tokenIndex]
    }

    public var isAtStart: Bool {
        guard let first = firstValidPosition else { return true }
        return position == first
    }

    public var isAtEnd: Bool {
        guard let last = lastValidPosition else { return true }
        return position == last
    }

    /// Tokens from the current position to the end of the book, inclusive.
    public var remainingTokenCount: Int {
        guard currentToken != nil else { return 0 }
        var remaining = 0
        for chapterIndex in position.chapterIndex..<chapters.count {
            let chapter = chapters[chapterIndex]
            if chapterIndex == position.chapterIndex {
                remaining += chapter.count - position.tokenIndex
            } else {
                remaining += chapter.count
            }
        }
        return remaining
    }

    private var firstValidPosition: BookPosition? {
        for (index, chapter) in chapters.enumerated() where !chapter.isEmpty {
            return BookPosition(chapterIndex: index, tokenIndex: 0)
        }
        return nil
    }

    private var lastValidPosition: BookPosition? {
        for index in chapters.indices.reversed() where !chapters[index].isEmpty {
            return BookPosition(chapterIndex: index, tokenIndex: chapters[index].count - 1)
        }
        return nil
    }

    // MARK: - Movement

    /// Moves one word forward (crossing into the next non-empty chapter).
    /// Returns whether the cursor moved.
    @discardableResult
    public mutating func advance() -> Bool {
        guard let next = nextPosition(after: position) else { return false }
        position = next
        return true
    }

    /// Moves one word backward (crossing into the previous non-empty
    /// chapter, landing on its last token).
    @discardableResult
    public mutating func retreat() -> Bool {
        guard let previous = previousPosition(before: position) else { return false }
        position = previous
        return true
    }

    /// Moves by a signed word count (negative moves backward), clamped at
    /// both ends. Returns the signed number of words actually moved.
    @discardableResult
    public mutating func advance(byWords words: Int) -> Int {
        guard words != 0, !isEmpty else { return 0 }
        var moved = 0
        if words > 0 {
            while moved < words, advance() { moved += 1 }
        } else {
            while moved > words, retreat() { moved -= 1 }
        }
        return moved
    }

    /// Moves by one chunk of the given size (clamped to 1...3 words).
    @discardableResult
    public mutating func advance(byChunkSize size: Int) -> Int {
        advance(byWords: Chunker.normalizedChunkSize(size))
    }

    /// Moves by one chunk of the cursor's configured `chunkSize`.
    @discardableResult
    public mutating func advanceByChunk() -> Int {
        advance(byWords: Chunker.normalizedChunkSize(chunkSize))
    }

    /// Jumps to the first token of `chapterIndex`. An empty requested
    /// chapter falls back to the nearest non-empty chapter: forward to
    /// its first token when one follows, otherwise backward to its
    /// *last* token — the same landing `normalizedPosition`/`go(to:)`
    /// (and `retreat()`) use, since moving backward reaches the end of
    /// the previous chapter first. Returns **whether the
    /// position actually changed**: `false` when already at the landing
    /// position, when the index is out of range, or when no chapter has
    /// tokens — and in the empty-chapter case the landing chapter may
    /// differ from `chapterIndex` while still returning `true` (the
    /// cursor did move). Callers that must confirm the exact chapter
    /// should compare `position.chapterIndex` after the call.
    @discardableResult
    public mutating func goToChapter(_ chapterIndex: Int) -> Bool {
        let before = position
        guard chapters.indices.contains(chapterIndex) else { return false }
        if !chapters[chapterIndex].isEmpty {
            position = BookPosition(chapterIndex: chapterIndex, tokenIndex: 0)
        } else if let next = nextNonEmptyChapter(after: chapterIndex) {
            position = BookPosition(chapterIndex: next, tokenIndex: 0)
        } else if let previous = previousNonEmptyChapter(before: chapterIndex) {
            // Backward fallback: last token, matching normalizedPosition.
            position = BookPosition(chapterIndex: previous, tokenIndex: chapters[previous].count - 1)
        }
        return position != before
    }

    /// First token of the next non-empty chapter after the current one.
    /// Returns whether the position actually changed (always the case when
    /// a later chapter exists, since the landing chapter differs).
    @discardableResult
    public mutating func goToNextChapter() -> Bool {
        let before = position
        guard let next = nextNonEmptyChapter(after: position.chapterIndex) else { return false }
        position = BookPosition(chapterIndex: next, tokenIndex: 0)
        return position != before
    }

    /// First token of the previous non-empty chapter before the current one.
    /// Returns whether the position actually changed (always the case when
    /// an earlier chapter exists, since the landing chapter differs).
    @discardableResult
    public mutating func goToPreviousChapter() -> Bool {
        let before = position
        guard let previous = previousNonEmptyChapter(before: position.chapterIndex) else { return false }
        position = BookPosition(chapterIndex: previous, tokenIndex: 0)
        return position != before
    }

    /// Sets an arbitrary position, clamped/normalized into the stream.
    public mutating func go(to newPosition: BookPosition) {
        position = Self.normalizedPosition(newPosition, in: chapters)
    }

    public mutating func reset() {
        if let first = firstValidPosition {
            position = first
        } else {
            position = BookPosition()
        }
    }

    // MARK: - Internals

    private func nextNonEmptyChapter(after chapterIndex: Int) -> Int? {
        var index = chapterIndex + 1
        while index < chapters.count {
            if !chapters[index].isEmpty { return index }
            index += 1
        }
        return nil
    }

    private func previousNonEmptyChapter(before chapterIndex: Int) -> Int? {
        var index = chapterIndex - 1
        while index >= 0 {
            if !chapters[index].isEmpty { return index }
            index -= 1
        }
        return nil
    }

    private func nextPosition(after current: BookPosition) -> BookPosition? {
        guard chapters.indices.contains(current.chapterIndex) else { return nil }
        if current.tokenIndex + 1 < chapters[current.chapterIndex].count {
            return BookPosition(chapterIndex: current.chapterIndex, tokenIndex: current.tokenIndex + 1)
        }
        guard let next = nextNonEmptyChapter(after: current.chapterIndex) else { return nil }
        return BookPosition(chapterIndex: next, tokenIndex: 0)
    }

    private func previousPosition(before current: BookPosition) -> BookPosition? {
        guard chapters.indices.contains(current.chapterIndex) else { return nil }
        if current.tokenIndex > 0 {
            return BookPosition(chapterIndex: current.chapterIndex, tokenIndex: current.tokenIndex - 1)
        }
        guard let previous = previousNonEmptyChapter(before: current.chapterIndex) else { return nil }
        return BookPosition(chapterIndex: previous, tokenIndex: chapters[previous].count - 1)
    }

    static func normalizedPosition(_ requested: BookPosition, in chapters: [[Token]]) -> BookPosition {
        guard !chapters.isEmpty else { return BookPosition() }
        let chapter = min(max(requested.chapterIndex, 0), chapters.count - 1)
        if !chapters[chapter].isEmpty {
            let token = min(max(requested.tokenIndex, 0), chapters[chapter].count - 1)
            return BookPosition(chapterIndex: chapter, tokenIndex: token)
        }
        // Empty chapter: prefer the next non-empty chapter's first token,
        // otherwise the previous non-empty chapter's last token.
        // goToChapter(_:) uses the same backward landing so both agree.
        var index = chapter + 1
        while index < chapters.count {
            if !chapters[index].isEmpty {
                return BookPosition(chapterIndex: index, tokenIndex: 0)
            }
            index += 1
        }
        index = chapter - 1
        while index >= 0 {
            if !chapters[index].isEmpty {
                return BookPosition(chapterIndex: index, tokenIndex: chapters[index].count - 1)
            }
            index -= 1
        }
        return BookPosition()
    }
}
