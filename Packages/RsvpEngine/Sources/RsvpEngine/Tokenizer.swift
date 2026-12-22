import Foundation

/// One emphasised slice of a paragraph. Offsets are `Character` offsets
/// into the paragraph's original (pre-rejoin) text.
public struct EmphasisRun: Codable, Equatable, Sendable {
    public var start: Int
    public var length: Int
    public var isItalic: Bool
    public var isBold: Bool

    public init(start: Int, length: Int, isItalic: Bool = false, isBold: Bool = false) {
        self.start = start
        self.length = length
        self.isItalic = isItalic
        self.isBold = isBold
    }

    public var end: Int { start + max(0, length) }
}

/// Simplified paragraph input for the tokenizer (SPEC §4.2).
public struct ParagraphInput: Equatable, Sendable {
    public var text: String
    public var isHeading: Bool
    public var emphasisRuns: [EmphasisRun]

    public init(text: String, isHeading: Bool = false, emphasisRuns: [EmphasisRun] = []) {
        self.text = text
        self.isHeading = isHeading
        self.emphasisRuns = emphasisRuns
    }

    /// Whole-paragraph emphasis convenience.
    public init(text: String, isHeading: Bool, isItalic: Bool, isBold: Bool) {
        self.text = text
        self.isHeading = isHeading
        if isItalic || isBold {
            self.emphasisRuns = [
                EmphasisRun(start: 0, length: text.count, isItalic: isItalic, isBold: isBold)
            ]
        } else {
            self.emphasisRuns = []
        }
    }
}

/// Pure text classification helpers shared by `Token` derived properties and
/// the tokenizer. Internal documented extensions only — the stored contract
/// fields on `Token` are exactly those in SPEC §4.2.
enum TokenTextClassifier {
    static let closingCharacters: Set<Character> = [
        "”", "\"", "'", "’", ")", "]", "}", "»", "›", "」", "』", "】", "〕", ">",
    ]
    static let openingCharacters: Set<Character> = [
        "“", "\"", "'", "‘", "(", "[", "{", "«", "‹", "「", "『", "【", "〔", "<",
    ]
    static let currencyOrOpeningPrefix: Set<Character> = [
        "$", "€", "£", "¥", "¢", "“", "\"", "'", "‘", "(", "[", "{",
    ]

    static func strippingTrailingClosers(_ text: String) -> String {
        var result = text
        while let last = result.last, closingCharacters.contains(last) {
            result.removeLast()
        }
        return result
    }

    static func strippingTrailingSentenceMarks(_ text: String) -> String {
        var result = text
        while let last = result.last, ",.;:!?".contains(last) {
            result.removeLast()
        }
        return strippingTrailingClosers(result)
    }

    static func isAllCaps(_ text: String) -> Bool {
        let letters = text.filter { $0.isLetter }
        return letters.count >= 3 && letters.allSatisfy { $0.isUppercase }
    }

    static func isNumberToken(_ text: String) -> Bool {
        var core = text
        while let first = core.first, currencyOrOpeningPrefix.contains(first) {
            core.removeFirst()
        }
        while let last = core.last,
              closingCharacters.contains(last) || ",.;:!?".contains(last)
        {
            core.removeLast()
        }
        // A trailing "%" is meaningful; the loop above does not strip it.
        guard !core.isEmpty, core.contains(where: { $0.isNumber }) else { return false }
        // Digits with internal grouping/decimal characters only. "/" and "-"
        // are allowed strictly between two digits (fractions / ranges).
        let chars = Array(core)
        for (index, char) in chars.enumerated() {
            if char.isNumber || char == "," || char == "." || char == "%" {
                continue
            }
            if (char == "/" || char == "-") && index > 0 && index < chars.count - 1
                && chars[index - 1].isNumber && chars[index + 1].isNumber
            {
                continue
            }
            if char == "+" && index == 0 {
                continue
            }
            return false
        }
        return true
    }

