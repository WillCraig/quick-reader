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

## Building

Open the Xcode project in the repo root (created by workstream A) and build for an iOS Simulator. No third-party dependencies to fetch.

## License

[MIT](LICENSE) © 2026 Will Craig
