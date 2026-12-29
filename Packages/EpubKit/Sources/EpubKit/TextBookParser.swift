import Foundation
import RsvpEngine

/// Plain-language errors for the text-format parsers (SPEC §12), in the
/// same shape as ``EpubError``: every case names the file and `message`
/// is safe to show verbatim.
public enum TextBookError: Error, Equatable, Sendable {
    case emptyFile(file: String)
    case noReadableText(file: String)
    /// The file the parser was asked to read could not be opened.
    /// Mirrors ``EpubError/unreadableFile(path:detail:)`` so URL-based
    /// text imports fail with the error type their callers already
    /// catch (#134) instead of leaking an EPUB error type.
    case unreadableFile(path: String, detail: String)

    public var message: String {
        switch self {
        case .emptyFile(let file):
            return "\(file) is empty, so it cannot be opened as a book."
        case .noReadableText(let file):
            return "No readable text could be found in \(file). The file may be damaged or not a text book."
        case .unreadableFile(let path, let detail):
            return "\(path) could not be read: \(detail)"
        }
    }
}

extension TextBookError: LocalizedError {
    public var errorDescription: String? { message }
}

/// The non-EPUB/PDF source formats (SPEC §7.3, v1.1: TXT, Markdown, HTML).
public enum TextBookFormat: String, Sendable, Equatable, CaseIterable {
    case txt
    case markdown
    case html

    /// Canonical source-file extension for `format` (`markdown` keeps
    /// whichever spelling the file arrived with — see ``fromExtension(_:)``).
    public var canonicalExtension: String { rawValue }

    /// Maps a filename extension to a format, or nil when the extension
    /// does not name a text format (`md` and `markdown` both mean
    /// Markdown; `htm` and `html` both mean HTML).
    public static func fromExtension(_ ext: String) -> TextBookFormat? {
        switch ext.lowercased() {
        case "txt": return .txt
        case "md", "markdown": return .markdown
        case "html", "htm": return .html
        default: return nil
        }
    }
}

/// TXT / Markdown / HTML ingestion (SPEC §7.3, §13 fixtures 1 and 3).
///
/// All three formats produce the same ``EpubBook`` shape as the EPUB
/// parser — chapters of §4.2 tokens built by the existing
/// ``ChapterTokenizer`` — so the app's import pipeline treats them
/// identically. This file is additive: the EPUB parser is untouched.
///
/// * **TXT** — decoded (UTF-8, UTF-16 via BOM/BOM-less heuristic, then
///   a detected legacy-encoding fallback — GBK, Shift-JIS, KOI8-R,
///   Windows-1252, … — reported as a book warning when guessed, #134);
///   Project Gutenberg header/footer
///   stripped between the `START/END OF THE PROJECT GUTENBERG` markers
///   (the header's `Title:`/`Author:` lines become metadata); hard
///   line breaks rejoined into paragraphs (blank line = paragraph
///   break, single newline = space, runs of short lines = verse);
///   chapters split on `Chapter X` / `Part X` / standalone-word /
///   ALL-CAPS-short-line headings, with a single-chapter fallback.
/// * **Markdown** — ATX (and setext) headings: level 1–2 start
///   chapters, deeper headings stay in-chapter heading blocks (when a
///   document has no level 1–2 headings, its shallowest level starts
///   chapters); lists, blockquotes and continuation lines become
///   paragraph text; links reduce to their link text; emphasis/code
///   markers are stripped (the words stay, unstyled); pipe tables are
///   recorded as ``TableRef`` markers (excluded from the token
///   stream, like EPUB tables); fenced code becomes a code verse
///   block. Horizontal rules are paragraph breaks with no text.
/// * **HTML** — a tolerant tag scanner (loose HTML need not be
///   well-formed XML): `p/div/section/li/...` blocks, `h1–h6`
///   headings (h1/h2 start chapters, with the same shallowest-level
///   fallback as Markdown), `pre` preserved as code verse blocks,
///   tables recorded as ``TableRef`` markers, entities decoded,
///   `script/style/head/nav/...` subtrees skipped. Hard breaks
///   follow the §13 Vinge fixture rule: a single `<br>` joins lines
///   with a space, a double `<br><br>` is a paragraph break. Title
///   comes from `<title>`, else the first `h1`; `<img>` contributes a
///   word boundary only (alt text is not tokenised, as in EPUB).
public enum TextBookParser {

    // MARK: - Entry points

    /// Parses `data` as the given format.
    public static func parse(data: Data, format: TextBookFormat, fileName: String = "book.txt") throws -> EpubBook {
        guard !data.isEmpty else { throw TextBookError.emptyFile(file: fileName) }
        let decoded = decodeData(data)
        let book: EpubBook
        switch format {
        case .txt: book = try parseText(decoded.text, fileName: fileName)
        case .markdown: book = try parseMarkdown(decoded.text, fileName: fileName)
        case .html: book = try parseHTML(decoded.text, fileName: fileName)
        }
        return withEncodingWarning(book, decoded: decoded, fileName: fileName)
    }

    /// Appends a plain-language warning when decoding had to guess a
    /// legacy encoding (#134) instead of silently mojibaking the text
    /// through a Windows-1252 fallback.
    static func withEncodingWarning(_ book: EpubBook, decoded: DecodedData, fileName: String) -> EpubBook {
        guard let encodingName = decoded.guessedEncodingName else { return book }
        var book = book
        book.warnings.append(
            "\(fileName) appears to use the \(encodingName) character encoding, "
                + "which was guessed because the file is not UTF-8 or UTF-16. "
                + "Some characters may appear garbled.")
        return book
    }

    /// Parses by filename extension, falling back to content sniffing
    /// (``sniffFormat(data:)``) for missing/foreign extensions.
    public static func parse(data: Data, fileName: String) throws -> EpubBook {
        guard !data.isEmpty else { throw TextBookError.emptyFile(file: fileName) }
        let ext = (fileName as NSString).pathExtension
        if let format = TextBookFormat.fromExtension(ext) {
            return try parse(data: data, format: format, fileName: fileName)
        }
        guard let format = sniffFormat(data: data) else {
            throw TextBookError.noReadableText(file: fileName)
        }
        return try parse(data: data, format: format, fileName: fileName)
    }

