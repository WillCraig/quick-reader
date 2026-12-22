import Foundation

/// Optimal Recognition Point (SPEC §4.1). Pure and deterministic.
///
/// Rule (Spritz-style table by length, capped): let `L` be the number of
/// letters/digits in the word. The ORP is the `table[L]`-th letter/digit
/// (0-based rank among letters/digits, so punctuation never becomes the
/// focal letter — e.g. in `1,000` the ORP is the second digit):
///
/// | L    | rank |
/// |------|------|
/// | 1–3  | 0    |
/// | 4–5  | 1    |
/// | 6–8  | 2    |
/// | 9–12 | 3    |
/// | 13+  | 4    |
///
/// The rank caps at 4, so very long words (German compounds, chemical
/// names — SPEC §12) anchor on their 5th letter/digit and are never
/// truncated by this rule. The returned index is a `Character` offset into
/// the original string (leading punctuation shifts it). For an empty word
/// or a word with no letters/digits the result is 0 by convention (callers
/// should guard `isEmpty` before rendering an ORP).
public enum ORP {
    public static func orpIndex(for word: String) -> Int {
        let characters = Array(word)
        let alphanumericOffsets = characters.indices.filter { characters[$0].isLetter || characters[$0].isNumber }
        guard !alphanumericOffsets.isEmpty else { return 0 }
        let length = alphanumericOffsets.count
        let rank: Int
        switch length {
        case ..<4:
            rank = 0
        case 4...5:
            rank = 1
        case 6...8:
            rank = 2
        case 9...12:
            rank = 3
        default:
            rank = 4
        }
        return alphanumericOffsets[min(rank, alphanumericOffsets.count - 1)]
    }

    /// The ORP character itself, or nil when the word has none.
    public static func orpCharacter(in word: String) -> Character? {
        let characters = Array(word)
        let index = orpIndex(for: word)
        guard !characters.isEmpty, index < characters.count else { return nil }
        // Punctuation-only words report index 0 but have no focal letter.
        guard characters.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        return characters[index]
    }
}
