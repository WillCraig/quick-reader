# Install Quick Reader on Will's iPad — tomorrow morning (issue #47)

Verified the night before (Dec 22): a signed device build succeeds and its
`.app` carries the CloudKit container entitlement (evidence at the
bottom). No Apple Developer portal click should remain. Follow this literally:

## The install (about 5 minutes)

1. Plug the iPad into this Mac with USB (or confirm it shows in Xcode's run
   destinations over Wi-Fi), unlock it, and tap "Trust" if it asks.
2. On the Mac, pull the latest `main`, then open the project in Xcode:

   ```sh
   xcodegen generate   # only if the project ever looks stale; normally skip
   open QuickReader.xcodeproj
   ```
3. In Xcode's toolbar: scheme **QuickReader**, run destination = **Will's iPad**.
4. Sanity-check signing once: click the **QuickReader** target →
   **Signing & Capabilities** → **Automatically manage signing** is checked and
   **Team** is **William Craig (R956U7L6NL)**. (Already set in
   `project.yml` / the regenerated `.xcodeproj` — this should already be right.)
5. Press **Run ▶** (⌘R). Xcode builds, installs, and launches the app on the
   iPad. If the iPad stops you with a Developer Mode / trust prompt, follow it
   (Settings → Privacy & Security → Developer Mode, restart if asked), then
   press Run again.

That Run button is the clean path. If Xcode's GUI ever refuses to provision,
the one fix is the same screen in step 4: re-check **Automatically manage
signing**, confirm the team, then Run again — or use the CLI build in the
evidence section below, which is how the profile was created.

## First launch — what to expect

- The app opens on the **Library** (empty the first time; later launches
  resume the last book, SPEC §3).
- **Local-only storage on first launch is expected, not a failure.** The
  library starts stored on-device only. The "iCloud sync" toggle in Settings
  (gear icon → Library) is live in this build: turning it on enables CloudKit
  mirroring for library/positions/settings, with automatic fallback to the
  local store if the container is unavailable (SPEC §9, `SYNC.md`). The
  CloudKit container `iCloud.com.willcraig.QuickReader` is present in the
  signed entitlements and provisioning profile (verified below). Deploying
  the CloudKit schema in the portal (if Xcode asks) is a later step — not
  tomorrow's gate; the app launches correctly either way.
- **No Push entitlement, by design.** Nothing in the app uses Push
  Notifications, so `aps-environment` was dropped from
  `QuickReader.entitlements` (#47 steering) rather than letting automatic
  signing fight over the Push capability. The CloudKit container +
  `CloudKit` service entries remain. If Xcode ever asks about Push, it is
  not needed for this install. (Debug build, not an App Store build.)

## Resume Widget (App Group)

The Resume Widget reads the last-book snapshot from App Group
`group.com.willcraig.QuickReader`. Both `QuickReader/QuickReader.entitlements`
and `QuickReaderWidget/QuickReaderWidget.entitlements` declare that
group (#101). Unsigned simulator builds (`CODE_SIGNING_ALLOWED=NO`)
skip entitlement application, so the store fails closed and the widget
shows "Can't show your last book" rather than the no-books copy.

On a signed device or simulator build, Xcode must provision the App
Group for team `R956U7L6NL`. If a CLI signed build fails with
"No Accounts" / App Group provisioning, open the project in Xcode,
confirm **QuickReader** and **QuickReaderWidget** → Signing &
Capabilities → App Groups → `group.com.willcraig.QuickReader` on
both, then Run again. Until the signed build can open the group, the
app itself is unaffected.

## Import your first book

1. In the Library, tap **+** (Import, top-right).
2. In the Files picker, choose a DRM-free **EPUB or PDF** (multi-select works).
3. The book appears in the Library. Tap it, then tap **Start Reading**
   (or **Resume**) to open the RSVP reader.

## Evidence (Dec 22, 2026 — signed builds run by the #47 agent)

Plain builds initially failed against the old wildcard profile
("doesn't include the iCloud capability … doesn't support the
iCloud.com.willcraig.QuickReader iCloud Identifier"). Adding
`-allowProvisioningUpdates` let Xcode create the missing profile
(`iOS Team Provisioning Profile: com.willcraig.QuickReader`,
`7b5a7170-11a3-4fe3-bfc6-149af7e3c8c0`) and both builds then succeeded.
Afterwards `aps-environment` was dropped (nothing uses Push, #47 steering)
and the generic build was re-run and re-verified with no `aps-environment`
in the signed entitlements:

```sh
# Specific-device build (build only — nothing was installed on the iPad):
xcodebuild build -allowProvisioningUpdates \
  -project QuickReader.xcodeproj -scheme QuickReader \
  -destination 'platform=iOS,id=00008101-001C64561EEB001E' \
  CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=R956U7L6NL \
  -derivedDataPath .build/DerivedData-signing-device
# → ** BUILD SUCCEEDED **

# Generic-device build (the #47 gate):
xcodebuild build -allowProvisioningUpdates \
  -project QuickReader.xcodeproj -scheme QuickReader \
  -destination 'generic/platform=iOS' \
  CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=R956U7L6NL \
  -derivedDataPath .build/DerivedData-signing
# → ** BUILD SUCCEEDED **
```

Signing identity used: `Apple Development: wdcraig99@gmail.com (NFQW5JB4QB)`.
`codesign --verify --deep --strict` passes on both `.app`s, and
`codesign -d --entitlements -` on the built app shows:

```xml
application-identifier                  R956U7L6NL.com.willcraig.QuickReader
com.apple.developer.icloud-container-identifiers  [ iCloud.com.willcraig.QuickReader ]
com.apple.developer.icloud-services     [ CloudKit ]
com.apple.developer.team-identifier     R956U7L6NL
```
(no `aps-environment` — dropped per above; nothing in the app uses Push)

The embedded provisioning profile likewise lists
`com.apple.developer.icloud-container-identifiers =
[iCloud.com.willcraig.QuickReader]`.