    /// Decodes text from `url` (UTF-8 / UTF-16 / detected legacy
    /// encoding fallback, see ``decodeText(_:)``) and parses it as
    /// `format`. Read failures throw ``TextBookError/unreadableFile``
    /// (#134) — the type callers of this parser already catch.
    public static func parse(url: URL, format: TextBookFormat) throws -> EpubBook {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw TextBookError.unreadableFile(path: url.path, detail: error.localizedDescription)
        }
        return try parse(data: data, format: format,
                         fileName: url.lastPathComponent.isEmpty ? "book.txt" : url.lastPathComponent)
    }

    /// Content sniff for extension-less/foreign-extension files:
    /// HTML when the text opens with an HTML prologue/tag, Markdown
    /// when an ATX heading appears near the top, otherwise TXT when
    /// the bytes decode to mostly-printable text, else nil.
    public static func sniffFormat(data: Data) -> TextBookFormat? {
        guard !data.isEmpty else { return nil }
        let text = decodeText(data)
        let trimmed = text.drop(while: { $0.isWhitespace || $0 == "\u{FEFF}" })
        guard !trimmed.isEmpty else { return nil }

        // Mostly-printable gate: binary data (images, zips that were
        // not caught earlier) must not be read as a text book.
        var controlCount = 0
        var checked = 0
        for scalar in text.unicodeScalars {
            if scalar.value == 0 { return nil }
            checked += 1
            if checked > 8192 { break }
            if scalar.value < 0x20, scalar != "\t", scalar != "\n", scalar != "\r" {
                controlCount += 1
            }
        }
        if checked > 0, Double(controlCount) / Double(min(checked, 8192)) > 0.02 { return nil }

        let lowered = String(trimmed.prefix(4096)).lowercased()
        if lowered.hasPrefix("<!doctype html") || lowered.hasPrefix("<html")
            || lowered.hasPrefix("<head") || lowered.hasPrefix("<body")
            || lowered.hasPrefix("<?xml") {
            return .html
        }
        if lowered.hasPrefix("<"),
           lowered.contains("<p>") || lowered.contains("<p ") || lowered.contains("<div")
            || lowered.contains("<body") || lowered.contains("<article") {
            return .html
        }
        for line in trimmed.split(separator: "\n", omittingEmptySubsequences: false).prefix(50) {
            if atxHeading(String(line)) != nil { return .markdown }
        }
        return .txt
    }

    // MARK: - Decoding (UTF-8 / UTF-16 BOM + heuristic / detected legacy)

    /// Result of decoding source bytes: the text plus, when a legacy
    /// encoding had to be guessed, its IANA encoding name (`nil` when
    /// a confident path — BOM, UTF-16 NUL pattern, strict UTF-8 —
    /// applied). Surfaced as a book warning by
    /// ``withEncodingWarning(_:decoded:fileName:)`` (#134).
    struct DecodedData {
        var text: String
        var guessedEncodingName: String?
    }

    /// Decodes source bytes to a string with LF line endings.
    /// Order: UTF-16 when a BOM says so (or when the NUL-byte pattern
    /// of BOM-less UTF-16 is unmistakable), strict UTF-8, then a
    /// legacy-encoding fallback (#134): NSString's encoding detection
    /// for multi-byte CJK encodings (GBK/GB18030, Shift-JIS/cp932,
    /// Big5, EUC-*), whose strict validity is strong evidence, and
    /// plausibility-scored single-byte candidates otherwise (KOI8-R,
    /// windows-1251, windows-1256, windows-1252, … — NSString
    /// detection alone misreads KOI8-R Russian as Arabic/ISO-8859-5).
    /// Any fallback decode is a guess and is reported via
    /// ``DecodedData/guessedEncodingName``. A leading BOM character
    /// is dropped.
    static func decodeText(_ data: Data) -> String {
        decodeData(data).text
    }

    static func decodeData(_ data: Data) -> DecodedData {
        var text: String?
        var guessed: String.Encoding?
        if data.starts(with: [0xFF, 0xFE]) {
            text = String(data: data, encoding: .utf16LittleEndian)
        } else if data.starts(with: [0xFE, 0xFF]) {
            text = String(data: data, encoding: .utf16BigEndian)
        } else if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            let payload = Data(data.dropFirst(3))
            text = String(data: payload, encoding: .utf8)
            if text == nil, let fallback = legacyDecodedText(payload) {
                text = fallback.text
                guessed = fallback.encoding
            }
        } else if let heuristic = utf16HeuristicEncoding(data) {
            text = String(data: data, encoding: heuristic)
        }
        if text == nil, !data.starts(with: [0xEF, 0xBB, 0xBF]) {
            if let utf8 = String(data: data, encoding: .utf8) {
                text = utf8
            } else if let fallback = legacyDecodedText(data) {
                text = fallback.text
                guessed = fallback.encoding
            }
        }
        if text == nil {
            text = String(data: data, encoding: .windowsCP1252)
                ?? String(decoding: data, as: UTF8.self)
            if guessed == nil { guessed = .windowsCP1252 }
        }
        var result = text ?? ""
        if result.hasPrefix("\u{FEFF}") { result.removeFirst() }
        let normalized = result
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return DecodedData(
            text: normalized,
            guessedEncodingName: guessed.map { encodingIANAName($0) })
    }

    /// Legacy-encoding fallback for bytes that are not strict UTF-8.
    /// Returns the decoded text and the winning encoding, or nil when
    /// no candidate strictly decodes (the caller then keeps its
    /// Windows-1252/lossy last resort).
    static func legacyDecodedText(_ data: Data) -> (text: String, encoding: String.Encoding)? {
        // 1. NSString detection, trusted for multi-byte CJK encodings:
        //    a strict decode in GB18030/cp932/Big5/EUC-* that yields
        //    CJK letters is strong evidence, and detection separates
        //    those families better than generic plausibility scoring.
        var detectedLossy: ObjCBool = false
        var converted: NSString?
        let detectedEncoding = String.Encoding(
            rawValue: NSString.stringEncoding(
                for: data, encodingOptions: nil,
                convertedString: &converted, usedLossyConversion: &detectedLossy))
        if !detectedLossy.boolValue,
           isMultiByteLegacyEncoding(detectedEncoding),
           let decoded = String(data: data, encoding: detectedEncoding),
           containsCJKLetter(decoded)
        {
            return (decoded, detectedEncoding)
        }

        // 2. Score the detected encoding plus curated legacy
        //    candidates on a sample; the best-scoring strict decode
        //    of the full data wins. Detected first so ties keep it.
        var candidates: [String.Encoding] = []
        func addCandidate(_ encoding: String.Encoding?) {
            if let encoding, !candidates.contains(encoding) {
                candidates.append(encoding)
            }
        }
        // UTF-family detections are not legacy candidates: BOM and the
        // UTF-16 NUL-pattern heuristic already own those paths, and a
        // spurious UTF-16 detection on binary data would decode NUL
        // bytes into printable characters, defeating sniffFormat's
        // mostly-printable gate for extension-less binary files.
        if !encodingIANAName(detectedEncoding).lowercased().hasPrefix("utf") {
            addCandidate(detectedEncoding)
        }
        for ianaName in legacyCandidateIANANames {
            addCandidate(encoding(forIANA: ianaName))
        }
        addCandidate(.windowsCP1252)

        var scored: [(order: Int, encoding: String.Encoding, score: Double)] = []
        for (order, encoding) in candidates.enumerated() {
            guard let sample = strictDecodedSample(data, encoding: encoding) else { continue }
            scored.append((order, encoding, encodingPlausibilityScore(sample)))
        }
        scored.sort {
            $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order
        }
        for entry in scored {
            if let full = String(data: data, encoding: entry.encoding) {
                return (full, entry.encoding)
            }
        }
        return nil
    }

    /// IANA names of legacy encodings worth trying when strict UTF-8
    /// fails, in tie-break order only (scoring decides).
    static let legacyCandidateIANANames: [String] = [
        "KOI8-R", "KOI8-U", "windows-1251", "ISO-8859-5",
        "windows-1256", "ISO-8859-6",
        "windows-1255", "ISO-8859-8",
        "windows-1253", "ISO-8859-7",
        "windows-1250", "ISO-8859-2",
        "windows-1254", "ISO-8859-9",
        "windows-1257", "ISO-8859-13",
        "windows-1252", "ISO-8859-1",
        "windows-874", "TIS-620",
        "GB18030", "Big5", "Shift_JIS", "windows-31j",
        "EUC-JP", "EUC-KR", "ISO-2022-JP", "ISO-2022-KR",
    ]

    static func encoding(forIANA name: String) -> String.Encoding? {
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
    }

    static func encodingIANAName(_ encoding: String.Encoding) -> String {
        let cfEncoding = CFStringConvertNSStringEncodingToEncoding(encoding.rawValue)
        if let name = CFStringConvertEncodingToIANACharSetName(cfEncoding) {
            return String(name)
        }
        return "unknown (\(encoding.rawValue))"
    }

    static func isMultiByteLegacyEncoding(_ encoding: String.Encoding) -> Bool {
        let name = encodingIANAName(encoding).lowercased()
        return name.contains("gb18030") || name.contains("gbk") || name.contains("gb2312")
            || name.contains("big5") || name.contains("932") || name.contains("shift")
            || name.contains("euc") || name.contains("iso-2022")
    }

    static func containsCJKLetter(_ text: String) -> Bool {
        text.unicodeScalars.contains { isCJKLetterScalar($0) }
    }

    static func isCJKLetterScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x303F, 0x3040...0x30FF, 0x31F0...0x31FF,
             0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7A3,
             0xF900...0xFAFF, 0xFF66...0xFF9D, 0x20000...0x2A6DF:
            return true
        default:
            return false
        }
    }

    /// Strictly decodes a bounded sample for scoring, trimming a few
    /// trailing bytes so a multi-byte character split by the sample
    /// boundary does not reject the right encoding.
    static func strictDecodedSample(_ data: Data, encoding: String.Encoding) -> String? {
        var sample = Data(data.prefix(32768))
        for _ in 0...8 {
            if let decoded = String(data: sample, encoding: encoding) {
                return decoded
            }
            guard !sample.isEmpty else { return nil }
            sample.removeLast()
        }
        return String(data: sample, encoding: encoding)
    }

    /// Generic text-plausibility score for a candidate decode (higher
    /// is better). Signals, all script-generic: letter/CJK ratio,
    /// uncommon-symbol and control ratios, mid-word mixed-case and
    /// all-caps-word ratios (wrong Cyrillic decodings turn ordinary
    /// words into `aBCd`/`ABCD` shapes), vowel ratio for cased
    /// scripts, mixed-script words, and a multilingual stopword hit
    /// rate (correct decodes contain the/в/le/في…; gibberish does
    /// not). Used only to choose among legacy candidates — strict
    /// UTF-8/BOM paths never reach it.
    static func encodingPlausibilityScore(_ text: String) -> Double {
        let sample = String(text.prefix(4096))
        guard !sample.isEmpty else { return 0 }
        let commonPunctuation: Set<Character> = [
            ".", ",", ";", ":", "!", "?", "\"", "'", "(", ")", "[", "]", "{", "}",
            "<", ">", "-", "—", "–", "/", "\\", "|", "@", "#", "$", "%", "^", "&",
            "*", "+", "=", "~", "`", "«", "»", "“", "”", "‘", "’", "‹", "›",
            "„", "‚", "·", "•", "…", "،", "。", "！", "？", "；", "：", "、", "，",
        ]
        var letters = 0, cjkLetters = 0, symbols = 0, controls = 0
        for character in sample {
            if character == "\u{FFFD}" {
                controls += 1
                continue
            }
            let scalars = character.unicodeScalars
            if scalars.contains(where: {
                ($0.value < 0x20 && $0.value != 0x09 && $0.value != 0x0A && $0.value != 0x0D)
                    || (0x7F...0x9F).contains($0.value) || (0xE000...0xF8FF).contains($0.value)
            }) {
                controls += 1
                continue
            }
            if character.isLetter {
                letters += 1
                if scalars.contains(where: { isCJKLetterScalar($0) }) { cjkLetters += 1 }
            } else if character.isNumber || character.isWhitespace
                        || commonPunctuation.contains(character) {
                // Ordinary word characters: no penalty.
            } else {
                symbols += 1
            }
        }

        var words = 0, mixedCaseLetters = 0, allCapsWords = 0
        var mixedScriptWords = 0, stopWords = 0
        var vowels = 0, casedScriptLetters = 0
        for word in sample.split(whereSeparator: { $0.isWhitespace }) {
            words += 1
            let wordLetters = Array(word.filter { $0.isLetter })
            guard !wordLetters.isEmpty else { continue }
            if Set(wordLetters.map { letterScriptBucket($0) }).count > 1 {
                mixedScriptWords += 1
            }
            let upperCount = wordLetters.filter { $0.isUppercase }.count
            if wordLetters.count >= 3, upperCount == wordLetters.count {
                allCapsWords += 1
            }
            for (index, letter) in wordLetters.enumerated() where index > 0 && letter.isUppercase {
                mixedCaseLetters += 1
            }
            for letter in wordLetters {
                let bucket = letterScriptBucket(letter)
                if bucket == 1 || bucket == 2 || bucket == 3 { // Latin/Greek/Cyrillic
                    casedScriptLetters += 1
                    let lowered = String(letter).lowercased()
                    if lowered.count == 1, legacyVowels.contains(lowered) {
                        vowels += 1
                    }
                }
            }
            let token = String(word)
                .lowercased()
                .trimmingCharacters(in: .punctuationCharacters)
            if legacyStopwords.contains(token) { stopWords += 1 }
        }

        let total = Double(sample.count)
        let maxWords = Double(max(words, 1))
        var score = Double(letters) / total * 10
            + Double(cjkLetters) / total * 20
            - Double(symbols) / total * 60
            - Double(controls) / total * 200
            - Double(mixedCaseLetters) / Double(max(letters, 1)) * 60
            - max(0, Double(allCapsWords) / maxWords - 0.25) * 60
            - Double(mixedScriptWords) / maxWords * 30
            + Double(stopWords) / maxWords * 120
        if casedScriptLetters >= 20 {
            let vowelRatio = Double(vowels) / Double(casedScriptLetters)
            if vowelRatio < 0.12 || vowelRatio > 0.70 {
                score -= 20
            } else if vowelRatio < 0.20 || vowelRatio > 0.60 {
                score -= 5
            }
        }
        return score
    }

    /// Coarse script buckets for mixed-script detection and the vowel
    /// check: 1 Latin, 2 Greek, 3 Cyrillic, 4 Armenian, 5 Hebrew,
    /// 6 Arabic, 7 Devanagari, 8 Thai, 9 Hiragana, 10 Katakana,
    /// 11 Hangul, 12 Han, 13 Georgian, 99 other letters.
    static func letterScriptBucket(_ character: Character) -> Int {
        guard let value = character.unicodeScalars.first?.value else { return 99 }
        switch value {
        case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F, 0x1E00...0x1EFF: return 1
        case 0x370...0x3FF, 0x1F00...0x1FFF: return 2
        case 0x400...0x52F: return 3
        case 0x530...0x58F: return 4
        case 0x590...0x5FF: return 5
        case 0x600...0x6FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF: return 6
        case 0x900...0x97F: return 7
        case 0xE00...0xE7F: return 8
        case 0x3040...0x309F: return 9
        case 0x30A0...0x30FF: return 10
        case 0xAC00...0xD7A3, 0x1100...0x11FF: return 11
        case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0xF900...0xFAFF, 0x20000...0x2A6DF: return 12
        case 0x10A0...0x10FF: return 13
        default: return 99
        }
    }

    /// Vowels for the Latin/Greek/Cyrillic vowel-ratio check
    /// (lowercased single-letter strings; includes common accents).
    static let legacyVowels: Set<String> = [
        "a", "e", "i", "o", "u", "y",
        "à", "á", "â", "ã", "ä", "å", "æ", "è", "é", "ê", "ë",
        "ì", "í", "î", "ï", "ò", "ó", "ô", "õ", "ö", "ø", "ù", "ú", "û", "ü", "ý", "ÿ",
        "а", "е", "ё", "и", "о", "у", "ы", "э", "ю", "я", "і", "ї", "є",
        "α", "ε", "η", "ι", "ο", "υ", "ω", "ά", "έ", "ή", "ί", "ό", "ύ", "ώ",
    ]

    /// Multilingual stopwords for the plausibility score. Deliberately
    /// small and generic — enough to reward a correct decode (which
    /// contains function words) over gibberish decodings of the same
    /// bytes (which almost never do).
    static let legacyStopwords: Set<String> = [
        // English
        "the", "of", "and", "a", "an", "to", "in", "is", "it", "you", "that", "he",
        "was", "for", "on", "are", "as", "with", "his", "they", "at", "be", "this",
        "have", "from", "or", "one", "had", "by", "but", "not", "what", "all",
        "were", "we", "when", "your", "can", "said", "there", "she", "do", "how",
        "their", "will", "over", "its", "now", "find", "long", "day", "did", "get",
        "come", "made", "may", "part", "under", "about", "out", "many", "then",
        "them", "these", "some", "her", "would", "make", "like", "him", "into",
        "time", "has", "look", "two", "more", "go", "see", "first", "way", "could",
        // Russian / Ukrainian / Bulgarian (shared Cyrillic function words)
        "в", "и", "на", "с", "по", "не", "что", "это", "он", "она", "они", "мы",
        "вы", "я", "ты", "как", "а", "то", "все", "так", "его", "но", "да", "к",
        "у", "же", "за", "бы", "только", "её", "мне", "было", "вот", "от", "меня",
        "ещё", "нет", "о", "из", "ему", "теперь", "когда", "даже", "ну", "вдруг",
        "ли", "если", "уже", "или", "ни", "быть", "был", "него", "до", "вас",
        "для", "при", "над", "под", "без", "между", "сегодня", "потом", "там", "где",
        // German
        "der", "die", "und", "in", "den", "von", "zu", "mit", "sich", "des", "auf",
        "für", "ist", "im", "dem", "nicht", "ein", "eine", "als", "auch", "es",
        "an", "werden", "aus", "er", "hat", "dass", "sie", "nach", "wird", "bei",
        "einer", "um", "am", "sind", "noch", "wie", "einem", "über", "einen", "so",
        "zum", "haben", "nur", "oder", "aber", "vor", "mehr", "durch", "man", "sein",
        "war", "ich",
        // French
        "le", "la", "les", "de", "des", "du", "un", "une", "et", "est", "dans",
        "que", "qui", "il", "ne", "sur", "pas", "ce", "se", "au", "aux", "en",
        "pour", "par", "plus", "je", "tu", "nous", "vous", "ils", "elles", "mon",
        "ton", "son", "notre", "votre", "leur", "a", "à", "avec", "tout", "toute",
        "tous",
        // Spanish / Portuguese / Italian basics
        "el", "los", "las", "un", "una", "y", "en", "es", "del", "se", "por",
        "para", "con", "no", "su", "al", "lo", "como", "más", "pero", "ya", "este",
        "sí", "porque", "esta", "entre", "cuando", "muy", "sin", "sobre", "también",
        "me", "hasta", "hay", "donde", "quien", "desde", "todo", "nos", "durante",
        "todos", "uno", "les", "ni", "contra", "otros", "ese", "eso", "ante",
        "ellos", "esto", "antes", "algunos", "unos", "yo", "otro", "otras", "otra",
        "o", "os", "do", "da", "dos", "das", "em", "um", "uma", "e", "é", "que",
        "se", "com", "não", "por", "para", "quando", "mais", "muito", "já",
        "il", "lo", "gli", "di", "che", "e", "è", "un", "una", "per", "con", "del",
        "della", "dello", "al", "alla", "da", "in", "su", "sulla", "anche", "come",
        "ma", "se", "non", "questo", "questa", "quello", "quella",
        // Dutch / Polish basics
        "de", "het", "een", "van", "ik", "te", "dat", "die", "in", "een", "hij",
        "het", "niet", "zijn", "is", "op", "aan", "met", "als", "voor", "hij",
        "had", "hebben", "maar", "om", "hem", "dan", "zouden", "of", "wat", "mijn",
        "men", "dit", "zo", "door", "over", "ze", "zich", "bij", "ook", "tot",
        "je", "mij", "uit", "der", "daar", "aan", "hoe", "ons", "kunnen", "er",
        "i", "w", "na", "z", "do", "nie", "to", "się", "że", "był", "a", "jak",
        "ale", "po", "o", "tym", "za", "który", "tak", "przez", "co", "czy", "już",
        "od", "jeśli", "jego", "ich", "może", "być", "tylko", "bardzo", "jeszcze",
        "też", "kiedy", "tam", "gdzie", "mi", "go", "nie",
        // Arabic / Hebrew / Greek basics
        "في", "من", "إلى", "على", "أن", "إن", "ما", "لا", "هذا", "هذه", "ذلك",
        "التي", "الذي", "كان", "عند", "بين", "غير", "كل", "أي", "بعد", "قبل", "لدى",
        "של", "לא", "הוא", "היא", "הם", "אני", "אתה", "אנחנו", "אתם", "זה", "זאת",
        "על", "מן", "אל", "כי", "אם", "גם", "רק", "כבר",
        "το", "ο", "η", "τα", "του", "της", "και", "σε", "να", "είναι", "για",
        "που", "με", "δεν", "θα", "από", "ως", "προς", "κατά", "μετά", "πριν",
        "υπό", "αντί", "χωρίς",
    ]

    /// BOM-less UTF-16 detection: in ASCII-heavy UTF-16LE text almost
    /// every odd byte is NUL (and vice versa for BE). Only fires when
    /// the pattern is strong, so real Latin-1 text is never mistaken.
    private static func utf16HeuristicEncoding(_ data: Data) -> String.Encoding? {
        let sample = data.prefix(512)
        guard sample.count >= 16, sample.count % 2 == 0 else { return nil }
        var evenZeros = 0, oddZeros = 0, pairs = 0
        for (index, byte) in sample.enumerated() {
            if index % 2 == 0 { if byte == 0 { evenZeros += 1 } }
            else if byte == 0 { oddZeros += 1 }
            if index % 2 == 1 { pairs += 1 }
        }
        guard pairs > 0 else { return nil }
        if Double(oddZeros) / Double(pairs) > 0.7, Double(evenZeros) / Double(pairs) < 0.05 {
            return .utf16LittleEndian
        }
        if Double(evenZeros) / Double(pairs) > 0.7, Double(oddZeros) / Double(pairs) < 0.05 {
            return .utf16BigEndian
        }
        return nil
    }

    // MARK: - Shared chapter assembly

    static func fallbackTitle(fileName: String) -> String {
        let stem = (fileName as NSString).deletingPathExtension
        return stem.isEmpty ? "Untitled" : stem
    }

    /// Builds the final ``EpubBook`` from per-chapter builders:
    /// tokenless builders drop out (indices remapped, §7.1 shape),
    /// tables/verse blocks are clamped to their retained chapter.
    static func assemble(
        builders: [TextChapterBuilder],
        title: String,
        authors: [String],
        fileName: String
    ) throws -> EpubBook {
        var chapters: [EpubChapter] = []
        var tableRefs: [TableRef] = []
        for (provisionalIndex, builder) in builders.enumerated() {
            let (tokens, text) = ChapterTokenizer.makeTokens(
                from: builder.characters, chapterIndex: provisionalIndex)
            guard !tokens.isEmpty else { continue }
            let retainedIndex = chapters.count
            var remapped = tokens
            for index in remapped.indices { remapped[index].chapterIndex = retainedIndex }
            let chapterTitle: String
            if let title = builder.title, !title.isEmpty {
                chapterTitle = title
            } else {
                chapterTitle = "Chapter \(retainedIndex + 1)"
            }
            let count = remapped.count
            let verses = builder.rebasedVerseBlocks(chapterIndex: retainedIndex, tokenCount: count)
            chapters.append(EpubChapter(
                index: retainedIndex, title: chapterTitle, href: "",
                tokens: remapped, text: text,
                imageHrefs: [], imagePlacements: [], verseBlocks: verses))
            for table in builder.tables {
                tableRefs.append(TableRef(chapterIndex: retainedIndex,
                                          tokenIndex: min(table.tokenIndex, count),
                                          rows: table.rows, caption: table.caption))
            }
        }
        guard !chapters.isEmpty else {
            throw TextBookError.noReadableText(file: fileName)
        }
        let toc = chapters.map {
            TocEntry(title: $0.title, href: $0.href, fragment: nil,
                     chapterIndex: $0.index, depth: 0)
        }
        return EpubBook(
            metadata: EpubMetadata(
                title: title.isEmpty ? fallbackTitle(fileName: fileName) : title,
                authors: authors),
            chapters: chapters,
            footnotes: [],
            tableRefs: tableRefs,
            images: [],
            coverData: nil,
            toc: toc,
            warnings: [])
    }

    // MARK: - TXT (SPEC §7.3, §13 fixture 1)

    /// Strips the Project Gutenberg header/footer. When a START marker
    /// exists, everything through it is dropped and everything from
    /// the END marker on is dropped; `Title:`/`Author:` lines in the
    /// header become metadata. Without markers the text is untouched
    /// (a bare END marker still cuts the license tail).
    static func stripGutenberg(lines: [String]) -> (content: [String], title: String?, author: String?) {
        func isMarker(_ line: String, _ word: String) -> Bool {
            let upper = line.uppercased()
            return upper.contains("START OF") && upper.contains("PROJECT GUTENBERG") && word == "START"
                || upper.contains("END OF") && upper.contains("PROJECT GUTENBERG") && word == "END"
        }
        let startIndex = lines.firstIndex(where: { isMarker($0, "START") })
        let endIndex = lines.firstIndex(where: { isMarker($0, "END") })
        guard startIndex != nil || endIndex != nil else {
            return (lines, nil, nil)
        }
        let headerEnd = startIndex ?? endIndex ?? lines.startIndex
        var title: String?
        var author: String?
        for line in lines[..<headerEnd] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if title == nil, trimmed.lowercased().hasPrefix("title:") {
                title = collapsedWhitespace(String(trimmed.dropFirst(6)))
            } else if author == nil, trimmed.lowercased().hasPrefix("author:") {
                author = collapsedWhitespace(String(trimmed.dropFirst(7)))
            }
        }
        let contentStart = startIndex.map { $0 + 1 } ?? lines.startIndex
        var contentEnd = lines.endIndex
        if let endIndex, endIndex >= contentStart {
            contentEnd = endIndex
        }
        return (Array(lines[contentStart..<contentEnd]),
                title?.isEmpty == false ? title : nil,
                author?.isEmpty == false ? author : nil)
    }

    static func parseText(_ text: String, fileName: String) throws -> EpubBook {
        let lines = text.components(separatedBy: "\n")
        let stripped = stripGutenberg(lines: lines)
        let content = stripped.content

        let accumulator = TextChapterAccumulator()
        var paragraph: [String] = []

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            defer { paragraph.removeAll(keepingCapacity: true) }
            let builder = accumulator.current
            let trimmedLines = paragraph.map { $0.trimmingCharacters(in: .whitespaces) }
            if isVerseLike(rawLines: paragraph, trimmedLines: trimmedLines) {
                builder.beginVerseBlock(.verse)
                for (offset, line) in trimmedLines.enumerated() {
                    if offset > 0 { builder.verseLineBreak() }
                    builder.appendText(line)
                }
                builder.endVerseBlock()
            } else {
                builder.paragraphBreak()
                for line in trimmedLines {
                    builder.appendText(line)
                    builder.appendSpace()
                }
            }
        }

        for index in content.indices {
            let rawLine = content[index]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushParagraph()
                continue
            }
            // A standalone "THE END" closes the book proper.
            if trimmed.uppercased() == "THE END" {
                flushParagraph()
                break
            }
            let nextBlank = index + 1 >= content.count
                || content[index + 1].trimmingCharacters(in: .whitespaces).isEmpty
            if let heading = txtChapterHeading(
                trimmed, previousBlank: paragraph.isEmpty, nextBlank: nextBlank) {
                flushParagraph()
                accumulator.startChapter(title: heading)
                accumulator.current.paragraphBreak()
                accumulator.current.appendText(heading, heading: true)
                continue
            }
            if isSeparatorLine(trimmed) {
                flushParagraph()
                accumulator.current.paragraphBreak()
                continue
            }
            paragraph.append(rawLine)
        }
        flushParagraph()

        return try assemble(
            builders: accumulator.finish(),
            title: stripped.title ?? "",
            authors: stripped.author.map { [$0] } ?? [],
            fileName: fileName)
    }

    /// Verse-like run detection for hard-wrapped TXT: three or more
    /// consecutive short lines (prose wrapped at a normal measure has
    /// full-width lines; verse lines are short), or three or more
    /// short indented lines. Such lines keep their line breaks.
    static func isVerseLike(rawLines: [String], trimmedLines: [String]) -> Bool {
        guard trimmedLines.count >= 3 else { return false }
        let lengths = trimmedLines.map(\.count)
        let indentedCount = rawLines.count(where: {
            $0.hasPrefix("  ") || $0.hasPrefix("\t")
        })
        if indentedCount >= 3, lengths.allSatisfy({ $0 <= 80 }) { return true }
        guard lengths.allSatisfy({ $0 <= 60 }) else { return false }
        let average = Double(lengths.reduce(0, +)) / Double(lengths.count)
        return average <= 45
    }

    /// Scene-break / rule lines in plain text (`***`, `---`, `* * *`):
    /// a paragraph break with no words.
    static func isSeparatorLine(_ trimmed: String) -> Bool {
        let markers = trimmed.filter { !$0.isWhitespace }
        guard markers.count >= 3 else { return false }
        let first = markers.first!
        return "-*_~=#".contains(first) && markers.allSatisfy { $0 == first }
    }

    /// TXT chapter heading detection. `previousBlank` means the line
    /// starts a fresh block (start of file, after a blank line, or at
    /// a paragraph boundary); `nextBlank` means a blank line (or EOF)
    /// follows. Returns the heading text (whitespace-collapsed) or nil.
    static func txtChapterHeading(
        _ trimmedLine: String, previousBlank: Bool, nextBlank: Bool
    ) -> String? {
        let words = trimmedLine.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty, words.count <= 12, trimmedLine.count <= 90 else { return nil }
        let heading = words.joined(separator: " ")

        // ALL-CAPS short line standing alone between blank lines.
        let letters = trimmedLine.filter { $0.isLetter }
        if previousBlank, !letters.isEmpty, !letters.contains(where: { $0.isLowercase }),
           words.count <= 10, trimmedLine.count <= 80,
           !trimmedLine.hasSuffix(","), !trimmedLine.hasSuffix(";"),
           nextBlank || words.count <= 5 {
            return heading
        }

        guard previousBlank else { return nil }
        let firstWord = words[0].trimmingCharacters(in: CharacterSet(charactersIn: ".:,;"))
            .lowercased()

        // Standalone structural words ("Preface", "Epilogue: …", …).
        let standalone: Set<String> = [
            "prologue", "epilogue", "preface", "introduction",
            "conclusion", "afterword", "appendix", "coda", "interlude",
        ]
        if standalone.contains(firstWord), words.count <= 8 {
            return heading
        }

        // "Chapter X" / "Part X" / "Book X" / "Section X" patterns,
        // optionally followed by a subtitle.
        if ["chapter", "part", "book", "section"].contains(firstWord), words.count >= 2 {
            let designator = words[1].trimmingCharacters(in: CharacterSet(charactersIn: ".:,;-—–"))
            let isNumber = !designator.isEmpty && designator.allSatisfy { $0.isNumber }
            let isRoman = !designator.isEmpty
                && designator.uppercased().allSatisfy { "IVXLCDM".contains($0) }
            let looksLikeHeading = isNumber || isRoman
                || words.count <= 6
                || trimmedLine.contains(": ") || trimmedLine.contains("—")
                || trimmedLine.contains("–")
                || words[1].hasSuffix(".") || words[1].hasSuffix(":")
            if looksLikeHeading { return heading }
        }
        return nil
    }

    // MARK: - Markdown (SPEC §7.3)

    static func parseMarkdown(_ text: String, fileName: String) throws -> EpubBook {
        let lines = text.components(separatedBy: "\n")
        let headings = markdownHeadingScan(lines)
        let chapterLevels = chapterHeadingLevels(presentLevels: headings.map(\.level))
        let bookTitle = markdownBookTitle(headings: headings)

        let accumulator = TextChapterAccumulator()
        var inFence = false
        var fenceCharacter: Character = "`"
        var fenceLength = 3
        var fenceFirstLine = true

        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            let builder = accumulator.current

            if inFence {
                if fenceClose(line, character: fenceCharacter, length: fenceLength) {
                    builder.endVerseBlock()
                    inFence = false
                } else {
                    if !fenceFirstLine { builder.verseLineBreak() }
                    fenceFirstLine = false
                    builder.appendText(line)
                }
                continue
            }
            if let fence = fenceOpen(line) {
                builder.paragraphBreak()
                builder.beginVerseBlock(.code)
                inFence = true
                fenceCharacter = fence.character
                fenceLength = fence.length
                fenceFirstLine = true
                continue
            }

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                builder.paragraphBreak()
                continue
            }

            // Setext heading: this line underlined by === / ---.
            if let level = setextLevel(nextLine: index < lines.count ? lines[index] : nil),
               !isListItem(line), atxHeading(line) == nil, !isHorizontalRule(trimmed) {
                let title = markdownInline(trimmed)
                appendMarkdownHeading(title: title, level: level,
                                      chapterLevels: chapterLevels, accumulator: accumulator)
                index += 1 // consume the underline
                continue
            }

            // Reference-link definitions are scaffolding, not text.
            if isReferenceDefinition(trimmed) {
                continue
            }

            if let heading = atxHeading(line) {
                appendMarkdownHeading(title: markdownInline(heading.title), level: heading.level,
                                      chapterLevels: chapterLevels, accumulator: accumulator)
                continue
            }

            if line.contains("|"), index < lines.count, isTableSeparator(lines[index]) {
                index += 1 // consume the separator row (not data)
                var rows = [parseMarkdownTableRow(line)]
                while index < lines.count {
                    let rowLine = lines[index]
                    if rowLine.trimmingCharacters(in: .whitespaces).isEmpty
                        || !rowLine.contains("|") { break }
                    rows.append(parseMarkdownTableRow(rowLine))
                    index += 1
                }
                builder.recordTable(rows: rows, caption: nil)
                continue
            }

            if isHorizontalRule(trimmed) {
                builder.paragraphBreak()
                continue
            }

            if let quote = blockquoteContent(line) {
                if quote.trimmingCharacters(in: .whitespaces).isEmpty {
                    builder.paragraphBreak()
                } else {
                    builder.appendText(markdownInline(quote))
                    builder.appendSpace()
                }
                continue
            }

            if let item = listItemContent(line) {
                builder.paragraphBreak()
                if !item.isEmpty {
                    builder.appendText(markdownInline(item))
                    builder.appendSpace()
                }
                continue
            }

            if trimmed.hasPrefix("<") {
                // Raw HTML line: keep its text, drop the tags.
                let cleaned = markdownInline(trimmed)
                if cleaned.trimmingCharacters(in: .whitespaces).isEmpty {
                    if isBlockTagLine(trimmed) { builder.paragraphBreak() }
                } else {
                    builder.appendText(cleaned)
                    builder.appendSpace()
                }
                continue
            }

            builder.appendText(markdownInline(line))
            builder.appendSpace()
        }
        if inFence { accumulator.current.endVerseBlock() }

        var builders = accumulator.finish()
        // A leading "# Book Title" line that became its own first
        // chapter (title page only) is metadata, not a chapter, when
        // real chapters follow it.
        if !bookTitle.isEmpty, builders.count > 1,
           let first = builders.first, first.title == bookTitle {
            let (tokens, _) = ChapterTokenizer.makeTokens(from: first.characters, chapterIndex: 0)
            if tokens.map(\.text) == collapsedWhitespace(bookTitle).split(separator: " ").map(String.init) {
                builders.removeFirst()
            }
        }

        return try assemble(builders: builders, title: bookTitle, authors: [], fileName: fileName)
    }

    static func appendMarkdownHeading(
        title: String, level: Int, chapterLevels: Set<Int>,
        accumulator: TextChapterAccumulator
    ) {
        if chapterLevels.contains(level) {
            accumulator.startChapter(title: title.isEmpty ? nil : title)
        }
        let builder = accumulator.current
        builder.paragraphBreak()
        builder.appendText(title, heading: true)
        builder.paragraphBreak()
    }

    /// All ATX/setext headings outside fenced code, in document order
    /// (inline markup already stripped from titles).
    static func markdownHeadingScan(_ lines: [String]) -> [(level: Int, title: String)] {
        var result: [(level: Int, title: String)] = []
        var inFence = false
        var fenceCharacter: Character = "`"
        var fenceLength = 3
        for index in lines.indices {
            let line = lines[index]
            if inFence {
                if fenceClose(line, character: fenceCharacter, length: fenceLength) {
                    inFence = false
                }
                continue
            }
            if let fence = fenceOpen(line) {
                inFence = true
                fenceCharacter = fence.character
                fenceLength = fence.length
                continue
            }
            if let heading = atxHeading(line) {
                result.append((heading.level, markdownInline(heading.title)))
            } else if let level = setextLevel(nextLine: index + 1 < lines.count ? lines[index + 1] : nil),
                      !line.trimmingCharacters(in: .whitespaces).isEmpty,
                      !isListItem(line), !isHorizontalRule(line.trimmingCharacters(in: .whitespaces)) {
                result.append((level, markdownInline(line.trimmingCharacters(in: .whitespaces))))
            }
        }
        return result
    }

    /// Book title for Markdown: the first level-1 heading, unless it
    /// is itself a chapter heading ("Chapter 1 …") or more level-1
    /// chapters follow it. Empty means "use the filename".
    static func markdownBookTitle(headings: [(level: Int, title: String)]) -> String {
        guard let first = headings.first(where: { $0.level == 1 }) else { return "" }
        let title = first.title
        let firstWord = title.split(separator: " ").first.map(String.init)?.lowercased() ?? ""
        if ["chapter", "part", "book", "section"].contains(firstWord) { return "" }
        let level1Count = headings.count(where: { $0.level == 1 })
        let hasDeeperChapter = headings.contains(where: { $0.level == 2 })
        if level1Count == 1 || hasDeeperChapter { return title }
        return ""
    }

    /// Which heading levels start chapters: 1–2 when present, else the
    /// shallowest level the document actually uses.
    static func chapterHeadingLevels(presentLevels: [Int]) -> Set<Int> {
        if presentLevels.contains(where: { $0 <= 2 }) {
            return Set([1, 2].filter { presentLevels.contains($0) })
        }
        if let minLevel = presentLevels.min() { return [minLevel] }
        return []
    }

    /// ATX heading parse: up to 3 leading spaces, 1–6 `#`, then a
    /// space (or end of line); a closing `#` run is stripped.
    static func atxHeading(_ line: String) -> (level: Int, title: String)? {
        var rest = line[...]
        var spaces = 0
        while let first = rest.first, first == " ", spaces < 4 {
            rest = rest.dropFirst()
            spaces += 1
        }
        guard spaces <= 3 else { return nil }
        var level = 0
        while let first = rest.first, first == "#", level <= 6 {
            rest = rest.dropFirst()
            level += 1
        }
        guard level >= 1, level <= 6 else { return nil }
        if let first = rest.first, first != " ", first != "\t" { return nil }
        var title = String(rest).trimmingCharacters(in: .whitespaces)
        // Closing sequence: trailing #'s preceded by a space.
        while title.hasSuffix("#") {
            let body = title.dropLast()
            if body.isEmpty || body.last == " " || body.last == "\t" {
                title = String(body).trimmingCharacters(in: .whitespaces)
            } else { break }
        }
        return (level, title)
    }

    static func setextLevel(nextLine: String?) -> Int? {
        guard let nextLine else { return nil }
        let trimmed = nextLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.allSatisfy({ $0 == "=" }) { return 1 }
        if trimmed.allSatisfy({ $0 == "-" }) { return 2 }
        return nil
    }

    static func fenceOpen(_ line: String) -> (character: Character, length: Int)? {
        let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        // leading-space allowance already consumed by the trim above;
        // fences are recognised anywhere at line start after trimming.
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        var length = 0
        for character in trimmed {
            if character == first { length += 1 } else { break }
        }
        guard length >= 3 else { return nil }
        if first == "`" {
            let info = trimmed.dropFirst(length)
            guard !info.contains("`") else { return nil }
        }
        return (first, length)
    }

    static func fenceClose(_ line: String, character: Character, length: Int) -> Bool {
        let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        var count = 0
        for characterInLine in trimmed {
            if characterInLine == character { count += 1 } else { break }
        }
        guard count >= length else { return false }
        return trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty
    }

    static func isHorizontalRule(_ trimmed: String) -> Bool {
        let markers = trimmed.filter { !$0.isWhitespace }
        guard markers.count >= 3, let first = markers.first else { return false }
        return (first == "-" || first == "*" || first == "_")
            && markers.allSatisfy { $0 == first }
    }

    static func isReferenceDefinition(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("[") else { return false }
        guard let close = trimmed.firstIndex(of: "]") else { return false }
        let after = trimmed.index(after: close)
        guard after < trimmed.endIndex, trimmed[after] == ":" else { return false }
        let destination = trimmed[trimmed.index(after: after)...]
            .trimmingCharacters(in: .whitespaces)
        return !destination.isEmpty && !destination.hasPrefix(" ")
    }

    static func blockquoteContent(_ line: String) -> String? {
        var rest = line[...]
        var spaces = 0
        while let first = rest.first, first == " ", spaces < 4 {
            rest = rest.dropFirst()
            spaces += 1
        }
        guard rest.first == ">" else { return nil }
        rest = rest.dropFirst()
        if rest.first == " " { rest = rest.dropFirst() }
        return String(rest)
    }

    /// List item content with the marker (and a `[ ]`/`[x]` checkbox)
    /// stripped; nil when the line is not a list item. Nesting is
    /// flattened — every item is its own paragraph.
    static func listItemContent(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        func stripCheckbox(_ content: String) -> String {
            for prefix in ["[ ] ", "[x] ", "[X] "] where content.hasPrefix(prefix) {
                return String(content.dropFirst(prefix.count))
            }
            return content
        }
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
            return stripCheckbox(String(trimmed.dropFirst(2)))
        }
        if trimmed == "-" || trimmed == "*" || trimmed == "+" { return "" }
        // Ordered: digits, then "." or ")", then a space.
        var index = trimmed.startIndex
        var digits = ""
        while index < trimmed.endIndex, trimmed[index].isNumber {
            digits.append(trimmed[index])
            index = trimmed.index(after: index)
        }
        if !digits.isEmpty, index < trimmed.endIndex,
           trimmed[index] == "." || trimmed[index] == ")",
           trimmed.index(after: index) < trimmed.endIndex,
           trimmed[trimmed.index(after: index)] == " " {
            return stripCheckbox(String(trimmed[trimmed.index(index, offsetBy: 2)...]))
        }
        return nil
    }

    static func isListItem(_ line: String) -> Bool { listItemContent(line) != nil }

    static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|"), trimmed.contains("-") else { return false }
        for cell in trimmed.split(separator: "|", omittingEmptySubsequences: false) {
            let cell = cell.trimmingCharacters(in: .whitespaces)
            if cell.isEmpty { continue }
            var body = cell[...]
            if body.first == ":" { body = body.dropFirst() }
            if body.last == ":" { body = body.dropLast() }
            guard !body.isEmpty, body.allSatisfy({ $0 == "-" }) else { return false }
        }
        return true
    }

    static func parseMarkdownTableRow(_ line: String) -> [String] {
        var body = line.trimmingCharacters(in: .whitespaces)
        if body.hasPrefix("|") { body = String(body.dropFirst()) }
        if body.hasSuffix("|") && !body.hasSuffix("\\|") { body = String(body.dropLast()) }
        return body.split(separator: "|", omittingEmptySubsequences: true).map {
            markdownInline($0.trimmingCharacters(in: .whitespaces))
        }
    }

    /// Inline Markdown → plain text: links/images reduce to their
    /// text, autolinks keep the URL, emphasis/code markers are
    /// stripped, raw HTML tags are dropped, entities decoded.
    static func markdownInline(_ input: String) -> String {
        var result = input
        // Images first (they contain the link pattern): keep alt text.
        result = regexReplace(result, MarkdownInlineRegex.imageParen, "$1")
        result = regexReplace(result, MarkdownInlineRegex.imageRef, "$1")
        // Links: [text](url), [text][ref] -> text.
        result = regexReplace(result, MarkdownInlineRegex.linkParen, "$2")
        result = regexReplace(result, MarkdownInlineRegex.linkRef, "$2")
        // Autolinks <https://…> / <mail@…> keep their text; other tags go.
        result = regexReplace(result, MarkdownInlineRegex.autolinkURL, "$1")
        result = regexReplace(result, MarkdownInlineRegex.autolinkEmail, "$1")
        result = regexReplace(result, MarkdownInlineRegex.htmlTag, "")
        // Code spans keep their contents (longest delimiter first).
        result = regexReplace(result, MarkdownInlineRegex.codeDouble, "$1")
        result = regexReplace(result, MarkdownInlineRegex.codeSingle, "$1")
        // Backslash escapes of punctuation become the literal character.
        result = regexReplace(result, MarkdownInlineRegex.backslashEscape, "$1")
        // Emphasis/strikethrough markers stripped, words kept.
        // Loop for nesting (***x*** inside **…** and the like).
        for _ in 0..<4 {
            let before = result
            result = regexReplace(result, MarkdownInlineRegex.emphasisTripleStar, "$1")
            result = regexReplace(result, MarkdownInlineRegex.emphasisTripleUnderscore, "$1")
            result = regexReplace(result, MarkdownInlineRegex.emphasisDoubleStar, "$1")
            result = regexReplace(result, MarkdownInlineRegex.emphasisDoubleUnderscore, "$1")
            result = regexReplace(result, MarkdownInlineRegex.strikethrough, "$1")
            result = regexReplace(result, MarkdownInlineRegex.emphasisStar, "$1")
            result = regexReplace(result, MarkdownInlineRegex.emphasisUnderscore, "$1")
            if result == before { break }
        }
        return decodeHTMLEntities(result)
    }

    static func isBlockTagLine(_ trimmed: String) -> Bool {
        let lowered = trimmed.lowercased()
        for tag in ["<p", "<div", "<section", "<article", "<blockquote", "<li",
                    "<ul", "<ol", "<h1", "<h2", "<h3", "<h4", "<h5", "<h6",
                    "<pre", "<table", "<hr", "<main", "<header", "<footer"] {
            if lowered.hasPrefix(tag) { return true }
        }
        return false
    }

    // MARK: - HTML (SPEC §7.3, §13 fixture 3)

    static func parseHTML(_ text: String, fileName: String) throws -> EpubBook {
        let presentLevels = htmlHeadingLevels(in: text)
        let chapterLevels = chapterHeadingLevels(presentLevels: presentLevels)
        let parser = HTMLTextParser(chapterLevels: chapterLevels)
        parser.parse(text)
        return try assemble(
            builders: parser.accumulator.finish(),
            title: parser.bookTitle,
            authors: parser.author.map { [$0] } ?? [],
            fileName: fileName)
    }

    static func htmlHeadingLevels(in text: String) -> [Int] {
        let lowered = text.lowercased()
        var levels: [Int] = []
        var searchStart = lowered.startIndex
        while let range = lowered.range(of: "<h", range: searchStart..<lowered.endIndex) {
            let digitIndex = range.upperBound
            if digitIndex < lowered.endIndex, let digit = lowered[digitIndex].wholeNumberValue,
               (1...6).contains(digit) {
                let after = lowered.index(after: digitIndex)
                if after >= lowered.endIndex || lowered[after] == ">"
                    || lowered[after] == " " || lowered[after] == "\t"
                    || lowered[after] == "\n" || lowered[after] == "/" {
                    levels.append(digit)
                }
            }
            searchStart = lowered.index(after: range.lowerBound)
        }
        return levels
    }

    // MARK: - Entities

    /// Decodes HTML entities: the five XML predefined + `&nbsp;` are
    /// built in here; the common named set is shared with the EPUB
    /// XHTML path (`XMLDOMParser.namedEntities`); decimal and hex
    /// numeric references are decoded generally. Unknown entities are
    /// left as-is.
    static func decodeHTMLEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        var result = ""
        result.reserveCapacity(input.count)
        var index = input.startIndex
        while index < input.endIndex {
            let character = input[index]
            guard character == "&" else {
                result.append(character)
                index = input.index(after: index)
                continue
            }
            var cursor = input.index(after: index)
            var name = ""
            let isNumeric = cursor < input.endIndex && input[cursor] == "#"
            if isNumeric { cursor = input.index(after: cursor) }
            while cursor < input.endIndex,
                  input[cursor].isLetter || input[cursor].isNumber {
                name.append(input[cursor])
                cursor = input.index(after: cursor)
                if name.count > 32 { break }
            }
            guard cursor < input.endIndex, input[cursor] == ";", !name.isEmpty else {
                result.append(character)
                index = input.index(after: index)
                continue
            }
            let scalarValue: UInt32?
            if isNumeric {
                if name.first == "x" || name.first == "X" {
                    scalarValue = UInt32(name.dropFirst(), radix: 16)
                } else {
                    scalarValue = UInt32(name)
                }
            } else {
                scalarValue = basicHTMLEntities[name] ?? XMLDOMParser.namedEntities[name]
            }
            if let scalarValue, let scalar = UnicodeScalar(scalarValue) {
                result.append(Character(scalar))
                index = input.index(after: cursor)
            } else {
                result.append(character)
                index = input.index(after: index)
            }
        }
        return result
    }

    private static let basicHTMLEntities: [String: UInt32] = [
        "amp": 0x26, "lt": 0x3C, "gt": 0x3E, "quot": 0x22, "apos": 0x27,
        "nbsp": 0xA0, "micro": 0xB5, "para": 0xB6, "middot": 0xB7,
        "ordm": 0xBA, "ordf": 0xAA, "sup1": 0xB9, "sup2": 0xB2, "sup3": 0xB3,
        "frac14": 0xBC, "frac34": 0xBE,
    ]

    // MARK: - Small shared helpers

    static func collapsedWhitespace(_ input: String) -> String {
        input.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func regexReplace(_ input: String, _ regex: NSRegularExpression, _ template: String) -> String {
        regex.stringByReplacingMatches(
            in: input, range: NSRange(input.startIndex..., in: input), withTemplate: template)
    }
}