    static func isURLOrEmail(_ text: String) -> Bool {
        let stripped = strippingTrailingSentenceMarks(text)
        guard !stripped.isEmpty else { return false }
        let lower = stripped.lowercased()
        if lower.contains("://") { return true }
        if lower.hasPrefix("www.") { return true }
        if let at = lower.firstIndex(of: "@") {
            let after = lower[lower.index(after: at)...]
            let before = lower[..<at]
            if !before.isEmpty && after.contains(".") && !after.contains("/") {
                return true
            }
        }
        // Bare domain ("example.com", "sub.example.co.uk").
        if !lower.contains(where: { $0.isWhitespace }) && lower.contains(".") {
            let parts = lower.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count >= 2,
               parts.allSatisfy({ part in
                   !part.isEmpty && part.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
               }),
               let last = parts.last,
               last.count >= 2,
               last.allSatisfy({ $0.isLetter }),
               parts.first?.contains(where: { $0.isLetter }) == true
            {
                return true
            }
        }
        return false
    }

    /// Abbreviation test on a token core that already has trailing closing
    /// quotes/brackets stripped (e.g. `Dr.` in `"Dr."` → `Dr.`).
    static func isAbbreviationOrInitialism(_ core: String) -> Bool {
        if Tokenizer.sentenceAbbreviations.contains(core.lowercased()) {
            return true
        }
        // Initials: "J." — a single uppercase letter plus a period.
        if core.count == 2, let first = core.first, first.isLetter, first.isUppercase,
           core.hasSuffix(".")
        {
            return true
        }
        // Dotted initialisms: "U.S.A." — alternating single letters and dots.
        let chars = Array(core)
        if chars.count >= 4, chars.count % 2 == 0 {
            var dotted = true
            for (index, char) in chars.enumerated() {
                if index % 2 == 0 {
                    if !char.isLetter { dotted = false; break }
                } else if char != "." {
                    dotted = false; break
                }
            }
            if dotted { return true }
        }
        return false
    }
}

/// SPEC §4.2 tokenizer.
///
/// Rules (all deterministic, Foundation-only):
/// - Whitespace-delimited words, except CJK characters (see below).
/// - Hyphenated line-breaks are rejoined before splitting: a hyphen at a
///   line break followed by a lowercase letter is dropped (`exam-\nple` →
///   `example`); followed by an uppercase letter the hyphen is kept and only
///   the line break is dropped (`New-\nYork` → `New-York`).
/// - Numbers with commas/decimals stay one token (`1,000.50`), as do
///   URLs/emails (whitespace splitting keeps them whole; pacing flags them
///   via `Token.isURLOrEmail` and `.other` punctuation class when they carry
///   no stronger terminator).
/// - Standalone punctuation (em-dash, ellipsis, commas, …) is never an
///   orphan token: it attaches to the previous token, or to the next token
///   when it leads a paragraph. A paragraph consisting only of punctuation
///   yields that single token.
/// - Sentence-end detection: `.` `!` `?` plus trailing closing quotes /
///   brackets, except abbreviations/initialisms (`Dr.`, `e.g.`, `J.`),
///   ellipses (`...` / `…`, classed `.other`), and internal decimal points.
/// - The last token of every paragraph is `.paragraphEnd` (this supersedes
///   sentence/comma classes and drives the 2.5× + blank-beat pacing).
/// - `characterOffset` is in `Character` units into the chapter plain text
///   (paragraphs joined with "\n\n"), pointing at the token's first
///   character in the *original* paragraph text, even for rejoined words.
/// - CJK (SPEC §12): each CJK character is its own token (character-chunk
///   mode), including CJK punctuation which attaches to the preceding
///   character token by the orphan rule. Non-CJK runs adjacent to CJK text
///   still tokenize as ordinary words. RTL text tokenizes on whitespace
///   only (RSVP for RTL is v2 per §12; ingestion routes it to Full Page).
public enum Tokenizer {
    /// Abbreviations that do not end a sentence (SPEC §4.2 lists Dr. Mr.
    /// Mrs. Ms. e.g. i.e. etc. U.S. U.K. vs. St. approx.; the remainder are
    /// common extensions). Stored lowercased, with trailing period.
    public static let sentenceAbbreviations: Set<String> = [
        "dr.", "mr.", "mrs.", "ms.", "e.g.", "i.e.", "etc.", "u.s.", "u.k.",
        "vs.", "st.", "approx.",
        "prof.", "sr.", "jr.", "inc.", "ltd.", "corp.", "dept.", "est.",
        "fig.", "no.", "al.",
        "jan.", "feb.", "mar.", "apr.", "jun.", "jul.", "aug.", "sept.",
        "sep.", "oct.", "nov.", "dec.",
    ]

