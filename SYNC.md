# Sync & Persistence (SPEC §9, §11, §4.6)

Workstream F. SwiftData + CloudKit for library/positions/highlights/settings,
a pure §9 position-conflict resolver, and a crash-safe local position file.

## iCloud container

- **Container identifier:** `iCloud.com.willcraig.QuickReader`
  (`SyncContainerPlan.cloudKitContainerIdentifier`).
- **Entitlements:** [`QuickReader/QuickReader.entitlements`](QuickReader/QuickReader.entitlements)
  declares that container under
  `com.apple.developer.icloud-container-identifiers`, enables the `CloudKit`
  and `CloudDocuments` iCloud services, and deliberately does **not** set
  `aps-environment` (nothing in the app uses Push — issue #47 — so the key is
  omitted rather than making provisioning fight automatic signing for an
  unused capability). For book source files in iCloud Drive (issue #33) it also
  declares the **separate** `com.apple.developer.ubiquity-container-identifiers`
  key with the same `iCloud.com.willcraig.QuickReader` container — that key
  is what `url(forUbiquityContainerIdentifier:)` requires on device; the
  CloudKit container key alone does not cover ubiquity access. (`project.yml`
  already wires this file via `CODE_SIGN_ENTITLEMENTS`, no `project.yml`
  change needed.) **INSTALL implication (#47):** the signed build must
  provision/create this container (iCloud + CloudDocuments capability on
  the App ID) or ubiquity resolution returns nil and §9 local fallback
  applies — books keep working locally, they just don't sync.
- **Code side:** `ModelContainerFactory` builds
  `ModelConfiguration(schema:…, cloudKitDatabase: .automatic)` — `.automatic`
  resolves the container identifier from the entitlements above.
- **What a signed build still needs (out of scope here — no release signing in
  this workstream):** a `DEVELOPMENT_TEAM`, the container created/provisioned in
  the Apple Developer portal for that team, and the iCloud capability
  (CloudKit + CloudDocuments) on the App ID. No Push Notifications capability
  and no `aps-environment` are needed (nothing uses Push, #47). Until then the
  app builds and runs unsigned/local-only; nothing in the simulator/CI build
  requires an account.

## Launch-time container plan (local-only mode)

`SyncContainerPlan.decide(inMemoryOnly:iCloudEnabled:)` is the pure decision;
`ModelContainerFactory` executes it:

| Condition | Container |
|---|---|
| In-memory requested (previews/tests) | In-memory store. Untouched by sync. |
| §11 iCloud gate **off** | Local-only store (`cloudKitDatabase: .none`). This is the **local-only mode** (§4.6/§11). |
| §11 iCloud gate **on** | CloudKit (`.automatic`); if container creation throws, fall back to local-only instead of failing launch. |

The gate is the `iCloudEnabled` key (`SyncContainerPlan.iCloudEnabledDefaultsKey`):
`SettingsView`'s `@AppStorage("iCloudEnabled")` (§11 Library → “iCloud sync”),
mirroring `GlobalSettings.iCloudEnabled`. It is read from `UserDefaults` at
launch because the synced `GlobalSettings` record can only be read after a
container exists. Current scaffold default is **off** in both stores, so stock
builds stay local until the toggle is enabled and a signed build is
provisioned. SPEC §9 now records this shipped default as off (#100). The
Settings toggle is live: `SettingsView`'s “iCloud sync” toggle
binds `@AppStorage("iCloudEnabled")` and mirrors changes into the unique
synced `GlobalSettings` record; because the container is chosen at launch,
toggling applies on next launch. After the container exists, Settings
copies the unique record back into `iCloudEnabled` (and the other mirrored
keys) so a second device can pick up the gate for the following launch (#99).

The fallback covers container **creation** failure (simulator without
entitlement/account, unprovisioned container, …). The factory logs that
failure (`os.Logger`, category `sync`) and records the *effective* kind
(`EffectiveSyncState`) so Settings can show “local only” after a fallback
instead of implying the still-on iCloud toggle means this launch is
syncing (#102). It cannot catch schema incompatibilities that only
surface during asynchronous mirroring — the schema was therefore made
CloudKit-compatible in `Models.swift` (below) and the remaining
deliberate incompatibilities are listed under “Known limits”.

## What syncs vs what doesn't (SPEC §9)

**Syncs via SwiftData + CloudKit** (when iCloud is on): the library records
(`Book`, `ChapterInfoRecord`, `PositionRecord`, `Highlight`, `Bookmark`,
`Collection`, `BookSettings`, `GlobalSettings`, `ReadingSession`) — i.e.
library, positions, highlights, settings.

**Does not sync:**

- **Book source files** (original EPUB/PDF) — in the app's iCloud Drive
  container (`Documents/Books` in the same container as CloudKit) when
  iCloud is on, so both devices can open the book (§9); local container
  when the gate is off / per-book local-only / iCloud unavailable. Wired by
  issue #33 — see “Book files in iCloud Drive” below.
- **Token caches** — **never sync**, by design (§9): always the local
  container, **regenerable per device** (rebuilt from the canonical source
  by `BookImporter.rebuild` if missing, excluded from sync).
- **Position file** (below) — a per-device crash-recovery copy; the synced
  `PositionRecord` is the cross-device truth.

## Book files in iCloud Drive (issue #33, SPEC §9/§11)

`BookFileStore` (`QuickReader/Sync/BookFileStore.swift`) is the single
resolver for where book files live. The *decision* is pure
(`BookStoragePolicy.decide(iCloudEnabled:isLocalOnlyForBook:ubiquityAvailable:)`);
only `BookFileStore.makeDefault` touches ubiquity APIs
(`ubiquityIdentityToken` + `url(forUbiquityContainerIdentifier:)` with the
same `SyncContainerPlan.cloudKitContainerIdentifier`, into
`Documents/Books`). Inputs, in precedence order:

1. **Global §11 gate off** (`iCloudEnabled` UserDefaults key — the same key
   `SyncContainerPlan` reads at launch and `SettingsView`'s live “iCloud
   sync” toggle writes) → local.
2. **Per-book local-only** (§11 “local-only books”) → local. The flag lives
   in `BookLocalOnlyStore` (UserDefaults key `localOnlyBookIDs`, by book
   UUID) and gates this device's writes/reads via
   `TokenCacheStore.sourceURL`. ⚠️ Coordinator note: it is *device-local*
   until a synced per-book field lands on `Book`/`BookSettings` (shared-file
   territory outside #33's ownership); the resolver takes it as a plain
   input, so wiring that field later is a one-line call-site change.
3. **Ubiquity unavailable** (signed out, unprovisioned, directory
   uncreatable) → local fallback; books keep working.
4. Otherwise → iCloud Drive.

Token caches ignore all of the above: always the legacy local directory
(Application Support/QuickReaderBooks — byte-for-byte the pre-#33
`containerDirectory()` path, so existing installs find caches in place).
New imports write the source to the resolved location and the cache
locally (`BookImporter.prepare(url:directory:)`; an explicit `directory:`
keeps the legacy both-files-there behavior for tests/previews).

- **Second-device flow (§9):** the synced `Book` record names the source
  file; on the other device the source is found in the ubiquity container
  while the token cache is absent by design → Reader's miss path checks
  source presence (`TokenCacheStore.existingSourceURL`): present →
  `BookImporter.rebuild` and proceed; absent → the plain-language
  “This book's file isn't on this device yet — it may still be syncing
  from iCloud.” state (never the bare “no token stream”). `rebuild` now
  preserves the canonical
  `sourceFileName` (previously it wrote a duplicate source under a new
  UUID name that nothing referenced) and writes a fresh local cache.
  Source files are immutable after import, so there is no content conflict
  to resolve; caches are regenerable, so there is nothing to merge.
- **Download-on-demand:** a ubiquity file that arrives as a placeholder
  (`.<name>.icloud`) resolves to its real URL with state `.notDownloaded`;
  `ensureDownloaded` kicks `startDownloadingUbiquitousItem` and polls
  (60 s bound inside `rebuild`/`makeReadable`), then proceeds. On timeout
  or when the file is nowhere on this device, callers get a plain-language
  `ImporterError.unreadable` (“isn't on this device yet…”), never a parse
  attempt against placeholder bytes.
- **Migration (existing installs):** `migrateSourceIfNeeded` copies a
  legacy local source into `Documents/Books` when policy says it belongs
  there — size-verified, never overwriting an existing synced copy, and
  **never deleting the local original** (it is the only copy until the
  synced leg is confirmed on a second device, #40). `rebuild` triggers it
  opportunistically (best-effort; failure changes nothing).
- **Storage used (§11 Data):** `BookFileStore.diskUsageBytes(sourceFileNames:tokenCacheFileNames:)`
  sums each physical source (either location) + local cache once;
  placeholders/missing count 0. The Settings UI figure itself is the
  settings slice's file.
- **Simulator caveat:** none of this verifies real ubiquity sync — the
  simulator has no iCloud account. Compile + local-path behavior are
  unit-tested (`QuickReaderTests/BookFileStoreTests.swift`); the
  two-device sync leg is issue #40 after install.

## Position conflict rule (SPEC §9)

`PositionConflictResolver` (`QuickReader/Sync/PositionConflict.swift`,
Foundation only) implements §9 as clarified by case (c′) (issue #16):

> “the further position wins only if it's newer *and* from a session that
> played ≥ 30 s; otherwise newest timestamp wins.” Case (c′): a further-but-
> newer position from a session that played < 30 s does **not** win — the
> nearer (existing) position is kept.

Inputs per side: `BookPosition` + `updatedAt` + `lastSessionSeconds`
(`PositionSnapshot`). “Further” is `(chapterIndex, tokenIndex)` order
(chapter dominates token, §4.2). Pinned truth table:

| Case | Winner | Path |
|---|---|---|
| (a) Further + newer + session ≥ 30 s | Further | Rule (`furtherNewerAndSessionAtLeast30Seconds`) |
| (b) Further + **older** (nearer is newer), any seconds | Nearer (newest) | Fallback |
| (c′) Further + newer + session **< 30 s** | **Nearer** | Case (c′) (`nearerWinsFurtherNewerButSessionUnder30Seconds`) |

Equal positions → newer timestamp's metadata wins (ties: larger session
length, then local). Equal timestamps with different positions → further
wins the tie. NaN session lengths count as below any threshold.

### Case (c′) — decided (issue #16)

The former literal reading of case (c) returned the further entry via the
fallback because it was also the newest — which made the ≥ 30 s clause
**semantically redundant**: a newer further entry always won (rule or
fallback), an older further entry always lost (fallback).

**Decision (issue #16): case (c′) wins.** Further + newer + session < 30 s
→ the **nearer (existing) position wins**, even though the further entry
has the newest timestamp. The ≥ 30 s clause must actually change outcomes,
matching the §9 anti-accidental-open intent (“prevents an accidental open
on the other device from wiping your place”): a short session that jumps
far ahead is distrusted even though newest. `resolve` returns the distinct
reason `nearerWinsFurtherNewerButSessionUnder30Seconds` for (c′), pinned by
`furtherNewerShortSessionNearWins` in `SyncTests.swift`.

## Crash-safe local position file (SPEC §9, §4.6)

`PositionFileStore` (`QuickReader/Sync/PositionFileStore.swift`, Foundation
only) writes one tiny JSON per book
(`position-<bookID>.json` in Application Support/QuickReader/Positions):
`bookID, chapterIndex, tokenIndex, updatedAt, sessionSeconds`, plus an
optional `pdfPageIndex` for Path B scanned PDFs (#237). `(chapterIndex,
tokenIndex)` stays the OCR/text resume cursor; the page is not stored in
`tokenIndex`.

- **Atomic:** write a unique temp file in the same directory → `fdatasync`
  (`FileHandle.synchronize()`) → rename over the destination
  (`replaceItemAt`/`moveItem`) → fsync the directory (best effort). A crash
  leaves the old complete file or the new complete file, never a torn one.
- **Load** never throws: missing / corrupt / truncated / wrong-book /
  invalid-fields → `nil`, and the file is left untouched. Callers fall back
  to the SwiftData `PositionRecord`.
- **Batched writes (§4.6):** `BatchedPositionWriter.schedule(_:)` debounces
  (default **5 s**, trailing latest-only — cheap per-word-advance writes);
  `flush()` writes immediately and cancels the timer — call it **on every
  pause/background** (§9 “on every pause”, §4.6 interruptions).

The reader (workstream E) owns the pause/play call sites; F provides the
store + batcher and their tests. `PersistedPosition.snapshot` feeds the
conflict resolver directly.

## Schema changes in `Models.swift` (⚠️ coordinator/E reconciliation)

Required for CloudKit mirroring (Apple documents that mirroring does not
support unique constraints or nonoptional relationships); flagged loudly per
the F brief:

1. **Removed `@Attribute(.unique)`** from all nine models' `id` properties.
   Identity is still a per-record `UUID` generated in code; uniqueness is no
   longer *enforced* by the store (it cannot be, across offline devices) —
   dedupe must happen in app code if ever needed.
2. **To-many relationships are now optional** (`[T]? = []`):
   `Book.chapters/highlights/bookmarks/sessions/collections` and
   `Collection.books`. Callers use `?? []` — minimal fixes landed in
   `BookSheetView` (4 lines) and one line of the existing smoke test.
   Workstream E: expect `book.chapters` etc. to be optional arrays.
3. **`PositionRecord.pdfPageIndex`** (#237): additive `Int` defaulting to
   `0`. SwiftData lightweight-migrates existing stores; CloudKit treats
   the new defaulted field as additive. Path B restore reads this field
   (and the crash-safe file's optional `pdfPageIndex`) and clamps to
   `Book.pdfPageCount`. Text/OCR resume still uses `(chapterIndex,
   tokenIndex)`.

`@Attribute(.externalStorage)` on `Book.coverData` was **kept**: large
binaries are what external storage is for, and covers are regenerable from
the book file (§9) regardless.

## Settings source of truth (#99)

`@AppStorage` / UserDefaults stay the live per-device source: ReaderView and
the launch iCloud gate read those keys, and the gate must be readable before
a container exists. `GlobalSettings` is the CloudKit mirror of the matching
fields (RSVP, reading, library, pacing JSON). Appearance, ORP bold/underline,
Push-to-Read, and session-resume keys stay device-local.

CloudKit cannot enforce uniqueness, so every read and write goes through
`GlobalSettings.unique(in:)`, which keeps one record (lowest `id`) and
deletes extras, merging non-default fields off a discarded duplicate.
Settings copies live keys onto that record on change.
`reconcileLiveSettings` copies a populated record back into UserDefaults
when Settings appears, so inbound CloudKit values become the live settings.
A never-mirrored default record plus already-stored live keys seeds the
record from UserDefaults so an upgrade does not wipe local customizations.
The iCloud default stays **off** (#100). Because the container is chosen at
launch, an inbound `iCloudEnabled` change applies on the following launch.

## Known limits of this slice

- No signed-device verification (by design: no signing/team in F). CloudKit
  creation fall-back is unit-tested with injected builders; real mirroring
  needs the portal provisioning above, then a two-device check.
- iCloud Drive book-file storage (§9) is wired by issue #33
  (`BookFileStore`, above) including local fallback, per-book/global
  local-only gating, placeholder download-on-demand, and copy-only
  migration. Real ubiquity sync is **not** simulator-verifiable; the
  signed-device two-device leg is issue #40.
- Per-book local-only flag is device-local (`BookLocalOnlyStore`) until a
  synced model field exists — see the coordinator note above.

## Tests

`QuickReaderTests/SyncTests.swift`: §9 truth table (a/b/c′, boundary 30 s,
equal-position metadata, ties, symmetry, NaN), `PositionFileStore`
round-trip/corrupt/truncated/foreign-book/invalid/overwrite-no-temp-litter/
stray-temp/remove, `BatchedPositionWriter` flush/debounce/cancel, and the
container plan + factory fallback (injected builders — no CloudKit needed).
`QuickReaderTests/SettingsAuditTests.swift` (issue #99): unique
`GlobalSettings` collapse, inbound record values landing in live
UserDefaults, upgrade seeding from stored keys, and outbound mirroring.
`QuickReaderTests/BookFileStoreTests.swift` (issue #33): storage policy
truth table (gate precedence, cache-always-local), per-book registry,
location resolution, placeholder/download classification, migration
(copy-never-delete, gated), `makeDefault` gating, `diskUsageBytes`, and
prepare→cache-loss→rebuild round-trip with a generated minimal EPUB.
Run via the scheme described in `README.md`.