/// Compiled once: `markdownInline` used to rebuild 10–20
/// `NSRegularExpression`s per Markdown line and per table cell (#126).
private enum MarkdownInlineRegex {
    static let imageParen = compile("!\\[([^\\]]*)\\]\\([^)]*\\)")
    static let imageRef = compile("!\\[([^\\]]*)\\]\\[[^\\]]*\\]")
    static let linkParen = compile("(!?)\\[([^\\]]+)\\]\\([^)]*\\)")
    static let linkRef = compile("(!?)\\[([^\\]]+)\\]\\[[^\\]]*\\]")
    static let autolinkURL = compile("<((?:https?|ftp)://[^>\\s]+)>")
    static let autolinkEmail = compile("<([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,})>")
    static let htmlTag = compile("</?[A-Za-z][^>]*>")
    static let codeDouble = compile("``([^`]+)``")
    static let codeSingle = compile("`([^`]+)`")
    static let backslashEscape = compile("\\\\([\\\\`*{}\\[\\]()#+\\-.!_>~|])")
    static let emphasisTripleStar = compile("\\*\\*\\*([^*]+)\\*\\*\\*")
    static let emphasisTripleUnderscore = compile("___([^_]+)___")
    static let emphasisDoubleStar = compile("\\*\\*([^*]+)\\*\\*")
    static let emphasisDoubleUnderscore = compile("__([^_]+)__")
    static let strikethrough = compile("~~([^~]+)~~")
    static let emphasisStar = compile("\\*([^\\*\\s][^*]*[^\\*\\s]|[^\\*\\s])\\*")
    static let emphasisUnderscore = compile("(?<![A-Za-z0-9])_([^_\\s][^_]*[^_\\s]|[^_\\s])_(?![A-Za-z0-9])")

