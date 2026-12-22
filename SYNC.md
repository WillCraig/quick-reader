# Sync & Persistence (SPEC §9, §11, §4.6)

Workstream F. SwiftData + CloudKit for library/positions/highlights/settings,
a pure §9 position-conflict resolver, and a crash-safe local position file.

## iCloud container

- **Container identifier:** `iCloud.com.willcraig.QuickReader`
  (`SyncContainerPlan.cloudKitContainerIdentifier`).
- **Entitlements:** [`QuickReader/QuickReader.entitlements`](QuickReader/QuickReader.entitlements)
  declares that container under
  `com.apple.developer.icloud-container-identifiers`, enables the `CloudKit`
  iCloud service, and sets `aps-environment` to `development`. It is wired via
  `CODE_SIGN_ENTITLEMENTS` in `project.yml`.
- **Code side:** `ModelContainerFactory` builds
  `ModelConfiguration(schema:…, cloudKitDatabase: .automatic)` — `.automatic`
  resolves the container identifier from the entitlements above.
- **What a signed build still needs (out of scope here — no release signing in
  this workstream):** a `DEVELOPMENT_TEAM`, the container created/provisioned in
  the Apple Developer portal for that team, the iCloud + Push Notifications
  capabilities on the App ID, and `aps-environment: production` for release
  builds. Until then the app builds and runs unsigned/local-only; nothing in
  the simulator/CI build requires an account.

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
provisioned (note: SPEC §9 calls iCloud “on (default)” for book files in
iCloud Drive — flipping the default is a coordinator decision, left as-is
here). The Settings toggle UI itself is disabled in the scaffold
(workstream A/E territory) and was not changed by F; the launch gate already
honors the key it will write.

The fallback covers container **creation** failure (simulator without
entitlement/account, unprovisioned container, …). It cannot catch schema
incompatibilities that only surface during asynchronous mirroring — the
schema was therefore made CloudKit-compatible in `Models.swift` (below) and
the remaining deliberate incompatibilities are listed under “Known limits”.

## What syncs vs what doesn't (SPEC §9)

**Syncs via SwiftData + CloudKit** (when iCloud is on): the library records
(`Book`, `ChapterInfoRecord`, `PositionRecord`, `Highlight`, `Bookmark`,
`Collection`, `BookSettings`, `GlobalSettings`, `ReadingSession`) — i.e.
library, positions, highlights, settings.

**Does not sync:**

- **Book files** (original EPUB/PDF) and **token caches** — by design (§9)
  they live as files, not records: book files in the app's iCloud Drive
  container when iCloud is on (both devices can open the book), token caches
  in the local container and **regenerable per device** (rebuilt if missing,
  excluded from sync). The iCloud *Drive* container/entitlement for book
  files is ingestion workstream territory and is not added here; only the
  CloudKit database container above is declared.
- **Position file** (below) — a per-device crash-recovery copy; the synced
  `PositionRecord` is the cross-device truth.

## Position conflict rule (SPEC §9)

`PositionConflictResolver` (`QuickReader/Sync/PositionConflict.swift`,
Foundation only) implements §9 verbatim:

> “the further position wins only if it's newer *and* from a session that
> played ≥ 30 s; otherwise newest timestamp wins.”

Inputs per side: `BookPosition` + `updatedAt` + `lastSessionSeconds`
(`PositionSnapshot`). “Further” is `(chapterIndex, tokenIndex)` order
(chapter dominates token, §4.2). Pinned truth table:

| Case | Winner | Path |
|---|---|---|
| (a) Further + newer + session ≥ 30 s | Further | Rule (`furtherNewerAndSessionAtLeast30Seconds`) |
| (b) Further + **older** (nearer is newer), any seconds | Nearer (newest) | Fallback |
| (c) Further + newer + session **< 30 s** | **Further** | Fallback (`newestTimestampWins`) |

Equal positions → newer timestamp's metadata wins (ties: larger session
length, then local). Equal timestamps with different positions → further
wins the tie. NaN session lengths count as below any threshold.

### ⚠️ Ambiguity in case (c) — flagged for the coordinator

Under the **literal reading** implemented above, case (c) returns the further
entry because it is also the newest — which makes the ≥ 30 s clause
**semantically redundant**: a newer further entry always wins (rule or
fallback), an older further entry always loses (fallback). The clause only
decides *which path* (`reason`) produced the result.

The **alternative reading** gives the clause teeth: “further wins only if
newer **and** ≥ 30 s; otherwise the **nearer** entry wins” — flipping (c) to
nearer. That matches the §9 parenthetical (“prevents an accidental open on
the other device from wiping your place”) under a different accident model:
a short session that somehow lands *ahead* is distrusted even though newest.

F implements the literal reading because the brief pinned (c) that way, and
keeps the rule/fallback paths distinct (`PositionResolutionReason`) so
flipping (c) is a one-line change in `resolve` plus its pinned test
(`furtherNewerShortSessionNewestWins`). **Coordinator: please confirm which
reading SPEC intends before position sync is relied on cross-device.**

## Crash-safe local position file (SPEC §9, §4.6)

`PositionFileStore` (`QuickReader/Sync/PositionFileStore.swift`, Foundation
only) writes one tiny JSON per book
(`position-<bookID>.json` in Application Support/QuickReader/Positions):
`bookID, chapterIndex, tokenIndex, updatedAt, sessionSeconds`.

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

`@Attribute(.externalStorage)` on `Book.coverData` was **kept**: large
binaries are what external storage is for, and covers are regenerable from
the book file (§9) regardless.

## Known limits of this slice

- No signed-device verification (by design: no signing/team in F). CloudKit
  creation fall-back is unit-tested with injected builders; real mirroring
  needs the portal provisioning above, then a two-device check.
- `GlobalSettings` sync vs the launch gate: the gate reads `UserDefaults`
  pre-container; reconciling the synced record with the key (single source
  of truth) belongs with whoever wires the Settings UI toggle live.
- iCloud Drive book-file storage (§9) is not wired here (ingestion owns book
  files); `Book.sourceFileName`/`tokenCacheFileName` already anticipate it.

## Tests

`QuickReaderTests/SyncTests.swift`: §9 truth table (a/b/c, boundary 30 s,
equal-position metadata, ties, symmetry, NaN), `PositionFileStore`
round-trip/corrupt/truncated/foreign-book/invalid/overwrite-no-temp-litter/
stray-temp/remove, `BatchedPositionWriter` flush/debounce/cancel, and the
container plan + factory fallback (injected builders — no CloudKit needed).
Run via the scheme described in `README.md`.
