# PdfIngestion

PDF ingestion for Quick Reader: **SPEC §7.2** (PDF, two paths), with token
semantics from **§4.2** and pacing signals from **§4.3**, error behaviour
from **§12**, and fixtures from **§13 (fixtures 2, 4, 5)**.

Self-contained Swift package. `swift-tools-version: 6.0` with Swift 6
language mode; platforms iOS 26 / macOS 15. Dependencies: PDFKit, Vision,
CoreGraphics, ImageIO, Foundation only — no third-party code, no UI
(page images are returned as `CGImage`/`Data`). No Xcode project here;
the app target depends on this package.

## Spec mapping (§7.2)

| SPEC §7.2 requirement | Implementation |
|---|---|
| Path chosen automatically, changeable per book | `PdfIngestor.classify(pdf:)` → `PdfPath` (`.reflow` / `.pageModeScanned`) + stats + plain-language `reason`. `ingest(pdf:)` routes to the matching result. The app may override per book (§7.5) by calling `reflow`/`pageMode` directly. |
| Path A: PDFKit per-page extraction | `reflow(pdf:)` — per-page lines from `PDFPage.string`, with real bounds from `page.selection(for:)` ranges. |
| Columns detected, read in order | `PdfLineExtractor.readingOrder`: y-descending, plus the documented gutter heuristic below. |
| Hyphenation rejoined | `PdfTokenizer.joinedText`: trailing `-` + next-line lowercase rejoins with the hyphen dropped; capital/digit keeps it (true compounds); soft hyphen always dropped. |
| Headers/footers/page-numbers stripped by repetition | Edge-zone (top/bottom 12% of page) lines whose normalised text (digits wild-carded) repeats on ≥60% of pages (≥3-page docs only); standalone page numbers (`7`, `Page 7 of 12`, `— 7 —`) stripped at edges on any document. |
| Behaves exactly like an EPUB (§4.2 stream) | `PdfReflowResult.tokens: [Token]` using the shared contract (`Token`, `FootnoteRef`, `BookPosition`, `PunctuationClass`) verbatim. Abbreviations (`Dr.`, `e.g.`, `U.S.`) classify `.none`; last token of a paragraph is `.paragraphEnd`. |
| Chapters from PDF outline; else single chapter + page list | `PDFDocument.outlineRoot` flattened in document order; pages before the first bookmark form an untitled opening chapter. No outline → one chapter + `pageList` TOC (`Page N` → first token position). |
| Path B: crisp page images, no tokens | `PdfPageModeResult` (page count, classification, source bytes) + one-shot `renderPage(pdf:pageIndex:scale:) -> CGImage` / `renderPageData(...) -> Data` (PNG/JPEG). Sequential page display should open a `PdfPageRenderSession` once and reuse it; the session actor serializes PDFKit access so one `PDFDocument` is never used from two threads at once. |
| "Make readable" OCR — user action, never silent | `makeReadable(pdf:options:)` (async, Vision `.accurate` + language correction, per-page render at 3×). Result is badged via `isOCR == true` + `ocrPageConfidences`. **The UI must gate this behind an explicit user tap** — it is never called during import. The code says so again at the API. |
| Book Sheet shows path + why (§7.2) | `classification.reason` pre-ingest; `bookSheetDescription` post-ingest: `Reflowed · 212 pages → 38 chapters` / `Scanned · 212 pages — page view, OCR not run` / `OCR · …`. |
| §12 plain-language errors | `PdfIngestionError` (`corrupt`, `passwordProtected`, `emptyDocument`, `noTextLayer`, `pageOutOfRange`, `ocrFailed`, `renderingFailed`) with `plainLanguageMessage`. A locked PDF (`PDFDocument.isLocked`) is refused up front as `passwordProtected` — never misclassified as scanned. |

## Classification heuristic (documented thresholds)

A page "has text" at ≥20 embedded characters. **Reflow** requires ≥50% of
pages to have text *and* ≥100 mean characters across those text pages —
so title/blank pages don't drag a born-digital book into Path B, and a
mostly-scanned book with a few text pages still lands in page mode.
Everything else is **page mode (scanned)**. Numbers ride along in
`PdfClassification` (`averageCharactersPerPage`, `fractionOfPagesWithText`).

## Reading-order / column heuristic (simplified, documented)