    private static func compile(_ pattern: String) -> NSRegularExpression {
        // Patterns are static literals copied from the previous per-call
        // compiles; a failure here is a programmer error.
        try! NSRegularExpression(pattern: pattern)
    }
}

// MARK: - Per-chapter styled-character builder

struct RawTable {
    var tokenIndex: Int
    var rows: [[String]]
    var caption: String?
}

/// Accumulates styled characters for one chapter (the same flattening
/// the EPUB chapter walker does), then tokenises via the shared
/// ``ChapterTokenizer``.
final class TextChapterBuilder {
    var title: String?
    private(set) var characters: [StyledCharacter] = []
    private var pendingSpace = false
    private var pendingParagraphStart = true

    // Incremental token counting for O(1) insertion-point indices,
    // mirroring `ChapterWalker.appendStyled` in ChapterParser.swift
    // (issue #131). The walker maintains this counter for exactly the
    // rules the final `ChapterTokenizer.makeTokens` numbering applies:
    // a whitespace group counts once its first letter/number lands
    // (pure-punctuation groups — leading orphans that prepend, later
    // orphans that merge back — never count), and a group following
    // `alnum + "-" + space` whose first letter is lowercase is a
    // hyphen-rejoined continuation of the previous counted group, not
    // a new token. Counting raw whitespace groups instead (the old
    // `ChapterTokenizer.startedTokenCount` rescan) put table/verse
    // markers one or more tokens off after `exam-\nple` or `word ...`.
    // `ChapterParser.swift` is owned by another change, so the
    // walker's mirrored counter is replicated here behind the same
    // `appendStyled` seam rather than shared by extraction.
    private var tokenCountSoFar = 0
    private var inGroup = false
    private var groupCounted = false
    private var pendingHyphenJoin = false

