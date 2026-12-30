# Quick Reader — Full Spec (Draft 4)
_Will Craig — iPhone + iPad, native iOS 26+, Swift 6_
_Decisions locked: (1) fast reader first — RSVP with red focal letter and upcoming-words preview is the product; (2) books first — EPUB/PDF; (3) strip-first on iPad. Articles/code are v1.1._

---

## 1. Product Definition
**What it is:** A personal, on-device RSVP fast reader for books. You import a DRM-free EPUB or PDF, press play, and read it in a thin strip window at the bottom of the iPad screen — one word at a time at a fixed focal point — at 2–4× normal reading speed, without moving your eyes or scrolling. Any word can expand instantly into its full page, and back.

**Who it's for:** Will, first and only user in v1. No account, no social, no store, no feed. Optimizing for one person's taste is a feature — every default below is his to change, and changes are remembered.

**Non-goals (v1):** Bookstore, DRM books (Apple Books/Kindle locks cannot be imported — stated, not worked around), social/highlight sharing, cloud AI, annotations on PDF page images, Android/Mac app, sync with Apple Books/Kindle.

**Success test:** A 300-page EPUB imported in under a few seconds, RSVP running in the strip at a comfortable 450 wpm within three taps of launch, position never lost, and a full chapter read in the strip feels *easier* than the same chapter paged — not like a party trick.

## 2. Platform & Window Behavior
- iOS 26+, iPhone and iPad, universal. SwiftUI shell, UIKit reader core.
- **iPad:** Designed for Stage Manager / Slide Over. Three supported window shapes, and the UI adapts to the *window*, not the device:
  - **Strip:** ~90–220 pt tall, full width — RSVP only, minimal chrome (see §4)
  - **Half:** RSVP on top, Sentence Peek / chapter text below
  - **Full:** Library or full-page reader
  The app requests a sensible default size per mode and remembers your last strip height.
- **iPhone:** Full-screen RSVP (the strip *is* the screen, word centered), library behind it. Landscape supported — longer preview trail in landscape.
- Rotation/resize never loses the current word. Layout re-anchors, playback pauses during the resize and resumes on release. Resize detection uses the **window** size measured at the app root (2026-12 revision): the reader's own toolbar collapsing — controls auto-hide while playing — must never masquerade as a window resize (it once tripped the auto-pause every ~3 s on full-height windows: pause, toolbar returns, settle, auto-resume, loop).
- No system-wide overlay exists on iOS — no PiP hack, no floating-over-other-apps claim. The strip is a normal resizable app window.

## 3. Navigation Map
- **Library** (home): Currently Reading shelf first, then All Books. Cover grid / list toggle.
- **Book Sheet:** cover, author, progress, chapters (TOC), highlights, per-book settings, Start / Resume.
- **Reader:** RSVP Strip ⇄ Full Page ⇄ Teleprompter — one segmented control / swipe between them, position shared exactly.
- **Settings:** global (see §11), reached from Library. No settings inside the strip except speed + font size.
- Resume rule: launching the app returns to the last book, last word, last mode — unless you explicitly went to Library last session, in which case Library opens.

