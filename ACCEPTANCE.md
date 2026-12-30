# Quick Reader — Acceptance Harness (Workstream G)

SPEC §13 (test corpus), §14 (performance budgets), §17 (acceptance
criteria), §4.5 (Sentence Peek). Issue #7.

**Honest headline:** this workstream delivers the acceptance *harness* and a
legally clean, generated/benched corpus — it does **not** make §17 fully
green. Generated-fixture legs are automated and passing; real-file legs are
measured on locally supplied copies where legally reachable (Mill public
domain; Turing and Chalmers hosted copies measured 2026-12-22, issue #42;
generated scan-like fixture 5 OCR quality measured 2026-12-22, issue #43)
or honestly blocked (real-world degraded scans); device legs (kill/relaunch timing, strip window,
cross-device sync, proxy log) remain manual/blocked as itemised below.
Nothing copyrighted is committed anywhere in this workstream.

## How to run

```sh
scripts/run_all_tests.sh            # all suites, teed logs, PASS/FAIL summary
```

- `swift test` for `Packages/RsvpEngine`, `Packages/EpubKit`,
  `Packages/PdfIngestion`, `Packages/Acceptance`, then `xcodebuild test`
  for the app (`QuickReaderTests`) on an iPhone simulator — the standard
  `Will Standard iPhone 17 Pro Max` when installed, otherwise the first
  available iPhone simulator with a loud warning. Override with
  `SIM_NAME=...`; `SKIP_APP=1` runs packages only; `REGENERATE_PROJECT=1`
  runs `xcodegen generate` first.
- Logs land in `.build/acceptance-logs/run-<random>/` (via `mktemp -d`, gitignored).
  The script exits nonzero if any suite fails.
- Local real-book fetch (Mill, public domain): `scripts/fetch_gutenberg.sh`
  downloads into `Packages/Acceptance/FixturesLocal/` — gitignored,
  **never commit those bytes**.

## Test inventory

| Suite | Tests | Covers |
|---|---:|---|
| `Packages/RsvpEngine` | 128 | Tokenizer/Pacing/ORP.orpIndex/Chunker/RsvpCursor/SessionPacer units |
| `Packages/EpubKit` | 71 | EPUB3/2 parsing, footnotes, tables, full-text index, partial import |
| `Packages/PdfIngestion` | 31 | PDF reflow/Path B/OCR, headers, columns, emphasis, outline→chapters (hand-written outline PDF + env-guarded real-Turing check, skips without `LOCAL_TURING_PDF`), fixture-5 OCR quality (env-guarded; skips without `QR_SCANNED_FIXTURE_PDF`) |
| `Packages/Acceptance` | 28 | This harness (below) |
| App (`QuickReaderTests`) | 257 | Swift Testing app suites on simulator: reader core/ORP/pagination, sync + position file, reading stats, teleprompter sync, settings audit, import routes, book sheets/files, resume widget, search index, token-cache format |
| **Total** | **515** | |

Counting method (regenerated 2026-12-27, issue #163): static declaration
counts — every XCTest `func test…()` under `Packages/*/Tests` plus every
Swift Testing `@Test` under `QuickReaderTests/`. Env-guarded tests count
as declared (they skip at runtime without their local fixtures), and no
parameterized `@Test(arguments:)` declarations exist, so declaration
count equals test-case count. README.md and PROFILING.md use this same
method.

Acceptance suite (`Packages/Acceptance/Tests/AcceptanceTests/`):

| File | Tests | SPEC |
|---|---:|---|
| `EpubAcceptanceTests` | 3 | §13 #6 synthetic novel, §7.1 import budget, §17 known-sentence position sync |
| `PdfAcceptanceTests` | 2 | §13 #2 Turing-like generated PDF, §13 #5 scanned Path B |
| `RsvpAcceptanceTests` | 5 | §17 ORP invariance (10k tokens), §4.3 pacing recorded-log table, ramp-in/resume, metronome |
| `SentencePeekTests` | 6 | §4.5 prev/cur/next window incl. chapter boundaries; position Codable round-trip |
| `PerfHarnessTests` | 2 | §14 Mac-proxy perf (cold decode to token 50,000; 10k pacing loop) |
| `ManifestTests` | 7 | §13 `fixtures/manifest.json` schema + generator/manifest drift pin |
| `TextAcceptanceTests` | 2 | §13 #1 TXT twin (Gutenberg header/footer strip), §13 #3 Vinge-style HTML stand-in (§7.3, #48) |
| `MobyDickLocalTests` | 1 | Real-book EPUB3 leg, env-guarded by `QR_MOBY_EPUB3` (skips without a local pg2701 file) |

## §13 fixtures (`Packages/Acceptance/fixtures/manifest.json`)

One entry per SPEC §13 fixture with name, `source`, license basis,
`expectedChapters`, `expectedWordCountRange` (±1% where measured),
`knownSentence` + tokenIndex (where known), `importTimeBudgetSec`,
`generatedBy`, `generatedNotCommitted`, `standIn`, `status`, and notes.
`ManifestTests` pins the generated entries to the in-code generators so
the JSON can never silently drift, and decode fails immediately on an
unknown vocabulary value or a malformed word-count range.

Allowed `source` values: `gutenberg` (Project Gutenberg, fetched locally),
`public` (other publicly reachable files, local or URL-only), `generated`
(original/synthetic material produced for the suite).

Allowed `status` values: `measured` (counts recorded from a local run),
`manual` (remaining verification is a human/local step), `automated`
(the suite generates and checks the fixture in-process), `blocked`
(the leg cannot be verified yet). These mix measurement state with
remaining work; they are a closed set, not free-form labels.

`expectedWordCountRange` is JSON `[min, max]` or `null` when unmeasured.
Decode requires the key, exactly two integers, and `min <= max`.

`generatedNotCommitted` is true when the fixture bytes are produced for
the suite and never committed. Fixture 6 is built in code at test time.
Fixture 5 is generated by the manually run
`scripts/generate_scanned_fixture.swift` (the OCR test skips without that
local PDF) and is therefore not produced automatically at test time.

| # | Fixture | Source | How verified here |
|---|---|---|---|
| 1 | Mill, *Utilitarianism* (Gutenberg #11224 EPUB/TXT) | gutenberg (public domain) | **Measured** 2026-12-22 with EpubKit on the locally fetched EPUB (debug Mac): 3 spine chapters, 30,632 tokens, 0 warnings, import 1.758 s vs 3.0 s budget. Known sentence recorded (ch. 1, token 1). Bytes deleted after the bench; counts only in the manifest. The v1.1 TXT stripping (§7.3) is now implemented (issue #48) and verified on a generated invented-header stand-in (`TextAcceptanceTests`); the real TXT twin's counts remain unmeasured. |
| 2 | Turing, *Computing Machinery and Intelligence* (PDF) | public (local only) | **Measured** 2026-12-22 (#42, debug Mac): UMBC born-digital copy reflows 22 pp → 11,768 tokens in 0.40 s vs 3.0 s budget, 1 fallback chapter (that copy has no outline), known sentence ch. 0 token 23. JSTOR-scan mirror carries a real 28-entry per-page outline (`p. 433`–`p. 460`) but scanned pages → correctly Path B. Outline→chapters on born-digital text verified via a `/tmp`-only section-outlined derivative (7 chapters, token total identical) and pinned in CI by a hand-written outline PDF in `PdfIngestionTests`; generated Turing-like stand-in still covers header/footer stripping (`PdfAcceptanceTests`). |
| 3 | Vinge, *The Coming Technological Singularity* (HTML) | public (URL only) | **Stand-in automated; real file manual.** The v1.1 HTML importer (§7.3/§16, issue #48) rejoins hard breaks (single `<br>` = space, double `<br>` = paragraph), verified exactly on a generated Vinge-style fixture (`TextAcceptanceTests`). The real file is referenced by URL only and never vendored, so its counts remain unmeasured. |
| 4 | Chalmers, *The Singularity: A Philosophical Analysis* (PDF) | public (local only) | **Measured** 2026-12-22 (#42, debug Mac): Gwern-hosted 2016 reprint reflows 54 pp → 26,381 tokens in 1.30 s vs 3.0 s budget, 1 fallback chapter (that copy has no outline; no heading-based chapter splitting), known sentence ch. 0 token 10. |
| 5 | Scanned-page PDF | generated | **Measured** 2026-12-22: locally generated image-only PDF (`scripts/generate_scanned_fixture.swift`; original prose rendered to page images, JPEG-re-encoded, embedded with no text layer — written outside the repo, never committed) → Path B ("Scanned · 3 pages — page view, OCR not run"), page render OK, `makeReadable` OCR word recall/precision **409/410 words (99.8%)**, per-page confidences 1.0, badge "OCR · 3 pages → 1 chapter" (`PdfIngestionTests.testLocalScannedFixtureOCRQuality`, env-guarded by `QR_SCANNED_FIXTURE_PDF` + ground-truth sidecar; skips cleanly without the local file). Blank-PDF Path B classification also covered in `PdfAcceptanceTests`. Real-world degraded scans + the on-device leg remain manual. |
| 6 | 500+ page novel EPUB, footnotes + images | generated | Automated exactly: 520-page synthetic novel, 26 chapters, 52,053 tokens, 26 footnotes with **0** marker words in the stream, cover + per-chapter images, known sentence at ch. 0 token 2. |

## §17 Acceptance Criteria — verbatim checklist, with status

> - [ ] Import fixtures 1, 2, 4, 6 (§13) with correct chapters/word counts and budgets met
> - [ ] RSVP: ORP anchor does not move by a single pixel across a 10,000-word run; pacing multipliers verified against a recorded session log
> - [ ] Sentence Peek from any word shows the right sentence; resuming lands on the exact token, in both directions with Full Page
> - [ ] Kill the app mid-chapter → relaunch → same word, < 300 ms
> - [ ] Read on iPad, open on iPhone → position correct per §9 conflict rule
> - [ ] Strip window at minimum height is fully usable; resize mid-playback loses nothing
> - [ ] A scanned PDF imports as Path B, OCR produces a readable stream, badge shown
> - [ ] No network traffic in a full session except iCloud (verified by proxy log)

1. **Import fixtures 1, 2, 4, 6 …** — *Partially automated.*
   Automated: fixture 6 generated-exact and fixture 2 generated stand-in
   (`EpubAcceptanceTests`, `PdfAcceptanceTests`, timing below). Measured:
   fixture 1 (Mill, counts above) and, 2026-12-22 (#42), fixtures 2 and 4 on
   locally supplied hosted copies (Turing UMBC copy 11,768 tokens; Turing
   JSTOR copy correctly Path B; Chalmers reprint 26,381 tokens — counts
   above). **Remaining gap:** neither measured hosted copy combines a text
   layer with a semantic section outline (JSTOR's outline is per-page over
   scans; the UMBC/Chalmers copies have no outline), so outline→chapters on
   real text was verified via a `/tmp`-only section-outlined derivative and
   is pinned in CI by a hand-written outline PDF (`PdfIngestionTests`); a
   born-digital copy with a native section outline would close the last
   real-file leg.
   Manual (once app import is wired end-to-end): fetch fixture 1 with
   `scripts/fetch_gutenberg.sh`, import EPUB+TXT locally, confirm chapters/
   word counts against the manifest ranges above.
2. **RSVP: ORP anchor … 10,000-word run; pacing … recorded session log** —
   *Automated at model level; pixel leg manual.* Automated:
   `testORPAnchorInvarianceOverTenThousandTokenRun` (10,000 synthetic tokens;
   §4.1 rank table re-derived independently test-side and matched against
   `ORP.orpIndex`; word leading edges vary across 10 distinct pre-ORP widths
   while the modelled anchor x stays constant) and
   `testSessionPacerMatchesSpec43RecordedLogTable` (15-row log at 300 wpm:
   every §4.3 multiplier incl. paragraph-end 2.5× + 250 ms blank beat and,
   since the 2026-12 revision, the non-stacking max(display, punctuation)
   decision plus the dwell/blank-tail split; separate ramp-in/resume-ramp and
   metronome-off rows). Manual: on device, play 10,000 words in the strip,
   screen-record, and confirm the red ORP letter never leaves the focal
   ticks — the pixel claim cannot be made from a width model.
3. **Sentence Peek … both directions with Full Page** — *Automated core;
   Full Page direction manual/blocked.* Automated:
   `SentencePeekTests` against `Acceptance.SentenceWindow` (§4.5): prev/
   current/next at sentence starts, mid-sentence offsets, paragraph starts,
   chapter ends, heading resolution, and no cross-chapter bleed; the
   Codable position round-trip lands cursor + peek on the exact token.
   Manual/blocked-on: RSVP→Full Page and back at the same word in the app
   UI (needs the reader surfaces; exact-word both-ways check on iPad and
   iPhone once they land).
4. **Kill the app mid-chapter → relaunch → same word, < 300 ms** —
   *Automated proxy only; device leg manual.* Automated (Mac proxy, below):
   cold-decode + cursor-to-token-50,000. Manual on iPad/iPhone: import a
   book, play to a noted word, kill from the app switcher, relaunch and
   check (a) same word on screen, (b) stopwatch/console-timestamped
   launch-to-word time < 300 ms. Simulator timing is not a substitute.
5. **Read on iPad, open on iPhone → position per §9 conflict rule** —
   *Implemented (Workstream F) + automated; cross-device device leg manual.*
   Automated: the full §9 rule in `QuickReaderTests/SyncTests.swift`
   (truth table (a)/(b)/(c′) incl. the 30 s boundary, ties, symmetry, NaN;
   crash-safe `PositionFileStore`; `BatchedPositionWriter` batching;
   container-plan/factory local fallback — see [SYNC.md](SYNC.md)), plus
   `BookPosition` Codable round-trips in
   `EpubAcceptanceTests`/`SentencePeekTests` (the unit that survives a
   device switch). Manual remains: on signed builds with the iCloud
   container provisioned, read ≥30 s on iPad to a noted word, open on
   iPhone and confirm the further-and-newer rule picks that word; then
   open briefly (<30 s session) on the other device and confirm the §9
   rule does not rewind it. The simulator has no iCloud account, so real
   mirroring is not simulator-verifiable.
6. **Strip window at minimum height … resize mid-playback** — *Manual;
   blocked-on app strip UI.* Exact steps on iPad: Stage Manager strip at
   minimum height, confirm word + preview trail + controls usable; drag to
   resize while playing, confirm playback pauses during resize, resumes
   after, and the word never changes. No automated leg exists (no UI in
   these packages by design).
7. **Scanned PDF imports as Path B, OCR … badge shown** — *Automated
   classification/badge; OCR quality measured on a generated scan-like
   fixture (2026-12-22), real-world scan + device leg still manual.*
   Automated: `PdfIngestionTests` (blank PDF → Path B, page render,
   `makeReadable` OCR-badged result) and
   `PdfAcceptanceTests.testScannedStylePDFClassifiesAsPageMode`.
   Measured: a locally generated image-only PDF
   (`scripts/generate_scanned_fixture.swift`, written outside the repo)
   classifies Path B, renders, and OCRs via `makeReadable` at 409/410
   word recall/precision (99.8%, confidences 1.0, `isOCR` badge
   "OCR · 3 pages → 1 chapter") —
   `PdfIngestionTests.testLocalScannedFixtureOCRQuality`, env-guarded
   by `QR_SCANNED_FIXTURE_PDF`. Manual remains: supply a real (degraded)
   scanned PDF on device, confirm Path B + "page view, OCR not run" on
   the Book Sheet, tap *Make readable*, confirm a readable stream and
   the OCR badge.
8. **No network traffic … except iCloud (verified by proxy log)** —
   *Manual; by-construction partial.* The engine/ingestion packages import
   no networking APIs at all (grep of `Packages/*/Sources` for
   `URLSession`/`import Network`: none), but the criterion asks for a proxy
   log. Manual: attach a proxy (e.g. mitmproxy/Charles) to iPad+iPhone,
   run a full import + read session, and verify the log shows only iCloud
   endpoints. Not run in this workstream.

## §14 Performance Budgets — targets vs measured (this Mac)

All measurements: Apple M1 Max Mac, Xcode 27.3 / Swift 6.4.4, **debug**
`swift test` builds, 2026-12-22. Debug builds understate release speed;
a Mac is not an iPad. Treat every number as a proxy with a stated caveat,
never as the device budget met.

| §14 budget | Target | Measured here | Caveat / status |
|---|---|---|---|
| Cold launch → last word screen, playable | < 300 ms (device) | **162–231 ms** (four debug runs) for cold JSON-decode of a 50,001-token cache (8.8 MB) + cursor positioning to token 50,000 (`PerfHarnessTests`) | Mac proxy, *pessimistic*: full-stream decode vs §14's per-chapter token paging. Device leg still manual (checklist #4). Hard CI guard is 2,000 ms; <300 ms is the recorded target, and both runs happened to land under it on this Mac. |
| Synthetic-novel import (§7.1, feeds §14/§17.1) | < 3 s (iPad Air 4) | **0.75–0.79 s** to parse the generated 52,053-token EPUB across debug runs (`EpubAcceptanceTests`); Mill's real 30,632-token EPUB benched at **1.758 s** | Debug Mac, parse-only (zip bytes prebuilt). Hard assert 10 s. Real-novel-on-iPad number still manual. |
| 10k-word pacing loop (engine throughput sanity) | — (no target) | **39–62 ms** for 10,000 `SessionPacer.duration` calls across debug runs (`PerfHarnessTests`) | Labels the loop cost only; says nothing about frame pacing. |
| RSVP rendering 120 Hz / zero dropped frames, 10 min @ 600 wpm | sustained | not measured | Needs the app renderer on a ProMotion device (manual). |
| Font/theme re-layout of current chapter | < 100 ms | not measured | Needs Full Page UI (manual/blocked on app reader). |
| Memory: token strings paged per chapter | 1M-word book OK | not measured | Design property (§9 cache + per-chapter paging); no harness leg yet. |
| Battery: 1 h strip RSVP ≤ normal reading app | ≤ 1 h equiv. | not measured | Device measurement before v1 is called done (§14). Manual. |
| ORP anchor (§17.2, listed here as measured) | never moves | constant at model level over 10,000 tokens (see checklist #2) | Width-model proxy; pixel leg manual on device. |

## Findings worth knowing (from measuring real/generated fixtures)

- **Mill via Gutenberg EPUB:** EpubKit yields 3 spine chapters (the
  Gutenberg file grouping, license file included) rather than Mill's 5
  logical chapters (10 TOC entries), and Gutenberg header/license tokens
  ride along in the stream. Header/footer stripping belongs to the v1.1
  TXT path (§7.3); if the same cleanliness is wanted for EPUB, it is a
  separate ingestion decision — recorded here, not silently assumed.
- **PDF footnotes stay inline** (documented PdfIngestion limitation):
  reference markers/note text remain tokens; only EPUB footnotes are
  excluded from the stream. `PdfAcceptanceTests` pins this behaviour.
- **CoreGraphics cannot write outlines, but hand-written bytes can.**
  Outline→chapter detection (fixtures 2/4) is now pinned in CI by a
  hand-written `/Outlines` PDF generated in code (`PdfIngestionTests`),
  and real hosted copies were measured 2026-12-22 (#42): no freely hosted
  copy found combines a text layer with a semantic outline — the JSTOR
  Turing mirror's outline is per-page (`p. 433`…) over scanned images
  (correctly Path B), while the UMBC Turing and Gwern Chalmers copies are
  born-digital with no outline (1 fallback chapter each).
- **Fixture 5 OCR measured on a generated scan-like PDF** (issue #43,
  2026-12-22): clean ~216-dpi-style pages with JPEG artifacts OCR at
  99.8% word recall/precision (409/410). That is a ceiling for clean
  scans, not a claim about degraded real-world scans (skew, bleed-
  through, low contrast, handwriting) — those remain the manual device
  leg in checklist #7.
- **`SentenceWindow` is an acceptance helper**, not shipped Peek UI: it
  pins the §4.5 extraction contract (per-chapter, headings excluded,
  paragraph starts begin sentences) for the app to adopt or replace.

## Fixture legality

Generated fixtures are built in code at test time (words from a fixed
built-in list; drawn PDF text). The only real book ever fetched is Mill
from Project Gutenberg (public domain), into the gitignored
`Packages/Acceptance/FixturesLocal/`; after counting it, the bytes were
deleted. `scripts/fetch_gutenberg.sh` re-fetches on demand. Turing and
Chalmers copies (#42) were fetched into the opencode tmp dir outside the
repo, measured locally (`LOCAL_TURING_PDF`-guarded test), and only counts
recorded here — no other real book text, PDF, or HTML appears in this
repository.