    private(set) var tables: [RawTable] = []
    private(set) var verseBlocks: [VerseBlockRef] = []

    private struct VerseContext {
        var kind: VerseKind
        var startToken: Int
        var lineStarts: [Int]
    }
    private var verseStack: [VerseContext] = []

    init(title: String? = nil) { self.title = title }

    var isEmpty: Bool { characters.allSatisfy { $0.character.isWhitespace } }

    func appendText(_ text: String, italic: Bool = false, bold: Bool = false, heading: Bool = false) {
        for character in text {
            if character == "\u{00AD}" || character == "\u{200B}" || character == "\u{FEFF}" {
                continue
            }
            if character.isWhitespace {
                if !characters.isEmpty { pendingSpace = true }
                continue
            }
            if pendingSpace {
                appendStyled(StyledCharacter(
                    character: " ", isItalic: false, isBold: false,
                    isHeading: heading, isParagraphStart: false))
                pendingSpace = false
            }
            appendStyled(StyledCharacter(
                character: character, isItalic: italic, isBold: bold,
                isHeading: heading, isParagraphStart: pendingParagraphStart))
            pendingParagraphStart = false
        }
    }

    /// Appends one styled character while maintaining the incremental
    /// token count. Mirrors `ChapterWalker.appendStyled` exactly —
    /// keep the two in step (see the note on `tokenCountSoFar`).
    private func appendStyled(_ styled: StyledCharacter) {
        let character = styled.character
        if character.isWhitespace {
            // Record whether the group that just ended could rejoin the
            // next one across a line-break hyphen (exam- ple).
            pendingHyphenJoin = characters.count >= 2
                && characters[characters.count - 1].character == "-"
                && (characters[characters.count - 2].character.isLetter
                    || characters[characters.count - 2].character.isNumber)
            inGroup = false
            groupCounted = false
        } else {
            if !inGroup {
                inGroup = true
                if pendingHyphenJoin, character.isLetter, character.isLowercase {
                    groupCounted = true // merged token already counted
                } else {
                    groupCounted = false
                }
                pendingHyphenJoin = false
            }
            if !groupCounted, character.isLetter || character.isNumber {
                tokenCountSoFar += 1
                groupCounted = true
            }
        }
        characters.append(styled)
    }