    public static func tokenize(chapterIndex: Int = 0, paragraphs: [ParagraphInput]) -> [Token] {
        var tokens: [Token] = []
        var paragraphStartOffset = 0
        for paragraph in paragraphs {
            let paragraphTokens = tokenizeParagraph(
                paragraph,
                chapterIndex: chapterIndex,
                startingTokenIndex: tokens.count,
                paragraphStartOffset: paragraphStartOffset
            )
            tokens.append(contentsOf: paragraphTokens)
            paragraphStartOffset += paragraph.text.count + 2 // "\n\n" joiner
        }
        return tokens
    }

    public static func tokenize(chapters: [[ParagraphInput]]) -> [[Token]] {
        chapters.enumerated().map { chapterIndex, paragraphs in
            tokenize(chapterIndex: chapterIndex, paragraphs: paragraphs)
        }
    }

    /// Tokenizes plain text, splitting paragraphs on blank lines. Internal
    /// single newlines stay inside a paragraph (so hyphen rejoins apply).
    public static func tokenize(text: String, chapterIndex: Int = 0) -> [Token] {
        tokenize(chapterIndex: chapterIndex, paragraphs: splitParagraphs(text).map { ParagraphInput(text: $0) })
    }

    static func splitParagraphs(_ text: String) -> [String] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var paragraphs: [String] = []
        var current: [String] = []
        for line in normalized.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !current.isEmpty {
                    paragraphs.append(current.joined(separator: "\n"))
                    current = []
                }
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty {
            paragraphs.append(current.joined(separator: "\n"))
        }
        return paragraphs
    }

    // MARK: - Paragraph pipeline

    private struct Piece {
        var text: String
        var originalStart: Int
        var originalEnd: Int // exclusive, in original paragraph Characters
    }

    private static func tokenizeParagraph(
        _ paragraph: ParagraphInput,
        chapterIndex: Int,
        startingTokenIndex: Int,
        paragraphStartOffset: Int
    ) -> [Token] {
        let (processed, map) = rejoinedCharacters(paragraph.text)
        let rawPieces = splitPieces(processed: processed, map: map)
        let merged = mergingOrphanPunctuation(rawPieces)
        guard !merged.isEmpty else { return [] }

        return merged.enumerated().map { index, piece in
            let isLast = index == merged.count - 1
            return Token(
                text: piece.text,
                chapterIndex: chapterIndex,
                tokenIndex: startingTokenIndex + index,
                characterOffset: paragraphStartOffset + piece.originalStart,
                isParagraphStart: index == 0,
                isHeading: paragraph.isHeading,
                isItalic: overlapsEmphasis(piece, paragraph.emphasisRuns, italic: true),
                isBold: overlapsEmphasis(piece, paragraph.emphasisRuns, italic: false),
                punctuationClass: punctuationClass(for: piece.text, isLastInParagraph: isLast)
            )
        }
    }

    /// Returns the rejoined characters plus, for each processed character,
    /// its index in the original string.
    private static func rejoinedCharacters(_ text: String) -> (processed: [Character], map: [Int]) {
        let original = Array(text)
        var processed: [Character] = []
        var map: [Int] = []
        var i = 0
        while i < original.count {
            if original[i] == "-", let previous = processed.last,
               previous.isLetter || previous.isNumber
            {
                var j = i + 1
                var sawNewline = false
                if j < original.count && (original[j] == "\n" || original[j] == "\r") {
                    sawNewline = true
                    if original[j] == "\r", j + 1 < original.count, original[j + 1] == "\n" {
                        j += 1
                    }
                    j += 1
                    while j < original.count && (original[j] == " " || original[j] == "\t") {
                        j += 1
                    }
                }
                if sawNewline && j < original.count && (original[j].isLetter || original[j].isNumber) {
                    let next = original[j]
                    if next.isLetter && !next.isUppercase {
                        // Soft hyphenation: drop "-\n" entirely.
                        i = j
                        continue
                    }
                    // Compound break: keep the hyphen, drop the line break.
                    processed.append("-")
                    map.append(i)
                    i = j
                    continue
                }
            }
            processed.append(original[i])
            map.append(i)
            i += 1
        }
        return (processed, map)
    }

    private static func splitPieces(processed: [Character], map: [Int]) -> [Piece] {
        var pieces: [Piece] = []
        var i = 0
        while i < processed.count {
            if processed[i].isWhitespace {
                i += 1
                continue
            }
            if isCJKCharacter(processed[i]) {
                pieces.append(Piece(text: String(processed[i]), originalStart: map[i], originalEnd: map[i] + 1))
                i += 1
                continue
            }
            let start = i
            while i < processed.count && !processed[i].isWhitespace && !isCJKCharacter(processed[i]) {
                i += 1
            }
            pieces.append(Piece(
                text: String(processed[start..<i]),
                originalStart: map[start],
                originalEnd: map[i - 1] + 1
            ))
        }
        return pieces
    }

    private static func isSolePunctuation(_ text: String) -> Bool {
        !text.contains(where: { $0.isLetter || $0.isNumber })
    }

    private static func mergingOrphanPunctuation(_ pieces: [Piece]) -> [Piece] {
        var merged: [Piece] = []
        var pendingLead: Piece?
        for piece in pieces {
            if isSolePunctuation(piece.text) {
                if !merged.isEmpty {
                    merged[merged.count - 1].text += piece.text
                    merged[merged.count - 1].originalEnd = piece.originalEnd
                } else if var pending = pendingLead {
                    pending.text += piece.text
                    pending.originalEnd = piece.originalEnd
                    pendingLead = pending
                } else {
                    pendingLead = piece
                }
                continue
            }
            var piece = piece
            if let pending = pendingLead {
                piece.text = pending.text + piece.text
                piece.originalStart = pending.originalStart
                pendingLead = nil
            }
            merged.append(piece)
        }
        if let pending = pendingLead {
            merged.append(pending)
        }
        return merged
    }

    private static func overlapsEmphasis(_ piece: Piece, _ runs: [EmphasisRun], italic: Bool) -> Bool {
        runs.contains { run in
            let flag = italic ? run.isItalic : run.isBold
            let runStart = max(0, run.start)
            let runEnd = max(runStart, run.end)
            guard flag, runEnd > runStart else { return false }
            return max(piece.originalStart, runStart) < min(piece.originalEnd, runEnd)
        }
    }

    static func punctuationClass(for text: String, isLastInParagraph: Bool) -> PunctuationClass {
        if isLastInParagraph { return .paragraphEnd }
        let core = TokenTextClassifier.strippingTrailingClosers(text)
        if core.hasSuffix("…") || core.hasSuffix("...") || core.hasSuffix("..") {
            return .other
        }
        if let last = core.last, last == "!" || last == "?" {
            return .sentenceEnd
        }
        if core.hasSuffix(".") {
            return TokenTextClassifier.isAbbreviationOrInitialism(core) ? .none : .sentenceEnd
        }
        if core.hasSuffix(",") { return .comma }
        if core.hasSuffix(";") || core.hasSuffix(":") { return .semicolonColon }
        if TokenTextClassifier.isURLOrEmail(text) { return .other }
        if core.hasSuffix("—") || core.hasSuffix("–") || core.hasSuffix("--") {
            return .other
        }
        if core.hasSuffix("。") || core.hasSuffix("！") || core.hasSuffix("？") {
            return .sentenceEnd
        }
        if core.hasSuffix("、") || core.hasSuffix("；") || core.hasSuffix("：") {
            return core.hasSuffix("、") ? .comma : .semicolonColon
        }
        return .none
    }

    static func isCJKCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3000...0x303F, // CJK punctuation
                 0x3040...0x30FF, // Hiragana / Katakana
                 0x31F0...0x31FF,
                 0x3400...0x4DBF, // Han ext. A
                 0x4E00...0x9FFF, // Han
                 0xAC00...0xD7A3, // Hangul syllables
                 0xF900...0xFAFF, // Han compatibility
                 0xFF66...0xFF9D:
                return true
            case 0x20000...0x2A6DF: // Han ext. B+
                return true
            default:
                return false
            }
        }
    }
}
