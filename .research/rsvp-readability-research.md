# RSVP readability research — making words easier to read as they fly by

_Research notes backing the pacing + readability work (Dec 2026). Sources at the
end. Where evidence is thin, that is called out explicitly._

## The two problems being solved

1. **"Weird pause and resume at periods"** — reproduced and root-caused in the
   simulator (instrumented `RsvpStripUIView.tick` + ReaderView lifecycle logs):
   a **toolbar-driven resize loop**. Every ~3.03 s: controls auto-hide (2.5 s
   timer) → conditional toolbar collapses → the reader's `GeometryReader` size
   changes by the 54 pt bar height → §2/§4.6 resize auto-pause fires →
   `isPlaying=false` makes the toolbar reappear (a second size change 40 ms
   later) → 400 ms settle task auto-resumes → `scheduleControlsAutoHide()`
   re-arms → repeat. Each cycle freezes the current word ~450–900 ms, re-ramps
   the pacer (5-word ramp), and jumps the word zone vertically by 27 pt twice.
   On top of that, §4.3's **stacking multipliers** make some punctuation words
   dwell enormous amounts (a 13+-letter paragraph-final word = 1.4 × 2.5 ×
   base + 250 ms ≈ 717 ms at 450 wpm) — which reads as the app stalling on a
   period.
2. **General readability of the RSVP view** — takes up space, not easy to
   parse at speed.

## Evidence-backed recommendations (ranked)

### 1. Punctuation pauses must not stack (and short words need less pause)