Lines are sorted by y descending (page-space, y up). Column split: merge
the x-intervals of non-spanning lines (<62% page width); a gap counts as a
gutter when its centre is in the middle 40% of the page, it is ≥max(24pt,
5% of page width) wide, and ≥3 lines lie entirely on each side. The widest
such gap wins; left column reads fully, then right. Spanning lines (titles)
above both columns read first, below read last. One gutter per page —
3-column layouts degrade to 2-column order. A synthetic two-column test
fixture (drawn interleaved, so only bounds+gutter can order it) covers this.

Paragraph breaks: vertical gap >1.6× median line height, a short
(<55% median width) terminal-punctuation line, or a jump back up the page
(column change). Paragraphs never span pages.

## Known limitations

- **Outline fixtures are hand-written, not drawn.** CoreGraphics exposes
  no practical API to *write* PDF outline items, so outline coverage comes
  from hand-written PDF bytes generated in code (the
  `testHandWrittenOutlinePDFReflowsToOutlineChapters` fixture: nested
  outline, untitled preface chapter, same-page duplicate dropped
  first-wins) plus the env-guarded `LOCAL_TURING_PDF` real-file check
  (issue #42; skips without a local copy, never committed). Real hosted
  copies measured 2026-12-22: no freely hosted Turing/Chalmers copy
  combines a text layer with a semantic section outline — the JSTOR
  Turing mirror's outline is per-page over scanned images (Path B),
  while born-digital copies have no outline (1 fallback chapter).
- Emphasis (bold/italic) is best-effort from PDFKit selection font names;
  the majority font per line decides. OCR lines are never bold/italic.
- Footnotes are not separated from the stream (`footnotes` stays empty):
  PDFKit gives no reliable footnote boundaries, and guessing would corrupt
  the RSVP stream. They remain inline text until/unless a future pass
  detects them.
- Header/footer stripping needs ≥3 pages for repetition (defaults);
  single-page documents rely on standalone-page-number stripping only.
- A line-break hyphen before a capital/digit keeps the hyphen; true
  compounds split before a lowercase continuation lose theirs — the
  standard, documented trade-off of rejoining (SPEC §4.2).
- `makeReadable` re-opens the PDF and re-renders per call (stateless by
  design, thread-safe); the app should cache the resulting token stream,
  per §9's regenerable-cache model.

## Tests

`swift test` — 18 tests (one env-guarded skip without `LOCAL_TURING_PDF`),
all generate their PDFs/images at test time
(no real or copyrighted PDFs in the repo):

- Born-digital 3-page fixture (SPEC §13 fixture 2/4 shape): classification,
  header/footer/page-number stripping, known-sentence token order,
  hyphen rejoin, punctuation classes, sequential `tokenIndex`, increasing
  `characterOffset`, fallback chapter + page list, Book Sheet string.
- Two-column synthetic page: left column fully before right.
- Blank (scanned-style) PDF: Path B classification, page rendering to PNG,
  `reflow` throwing `noTextLayer`. A `PdfPageRenderSession` renders two
  pages from one open and still rejects out-of-range indexes.
- Bold/italic detection fixture.
- Corrupt/empty data and out-of-range page errors.
- Classification density math: mean is over text pages only (exact
  per-page-count unit test at the 100-char gate, plus a generated mixed
  prose/short-page PDF). Password-protected PDF (hand-written bytes with
  a Standard `/Encrypt` trailer dict, so PDFKit reports `isLocked`)
  throws the dedicated `passwordProtected` error from
  classify/ingest/reflow. PDF results carry no footnotes and no Book
  Sheet string mentions them.
- Hand-written outline PDF (issue #42): real `/Outlines` tree in generated
  bytes; untitled preface + nested + closing chapters with exact token
  counts, same-page duplicate bookmark dropped, known-sentence position.
  Env-guarded real-Turing check (`TuringLocalFixtureTests`): skips in CI;
  with `LOCAL_TURING_PDF` set asserts honest ingest on a local copy.
- Vision OCR on a rendered text image asserts a known word (skips with an
  explanation if Vision is unavailable in the host); `makeReadable` on a
  blank scanned PDF asserts the OCR-badged empty result. Note: the first
  Vision `.accurate` call in a fresh process can take ~a minute on macOS
  (model load); subsequent calls are fast.
