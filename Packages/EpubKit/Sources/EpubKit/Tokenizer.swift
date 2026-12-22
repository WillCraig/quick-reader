import Foundation
import RsvpEngine

/// One character of flattened chapter text plus the styles inherited from
/// its inline ancestors (SPEC §4.2: italics/bold preserved, publisher CSS
/// otherwise discarded).
struct StyledCharacter {
    var character: Character
    var isItalic: Bool
    var isBold: Bool
    var isHeading: Bool
    var isParagraphStart: Bool
}

/// Turns a flattened styled-character stream into the canonical token
/// stream (SPEC §4.2, simplified):
///
/// * whitespace tokenisation — numbers with commas/decimals (`1,000.50`),
///   URLs, e-mails and hyphenated compounds are single tokens because
///   they contain no whitespace;
/// * hyphenated line breaks rejoined (`exam-\nple` → `example`);
/// * pure-punctuation tokens (a free-standing `—`, `...`, `"`) are merged
///   into the preceding token, never orphaned — a leading orphan is
///   prepended to the following token instead;
/// * abbreviations/initials (Dr., e.g., U.S., J.) get punctuation class
///   `.none` so they never trigger a sentence pause (§4.2/§4.3);
/// * the last non-heading token of a paragraph is `.paragraphEnd`.
enum ChapterTokenizer {
    /// Abbreviations whose trailing full stop is not a sentence end.
    /// Compared lower-cased, final dot already removed.
    static let abbreviations: Set<String> = [
        "dr", "mr", "mrs", "ms", "prof", "sr", "jr", "st", "vs",
        "etc", "e.g", "i.e", "u.s", "u.k", "u.s.a", "a.m", "p.m",
        "fig", "figs", "no", "nos", "approx", "dept", "est", "inc",
        "ltd", "corp", "al", "ca", "jan", "feb", "mar", "apr", "jun",
        "jul", "aug", "sep", "sept", "oct", "nov", "dec",
    ]

    /// Characters stripped from the end of a token before its terminating
    /// punctuation is judged (closing quotes/brackets belong to the word).
    static let trailingClosers: Set<Character> = ["\"", "'", "”", "’", ")", "]", "}", "»", "›"]

    static func punctuationClass(of rawText: String) -> PunctuationClass {
        var core = rawText
        while let last = core.last, trailingClosers.contains(last) {
            core.removeLast()
        }
        guard let last = core.last else { return .other }

        // Ellipsis reads as a sentence-scale pause.
        if last == "…" || core.hasSuffix("...") || core.hasSuffix("..") {
            return .sentenceEnd
        }

        // URLs/e-mails are single tokens (§4.2) and never sentence ends.
        let lowered = core.lowercased()
        if lowered.contains("://") || lowered.hasPrefix("www.") || (lowered.contains("@") && lowered.contains(".")) {
            return .other
        }

        switch last {
        case ",", "，":
            return .comma
        case ";", ":", "；", "：":
            return .semicolonColon
        case ".", "!", "?", "！", "？", "。":
            if last == "." && isAbbreviation(core) { return .none }
            return .sentenceEnd
        case "-", "—", "–", "/":
            return .other
        default:
            return .none
        }
    }

    /// True when `core` (closers already stripped, ending in `.`) is a
    /// known abbreviation or a run of single-letter initials like `J.R.R.`.
    static func isAbbreviation(_ core: String) -> Bool {
        guard core.hasSuffix(".") else { return false }
        let stem = String(core.dropLast()).lowercased()
        guard !stem.isEmpty else { return false }
        if abbreviations.contains(stem) { return true }
        // Initials: every dot-separated component is a single letter.
        let parts = stem.split(separator: ".", omittingEmptySubsequences: false)
        return parts.allSatisfy { $0.count == 1 && $0.first?.isLetter == true }
    }

