# Acceptance — test corpus & harness (Workstream G)

SPEC §13 (corpus), §14 (budgets), §17 (criteria), §4.5 (Sentence Peek).
See [../../ACCEPTANCE.md](../../ACCEPTANCE.md) for the checklist, measured
numbers, and honest blocked/manual legs.

```sh
swift test                              # this package only (21 tests)
../../scripts/run_all_tests.sh         # every suite in the repo
../../scripts/fetch_gutenberg.sh       # local Mill EPUB/TXT (gitignored, never commit)
```

## Layout

- `Sources/Acceptance/` — library (Foundation + RsvpEngine only, no UI):
  - `SentenceWindow.swift` — §4.5 prev/current/next extraction over
    `[RsvpEngine.Token]` chapters (per-chapter, headings excluded;
    out-of-range yields nil). Acceptance helper, not Peek UI.
  - `FixtureManifest.swift` — typed decoding of `fixtures/manifest.json`.
- `fixtures/manifest.json` — all six §13 fixtures (closed `source`/`status`
  vocabularies, license basis, expected chapters/word range, known sentence,
  budgets, `generatedNotCommitted`). `ManifestTests` pins generated entries
  to the generators and rejects malformed ranges at decode.
- `FixturesLocal/` — gitignored drop zone for locally fetched real books
  (Mill). Contains only a `.gitignore`; real bytes never enter git.
- `Tests/AcceptanceTests/` — suites per spec area (EPUB novel, Turing-like
  PDF, ORP/pacing recorded log, Sentence Peek, §14 Mac-proxy perf, manifest).
  Test files import exactly one ingestion module each: EpubKit, PdfIngestion
  and RsvpEngine each carry their own copy of the §4.2 contract types, so
  unqualified `Token`/`BookPosition` would be ambiguous across modules.

## Rules

- Generated fixtures only in code; no copyrighted books/PDFs/HTML in git.
- Mill (Gutenberg #11224, public domain) may be fetched locally and
  *counted*; record counts in the manifest, delete the bytes.
- Perf numbers from `swift test` are debug-Mac proxies — always labelled
  as such, never reported as iPad measurements.
