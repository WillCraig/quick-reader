import Foundation

/// Shared token contract (coordinator-owned names/fields — do not rename).
public enum PunctuationClass: String, Codable, Sendable, CaseIterable {
    case none
    case comma
    case semicolonColon
    case sentenceEnd
    case paragraphEnd
    case other
}

public struct Token: Codable, Equatable, Sendable {
    public var text: String
    public var chapterIndex: Int
    public var tokenIndex: Int
    /// Offset in `Character` (grapheme-cluster) units from the start of the
    /// chapter's plain text, where paragraphs are joined with "\n\n".
    public var characterOffset: Int
    public var isParagraphStart: Bool
    public var isHeading: Bool
    public var isItalic: Bool
    public var isBold: Bool
    public var punctuationClass: PunctuationClass

    public init(
        text: String,
        chapterIndex: Int = 0,
        tokenIndex: Int = 0,
        characterOffset: Int = 0,
        isParagraphStart: Bool = false,
        isHeading: Bool = false,
        isItalic: Bool = false,
        isBold: Bool = false,
        punctuationClass: PunctuationClass = .none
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

    /// Number of letters/digits in `text` — punctuation (commas, dashes,
    /// quotes) does not count toward word length for pacing/ORP.
    public var alphanumericLength: Int {
        text.count(where: { $0.isLetter || $0.isNumber })
    }

    /// Derived by pattern from `text` (no stored field beyond the contract).
    public var isNumberToken: Bool { TokenTextClassifier.isNumberToken(text) }

    /// Derived by pattern from `text` (no stored field beyond the contract).
    public var isURLOrEmail: Bool { TokenTextClassifier.isURLOrEmail(text) }

    /// True when the token contains 3+ letters and every letter is uppercase
    /// (SPEC §4.3 "All-caps / acronym (3+ caps)").
    public var isAllCaps: Bool { TokenTextClassifier.isAllCaps(text) }
}

public struct FootnoteRef: Codable, Equatable, Sendable {
    public var id: String
    public var chapterIndex: Int
    public var text: String

    public init(id: String, chapterIndex: Int, text: String) {
        self.id = id
        self.chapterIndex = chapterIndex
        self.text = text
    }
}

public struct BookPosition: Codable, Equatable, Sendable, Comparable {
    public var chapterIndex: Int
    public var tokenIndex: Int

    public init(chapterIndex: Int = 0, tokenIndex: Int = 0) {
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
