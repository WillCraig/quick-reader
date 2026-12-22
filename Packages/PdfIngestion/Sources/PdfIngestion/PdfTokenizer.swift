import Foundation
import RsvpEngine

/// Paragraph assembly + tokenisation for reflowed PDF text (SPEC §4.2).
/// This is the PDF-flavoured slice of tokenisation: whitespace-delimited
/// tokens with punctuation attached, hyphenated line-breaks rejoined.
/// It deliberately knows nothing about EPUB runs or URLs beyond keeping
/// them in one whitespace-delimited token.
enum PdfTokenizer {

    // MARK: Paragraph breaks

    /// Groups a page's reading-ordered lines into paragraphs.
    /// A break happens when:
    ///  - the vertical gap exceeds 1.6× the page's median line height, or
    ///  - the previous line is short (<55% of median line width) and ends
    ///    with terminal punctuation, or
    ///  - the line jumps back up the page (column change in reading order).
    /// Paragraphs never span pages: a page break is a paragraph break.
    static func paragraphs(from lines: [ExtractedLine]) -> [[ExtractedLine]] {
        guard !lines.isEmpty else { return [] }
        let medianHeight = median(lines.map(\.height)) ?? 12
        let medianWidth = median(lines.map(\.width)) ?? 0

        var result: [[ExtractedLine]] = []
        var current: [ExtractedLine] = []
        for line in lines {
            if let prev = current.last {
                let gap = prev.minY - line.maxY
                let jumpedUp = line.maxY > prev.maxY + 0.5 * medianHeight
                let prevShortTerminal = medianWidth > 0
                    && prev.width < 0.55 * medianWidth
                    && endsWithTerminalPunctuation(prev.text)
                if gap > 1.6 * medianHeight || jumpedUp || prevShortTerminal {
                    result.append(current)
                    current = []
                }
            }
            current.append(line)
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    static func median(_ values: [CGFloat]) -> CGFloat? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) / 2
        }
        return sorted[mid]
    }

    static func endsWithTerminalPunctuation(_ text: String) -> Bool {
        guard let last = coreLastCharacter(of: text) else { return false }
        return ".!?。！？…".contains(last)
    }

    /// Last character after stripping trailing closers/quotes.
    static func coreLastCharacter(of text: String) -> Character? {
        var idx = text.endIndex
        while idx > text.startIndex {
            let prev = text.index(before: idx)
            let ch = text[prev]
            if "\"”’'` )]}>»".contains(ch) {
                idx = prev
            } else {
                return ch
            }
        }
        return nil
    }

    // MARK: Line joining (hyphenation rejoin, SPEC §4.2)

    /// Joins a paragraph's lines into one string, returning the joined
    /// text plus, for each character, the index of the source line it came
    /// from (used to propagate bold/italic/heading per token).
    ///
    /// Hyphen rules: a line ending in `-` (or U+2010/U+2011) after a letter,
    /// with the next line starting with a lowercase letter, is rejoined
    /// with the hyphen dropped ("hyphen-" + "ated" → "hyphenated").
    /// A following capital/digit keeps the hyphen (true compounds).
    /// A soft hyphen (U+00AD) is always dropped and joined directly.
    static func joinedText(forParagraph lines: [ExtractedLine]) -> (text: String, sourceLinePerCharacter: [Int]) {
        var characters: [Character] = []
        var source: [Int] = []
        for (index, line) in lines.enumerated() {
            let lineCharacters = Array(line.text)
            guard index > 0 else {
                characters.append(contentsOf: lineCharacters)
                source.append(contentsOf: repeatElement(index, count: lineCharacters.count))
                continue
            }
            if let lastChar = characters.last {
                let secondLast: Character? = characters.count > 1 ? characters[characters.count - 2] : nil
                let nextFirst = lineCharacters.first
                if lastChar == "\u{00AD}" {
                    characters.removeLast(); source.removeLast()
                    characters.append(contentsOf: lineCharacters)
                    source.append(contentsOf: repeatElement(index, count: lineCharacters.count))
                    continue
                }
                if "-‐‑".contains(lastChar),
                   let secondLast, secondLast.isLetter,
                   let nextFirst {
                    if nextFirst.isLowercase {
                        characters.removeLast(); source.removeLast()
                    }
                    characters.append(contentsOf: lineCharacters)
                    source.append(contentsOf: repeatElement(index, count: lineCharacters.count))
                    continue
                }
            }
            characters.append(" ")
            source.append(index)
            characters.append(contentsOf: lineCharacters)
            source.append(contentsOf: repeatElement(index, count: lineCharacters.count))
        }
        return (String(characters), source)
    }

    // MARK: Punctuation class (SPEC §4.3 pacing signals)

    private static let abbreviations: Set<String> = [
        "dr", "mr", "mrs", "ms", "prof", "sr", "jr", "st", "vs", "etc",
        "e.g", "i.e", "u.s", "u.k", "cf", "fig", "no", "approx", "dept",
        "govt", "inc", "ltd", "al",
    ]

    /// `isParagraphEnd` wins over sentence end: the last token of a
    /// paragraph carries `.paragraphEnd` even if it ends with ".".
    /// Abbreviations ("Dr.", "e.g.", "U.S.") are `.none` so they do not
    /// trigger sentence pauses (SPEC §4.2).
    static func punctuationClass(of token: String, isParagraphEnd: Bool) -> PunctuationClass {
        if isParagraphEnd { return .paragraphEnd }
        guard let last = coreLastCharacter(of: token) else { return .none }
        switch last {
        case ",", "，", "、":
            return .comma
        case ";", ":", "；", "：", "؛":
            return .semicolonColon
        case ".", "!", "?", "。", "！", "？":
            return isAbbreviation(token) ? .none : .sentenceEnd
        default:
            // Any other trailing punctuation (…, em-dash, etc.) is .other;
            // trailing letters/digits are .none.
            if last.isLetter || last.isNumber { return .none }
            return .other
        }
    }

    static func isAbbreviation(_ token: String) -> Bool {
        // Core: token minus trailing closers, lowercased, final "." removed
        // for the set lookup (so "Dr." → "dr", "e.g." → "e.g").
        var core = token
        while let last = core.last, "\"”’'`.)]}>»".contains(last), last != "." {
            core.removeLast()
        }
        while let last = core.last, "\"”’'`".contains(last) {
            core.removeLast()
        }
        var lowered = core.lowercased()
        if lowered.hasSuffix(".") { lowered.removeLast() }
        if abbreviations.contains(lowered) { return true }
        // Initialisms like "U.S." / "P.O.": letters each followed by ".".
        if lowered.count >= 3 {
            let parts = lowered.split(separator: ".", omittingEmptySubsequences: false)
            if parts.allSatisfy({ $0.count == 1 && $0.first?.isLetter == true }), !parts.isEmpty {
                // e.g. "u.s" → ["u","s"]
                return true
            }
        }
        return false
    }
}