    /// A single joining space (hard-wrapped line join).
    func appendSpace() {
        if !characters.isEmpty { pendingSpace = true }
    }

    func paragraphBreak() {
        if !characters.isEmpty { pendingSpace = true }
        pendingParagraphStart = true
    }

    /// Insertion-point token index now (same convention as EPUB
    /// table refs: the next token to be written), maintained
    /// incrementally by ``appendStyled(_:)`` so it mirrors the final
    /// tokenizer's numbering after hyphen rejoins and orphan merges.
    func currentTokenIndex() -> Int {
        tokenCountSoFar
    }

    func recordTable(rows: [[String]], caption: String?) {
        let tokenIndex = currentTokenIndex()
        tables.append(RawTable(tokenIndex: tokenIndex, rows: rows, caption: caption))
        paragraphBreak()
    }

    // MARK: verse/code blocks

    func beginVerseBlock(_ kind: VerseKind) {
        paragraphBreak()
        let start = currentTokenIndex()
        verseStack.append(VerseContext(kind: kind, startToken: start, lineStarts: [start]))
    }

    func verseLineBreak() {
        guard !verseStack.isEmpty else { paragraphBreak(); return }
        let index = currentTokenIndex()
        let top = verseStack.count - 1
        if verseStack[top].lineStarts.last != index {
            verseStack[top].lineStarts.append(index)
        }
        paragraphBreak()
    }