## 4. The RSVP Engine — Detailed Spec
### 4.1 Display
- Current word centered horizontally in the strip; its **Optimal Recognition Point (ORP)** sits on a fixed vertical anchor line at ~40% of strip width from the left edge of the word zone (not screen center — the word is positioned *so the ORP is centered*). The word zone's geometry is **independent of chrome**: the glass toolbar draws over the reading surface instead of pushing it down, so the focal point never moves except on a real window resize (2026-12 revision — it used to hop ~27 pt whenever chrome appeared or auto-hid).
- **ORP letter in red** (#FF6B60 default — lifted and desaturated for dark backgrounds; any color pickable; "no color" allowed). Rest of word in theme text color. Optional underline/bold on ORP in addition to color (for color-blind use).
- Focal ticks: short vertical marks above and below the anchor line, subtle, fade after 3 seconds of playback.
- **Preview trail:** the next **4 words** shown to the right of the current word, progressively smaller and more transparent (55% → 38% → 26% → 16%; 2026-12 revision — the first upcoming word is no longer full-opacity, so the trail reads as clearly subordinate context instead of competing with the current word). The previous 2 words trail left, fading out (35% → 18%). Trail length adjustable 0–6; 0 = pure classic single-word.
  - In a *narrow* window (iPhone portrait, small Slide Over), trail compresses to next 2 words; it never shrinks the current word.
  - A trail word that begins a new sentence or paragraph gets a wider gap before it — a quiet parse cue (2026-12 revision).
- Font in strip: independent of full-page font. Default SF Pro, semibold, **40 pt** default (2026-12 revision, up from 34 — larger type is easier to identify at flash speeds and still fits a 14-character word), sized to fit a 14-character word without shrinking; longer words scale down smoothly (never clipped, never wrapped).
- Chapter headings: shown as a centered title card held for 1.2 s (scaled by speed), then playback continues.

### 4.2 Tokenization (how a book becomes a word stream)
- Canonical stream = ordered tokens per chapter, each token knows: text, chapter index, character offset in chapter source, isParagraphStart, isHeading, punctuation class, emphasis (italic/bold runs preserved for Full Page; in RSVP, italics shown italic).
- Never split: hyphenated line-breaks are rejoined; numbers with commas/decimals stay one token ("1,000.50"); abbreviations from a built-in list (Dr., Mr., e.g., i.e., etc., U.S.) do not trigger sentence pauses; URLs/emails are single tokens and get extra time.
- Dialogue, em-dashes, and ellipses tokenize as attached punctuation, never orphan tokens.
- Position is stored as **(chapterIndex, tokenIndex)** — survives font changes, reflow, and device switches exactly. This is the single source of truth; page numbers are derived, never stored.

### 4.3 Pacing Model (all multipliers relative to base word duration = 60,000 / wpm ms)
| Condition | Multiplier |
|---|---|
| Normal word | 1.0× |
| Word length 9–12 chars | 1.2× |
| Word length 13+ chars | 1.4× |
| Comma, semicolon, colon | 1.5× |
| End of sentence (. ! ?) | 2.0× |
| End of paragraph | 2.5× + brief blank beat |
| Number token | 1.5× |
| All-caps / acronym (3+ caps) | 1.3× |
| Paragraph's first word | 1.2× |
- **Pauses do not stack (2026-12 revision).** Display factors (length, number, all-caps, URL/email, paragraph-first) multiply with each other; the punctuation factor then *replaces* rather than compounds: a token's total is `max(display factors, punctuation factor)`. Stacking produced measured 3.5×+ dwells on long paragraph-final words (a ~717 ms frozen word at 450 wpm) that read as the reader stalling on a period.
- **Sentence/paragraph beats are gaps, not frozen words (2026-12 revision).** A sentence- or paragraph-end frame splits into *dwell* (word visible, its display-factor time) + *blank tail* (word hidden — and the upcoming trail with it — for the punctuation pause; the paragraph blank beat joins the tail). The boundary reads as a musical beat; token totals are unchanged, so wpm math, stats, and chunk invariants hold. Comma/semicolon pauses stay as extra dwell (a blank there would flicker). Under Reduce Motion the split is skipped (§12: no flashing) and the extra time stays as dwell.
- **Ramp-in:** first 10 words of a session run at 60% → 100% of target speed. **Ramp-out on pause:** none — pause is instant, resume re-ramps over 5 words.
- Smart Pacing is one toggle; off = metronome-constant speed. Every multiplier above is individually adjustable in Settings → Pacing (advanced sheet), with a Reset.
- Speed range **100–1,000 wpm**, steps of 10 (25 above 600). Changed live by swipe, keys, or slider — display flashes "450 wpm" for 800 ms, playback never stutters on change.
- **Chunk mode:** 1 / 2 / 3 words per frame. In chunk mode the ORP anchors on the middle word's focal letter and pacing uses the longest word + terminating punctuation of the chunk.

### 4.4 Controls — complete map
| Action | Touch | Keyboard | Pencil |
|---|---|---|---|
| Play / Pause | Tap word zone | Space | Tap |
| Speed ± | Swipe up/down on right third; slider in controls | ↑ / ↓ (10 wpm), Shift+↑/↓ (50) | Swipe up/down |
| Rewind 10 words | Tap left edge / ⏪ button | ← | — |
| Forward 10 words | Tap right edge | → | — |
| Sentence Peek | Long-press word zone | P | Long-press |
| Chapter prev/next | Controls bar | ⌥← / ⌥→ | — |
| Jump to Full Page at this word | Double-tap | Return | Double-tap |
| Font size ± | Pinch on word zone | ⌘+ / ⌘− | — |
| Show/hide controls | Single tap on empty strip area | Esc hides | Tap |
Controls bar auto-hides after 2.5 s of playback. While paused, controls stay.

**Push-to-Read mode (opt-in, Settings → Reading):** with an external keyboard in the RSVP strip, holding Space plays while the key is down and releasing pauses instantly (auto-repeat is ignored). When the mode is off, Space keeps the standard press-to-toggle mapping above.

### 4.5 Sentence Peek & Context
- Long-press (or P) freezes playback and shows, in place: the full current sentence highlighted with the current word bold, plus one sentence before and after, in a card that grows the strip upward (Half shape on iPad; overlay sheet on iPhone).
- From Peek: tap any word to move the RSVP position there; scroll to read normally; "Resume" returns to the exact word.
- This is a core feature, not a nicety — it gets its own acceptance tests.

### 4.6 Session Behavior
- **Interruptions:** Phone call, Siri, app switch, window resize → auto-pause, position saved immediately (every word advance is cheap to persist; batched writes every 5 s and on every pause/background).
- **Background:** Playback does not continue hidden (it's visual). Widget/Live Activity show book + progress; tapping resumes.
- **AirPods / media keys:** Play/pause from AirPods stem / Control Center maps to RSVP play/pause when the app is the active audio-less "now playing" — if iOS won't grant that without audio, fallback is a silent-track-free design: controls in-app only. *Flagged as a spike, not a promise.*
- **End of chapter:** Title card for next chapter; if "Pause at chapter end" is on, wait for a tap.
- **End of book:** Book marked Finished, session recap card (time, avg wpm, words), one tap to Library or Next Book in series/collection.
- **Idle:** Screen does not auto-lock while playing (idle timer disabled only during playback, restored on pause).

## 5. Full-Page Reader
- Paginated (default) or continuous scroll, per book. TextKit 2 layout, pre-rendered ahead, instant page turns.
- Two-way position sync with RSVP at token level: double-tap in RSVP → page opens at that word (highlighted briefly); "▶ RSVP from here" on any page → strip starts at the first word of that page (long-press a word in scroll mode to start exactly there).
- TOC drawer, search-in-book (results list with context, tap jumps — in either mode), dictionary lookup, highlight (long-press drag), footnote popovers.
- Images from EPUB render inline, tap to enlarge. Tables render as tables in Full Page; in RSVP they are skipped with a tappable "Table — view" card (RSVP-ing a table is nonsense and the app says so).
- Poetry / verse / code blocks: detected by line structure; RSVP offers them line-by-line (Step behavior) instead of word stream, with a one-time explain-and-remember choice per book.

## 6. Teleprompter Mode (secondary)
- Continuous smooth scroll in strip or full page, speed in wpm (same pacing model minus per-word pauses), current line kept at anchor height, tap = pause, same position model. For passages where RSVP fights the material.

## 7. Book Ingestion Pipeline
### 7.1 EPUB (primary)
1. Unzip in sandbox, parse OPF: metadata (title, author, series, language), spine order, manifest.
2. Chapters from spine + nav (EPUB 3) / NCX (EPUB 2); fall back to spine-file boundaries, then to heading detection.
3. XHTML → token stream + styled full-page model in one pass. Publisher CSS discarded except: italics/bold, blockquotes, headings, lists, images, footnotes.
4. Footnotes/endnotes (epub:type + backlink detection) become popovers; their text is *excluded* from the RSVP stream, reachable from Peek/Full Page.
5. Cover: first cover image → library thumbnail (generated placeholder with title/author if none).
6. Index: full-text search index built at import (background, book is readable before indexing finishes).
7. Import time budget: a normal novel < 3 s end-to-end on iPad Air 4; progress shown only if > 1 s.
### 7.2 PDF (two paths, chosen automatically, changeable per book)
- **Path A — Reflow (default for born-digital):** PDFKit text extraction per page, columns detected and read in order, hyphenation rejoined, headers/footers/page-numbers detected by repetition and stripped. Result behaves exactly like an EPUB. Chapter detection from PDF outline bookmarks; if none, one "chapter" per logical break / whole document, with TOC offered as page list.
- **Path B — Page (fixed layout):** For scanned or layout-critical PDFs. Page images rendered crisply (PDFKit), page-turn in Full Page; RSVP unavailable *until* OCR is run — "Make readable" button runs Vision OCR on-device, produces a Path-A stream, and the book is badged "OCR" with per-page confidence available. OCR is a user action, never silent.
- The chosen path and why ("Reflowed · 212 pages → 38 chapters" / "Scanned — page view, OCR not run") is shown on the Book Sheet. No silent bad imports.
### 7.3 Other formats (v1.1): TXT (with Gutenberg header/footer stripping — see §13), Markdown, HTML, RTF.
### 7.4 Import routes
Files/iCloud picker (multi-select), Share Sheet, drag-and-drop onto Library (iPad), AirDrop → "Open in Quick Reader", Open-in from Mail/Files. Duplicate detection by file hash + title/author: importing a duplicate offers "Replace (keep my place if the stream matches)" / "Keep both" / Cancel.
### 7.5 Metadata editing
Title, author, series + number, cover (pick from book images or a photo) — editable on the Book Sheet; edits sync.

## 8. Library
- Shelves: **Currently Reading** (sorted by last read), **Want to Read**, **Finished**, **All**, plus user **Collections**.
- Sort: recent, title, author, length (words), progress. Search across title/author *and* full text of all books.
- Each row/cover shows: progress %, time left at your speed for that book, last-read date, format badge (EPUB / PDF / OCR).
- Actions: Resume, Book Sheet, Move to shelf/collection, Export highlights, Remove (with "files stay in iCloud" vs "delete everywhere" choice, see §9).
- Reading stats (private, on-device, Library footer or its own quiet page): total words read, time read, average wpm trend. No streaks, no badges, no nagging.

## 9. Data, Sync & Storage
- **Entities:** Book, Chapter, TokenStream (cached file per book), Position (chapter+token, per book), Highlight, Bookmark, Collection, BookSettings, GlobalSettings, ReadingSession (for stats/time-left learning).
- **Storage:** Book files + token caches in the app's iCloud Drive container when iCloud is on — books appear on both devices; caches are regenerable and excluded from sync (rebuilt per device). The shipped default is **off**, matching the coordinator decision already documented in SYNC.md: stock/unsigned builds stay local until a signed build is provisioned and the Settings toggle is enabled. Local-only mode in Settings for any book or globally.
- **Sync:** SwiftData + CloudKit for library/positions/highlights/settings. **Conflict rule for position: the further position wins only if it's newer *and* from a session that played ≥ 30 s; otherwise newest timestamp wins.** Case (c′): a further-but-newer position from a session that played < 30 s does **not** win — the nearer (existing) position is kept, so the ≥ 30 s clause actually changes the outcome. (Prevents an accidental open on the other device from wiping your place.)
- Position also written to a tiny local file on every pause — even a crash mid-chapter loses at most the words since the last pause.
- Export: highlights/notes per book as Markdown; whole-library backup as a folder of original files + JSON of positions/highlights.

## 10. Typography, Themes, Display
- Full-page fonts: New York (default serif), SF Pro, Charter-like system serif, Georgia-equivalent where available, imported fonts (Files), OpenDyslexic. Strip font separately settable.
- Controls: size (continuous slider), line height, letter spacing, paragraph spacing, margin width, hyphenation on/off, justification on/off. Per-book overrides optional; global by default.
- Themes: Paper (warm white), Pure White, Sepia, Dim (dark gray), OLED Black. Auto-switch with system dark mode optional per theme pair. Strip can have its own theme (default OLED Black — battery + contrast for the red ORP). Dark-theme text is off-white (#E8E8E8), never pure #FFFFFF: pure white on black maximizes halation — glowing, bleeding letterforms, markedly worse for the ~40–50% of readers with some astigmatism (2026-12 revision).
- Brightness: in-app brightness slider in Full Page (does not change system brightness).

## 11. Settings (exhaustive list, grouped)
- **RSVP:** default wpm, per-book speed memory on/off, chunk size, preview trail length, ORP color + style (color/bold/underline), Smart Pacing on/off + advanced multipliers, ramp-in on/off, pause at chapter end, title-card duration.
- **Reading:** default mode (RSVP/Teleprompter/Full Page), pagination vs scroll, keep screen awake while playing (on), session recap on/off, Push-to-Read hold-Space mode (off by default).
- **Appearance:** fonts (page/strip), sizes, themes, auto-dark.
- **Library:** iCloud on/off, local-only books, auto-mark Finished threshold (≥ 98%), duplicate behavior (ask/replace).
- **Data:** storage used, rebuild caches, export highlights (all), backup library, delete all.
- Every setting takes effect live, no restart, and syncs via iCloud except device-specific ones (strip height, brightness).

## 12. Accessibility & Edge Cases
- VoiceOver: Library and Full Page fully navigable; RSVP itself announces via Peek (word-stream reading aloud is TTS, v2 — RSVP is not faked for VoiceOver).
- Reduce Motion: preview trail becomes static (no fading), title cards shorten. Dynamic Type in all chrome; RSVP word size is user-set, not Dynamic Type (by design, with a settings note).
- Languages: left-to-right languages fully supported in v1; the tokenizer is Unicode-correct (CJK = character-chunk mode, adjustable). RTL (Arabic/Hebrew) books open in Full Page; RSVP RTL is v2 and the app says so at import.
- Very long words, chemical names, German compounds: scale-to-fit + 1.4× time; never truncated.
- Broken files: corrupt EPUB/PDF → plain-language error naming the file and the problem, partial import offered when chapters parse.

## 13. Test Corpus (acceptance fixtures)
Real files, chosen because each breaks naive readers:
1. **Mill, *Utilitarianism* (Project Gutenberg EPUB/TXT)** — clean EPUB path; TXT version tests license header/footer stripping.
2. **Turing, *Computing Machinery and Intelligence* (PDF)** — academic PDF reflow, footnotes, references.
3. **Vinge, *The Coming Technological Singularity* (HTML)** — hard line breaks that must rejoin into paragraphs (v1.1 format, ingestion logic specified now).
4. **Chalmers, *The Singularity: A Philosophical Analysis* (PDF)** — long dense PDF, headings → chapters.
5. A scanned-page PDF — Path B + OCR flow.
6. A 500+ page novel EPUB with footnotes and images — performance + footnote exclusion from the stream.
Each fixture gets: expected chapter count, expected word count (±1%), a known sentence at a known token index (position-sync test), and an import-time budget.

## 14. Performance Budgets
- Cold launch → last word on screen, playable: **< 300 ms** (library loads lazily behind it).
- RSVP rendering: word changes are pre-computed layout; frame budget never includes text shaping on the main thread during playback. Sustained 120 Hz on ProMotion, 60 Hz floor elsewhere, zero dropped frames in a 10-minute session at 600 wpm.
- Font/theme change in Full Page: re-layout of current chapter < 100 ms; rest in background.
- Memory: one book's full token stream in RAM, token *strings* paged per chapter — a 1M-word book is not 1M strings at once.
- Battery: 1 hour of strip RSVP on OLED Black ≤ a normal reading app's hour; measured before v1 is called done.

## 15. Architecture
- SwiftUI: Library, Book Sheet, Settings, Peek cards.
- UIKit + TextKit 2 / CoreText: Full-Page reader (`UIViewRepresentable` bridge).
- RSVP renderer: Core Animation / `CADisplayLink`-driven layer with pre-shaped `CTLine`s; **Metal only if profiling shows CA can't hold 120 Hz with the preview trail** — decision by measurement, spike in week 1. (Earlier draft said Metal-first; corrected: don't pay Metal's complexity until a number demands it.)
- Ingestion: Foundation + PDFKit + Vision (OCR) + a purpose-built EPUB parser (no third-party EPUB dependency in v1 — it's zip + XML + XHTML, and owning it means owning the token offsets everything else depends on).
- SwiftData + CloudKit sync; Swift 6 concurrency, ingestion and indexing as background actors.
- No third-party SDKs, no analytics, no network calls except iCloud and a URL the user explicitly imports (v1.1).

## 16. Scope — Frozen
**v1:** §4 RSVP engine complete, §5 Full Page (pagination, TOC, search-in-book, dictionary, footnotes), §6 Teleprompter, §7 EPUB + PDF (both paths, OCR manual), §8 Library, §9 sync, §10–11 complete, Resume Widget.
**v1.1:** TXT/MD/HTML import, article/URL extraction, OPDS, highlights Markdown export UI, Live Activity.
**v2:** TTS with highlighting, RSVP for RTL, attention pause, on-device chapter summaries, Pencil annotation, Apple Watch remote (play/pause/speed).

## 17. Acceptance Criteria (v1 is done when all are true)
- [ ] Import fixtures 1, 2, 4, 6 (§13) with correct chapters/word counts and budgets met
- [ ] RSVP: ORP anchor does not move by a single pixel across a 10,000-word run; pacing multipliers verified against a recorded session log
- [ ] Sentence Peek from any word shows the right sentence; resuming lands on the exact token, in both directions with Full Page
- [ ] Kill the app mid-chapter → relaunch → same word, < 300 ms
- [ ] Read on iPad, open on iPhone → position correct per §9 conflict rule
- [ ] Strip window at minimum height is fully usable; resize mid-playback loses nothing
- [ ] A scanned PDF imports as Path B, OCR produces a readable stream, badge shown
- [ ] No network traffic in a full session except iCloud (verified by proxy log)

## 18. Still Open (small, and defaults are set if unanswered)
1. **Name** — working title "Quick Reader." Candidates if wanted: Strip, Focal, OneWord, Redletter (the red ORP makes this one apt). Default: keep Quick Reader until the prototype earns a name.
2. **Preview trail side** — next words to the *right* (reading direction, current default) vs. stacked *below* the current word. Default: right.
3. **Session recap** — shown at pause-end/chapter-end (current default: chapter/book end only, dismissible, can be turned off).
4. **TTS in v1?** — currently v2. Pulling it forward would trade against RSVP polish; default: no.
