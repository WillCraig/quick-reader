# Profiling — RSVP strip renderer: Core Animation vs Metal (§15)

SPEC §15 decision rule: *"Metal only if profiling shows CA can't hold 120 Hz
with the preview trail — decision by measurement."* This file records what
was instrumented, what was measured in workstream E, and how to re-profile
before anyone pays Metal's complexity.

## What ships

`RsvpStripView` is a `CALayer` tree driven by `CADisplayLink`:

- Current word, previous-2 trail, and next-≤6 trail are `CATextLayer`s whose
  attributed strings are shaped **once** in `WordShaper` (CTLine-measured:
  total width, ORP offset/width) and cached per (text, size, ORP style).
- The next 4 frames are shaped ahead in `applyFrame()` (`onPrepareAhead`)
  outside the playback moment (§14: no text shaping in the playback loop).
- Per frame the driver only re-parents cached layers, sets `position`
  (ORP anchor = 40% of width, §4.1) and opacity. At 600 wpm the frame
  deadline is 100 ms; layer repositioning is sub-millisecond work.
- Debug builds wrap the advance/render step in an `os_signpost` interval
  (`subsystem com.willcraig.QuickReader`, category `RsvpStrip`,
  interval name `RsvpFrame`) — see `RsvpStripView.tick()`.

## Measurements taken for workstream E (Dec 2026)

Environment: macOS, Xcode 27.3, iOS 27.0 simulator runtimes available on
this Mac are **iPhone 18 Pro** (no iPhone 17 runtime is installed — the
brief's "iPhone 17 simulator" was substituted with the booted iPhone 18
Pro, noted here and in the PR).

- `xcodebuild … build` (generic iOS Simulator): **SUCCEEDED**.
- App unit tests (Simulator): **257 declared** (Swift Testing `@Test`
  count, regenerated for #163 — method in [ACCEPTANCE.md](ACCEPTANCE.md)) —
  including real-font ORP shaping metrics (`WordShaper`: positive widths,
  ORP width > 0, pre+ORP ≤ total) and pure anchor-invariance geometry
  across a word list.
- Package tests (macOS `swift test`): RsvpEngine **121**, EpubKit **56**,
  PdfIngestion **19** (same regenerated declared-test counting method).
- Simulator smoke: app installed + launched on the booted simulator,
  Library rendered, Import present, no crash (screenshot checked).

Not measured here (honest gaps): a sustained real-device 600 wpm playback
session and Instruments frame-time traces. The simulator has no
ProMotion CADisplayLink cadence comparable to hardware, and no book was
seeded into the simulator's SwiftData store in this pass (import is via
the Files picker), so a visual strip screenshot at 600 wpm could not be
captured headlessly. The signpost instrumentation is in place precisely so
the numbers below can be captured on device in minutes.

## Conclusion

**Stay with Core Animation.** Rationale, by the SPEC's own test: word
changes are pre-computed layer repositioning with shaping cached ahead —
there is no per-frame text shaping or drawing left for CA to miss a
deadline on, at 60 Hz or 120 Hz. Metal would only be justified by a
measured frame-time problem this design does not have (SPEC §15/§14:
"don't pay Metal's complexity until a number demands it").

Re-open this decision if, on a ProMotion device, `RsvpFrame` signpost
intervals or the Core Animation instrument show dropped frames during a
10-minute 600 wpm session with a 6-word trail (§14 budget).

## How to re-profile

1. On a ProMotion iPhone/iPad, install a DEBUG build, import any EPUB,
   open it, set speed to 600 wpm, trail length 6, press play.
2. In Instruments, use the **Core Animation** template and/or
   **os_signpost** points into `RsvpFrame` intervals for 60 s of playback.
   Budget check: interval duration ≪ 8.3 ms (120 Hz) / 16.7 ms (60 Hz),
   zero dropped frames (§14).
3. Repeat at strip minimum height (90 pt, §2) and after a font-size pinch
   (cache rebuild happens on style change, not per word).
4. If intervals blow the budget, first suspects in order: cache misses in
   `WordShaper.shape` during playback (log cache key size), then trail
   layer count. Only if layer compositing itself is the bottleneck is
   Metal worth revisiting (§15).