    func endVerseBlock() {
        guard let context = verseStack.popLast() else { return }
        let endToken = currentTokenIndex()
        var starts = context.lineStarts.filter { $0 >= context.startToken && $0 < endToken }
        if starts.first != context.startToken { starts.insert(context.startToken, at: 0) }
        var lines: [VerseLineSpan] = []
        for (offset, start) in starts.enumerated() {
            let end = offset + 1 < starts.count ? starts[offset + 1] : endToken
            if end > start { lines.append(VerseLineSpan(startToken: start, endToken: end)) }
        }
        if !lines.isEmpty {
            verseBlocks.append(VerseBlockRef(
                chapterIndex: 0, startTokenIndex: context.startToken,
                kind: context.kind, lines: lines))
        }
        paragraphBreak()
    }

    /// Verse blocks carry a placeholder chapter index (0) while
    /// building; assembly rebases them onto the retained chapter
    /// numbering (tokenless chapters drop out) via this method.
    func rebasedVerseBlocks(chapterIndex: Int, tokenCount: Int) -> [VerseBlockRef] {
        verseBlocks.compactMap { block in
            let lines = block.lines.compactMap { line -> VerseLineSpan? in
                let start = min(line.startToken, tokenCount), end = min(line.endToken, tokenCount)
                return end > start ? VerseLineSpan(startToken: start, endToken: end) : nil
            }
            guard !lines.isEmpty else { return nil }
            return VerseBlockRef(chapterIndex: chapterIndex,
                                 startTokenIndex: min(block.startTokenIndex, tokenCount),
                                 kind: block.kind, lines: lines)
        }
    }
}

/// Sequence of chapter builders with "start a chapter" semantics
/// shared by the three parsers: starting a chapter when the current
/// builder is still empty just titles it (no empty preamble chapter).
final class TextChapterAccumulator {
    private var builders: [TextChapterBuilder] = []
    private(set) var current = TextChapterBuilder()

    func startChapter(title: String?) {
        if current.isEmpty {
            if current.title == nil { current.title = title }
        } else {
            builders.append(current)
            current = TextChapterBuilder(title: title)
        }
    }

    func finish() -> [TextChapterBuilder] {
        builders.append(current)
        return builders
    }
}

// MARK: - HTML walker

/// Tolerant HTML scanner for loose article HTML (the §13 Vinge shape:
/// `<br>`-separated hard-wrapped lines, no `<p>` wrappers). Not a DOM:
/// a tag/text sweep with explicit mode stacks for skip subtrees,
/// tables, `pre`, and heading capture — malformed nesting degrades
/// to plain text flow instead of failing the import.
final class HTMLTextParser {
    let accumulator = TextChapterAccumulator()
    private let chapterLevels: Set<Int>

    private(set) var bookTitle = ""
    private(set) var author: String?

    private var titleTagText = ""
    private var firstH1Text = ""
    private var capturingTitle = false

    private var skipStack: [String] = []
    private var italicDepth = 0
    private var boldDepth = 0

    private var headingLevel: Int?
    private var headingIsChapterStart = false
    private var headingPieces: [String] = []

    private var preDepth = 0
    private var pendingBreaks = 0

    private struct TableState {
        var rows: [[String]] = []
        var caption: String?
        var currentRow: [String]?
        var cellPieces: [String]?
        var cellSpan = 1
        var captionPieces: [String]?
        var inCaption = false
    }
    private var table: TableState?

    init(chapterLevels: Set<Int>) { self.chapterLevels = chapterLevels }

    private var builder: TextChapterBuilder { accumulator.current }

    func parse(_ html: String) {
        var index = html.startIndex
        while index < html.endIndex {
            if html[index] == "<" {
                // Comments: skip to "-->".
                if html[index...].hasPrefix("<!--") {
                    let search = html.index(index, offsetBy: 4, limitedBy: html.endIndex) ?? html.endIndex
                    if let close = html.range(of: "-->", range: search..<html.endIndex) {
                        index = close.upperBound
                    } else { break }
                    continue
                }
                guard let tagEnd = findTagEnd(html, from: index) else {
                    handleText(decodeEntities(String(html[index...])))
                    break
                }
                let tagContent = String(html[html.index(after: index)..<tagEnd])
                handleTag(tagContent)
                index = html.index(after: tagEnd)
            } else {
                let next = html[index...].firstIndex(of: "<") ?? html.endIndex
                handleText(decodeEntities(String(html[index..<next])))
                index = next
            }
        }
        if capturingTitle { finishTitleCapture() }
        if headingLevel != nil { finishHeading() }
        if preDepth > 0 { builder.endVerseBlock(); preDepth = 0 }
        if table != nil { finishTable() }
        bookTitle = !titleTagText.isEmpty ? titleTagText : firstH1Text
    }

    private func decodeEntities(_ text: String) -> String {
        TextBookParser.decodeHTMLEntities(text)
    }