The rsvp-timing engine (used by Velo's Focus Mode) documents exactly the
stutter Quick Reader's §4.3 stacking produces: *"when a word is both
first-after-break and punctuated, the larger of the two pauses wins rather
than the two compounding, which produced a ~3× stutter"*, and punctuation
pauses are **graduated by word length** *"because a 2-letter word taking a
full-length pause reads as a hitch."*

**Change:** punctuation no longer multiplies with length/number/caps/URL/
paragraph-first factors — `max(display factors, pause factor)` wins. Keep
per-token totals close to today's for the common cases (short word + period =
2.0× total, exactly as SPEC §4.3's table reads).

### 2. Render the sentence/paragraph pause as a *gap*, not a lingering word

Quick Reader currently implements "2.5× + 250 ms blank beat" as **one long
dwell of the final word** (the "blank beat" is not blank — the word just sits
there ~583 ms). Research and practice both favor a visible boundary:

- OpenSpritz (the Spritz-style implementation used in the smart-glasses
  reading study) paused **for the duration of ~3 words after each punctuation
  character** — a gap, not a dwell.
- rsvp-timing renders a paragraph break **as a blank beat token** — the gap is
  the signal.
- ScrollWizard ships fixed added pauses: comma/semicolon **+100 ms**, sentence
  end **+300 ms**, paragraph break **+500 ms** — and reports users tune them
  ±50–100 ms to restore comprehension before dropping wpm.
- Benedetto et al. (2015) and the RSVP literature generally: pauses at clause
  and sentence boundaries are where the mind assembles meaning; they are
  *critical*, but nothing says the word itself must be the thing that lingers.

**Change:** split each sentence-/paragraph-end frame into **dwell (word
visible, its display-factor duration) + blank tail (word hidden)**, keeping
the token's total duration identical, so wpm math, stats, and chunk-mode
invariants are untouched. Comma/semicolon pauses stay as extra dwell (they are
micro-beats; a blank there would flicker). Under Reduce Motion the split is
skipped (no flashing) and the extra time stays as dwell.

### 3. Fix the resize auto-pause loop (the actual "pause and resume thing")

Pause-on-resize should react to the **window** resizing (SPEC §2: Stage
Manager drag, rotation), never to the app's own toolbar collapsing. The
window size is measured at the app root (`RootView`'s `GeometryReader`,
outside every `NavigationStack`) and handed to the reader via environment; the
reader's own toolbar can then collapse freely without ever tripping §2's
auto-pause. This is strictly more SPEC-correct too: §2 says the UI adapts to
the *window*, not the view's current content geometry.

### 4. Soften the OLED theme: off-white on black, calmer red (halation)

Multiple independent sources converge (WCAG dark-mode guidance, Material,
astigmatism explainers): **pure #FFFFFF on pure #000000 is the worst
readable pairing for sustained reading** — halation makes bright letterforms
glow/bleed, markedly worse for the ~40–50% of people with some astigmatism
(pupil dilates on dark ground → light scatters). Recommended instead:
off-white text (#E0E0E0–#E8E8E8, ~11–15:1) on black or near-black, and
**desaturated/lifted accents on dark backgrounds** (a pure saturated red
glares).

**Change (strip defaults):** text #FFFFFF → **#E8E8E8** (OLED background
stays true #000000 for the OLED battery/contrast intent), default ORP red
#FF3B30 → **#FF6B60** (lifted, less saturated, still clearly distinct from
the off-white). Dim theme text likewise softened.

### 5. Declutter the focal zone — subordinate the preview trail

The current trail shows the first upcoming word at **100% opacity** — two
full-brightness words compete for the fovea on every frame. Context preview
helps (Fixxate ships a dimmed context strip because *"pure single-word
display felt like reading in a sensory deprivation tank"*), but it must read
as clearly secondary.

**Change:** next-trail opacity 1.0/0.6/0.35/0.2 → **0.55/0.38/0.26/0.16**,
gentler scale steps (0.92/0.84/0.78/0.72 instead of 0.88/0.76/0.64/0.55), and
a **wider gap before a trail word that starts a new sentence** (a quiet
parse cue — sentence-boundary signaling, see #2). Previous-word trail dims a
notch further (0.35/0.18).

### 6. Bigger type at the focal point

Reading-speed research (visual-span work) and every mainstream RSVP app point
the same way: at flash speeds, larger type is easier to identify; there is no
award for fitting the word in a small box. The full-screen iPhone surface has
the room.

**Change:** default strip font 34 pt → **40 pt** (still fits a 14-character
word at 440 pt width; longer words fit-scale as before).

### 7. Keep the focal point *still* — vertically too

The ORP anchor's horizontal invariance is already pinned by §17 ("not a
single pixel"). Vertical stability got no such guarantee: today the word zone
re-centers whenever the nav bar collapses/expands (27 pt hop each way). With
#3 the *pause* loop is gone, but the one-time hop at auto-hide/pause remains.

**Change:** the RSVP pane ignores the top safe area, so the word zone's
geometry is identical whether the glass toolbar is showing or not; the iOS 26
toolbar draws over the black surface (Liquid Glass over OLED reads as dark
glass). The word never moves for any reason except a real window resize.

### 8. Compact the reader chrome

The floating capsule (transport row + labeled action pills row) is the bulk
of the "takes a lot of space on screen" feeling while paused. Mechanical
compaction: tighter vertical padding, smaller inter-row spacing, caption-size
pill labels. No structural change (SPEC §4.4 map is untouched).

### 9. Comprehension guardrails (context for defaults, no code change)

- RSVP comprehension ≈ normal reading **near your normal speed**, falls
  beyond it; 600+ wpm is skimming (Rayner et al. 2016; Schotter et al. 2014).
- Regression prevention is the mechanism — Sentence Peek (§4.5) and 10-word
  jumps are the right compensation (Fixxate builds the same: pause/step-back
  as "a manual stand-in for the regression RSVP removes").
- Blink rate drops sharply during RSVP (Benedetto 2015: 4.7 vs 8.5 blinks/min
  vs traditional) → dry-eye fatigue; the existing keep-screen-awake and
  session-recap affordances are the right place to surface break reminders
  later (not in this change).

## Not adopted (documented for later)

- **Pause graduation by word length** (rsvp-timing attenuates a punctuation
  pause on short words — "a 2-letter word taking a full-length pause reads as
  a hitch"): plausible next refinement, but it changes every short punctuated
  word's timing and couldn't be A/B-tested here. The non-stacking max model
  plus the blank-tail beat already remove the worst hitches.
- **Fixed-ms punctuation pauses** (ScrollWizard's 100/300/500): cleaner
  speed-independence than multipliers, but §4.3's multiplier model is
  persisted, synced, and per-book overridable; the multiplier model stays
  (defaults already land in the researched range at the 450 wpm default:
  +133 ms sentence, +333+250 ms paragraph).
- **Chunking default > 1**: research on 2–3 word chunks is mixed and
  chunking is already available per-book; default stays 1.
- **Bionic/first-letter-bold modes**: different reading technique, out of
  scope.
- **Full context strip above/below the word** (Fixxate-style): Sentence Peek
  already covers the "lost the thread" case on demand; a persistent context
  strip competes with the preview trail and adds moving parts to the §14
  frame budget. Revisit if the trail change isn't enough.

## Sources

- Benedetto et al. (2015), *Rapid serial visual presentation in reading: The
  case of Spritz*, Computers in Human Behavior 45, 352–358 —
  https://tsw.it/wp-content/uploads/Rapid-serial-visual-presentation-in-reading-The-case-of-Spritz-1.pdf
  (comprehension, blink rate / visual fatigue, ocular behavior)
- Rayner, Schotter, Masson, Potter & Treiman (2016), *So Much to Read, So
  Little Time: How Do We Read and Can Speed Reading Help?*, PSPI 17(1) — via
  https://speble.com/blog/rsvp-reading-without-eye-movement and
  https://theconversation.com/spritz-and-other-speed-reading-apps-prose-and-cons-24467
- Schotter, Tran & Rayner (2014), masking/regression study — via
  https://tachiapp.com/learn/what-is-rsvp-reading
- O'Regan et al. (1984) / O'Regan & Jacobs (1992) — optimal viewing position
  (the research under ORP) — via
  https://tachiapp.com/learn/optimal-recognition-point
- rsvp-timing engine (pause graduation, non-compounding pauses, paragraph
  break as blank beat, ORP table) —
  https://github.com/kegbenk/rsvp-timing and
  https://veloreader.com/guides/rsvp-reading-algorithm.html
- ScrollWizard RSVP guide (fixed punctuation pause defaults 100/300/500 ms,
  pause tuning advice) —
  https://scrollwizard.com/guides/rsvp-speed-reader
- Fixxate write-up (context strip rationale, pause multipliers, timing
  loop design) —
  https://medium.com/@ankitsharma61016/fixxate-i-built-a-distraction-free-speed-reading-app-for-the-infinite-web-1b877ccdc37e
- Tachi RSVP guide (multiplier pauses 1.5×/2×, comprehension guidance) —
  https://tachiapp.com/learn/what-is-rsvp-reading
- Smart-glasses reading study (text position effects; OpenSpritz
  pause-equals-3-words gap) —
  https://researchgate.net/publication/324665702_Reading_on_Smart_Glasses_The_Effect_of_Text_Position_Presentation_Type_and_Walking
- Åkerman (2020), qualitative RSVP study (red-letter focus aid reception) —
  https://diva-portal.org/smash/get/diva2:1480682/FULLTEXT01.pdf
- Dark-mode halation / off-white guidance (multiple, converging):
  https://eclipsemode.online/guides/dark-mode-and-astigmatism (47%
  astigmatism figure, 121212+off-white remedy),
  https://csstopsites.com/accessible-dark-backgrounds (WCAG ratios,
  #E8E8E8-on-black recommendation),
  https://whitebackground.io/white-text-on-black-background-readability
  (polarity research summary),
  https://builtux.com/dark-mode-ui-palette-design-contrast-saturation
  (accent desaturation on dark),
  https://peterfreedman.com/universal-web/dark-mode-and-reading-surfaces
  (sustained-reading polarity evidence)
