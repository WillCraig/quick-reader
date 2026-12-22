import Foundation

// Shared token contract (coordinator-unified names — see workstream brief).
// These types are the interchange surface between ingestion and the RSVP
// engine (SPEC.md §4.2): position is (chapterIndex, tokenIndex), never a
// page number.

/// Coarse pacing class of a token's terminating punctuation (SPEC §4.2/§4.3).
public enum PunctuationClass: String, Codable, Sendable {
    case none
    case comma
    case semicolonColon
    case sentenceEnd
    case paragraphEnd
    case other
}

/// One word in the canonical RSVP token stream (SPEC §4.2).
public struct Token: Codable, Equatable, Sendable {
    public var text: String
    public var chapterIndex: Int
    /// 0-based index of this token within its chapter.
    public var tokenIndex: Int
    /// Character offset (counted in `Character`s) of this token inside
    /// `EpubChapter.text` — the chapter's reconstructed plain text.
    public var characterOffset: Int
    public var isParagraphStart: Bool
    public var isHeading: Bool
    public var isItalic: Bool
    public var isBold: Bool
    public var punctuationClass: PunctuationClass

    public init(
        text: String,
        chapterIndex: Int,
        tokenIndex: Int,
        characterOffset: Int,
        isParagraphStart: Bool,
        isHeading: Bool,
        isItalic: Bool,
        isBold: Bool,
        punctuationClass: PunctuationClass
    ) {
        self.text = text
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
        self.characterOffset = characterOffset
        self.isParagraphStart = isParagraphStart
        self.isHeading = isHeading
        self.isItalic = isItalic
        self.isBold = isBold
        self.punctuationClass = punctuationClass
    }
}

/// A footnote/endnote excluded from the token stream (SPEC §7.1 step 4),
/// kept as popover data anchored at the referencing token.
///
/// `chapterIndex`/`tokenIndex` are the anchor: the token position at which
/// the reference marker occurred (the index of the next token after the
/// marker). When no reference could be found, the anchor falls back to the
/// definition's own position — see EpubKit README.
public struct FootnoteRef: Codable, Equatable, Sendable {
    public var id: String
    public var chapterIndex: Int
    public var tokenIndex: Int
    public var text: String

    public init(id: String, chapterIndex: Int, tokenIndex: Int, text: String) {
        self.id = id
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
        self.text = text
    }
}

/// Reading position (SPEC §4.2): ordered first by chapter, then by token.
public struct BookPosition: Codable, Equatable, Sendable, Comparable, Hashable {
    public var chapterIndex: Int
    public var tokenIndex: Int

    public init(chapterIndex: Int, tokenIndex: Int) {
        self.chapterIndex = chapterIndex
        self.tokenIndex = tokenIndex
    }

    public static func < (lhs: BookPosition, rhs: BookPosition) -> Bool {
        if lhs.chapterIndex != rhs.chapterIndex {
            return lhs.chapterIndex < rhs.chapterIndex
        }
        return lhs.tokenIndex < rhs.tokenIndex
    }
}