    /// Index of the `>` closing the tag that starts at `start`,
    /// ignoring `>` inside quoted attribute values.
    private func findTagEnd(_ html: String, from start: String.Index) -> String.Index? {
        var cursor = start
        var quote: Character?
        while cursor < html.endIndex {
            let character = html[cursor]
            if let activeQuote = quote {
                if character == activeQuote { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                return cursor
            }
            cursor = html.index(after: cursor)
        }
        return nil
    }

    private func handleText(_ decoded: String) {
        if capturingTitle {
            titleTagText += decoded
            return
        }
        if !skipStack.isEmpty { return }
        if table != nil {
            guard var state = table else { return }
            if state.inCaption {
                state.captionPieces?.append(decoded)
            } else if state.cellPieces != nil {
                state.cellPieces?.append(decoded)
            }
            table = state
            return
        }
        let capturingHeading = headingLevel != nil
        if capturingHeading { headingPieces.append(decoded) }

        if preDepth > 0 {
            let segments = decoded.components(separatedBy: "\n")
            for (offset, segment) in segments.enumerated() {
                if offset > 0 { builder.verseLineBreak() }
                if !segment.isEmpty {
                    builder.appendText(segment, italic: italicDepth > 0, bold: boldDepth > 0)
                }
            }
            if decoded.contains(where: { !$0.isWhitespace }) { pendingBreaks = 0 }
            return
        }

        builder.appendText(decoded, italic: italicDepth > 0, bold: boldDepth > 0,
                           heading: headingLevel != nil)
        // Whitespace-only runs (source formatting between <br>s) do
        // not reset the single/double-<br> count.
        if decoded.contains(where: { !$0.isWhitespace }) { pendingBreaks = 0 }
    }

    private func handleTag(_ rawContent: String) {
        let content = rawContent.trimmingCharacters(in: .whitespaces)
        guard !content.isEmpty else { return }
        if content.hasPrefix("!") || content.hasPrefix("?") { return } // doctype / PI

        let closing = content.hasPrefix("/")
        let body = closing ? String(content.dropFirst()).trimmingCharacters(in: .whitespaces) : content
        var nameEnd = body.startIndex
        while nameEnd < body.endIndex, body[nameEnd].isLetter || body[nameEnd].isNumber {
            nameEnd = body.index(after: nameEnd)
        }
        guard nameEnd > body.startIndex else { return }
        let name = String(body[body.startIndex..<nameEnd]).lowercased()
        let rest = String(body[nameEnd...])
        let selfClosing = rest.trimmingCharacters(in: .whitespaces).hasSuffix("/")
        let attributes = parseAttributes(rest)

        if closing {
            handleEndTag(name)
            return
        }

        if capturingTitle {
            // A well-formed title ends at </title> (handleEndTag). If a
            // block/head boundary arrives first, end capture so malformed
            // markup cannot swallow the body (#256), then process the tag.
            if name == "title" { return }
            let endsCapture = name == "head" || name == "body"
                || Self.blockTags.contains(name)
                || Self.headingTags.contains(name)
            guard endsCapture else { return }
            finishTitleCapture()
        }

        // <title>: captured for metadata, never tokenised. Only the first
        // document title counts, and titles inside skipped subtrees (e.g.
        // <svg><title>) must not leak into metadata or swallow the body.
        if name == "title" {
            let allowedScope = skipStack.isEmpty || skipStack == ["head"]
            if allowedScope, titleTagText.isEmpty, !selfClosing {
                titleTagText = ""
                capturingTitle = true
            }
            return
        }

        if name == "meta" {
            if attributes["name"]?.lowercased() == "author",
               let contentAttr = attributes["content"], !contentAttr.trimmingCharacters(in: .whitespaces).isEmpty {
                author = TextBookParser.collapsedWhitespace(decodeEntities(contentAttr))
            }
            return
        }

        // A body start implicitly closes an unclosed head (#256).
        if name == "body", skipStack.last == "head" { skipStack.removeLast() }

        // Inside a skipped subtree: track nesting until it closes.
        if !skipStack.isEmpty {
            if !isVoid(name), !selfClosing { skipStack.append(name) }
            return
        }
        if Self.skipTags.contains(name) || isHidden(attributes) {
            if !isVoid(name), !selfClosing { skipStack.append(name) }
            return
        }

        if table != nil {
            handleTableStart(name: name, attributes: attributes, selfClosing: selfClosing)
            return
        }
        if name == "table" {
            table = TableState()
            builder.paragraphBreak()
            pendingBreaks = 0
            return
        }

        switch name {
        case "br":
            if preDepth > 0 {
                builder.verseLineBreak()
            } else if pendingBreaks == 0 {
                pendingBreaks = 1
                builder.appendSpace()
            } else {
                pendingBreaks += 1
                builder.paragraphBreak()
            }
            return
        case "hr":
            builder.paragraphBreak()
            pendingBreaks = 0
            return
        case "img":
            builder.appendSpace()
            pendingBreaks = 0
            return
        case "pre":
            builder.paragraphBreak()
            if preDepth == 0 { builder.beginVerseBlock(.code) }
            preDepth += 1
            pendingBreaks = 0
            return
        case "h1", "h2", "h3", "h4", "h5", "h6":
            let level = Int(name.dropFirst()) ?? 1
            builder.paragraphBreak()
            pendingBreaks = 0
            headingLevel = level
            headingPieces = []
            headingIsChapterStart = chapterLevels.contains(level)
            if headingIsChapterStart {
                accumulator.startChapter(title: nil)
            }
            return
        case "em", "i":
            italicDepth += 1
            return
        case "strong", "b":
            boldDepth += 1
            return
        default:
            break
        }

        if Self.blockTags.contains(name) {
            builder.paragraphBreak()
            pendingBreaks = 0
        }
    }

    private func handleEndTag(_ name: String) {
        if capturingTitle {
            if name == "title" { finishTitleCapture(); return }
            let endsCapture = name == "head" || name == "body"
                || Self.blockTags.contains(name)
                || Self.headingTags.contains(name)
            guard endsCapture else { return }
            finishTitleCapture()
            // Fall through so </head> still closes its skipped subtree (#256).
        }
        if !skipStack.isEmpty {
            if let position = skipStack.lastIndex(of: name) {
                skipStack.removeSubrange(position...)
            }
            return
        }
        if table != nil {
            handleTableEnd(name)
            return
        }
        if name == "pre" && preDepth > 0 {
            preDepth -= 1
            if preDepth == 0 {
                builder.endVerseBlock()
                pendingBreaks = 0
            }
            return
        }
        if Self.headingTags.contains(name), headingLevel != nil {
            finishHeading()
            return
        }
        switch name {
        case "em", "i":
            italicDepth = max(0, italicDepth - 1)
        case "strong", "b":
            boldDepth = max(0, boldDepth - 1)
        default:
            if Self.blockTags.contains(name) {
                builder.paragraphBreak()
                pendingBreaks = 0
            }
        }
    }

    private func finishTitleCapture() {
        titleTagText = TextBookParser.collapsedWhitespace(titleTagText)
        capturingTitle = false
    }

    private func finishHeading() {
        let text = TextBookParser.collapsedWhitespace(headingPieces.joined(separator: " "))
        if headingIsChapterStart, !text.isEmpty, builder.title == nil {
            builder.title = text
        }
        if headingLevel == 1, firstH1Text.isEmpty {
            firstH1Text = text
        }
        headingLevel = nil
        headingPieces = []
        headingIsChapterStart = false
        builder.paragraphBreak()
        pendingBreaks = 0
    }

    // MARK: table capture

    private func handleTableStart(name: String, attributes: [String: String], selfClosing: Bool) {
        guard var state = table else { return }
        switch name {
        case "caption":
            state.inCaption = true
            state.captionPieces = []
        case "tr":
            // Close any dangling cell/row from malformed markup.
            if let pieces = state.cellPieces {
                closeCell(&state, pieces: pieces)
            }
            state.currentRow = []
        case "td", "th":
            if state.currentRow == nil { state.currentRow = [] }
            state.cellPieces = []
            // #255: clamp absurd colspan values so a tiny malformed file
            // cannot hang or OOM the importer.
            state.cellSpan = min(max(1, Int(attributes["colspan"] ?? "") ?? 1), Self.maximumExpandedColumns)
            if selfClosing { closeCell(&state, pieces: []) }
        default:
            break
        }
        table = state
    }

    private func closeCell(_ state: inout TableState, pieces: [String]) {
        let text = TextBookParser.collapsedWhitespace(pieces.joined(separator: " "))
        for _ in 0..<state.cellSpan { state.currentRow?.append(text) }
        state.cellPieces = nil
        state.cellSpan = 1
    }

    private func handleTableEnd(_ name: String) {
        guard var state = table else { return }
        switch name {
        case "td", "th":
            if let pieces = state.cellPieces { closeCell(&state, pieces: pieces) }
        case "tr":
            if let pieces = state.cellPieces { closeCell(&state, pieces: pieces) }
            if let row = state.currentRow, !row.isEmpty { state.rows.append(row) }
            state.currentRow = nil
        case "caption":
            if let pieces = state.captionPieces {
                let caption = TextBookParser.collapsedWhitespace(pieces.joined(separator: " "))
                state.caption = caption.isEmpty ? nil : caption
            }
            state.captionPieces = nil
            state.inCaption = false
        case "table":
            table = state
            finishTable()
            return
        default:
            break
        }
        table = state
    }

    private func finishTable() {
        guard var state = table else { return }
        if let pieces = state.cellPieces { closeCell(&state, pieces: pieces) }
        if let row = state.currentRow, !row.isEmpty { state.rows.append(row) }
        table = nil
        if !state.rows.isEmpty {
            builder.recordTable(rows: state.rows, caption: state.caption)
        } else {
            builder.paragraphBreak()
        }
        pendingBreaks = 0
    }

    // MARK: tag helpers

    private func isVoid(_ name: String) -> Bool {
        Self.voidTags.contains(name)
    }

    private func isHidden(_ attributes: [String: String]) -> Bool {
        if attributes.keys.contains("hidden") { return true }
        guard let style = attributes["style"]?.lowercased() else { return false }
        let compact = style.replacingOccurrences(of: " ", with: "")
        return compact.contains("display:none") || compact.contains("visibility:hidden")
    }

    private func parseAttributes(_ rest: String) -> [String: String] {
        var attributes: [String: String] = [:]
        var index = rest.startIndex
        func skipSeparators() {
            while index < rest.endIndex,
                  rest[index].isWhitespace || rest[index] == "/" {
                index = rest.index(after: index)
            }
        }
        while index < rest.endIndex {
            skipSeparators()
            guard index < rest.endIndex else { break }
            var key = ""
            while index < rest.endIndex, !rest[index].isWhitespace,
                  rest[index] != "=", rest[index] != "/" {
                key.append(rest[index])
                index = rest.index(after: index)
            }
            skipSeparators()
            var value = ""
            if index < rest.endIndex, rest[index] == "=" {
                index = rest.index(after: index)
                skipSeparators()
                if index < rest.endIndex, rest[index] == "\"" || rest[index] == "'" {
                    let quote = rest[index]
                    index = rest.index(after: index)
                    while index < rest.endIndex, rest[index] != quote {
                        value.append(rest[index])
                        index = rest.index(after: index)
                    }
                    if index < rest.endIndex { index = rest.index(after: index) }
                } else {
                    while index < rest.endIndex, !rest[index].isWhitespace {
                        value.append(rest[index])
                        index = rest.index(after: index)
                    }
                }
            }
            if !key.isEmpty {
                attributes[key.lowercased()] = value
            }
        }
        return attributes
    }

    /// Upper bound on one cell's expanded `colspan` (#255).
    static let maximumExpandedColumns = 100

    private static let voidTags: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr",
    ]

    private static let skipTags: Set<String> = [
        "script", "style", "head", "nav", "iframe", "svg", "object",
        "form", "noscript", "template", "select", "textarea", "button",
        "audio", "video", "canvas", "map",
    ]

    private static let headingTags: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]

    private static let blockTags: Set<String> = [
        "p", "div", "section", "article", "main", "blockquote", "ul", "ol",
        "li", "dt", "dd", "figcaption", "figure", "header", "footer",
        "aside", "address", "details", "summary", "search", "hgroup",
    ]
}
