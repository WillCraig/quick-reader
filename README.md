# Quick Reader

A native iOS RSVP (Rapid Serial Visual Presentation) fast-reading app for books.

Import a DRM-free EPUB or PDF, press play, and read one word at a time at a fixed focal point — with a red ORP (Optimal Recognition Point) focal letter and a preview trail of upcoming words — at 2–4× normal reading speed, without moving your eyes or scrolling. Any word can expand instantly into its full page, and back.

- **Platform:** iOS 26+, iPhone + iPad (universal), Swift 6, SwiftUI shell + UIKit/TextKit 2 reader core
- **No third-party dependencies, no analytics, no network calls** except iCloud (and a URL the user explicitly imports, v1.1)
- **Formats (v1):** EPUB (primary), PDF (reflow Path A + page Path B + manual on-device Vision OCR)
- **Position model:** `(chapterIndex, tokenIndex)` — survives font changes, reflow, and device switches exactly

## Status

Draft 4 spec is the single source of truth — see [SPEC.md](SPEC.md).
Decisions locked: (1) fast reader first — RSVP with red focal letter and upcoming-words preview is the product; (2) books first — EPUB/PDF; (3) strip-first on iPad. Articles/code are v1.1.

**v1 first run (Dec 2026) — built and green on Simulator:** XcodeGen project (`project.yml`), local packages `Packages/RsvpEngine` (tokenizer/pacing/ORP/chunking/cursor, §4), `Packages/EpubKit` (§7.1), `Packages/PdfIngestion` (Path A reflow / Path B page / manual Vision OCR, §7.2), `Packages/Acceptance` (§13-14 harness); app target with Library (§8), Settings skeleton (§11), Importer, CADisplayLink RSVP strip + Sentence Peek + TextKit 2 Full Page + Teleprompter (§4-6, see [PROFILING.md](PROFILING.md) for the CA-vs-Metal call), SwiftData + CloudKit sync (§9, see [SYNC.md](SYNC.md)). Full gate: `scripts/run_all_tests.sh` — 511 declared tests (counting method in [ACCEPTANCE.md](ACCEPTANCE.md)). §17 acceptance is **not** yet fully green — device legs remain manual (§17 checklist in [ACCEPTANCE.md](ACCEPTANCE.md)). Not yet installed on a physical iPad (Simulator + tests are the bar for this run).

## Building

The Xcode project is generated with [XcodeGen](https://github.com/yonaskolb/XcodeGen) from `project.yml` (committed). Regenerate after adding/removing source files:

```sh
xcodegen generate
```

Build for the iOS Simulator (deployment target iOS 26.0, universal iPhone + iPad, no signing required):

```sh
xcodebuild -project QuickReader.xcodeproj -scheme QuickReader -destination 'generic/platform=iOS Simulator' build CODE_SIGNING_ALLOWED=NO
```

Run the smoke tests (Swift Testing, in-memory SwiftData):

```sh
xcodebuild -project QuickReader.xcodeproj -scheme QuickReader -destination 'platform=iOS Simulator,name=iPhone 18 Pro' test CODE_SIGNING_ALLOWED=NO
```

(Tests need a concrete simulator — pick any installed one with `xcrun simctl list devices available`.)

No third-party dependencies to fetch. Xcode 27 / Swift 6 toolchain; see `SPEC.md` §15 for the architecture.

## Sync (SPEC §9)

SwiftData + CloudKit sync (`iCloud.com.willcraig.QuickReader`), the §9
position-conflict rule (further wins only if newer **and** session ≥ 30 s;
case (c′): further-but-newer with session < 30 s keeps the nearer existing
position), and a crash-safe per-book position file written
on every pause (batched every 5 s during playback, §4.6). Setup, what syncs
vs what stays a regenerable local file, and the local-only toggle are in
[SYNC.md](SYNC.md).

## License

[MIT](LICENSE) © 2026 Will Craig
