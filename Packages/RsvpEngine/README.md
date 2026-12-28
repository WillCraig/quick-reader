# RsvpEngine

Self-contained Swift package implementing the RSVP heart of Quick Reader:
tokenization, pacing, ORP, chunking, and the position cursor. Foundation
only — no UI imports. Swift tools 6.0; platforms iOS 26 (`.iOS("26.0")`
string form, because the `.v26` enum needs PackageDescription 6.2) and
macOS 15 (so `swift test` runs locally on a Mac).

```sh
cd Packages/RsvpEngine && swift test
```

## Spec map

| Area | Spec | Code | Notes / decisions where the spec is silent |
|---|---|---|---|
| Token stream & position | §4.2 | `Types.swift`, `Tokenizer.swift` | `Token`/`FootnoteRef`/`BookPosition` use the exact shared contract fields. `characterOffset` is in `Character` (grapheme) units into the chapter text with paragraphs joined by `"\n\n"`, pointing into the *original* paragraph text (even after hyphen rejoins). Position `(chapterIndex, tokenIndex)` is the single source of truth. |
| Never-split tokens | §4.2 | `Tokenizer` | Numbers with commas/decimals (`1,000.50`) stay whole (whitespace split + numeric pattern flag). Hyphenated line-breaks rejoin: dropped hyphen before a lowercase continuation (`exam-\nple` → `example`), kept hyphen before an uppercase one (`New-\nYork` → `New-York`). |
| Abbreviations | §4.2 | `Tokenizer.sentenceAbbreviations`, `TokenTextClassifier.isSentenceFinalAbbreviation` | Required list (Dr. Mr. Mrs. Ms. e.g. i.e. etc. U.S. U.K. vs. St. approx.) plus documented common extensions (Prof., months, …), single-letter initials (`J.`) and dotted initialisms (`U.S.A.`). Contextual, not blanket: the never-ending subset (titles/labels — Dr. Mr. Mrs. Ms. Prof. Sr. Jr. St. vs. Fig. No. approx. e.g. i.e.) never classes as `.sentenceEnd`, and single-letter initials never do alone; other listed abbreviations class as `.sentenceEnd` only when the next token starts capitalized (`…etc. She left.`), else `.none`. Paragraph-final always wins as `.paragraphEnd`. |
| URLs / emails | §4.2 | `Token.isURLOrEmail` (derived, no extra stored field) | Single token; carries `.other` punctuation class unless a stronger terminator (sentence/comma/paragraph-end) applies, and pacing applies `urlEmailMultiplier` (default 1.5×, adjustable — §4.2 says "extra time" without a number). Bare domains (`example.com`) count only with a known TLD (built-in list), so missing-space boundaries (`end.Start`, `file.txt`) are not misread as domains. |
| Dialogue / dashes / ellipses | §4.2 | `Tokenizer` orphan-punctuation merge | Standalone `—`, `...`/`…`, commas, etc. attach to the previous token (or the next at paragraph start); never orphan tokens. Ellipsis class is `.other`, not sentence-end. |
| Sentence-end detection | §4.2/§4.3 | `Tokenizer.punctuationClass(for:isLastInParagraph:)` | `.`/`!`/`?` plus trailing closing quotes/brackets. The last token of a paragraph is always `.paragraphEnd`, superseding sentence/comma (it drives the 2.5× + blank beat). `,` → `.comma`; `;`/`:` → `.semicolonColon`; trailing dash/ellipsis/URL → `.other`. |
| Emphasis | §4.2 | `ParagraphInput`/`EmphasisRun` | Simplified runs (start/length in paragraph `Character` offsets) or whole-paragraph italics/bold; token flags by range overlap. |
| CJK | §12 | `Tokenizer.isCJKCharacter` | Character-chunk mode: every CJK character is its own token; CJK punctuation attaches to the preceding character (sentence-end for `。！？`, comma/semicolon for `、；：`). Non-CJK runs still tokenize as words. RTL tokenizes on whitespace only (RSVP RTL is v2, §12). |
| ORP | §4.1 | `ORP.orpIndex(for:)` | Spritz-style table by letter/digit count — 1–3→rank 0, 4–5→1, 6–8→2, 9–12→3, 13+→4 (capped at the 5th letter, so German compounds/chemical names anchor deterministically and are never truncated). Rank counts letters/digits only, so the focal letter is never punctuation (`1,000` → second digit). Returns a `Character` offset into the original word; 0 for empty/punctuation-only. In chunk mode the anchor is the middle word (§4.3). |
| Pacing multipliers | §4.3 table | `PacingConfig` + `Pacing.multiplier(for:config:)` | Defaults exactly the table: length 9–12 → 1.2, 13+ → 1.4, comma/semicolon/colon → 1.5, sentence-end → 2.0, paragraph-end → 2.5, number → 1.5, all-caps (3+ caps letters) → 1.3, paragraph-first → 1.2. Every multiplier is individually adjustable (and clamped ≥ 0). **Stacking decision** (spec silent): factors multiply; punctuation contributes exactly one factor. Word length counts letters/digits only. |
| Smart pacing off | §4.3 | `PacingConfig.smartPacing` | All smart factors become 1.0 and the blank beat disappears (metronome). Ramp-in is independent (§11 lists it separately) and still applies unless `rampInEnabled` is off. |
| Ramp-in / resume | §4.3 | `Pacing.rampSpeedFactor`, `SessionPacer` | Session word counter (0-based). Word 0 runs at 60% speed, rising linearly to 100% at word 9 (10-word ramp); resume re-ramps over 5 words (`SessionPacer.resume()`, `restart()` for a fresh session). Duration multiplier is `1/speedFactor`. `SessionPacer` advances by 1 per word / by chunk word-count. |
| Speed range/steps | §4.3 | `Pacing.snappedWpm` | Clamped 100…1000; steps of 10 up to 600, 25 above 600, nearest step, ties up. All duration APIs snap wpm first. |
| Blank beat | §4.3 | `PacingConfig.paragraphBlankBeatMs` (default **250 ms**) | Extra fixed pause after a paragraph-end token; included in `durationMs`, excluded from `wordDurationMs`, not ramp-scaled, 0 when smart pacing is off. |
| Chunk mode | §4.3 | `Chunker`, `Chunk`, `Pacing.chunkDurationMs` | Sizes 1/2/3 (clamped). Frame pacing **sums** the per-token multipliers (`chunkMultiplier` = Σ `multiplier(for:)`): each token keeps its own length/punctuation/number/all-caps/URL/paragraph-first factors, ramp advances per word, and blank beats sum per paragraph-end token — so chunk N lasts exactly as long as its N words at 1-word pacing (effective-wpm invariant; this supersedes an earlier longest-token reading that delivered ~N× speed). Anchor token is `count/2` (middle; upper-middle for 2). A 1-word chunk's duration equals its token's duration. |
| Cursor | §4.2/§4.4 | `RsvpCursor` | Value type over `[[Token]]`; clamps into range, skips empty chapters, crosses chapters on advance/retreat, `advance(byWords:)` returns the signed words actually moved, chapter jumps land on chapter token 0 (previous-chapter from mid-chapter goes to the *previous* chapter). |
| Chapter heading card | §4.1 | (token flag only) | Tokens carry `isHeading`; the 1.2 s title-card hold is a UI/session concern outside this package. |

## API sketch

```swift
let chapters = Tokenizer.tokenize(chapters: [
    [ParagraphInput(text: "Chapter text here."), ParagraphInput(text: "A heading", isHeading: true)],
])
var cursor = RsvpCursor(chapters: chapters, chunkSize: 2)
let config = PacingConfig()                 // SPEC §4.3 defaults
var pacer = SessionPacer(wpm: 450, config: config)
if let token = cursor.currentToken {
    let ms = pacer.duration(for: token)     // includes ramp + blank beat
}
let chunks = Chunker.chunks(of: chapters[0], chunkSize: 3)
let frameMs = pacer.chunkDuration(for: chunks[0])
let focal = ORP.orpIndex(for: token.text)   // Character offset of ORP letter
```