    /// Builds final tokens + reconstructed plain text from flattened
    /// characters. `chapterIndex` is the provisional (spine-order) index;
    /// the parser remaps it once empty chapters are dropped.
    static func makeTokens(from input: [StyledCharacter], chapterIndex: Int) -> (tokens: [Token], text: String) {
        let characters = rejoinHyphenatedLineBreaks(input)

        // Whitespace groups.
        struct Group {
            var text: String
            var isParagraphStart: Bool
            var isHeading: Bool
            var isItalic: Bool
            var isBold: Bool
        }
        var groups: [Group] = []
        var current: [StyledCharacter] = []
        func flush() {
            guard let first = current.first else { return }
            groups.append(Group(
                text: String(current.map(\.character)),
                isParagraphStart: current.contains(where: \.isParagraphStart),
                isHeading: first.isHeading,
                isItalic: first.isItalic,
                isBold: first.isBold))
            current.removeAll(keepingCapacity: true)
        }
        for styled in characters {
            if styled.character.isWhitespace {
                flush()
            } else {
                current.append(styled)
            }
        }
        flush()

        // Merge orphan punctuation into its neighbour (§4.2).
        var merged: [Group] = []
        var leadingOrphans = ""
        for group in groups {
            let isOrphan = !group.text.contains(where: { $0.isLetter || $0.isNumber })
            if isOrphan {
                if let lastIndex = merged.indices.last {
                    merged[lastIndex].text += group.text
                } else {
                    leadingOrphans += group.text
                }
                continue
            }
            var group = group
            if !leadingOrphans.isEmpty {
                group.text = leadingOrphans + group.text
                leadingOrphans = ""
            }
            merged.append(group)
        }
        if !leadingOrphans.isEmpty {
            // Chapter consisted solely of punctuation: keep one token so
            // offsets stay well-defined rather than dropping the text.
            merged.append(Group(
                text: leadingOrphans, isParagraphStart: true,
                isHeading: false, isItalic: false, isBold: false))
        }

        var tokens: [Token] = []
        tokens.reserveCapacity(merged.count)
        for (index, group) in merged.enumerated() {
            var punctuation = punctuationClass(of: group.text)
            let isLastInParagraph = index == merged.count - 1 || merged[index + 1].isParagraphStart
            if isLastInParagraph && !group.isHeading {
                punctuation = .paragraphEnd
            }
            tokens.append(Token(
                text: group.text,
                chapterIndex: chapterIndex,
                tokenIndex: index,
                characterOffset: 0,
                isParagraphStart: group.isParagraphStart,
                isHeading: group.isHeading,
                isItalic: group.isItalic,
                isBold: group.isBold,
                punctuationClass: punctuation))
        }

        // Reconstructed plain text + offsets (§4.2 "character offset in
        // chapter source"): space-joined, paragraph breaks as "\n\n".
        // The offset is tracked incrementally — `text.count` per token
        // would be O(chapter²) on long chapters.
        var text = ""
        var offset = 0
        for index in tokens.indices {
            if index > 0 {
                let separator = tokens[index].isParagraphStart ? "\n\n" : " "
                text += separator
                offset += separator.count
            }
            tokens[index].characterOffset = offset
            text += tokens[index].text
            offset += tokens[index].text.count
        }
        return (tokens, text)
    }

    /// `exam-` + whitespace + lowercase letter is a line-break hyphen:
    /// drop the hyphen and the whitespace so the fragments rejoin.
    static func rejoinHyphenatedLineBreaks(_ input: [StyledCharacter]) -> [StyledCharacter] {
        var output: [StyledCharacter] = []
        output.reserveCapacity(input.count)
        var index = 0
        while index < input.count {
            let styled = input[index]
            if styled.character == "-",
               let previous = output.last,
               previous.character.isLetter || previous.character.isNumber {
                var lookahead = index + 1
                var sawWhitespace = false
                while lookahead < input.count && input[lookahead].character.isWhitespace {
                    sawWhitespace = true
                    lookahead += 1
                }
                if sawWhitespace, lookahead < input.count {
                    let next = input[lookahead].character
                    if next.isLetter && next.isLowercase {
                        // Skip hyphen + whitespace; the letter at
                        // `lookahead` is emitted on the next iteration.
                        index = lookahead
                        continue
                    }
                }
            }
            output.append(styled)
            index += 1
        }
        return output
    }

    /// Tokens started so far in a partially built character stream — the
    /// insertion-point index used for footnote anchors and table refs.
    static func startedTokenCount(_ characters: [StyledCharacter]) -> Int {
        var count = 0
        var inToken = false
        for styled in characters {
            if styled.character.isWhitespace {
                inToken = false
            } else if !inToken {
                count += 1
                inToken = true
            }
        }
        return count
    }
}
