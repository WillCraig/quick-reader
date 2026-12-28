import Foundation
import RsvpEngine

/// Paragraph assembly + tokenisation for reflowed PDF text (SPEC §4.2).
/// This is the PDF-flavoured slice of tokenisation: whitespace-delimited
/// tokens with punctuation attached, hyphenated line-breaks rejoined.
/// Punctuation pacing is NOT reimplemented here: it delegates to
/// RsvpEngine's shared classifier (#136), so PDF and EPUB streams pace
/// identically.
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
    /// from (used to propagate bold/italic/heading per token) and its
    /// offset in the *original* paragraph text (the lines joined with
    /// "\n"), plus that original text's total length.
    ///
    /// Hyphen rules: a line ending in `-` (or U+2010/U+2011) after a letter,
    /// with the next line starting with a lowercase letter, is rejoined
    /// with the hyphen dropped ("hyphen-" + "ated" → "hyphenated").
    /// A following capital/digit keeps the hyphen (true compounds).
    /// A soft hyphen (U+00AD) is always dropped and joined directly.
    ///
    /// The original-offset map is the PDF counterpart of RsvpEngine's
    /// `rejoinedCharacters` map (#137): a token's `characterOffset` must
    /// point into the original text even after a rejoined word, so a
    /// dropped hyphen and its line break still count there.
    static func joinedText(forParagraph lines: [ExtractedLine]) -> (text: String, sourceLinePerCharacter: [Int], originalOffsetPerCharacter: [Int], originalLength: Int) {
        var characters: [Character] = []
        var source: [Int] = []
        var originalOffsets: [Int] = []
        // Cursor into the original paragraph text (lines joined "\n"):
        // the offset the next original character will occupy.
        var originalCursor = 0
        func appendLine(_ lineCharacters: [Character], lineIndex: Int) {
            characters.append(contentsOf: lineCharacters)
            source.append(contentsOf: repeatElement(lineIndex, count: lineCharacters.count))
            originalOffsets.append(contentsOf: originalCursor..<(originalCursor + lineCharacters.count))
            originalCursor += lineCharacters.count
        }
        for (index, line) in lines.enumerated() {
            let lineCharacters = Array(line.text)
            guard index > 0 else {
                appendLine(lineCharacters, lineIndex: index)
                continue
            }
            if let lastChar = characters.last {
                let secondLast: Character? = characters.count > 1 ? characters[characters.count - 2] : nil
                let nextFirst = lineCharacters.first
                if lastChar == "\u{00AD}" {
                    characters.removeLast(); source.removeLast(); originalOffsets.removeLast()
                    originalCursor += 1 // skip the original "\n" at the break
                    appendLine(lineCharacters, lineIndex: index)
                    continue
                }
                if "-‐‑".contains(lastChar),
                   let secondLast, secondLast.isLetter,
                   let nextFirst {
                    if nextFirst.isLowercase {
                        characters.removeLast(); source.removeLast(); originalOffsets.removeLast()
                    }
                    originalCursor += 1 // skip the original "\n" at the break
                    appendLine(lineCharacters, lineIndex: index)
                    continue
                }
            }
            characters.append(" ")
            source.append(index)
            originalOffsets.append(originalCursor)
            originalCursor += 1 // the separator stands in for the original "\n"
            appendLine(lineCharacters, lineIndex: index)
        }
        return (String(characters), source, originalOffsets, originalCursor)
    }

    // MARK: Punctuation class (SPEC §4.3 pacing signals)

    /// Punctuation classification delegates to RsvpEngine's shared
    /// classifier (#136): PdfIngestion already depends on RsvpEngine
    /// (see Package.swift), so there is one closer set, one abbreviation
    /// list, and one sentence-end rule for PDF and EPUB streams. The
    /// former private copies had already diverged — PDF always classed
    /// `etc.` as `.none`, RsvpEngine classes sentence-final `etc.`
    /// (before a capitalized next token) as `.sentenceEnd`.
    ///
    /// `isParagraphEnd` wins over sentence end in the shared classifier:
    /// the last token of a paragraph carries `.paragraphEnd` even if it
    /// ends with ".". Abbreviations ("Dr.", "e.g.", "U.S.") are `.none`
    /// unless sentence-final in context (next token capitalized).
    ///
    /// - Parameter nextTokenText: next token in the stream, when known,
    ///   for contextual abbreviation handling. Defaults to `nil` so
    ///   existing call sites (`PdfIngestor`) keep compiling unchanged;
    ///   with no next token a contextual abbreviation such as `etc.`
    ///   stays `.none`, matching the old 2-argument behaviour.
    static func punctuationClass(
        of token: String,
        isParagraphEnd: Bool,
        nextTokenText: String? = nil
    ) -> PunctuationClass {
        Tokenizer.punctuationClass(
            for: token,
            isLastInParagraph: isParagraphEnd,
            nextTokenText: nextTokenText)
    }

    /// Compatibility shim kept for internal callers/tests: whether
    /// `token` (closers aside, ending in ".") is a known abbreviation
    /// or initialism. Now answered by the shared classifier — with no
    /// next token, a contextual abbreviation classes as `.none` while
    /// an ordinary sentence-final word classes as `.sentenceEnd`.
    static func isAbbreviation(_ token: String) -> Bool {
        var core = token
        while let last = core.last, "\"”’'`.)]}>» ›".contains(last), last != "." {
            core.removeLast()
        }
        guard core.hasSuffix(".") else { return false }
        return punctuationClass(of: core, isParagraphEnd: false) == .none
    }
}
