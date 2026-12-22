import Foundation
import RsvpEngine

/// One sentence of a chapter's token stream (SPEC §4.5): the tokens from
/// just after the previous sentence boundary up to and including the
/// sentence-terminating token. Heading tokens are never part of a
/// sentence (see `SentenceWindow`).
public struct SentenceRange: Equatable, Sendable {
    public var chapterIndex: Int
    public var tokens: [Token]

    public init(chapterIndex: Int, tokens: [Token]) {
        self.chapterIndex = chapterIndex
        self.tokens = tokens
    }

    /// Token texts joined with single spaces — what Peek displays.
    public var text: String { tokens.map(\.text).joined(separator: " ") }

    /// 0-based index of this sentence's first token within its chapter.
    public var startTokenIndex: Int { tokens.first?.tokenIndex ?? 0 }
}

/// The SPEC §4.5 Sentence Peek window: the sentence containing a position,
/// plus one sentence before and one after, in the same chapter.
///
/// Contract (Workstream G acceptance helper — the app's Peek UI may adopt
/// or replace this, but the tests pin this behaviour):
/// - A sentence ends at a token whose `punctuationClass` is
///   `.sentenceEnd` or `.paragraphEnd`; a new sentence also starts at a
///   paragraph-start token, so paragraph breaks always begin a sentence
///   even if the previous token carried no terminator.
/// - Heading tokens (`isHeading`) belong to no sentence. A position on a
///   heading token resolves forward to the chapter's first body sentence.
/// - The window never crosses a chapter boundary: `previous` is nil for
///   the first body sentence of a chapter, `next` is nil for the last.
/// - An out-of-range position (unknown chapter, or a token index past the
///   chapter's last token) yields nil.
public struct SentenceWindow: Equatable, Sendable {
    public var previous: SentenceRange?
    public var current: SentenceRange
    public var next: SentenceRange?
    public var position: BookPosition
    /// Index of the current token inside `current.tokens` (0-based), so
    /// Peek can bold exactly the word playback was frozen on (§4.5).
    public var currentTokenOffsetInSentence: Int

    public init(
        previous: SentenceRange?,
        current: SentenceRange,
        next: SentenceRange?,
        position: BookPosition,
        currentTokenOffsetInSentence: Int
    ) {
        self.previous = previous
        self.current = current
        self.next = next
        self.position = position
        self.currentTokenOffsetInSentence = currentTokenOffsetInSentence
    }

    /// Splits one chapter's tokens into body sentences (§4.5 contract
    /// above). Heading tokens are dropped; a chapter with no body tokens
    /// yields no sentences.
    public static func sentences(inChapter chapter: [Token]) -> [SentenceRange] {
        guard let first = chapter.first else { return [] }
        let chapterIndex = first.chapterIndex
        var sentences: [SentenceRange] = []
        var current: [Token] = []
        for token in chapter where !token.isHeading {
            if token.isParagraphStart, !current.isEmpty {
                sentences.append(SentenceRange(chapterIndex: chapterIndex, tokens: current))
                current = []
            }
            current.append(token)
            if token.punctuationClass == .sentenceEnd || token.punctuationClass == .paragraphEnd {
                sentences.append(SentenceRange(chapterIndex: chapterIndex, tokens: current))
                current = []
            }
        }
        if !current.isEmpty {
            sentences.append(SentenceRange(chapterIndex: chapterIndex, tokens: current))
        }
        return sentences
    }

    /// The Peek window for `position` in a `[[Token]]` book stream, or nil
    /// when the position is out of range / the chapter has no body tokens.
    public static func window(chapters: [[Token]], at position: BookPosition) -> SentenceWindow? {
        guard chapters.indices.contains(position.chapterIndex) else { return nil }
        let chapter = chapters[position.chapterIndex]
        guard chapter.indices.contains(position.tokenIndex) else { return nil }

        let sentences = sentences(inChapter: chapter)
        guard !sentences.isEmpty else { return nil }

        // Heading tokens resolve forward to the first body sentence whose
        // last token is at or after the position.
        let located: (sentenceIndex: Int, offset: Int)
        let token = chapter[position.tokenIndex]
        if token.isHeading {
            guard let sentenceIndex = sentences.firstIndex(where: {
                ($0.tokens.last?.tokenIndex ?? 0) >= position.tokenIndex
            }) else { return nil }
            located = (sentenceIndex, 0)
        } else {
            guard let sentenceIndex = sentences.firstIndex(where: {
                $0.tokens.contains { $0.tokenIndex == position.tokenIndex }
            }) else { return nil }
            let offset = sentences[sentenceIndex].tokens.firstIndex {
                $0.tokenIndex == position.tokenIndex
            } ?? 0
            located = (sentenceIndex, offset)
        }

        let index = located.sentenceIndex
        return SentenceWindow(
            previous: index > 0 ? sentences[index - 1] : nil,
            current: sentences[index],
            next: index + 1 < sentences.count ? sentences[index + 1] : nil,
            position: position,
            currentTokenOffsetInSentence: located.offset
        )
    }
}
