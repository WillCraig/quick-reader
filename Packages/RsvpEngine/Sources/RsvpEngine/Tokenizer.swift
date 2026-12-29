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
        var letterCount = 0
        for character in text {
            guard character.isLetter else { continue }
            letterCount += 1
            if !character.isUppercase { return false }
        }
        return letterCount >= 3
    }

    static func isNumberToken(_ text: String) -> Bool {
        var core = text[...]
        while let first = core.first, currencyOrOpeningPrefix.contains(first) {
            core = core.dropFirst()
        }
        while let last = core.last,
              closingCharacters.contains(last) || ",.;:!?".contains(last)
        {
            core = core.dropLast()
        }
        // A trailing "%" is meaningful; the loop above does not strip it.
        guard !core.isEmpty, core.contains(where: { $0.isNumber }) else { return false }
        // Digits with internal grouping/decimal characters only. "/" and "-"
        // are allowed strictly between two digits (fractions / ranges).
        var index = core.startIndex
        while index < core.endIndex {
            let char = core[index]
            if char.isNumber || char == "," || char == "." || char == "%" {
                index = core.index(after: index)
                continue
            }
            if char == "/" || char == "-" {
                let next = core.index(after: index)
                if index > core.startIndex, next < core.endIndex,
                   core[core.index(before: index)].isNumber, core[next].isNumber
                {
                    index = next
                    continue
                }
            }
            if char == "+", index == core.startIndex {
                index = core.index(after: index)
                continue
            }
            return false
        }
        return true
    }

    /// Top-level domains recognized for bare-domain detection. A real list
    /// is required: without it, a missing-space sentence boundary such as
    /// `end.Start` (or `file.txt`) looks exactly like a domain and wrongly
    /// earns URL pacing. Limitation: bare domains under TLDs absent from
    /// this list are not flagged (they still tokenize as one token; only
    /// the extra URL time is missed), and a run-on whose second word happens
    /// to be a TLD (`arrived.In` → `in`) is still read as a domain.
    static let knownTopLevelDomains: Set<String> = [
        // Generic (pre-2012 + common new gTLDs)
        "com", "org", "net", "edu", "gov", "mil", "int", "info", "biz", "name",
        "pro", "aero", "museum", "coop", "jobs", "mobi", "travel", "tel", "post",
        "io", "co", "me", "tv", "cc", "bz", "ws", "nu", "ag", "am", "fm", "la",
        "sh", "ac", "gg", "je", "im", "gs", "ms", "ly", "to", "vc", "sc", "sx",
        "app", "dev", "xyz", "site", "online", "tech", "blog", "news", "store",
        "shop", "cloud", "digital", "world", "life", "live", "today", "email",
        "chat", "design", "photo", "video", "audio", "games", "fun", "space",
        "earth", "systems", "solutions", "company", "business", "agency",
        // Country codes (common in published text)
        "us", "uk", "de", "fr", "jp", "cn", "au", "ca", "it", "nl", "se", "es",
        "ru", "br", "in", "mx", "za", "kr", "tw", "pl", "be", "at", "ch", "dk",
        "no", "fi", "ie", "nz", "sg", "hk", "tr", "gr", "pt", "il", "ar", "cl",
        "pe", "ve", "cz", "hu", "ro", "bg", "hr", "rs", "sk", "si", "lt", "lv",
        "ee", "is", "lu", "mt", "cy", "id", "my", "th", "vn", "ph", "pk", "bd",
        "lk", "np", "eg", "ng", "ke", "gh", "tz", "ug", "ma", "dz", "tn",
    ]

    static func isURLOrEmail(_ text: String) -> Bool {
        let stripped = trimmingTrailingSentenceMarks(text)
        guard !stripped.isEmpty else { return false }
        if stripped.contains("://") { return true }
        if hasASCIIPrefixIgnoringCase(stripped, "www.") { return true }
        if let at = stripped.firstIndex(of: "@") {
            let after = stripped[stripped.index(after: at)...]
            let before = stripped[..<at]
            if !before.isEmpty && after.contains(".") && !after.contains("/") {
                return true
            }
        }
        // Bare domain ("example.com", "sub.example.co.uk"). The final label
        // must be a known TLD so that run-on sentences with a missing space
        // ("end.Start", "word.Then") and filenames ("file.txt") are not
        // misclassified as domains and given URL pacing.
        if !stripped.contains(where: { $0.isWhitespace }) && stripped.contains(".") {
            return isBareDomain(stripped)
        }
        return false
    }

    /// Trailing sentence marks then closing quotes/brackets, without
    /// allocating a new `String` (#126).
    static func trimmingTrailingSentenceMarks(_ text: String) -> Substring {
        var slice = text[...]
        while let last = slice.last, ",.;:!?".contains(last) {
            slice = slice.dropLast()
        }
        while let last = slice.last, closingCharacters.contains(last) {
            slice = slice.dropLast()
        }
        return slice
    }

    private static func hasASCIIPrefixIgnoringCase(_ text: Substring, _ prefix: String) -> Bool {
        var index = text.startIndex
        for expected in prefix {
            guard index < text.endIndex else { return false }
            let character = text[index]
            if expected == "." {
                guard character == "." else { return false }
            } else {
                let lowered = character.lowercased()
                guard lowered == String(expected) || character == expected else { return false }
            }
            index = text.index(after: index)
        }
        return true
    }

    /// Walks `.`-separated labels in place of `split` + `lowercased` (#126).
    private static func isBareDomain(_ text: Substring) -> Bool {
        var partCount = 0
        var firstPartHasLetter = false
        var lastPart = text[text.startIndex..<text.startIndex]
        var partStart = text.startIndex
        var index = text.startIndex
        while true {
            let atEnd = index == text.endIndex
            if atEnd || text[index] == "." {
                let part = text[partStart..<index]
                guard !part.isEmpty,
                      part.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" })
                else { return false }
                if partCount == 0 {
                    firstPartHasLetter = part.contains(where: { $0.isLetter })
                }
                lastPart = part
                partCount += 1
                if atEnd { break }
                partStart = text.index(after: index)
            }
            if atEnd { break }
            index = text.index(after: index)
        }
        guard partCount >= 2, firstPartHasLetter else { return false }
        return knownTopLevelDomains.contains(lastPart.lowercased())
    }

    /// Lookup key for an abbreviation core: leading opening quotes/brackets
    /// stripped, lowercased (`"etc.` → `etc.`). Trailing closers are assumed
    /// already stripped by the caller.
    static func abbreviationKey(_ core: String) -> String {
        var result = core
        while let first = result.first, openingCharacters.contains(first) {
            result.removeFirst()
        }
        return result.lowercased()
    }

    /// Abbreviations that (almost) never end a sentence because what follows
    /// is their complement — a name, a number, or an example — even when that
    /// complement is capitalized: titles (`Dr. Smith`, `St. Louis`), labels
    /// (`Fig. 3`, `No. 5` in `vs. Jones`), `approx.` before a quantity, and
    /// `e.g.`/`i.e.` introducing an appositive. All other listed
    /// abbreviations (etc., U.S., Inc., …) are contextual: sentence-final
    /// when the next token is capitalized. Limitation: a contextual
    /// abbreviation before a capitalized proper noun mid-sentence
    /// (`the U.S. Army`) is read as sentence-final; that ambiguity is not
    /// resolvable from the token stream alone.
    static let neverSentenceEndingAbbreviations: Set<String> = [
        "dr.", "mr.", "mrs.", "ms.", "prof.", "sr.", "jr.", "st.",
        "vs.", "fig.", "no.", "approx.", "e.g.", "i.e.",
    ]

    /// Whether the next token's first letter (after any opening
    /// quotes/brackets) is uppercase. `nil` (no next token) is not
    /// capitalized here — paragraph-final tokens are handled earlier as
    /// `.paragraphEnd`, a stronger pause than `.sentenceEnd`.
    static func nextTokenStartsCapitalized(_ text: String?) -> Bool {
        guard let text else { return false }
        var rest = text[...]
        while let first = rest.first, openingCharacters.contains(first) {
            rest = rest.dropFirst()
        }
        guard let first = rest.first else { return false }
        return first.isLetter && first.isUppercase
    }

    /// True when an abbreviation/initialism core ends a sentence in context:
    /// it is not a never-ending abbreviation or a single initial (`J.` —
    /// a name initial is followed by a surname, not a new sentence), and
    /// the next token starts capitalized.
    static func isSentenceFinalAbbreviation(core: String, nextTokenText: String?) -> Bool {
        let key = abbreviationKey(core)
        if neverSentenceEndingAbbreviations.contains(key) { return false }
        // Single-letter initial: "J." — never sentence-final on its own.
        var trimmed = core
        while let first = trimmed.first, openingCharacters.contains(first) {
            trimmed.removeFirst()
        }
        if trimmed.count == 2, let first = trimmed.first, first.isLetter, first.isUppercase,
           trimmed.hasSuffix(".")
        {
            return false
        }
        return nextTokenStartsCapitalized(nextTokenText)
    }

    /// Abbreviation test on a token core that already has trailing closing
    /// quotes/brackets stripped (e.g. `Dr.` in `"Dr."` → `Dr.`).
    static func isAbbreviationOrInitialism(_ core: String) -> Bool {
        if Tokenizer.sentenceAbbreviations.contains(abbreviationKey(core)) {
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
/// - Hyphenated line-breaks are rejoined before splitting (ASCII `-`,
///   soft hyphen U+00AD — always dropped — and Unicode hyphen U+2010):
///   a hyphen at a line break followed by an uppercase letter or digit
///   is kept (`New-\nYork` → `New-York`). Before a lowercase letter the break is
///   either soft hyphenation (hyphen dropped: `examina-\ntion` →
///   `examination`) or a compound split at its hyphen (hyphen kept:
///   `twenty-\none` → `twenty-one`); `shouldKeepHyphenAtSoftBreak` decides
///   using small built-in word lists (see its documentation for limits).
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
///   Abbreviations are contextual: a sentence-final abbreviation before a
///   capitalized next token (`...and so on, etc. She left.`) is
///   `.sentenceEnd`, while never-ending abbreviations (`Dr. Smith`) and
///   lowercase continuations (`etc. right now`) stay `.none` — see
///   `TokenTextClassifier.isSentenceFinalAbbreviation`. Bare domains count
///   as URLs only with a known TLD, so a missing-space boundary
///   (`end.Start`) is not given URL pacing.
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
    /// common extensions, including PdfIngestion's former private list
    /// (`cf.`, `govt.`) — this set is the single shared list (#136).
    /// Stored lowercased, with trailing period.
    public static let sentenceAbbreviations: Set<String> = [
        "dr.", "mr.", "mrs.", "ms.", "e.g.", "i.e.", "etc.", "u.s.", "u.k.",
        "vs.", "st.", "approx.",
        "prof.", "sr.", "jr.", "inc.", "ltd.", "corp.", "dept.", "est.",
        "fig.", "no.", "al.", "cf.", "govt.",
        "jan.", "feb.", "mar.", "apr.", "jun.", "jul.", "aug.", "sept.",
        "sep.", "oct.", "nov.", "dec.",
    ]

    // MARK: - Soft-hyphen rejoin word lists

    /// Lowercased hyphenated compounds recognized at a line break
    /// (`left-right`, where each side is the letter run adjacent to the
    /// break; for longer compounds only the two runs touching the break
    /// are matched, e.g. `mother-\nin-law` matches via the both-fragments
    /// rule below, not this list).
    static let knownHyphenatedCompounds: Set<String> = [
        "twenty-one", "twenty-two", "twenty-three", "twenty-four", "twenty-five",
        "twenty-six", "twenty-seven", "twenty-eight", "twenty-nine",
        "thirty-one", "thirty-two", "thirty-three", "thirty-four", "thirty-five",
        "thirty-six", "thirty-seven", "thirty-eight", "thirty-nine",
        "forty-one", "forty-two", "forty-three", "forty-four", "forty-five",
        "forty-six", "forty-seven", "forty-eight", "forty-nine",
        "fifty-one", "fifty-two", "fifty-three", "fifty-four", "fifty-five",
        "fifty-six", "fifty-seven", "fifty-eight", "fifty-nine",
        "sixty-one", "sixty-two", "sixty-three", "sixty-four", "sixty-five",
        "sixty-six", "sixty-seven", "sixty-eight", "sixty-nine",
        "seventy-one", "seventy-two", "seventy-three", "seventy-four",
        "seventy-five", "seventy-six", "seventy-seven", "seventy-eight",
        "seventy-nine", "eighty-one", "eighty-two", "eighty-three",
        "eighty-four", "eighty-five", "eighty-six", "eighty-seven",
        "eighty-eight", "eighty-nine", "ninety-one", "ninety-two",
        "ninety-three", "ninety-four", "ninety-five", "ninety-six",
        "ninety-seven", "ninety-eight", "ninety-nine",
        "well-known", "well-being", "long-term", "short-term", "high-quality",
        "full-time", "part-time", "follow-up", "built-in", "check-in",
        "first-class", "second-hand", "third-party", "high-school",
        "middle-school", "trade-off", "e-mail", "x-ray", "t-shirt",
        "co-operate", "re-enter", "hard-working", "up-to", "state-of",
        "mother-in", "father-in", "sister-in", "brother-in",
    ]

    /// Single words commonly split by soft hyphenation whose two fragments
    /// are both complete words (`some-\nthing`, `with-\nout`). Membership
    /// takes precedence over the both-fragments-complete rule: the rejoined
    /// form is a known single word, so the hyphen is dropped.
    static let knownMergedWords: Set<String> = [
        "something", "someone", "somebody", "sometime", "sometimes",
        "somewhere", "anything", "anyone", "anybody", "anywhere",
        "everything", "everyone", "everybody", "everywhere", "whatever",
        "whenever", "wherever", "however", "without", "within", "into",
        "upon", "onto", "among", "become", "understand", "undertake",
        "overtake", "overflow", "underground", "background", "backbone",
        "overnight", "afternoon", "example", "examination", "information",
        "education", "development", "government", "important", "different",
        "available", "following", "including", "regarding",
    ]

    /// Common complete words used by the both-fragments-complete heuristic:
    /// if both letter runs touching a lowercase line-break hyphen are in
    /// this set (and the rejoined/other lists did not decide), the break is
    /// treated as a compound split and the hyphen is kept. Deliberately
    /// small — no full dictionary is available in this package, so rare
    /// compounds outside the lists follow this heuristic and may err
    /// either way (documented limitation).
    static let commonCompleteWords: Set<String> = [
        "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen",
        "seventeen", "eighteen", "nineteen", "twenty", "thirty", "forty",
        "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand",
        "well", "known", "being", "full", "time", "part", "long", "short",
        "term", "high", "low", "quality", "mother", "father", "sister",
        "brother", "son", "daughter", "in", "law", "state", "art", "of", "up",
        "to", "out", "back", "ground", "over", "under", "thing", "some",
        "with", "be", "come", "after", "noon", "good", "first", "class",
        "second", "hand", "third", "party", "middle", "school", "built",
        "follow", "check", "hard", "work", "working", "trade", "off",
        "run", "exam",
    ]

    /// Decides whether a `-\n` before a lowercase letter is a compound
    /// split (keep hyphen) or soft hyphenation (drop it). Priority:
    /// known merged single word → drop; known hyphenated compound → keep;
    /// single-letter left fragment (`e-\nmail`) → keep; both fragments are
    /// common complete words → keep; otherwise drop. The lists above are
    /// small by necessity (no dictionary in-package): an unlisted compound
    /// whose fragments are not both common words will be merged, and an
    /// unlisted merged word whose fragments are both common words (and
    /// absent from `knownMergedWords`) will be kept hyphenated.
    static func shouldKeepHyphenAtSoftBreak(leftFragment: String, rightFragment: String) -> Bool {
        let left = leftFragment.lowercased()
        let right = rightFragment.lowercased()
        guard !left.isEmpty, !right.isEmpty else { return false }
        if knownMergedWords.contains(left + right) { return false }
        if knownHyphenatedCompounds.contains("\(left)-\(right)") { return true }
        if left.count == 1 { return true }
        // A digit-bearing left fragment (`24-` in `24-hour`) is a numeric
        // modifier compound, not soft hyphenation of a letter word: a
        // broken letter word does not end in a digit run like this (#135).
        if left.contains(where: { $0.isNumber }) { return true }
        return commonCompleteWords.contains(left) && commonCompleteWords.contains(right)
    }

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
        // CRLF first, then lone CR (classic Mac line endings), so a
        // `\r\r` blank line is a paragraph break like `\n\n` (#135).
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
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

        var sweep = EmphasisSweep(runs: paragraph.emphasisRuns)
        var tokens: [Token] = []
        tokens.reserveCapacity(merged.count)
        for (index, piece) in merged.enumerated() {
            let isLast = index == merged.count - 1
            let emphasis = sweep.flags(overlapping: piece)
            tokens.append(Token(
                text: piece.text,
                chapterIndex: chapterIndex,
                tokenIndex: startingTokenIndex + index,
                characterOffset: paragraphStartOffset + piece.originalStart,
                isParagraphStart: index == 0,
                isHeading: paragraph.isHeading,
                isItalic: emphasis.isItalic,
                isBold: emphasis.isBold,
                punctuationClass: punctuationClass(
                    for: piece.text,
                    isLastInParagraph: isLast,
                    nextTokenText: index + 1 < merged.count ? merged[index + 1].text : nil
                )
            ))
        }
        return tokens
    }

    /// Returns the rejoined characters plus, for each processed character,
    /// its index in the original string.
    private static func rejoinedCharacters(_ text: String) -> (processed: [Character], map: [Int]) {
        let original = Array(text)
        var processed: [Character] = []
        var map: [Int] = []
        var i = 0
        while i < original.count {
            // Line-break hyphens (#135): ASCII `-`, soft hyphen (U+00AD,
            // invisible discretionary hyphenation), and Unicode hyphens
            // (U+2010 / U+2011, as PdfTokenizer already treats them).
            let hyphenCharacter = original[i]
            let isSoftHyphen = hyphenCharacter == "\u{00AD}"
            let isLineBreakHyphen = hyphenCharacter == "-" || isSoftHyphen
                || hyphenCharacter == "\u{2010}" || hyphenCharacter == "\u{2011}"
            if isLineBreakHyphen, let previous = processed.last,
               previous.isLetter || previous.isNumber
            {
                var j = i + 1
                var sawNewline = false
                // `Array(text)` grapheme-clusters CRLF into ONE Character
                // (`"\r\n"`), so all three spellings must be recognised.
                if j < original.count && (original[j] == "\n" || original[j] == "\r" || original[j] == "\r\n") {
                    sawNewline = true
                    if original[j] == "\r", j + 1 < original.count, original[j + 1] == "\n" {
                        j += 1
                    }
                    j += 1
                    while j < original.count && (original[j] == " " || original[j] == "\t") {
                        j += 1
                    }
                }
                if isSoftHyphen && !sawNewline,
                   j < original.count && (original[j].isLetter || original[j].isNumber)
                {
                    // Inline soft hyphen between alphanumerics: invisible
                    // discretionary break, drop it and join the fragments.
                    i = j
                    continue
                }
                if sawNewline && j < original.count && (original[j].isLetter || original[j].isNumber) {
                    if isSoftHyphen {
                        // Soft hyphenation: always join without a hyphen
                        // (`exam\u{00AD}\nple` → `example`).
                        i = j
                        continue
                    }
                    let next = original[j]
                    if next.isLetter && !next.isUppercase {
                        // Lowercase continuation: soft hyphenation (drop
                        // "-\n", `examina-\ntion` → `examination`) or a
                        // compound split at its hyphen (keep the hyphen,
                        // `twenty-\none` → `twenty-one`). Decide from the
                        // alphanumeric runs touching the break — digits
                        // included, so `24-\nhour` reads as the compound
                        // `24-hour`, not `24hour` (#135).
                        var leftStart = processed.count
                        while leftStart > 0
                            && (processed[leftStart - 1].isLetter || processed[leftStart - 1].isNumber)
                        {
                            leftStart -= 1
                        }
                        let leftFragment = String(Array(processed[leftStart...]))
                        var rightEnd = j
                        while rightEnd < original.count
                            && (original[rightEnd].isLetter || original[rightEnd].isNumber)
                        {
                            rightEnd += 1
                        }
                        let rightFragment = String(original[j..<rightEnd])
                        if shouldKeepHyphenAtSoftBreak(leftFragment: leftFragment, rightFragment: rightFragment) {
                            processed.append(hyphenCharacter)
                            map.append(i)
                        }
                        i = j
                        continue
                    }
                    // Compound break: keep the hyphen, drop the line break.
                    processed.append(hyphenCharacter)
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

    /// Linear sweep over emphasis runs sorted by start. Tokens arrive in
    /// document order, so each paragraph is O(tokens + runs) rather than
    /// O(tokens × runs) (#126). Overlap matches the former per-token scan:
    /// a run marks a piece when the half-open ranges intersect.
    private struct EmphasisSweep {
        private struct Run {
            var start: Int
            var end: Int
            var isItalic: Bool
            var isBold: Bool
        }

        private let runs: [Run]
        private var firstLive = 0
        private var previousStart = Int.min

        init(runs: [EmphasisRun]) {
            self.runs = runs.compactMap { run in
                let start = max(0, run.start)
                let end = max(start, run.end)
                guard end > start, run.isItalic || run.isBold else { return nil }
                return Run(start: start, end: end, isItalic: run.isItalic, isBold: run.isBold)
            }
            .sorted { lhs, rhs in
                if lhs.start != rhs.start { return lhs.start < rhs.start }
                return lhs.end < rhs.end
            }
        }

        mutating func flags(overlapping piece: Piece) -> (isItalic: Bool, isBold: Bool) {
            if piece.originalStart < previousStart {
                firstLive = 0
            }
            previousStart = piece.originalStart
            while firstLive < runs.count && runs[firstLive].end <= piece.originalStart {
                firstLive += 1
            }
            var isItalic = false
            var isBold = false
            var index = firstLive
            while index < runs.count && runs[index].start < piece.originalEnd {
                let run = runs[index]
                if run.end > piece.originalStart {
                    if run.isItalic { isItalic = true }
                    if run.isBold { isBold = true }
                    if isItalic && isBold { break }
                }
                index += 1
            }
            return (isItalic, isBold)
        }
    }

    /// Shared punctuation classifier (public so PdfIngestion can delegate
    /// to this single implementation instead of keeping a drifting copy
    /// — #136). Sentence-final abbreviations are contextual: pass
    /// `nextTokenText` so `etc.` before a capitalized token is
    /// `.sentenceEnd` in every ingestion stream.
    public static func punctuationClass(for text: String, isLastInParagraph: Bool, nextTokenText: String? = nil) -> PunctuationClass {
        // Paragraph-final supersedes everything, including the abbreviation
        // rule below: a sentence-final abbreviation at a paragraph break
        // (e.g. trailing "etc.") already gets the stronger 2.5× + blank-beat
        // paragraph pause rather than a plain sentence pause.
        if isLastInParagraph { return .paragraphEnd }
        let core = TokenTextClassifier.strippingTrailingClosers(text)
        if core.hasSuffix("…") || core.hasSuffix("...") || core.hasSuffix("..") {
            return .other
        }
        if let last = core.last, last == "!" || last == "?" {
            return .sentenceEnd
        }
        if core.hasSuffix(".") {
            if TokenTextClassifier.isAbbreviationOrInitialism(core) {
                // Contextual: sentence-final abbreviations ("...and so on,
                // etc. She left.") keep their sentence pause when the next
                // token is capitalized; titles/labels and lowercase
                // continuations ("etc. right now") do not.
                return TokenTextClassifier.isSentenceFinalAbbreviation(core: core, nextTokenText: nextTokenText)
                    ? .sentenceEnd
                    : .none
            }
            return .sentenceEnd
        }
        // `，` (full-width comma, U+FF0C) earns the same comma pause (#135);
        // `؛` (Arabic semicolon) matches the class PdfIngestion used (#136).
        if core.hasSuffix(",") || core.hasSuffix("，") { return .comma }
        if core.hasSuffix(";") || core.hasSuffix(":") || core.hasSuffix("؛") { return .semicolonColon }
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
