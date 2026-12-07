# Releasing Glance

This is the runbook for cutting a new release.

**Publishing a release is the rollout.** From 1.3.0, installed copies of
Glance update themselves (on by default) from the latest *published* GitHub
release. So `release.sh` never publishes anything: it builds, signs,
notarizes and checks a DMG, then uploads it to a **draft** release. A person
writes the notes, tests the update, and publishes the draft by hand.

Publishing needs the one-time Apple Developer setup below: `release.sh` only
uploads a DMG that is Developer ID signed and notarized, because installed
copies only update to such a build. Without that setup you can still make an
unsigned DMG for local testing with `./release.sh --no-upload`.

> [!CAUTION]
> **Never change the update handshake.** Each update is installed by the
> version being *replaced* — the swap, the helper and any restore all run
> from the old version — and finished by the new one. So these are a
> permanent contract between every version ever shipped and every future
> one (`UpdateTests.testUpdateHandshakeContractIsPinned` pins them):
>
> - the `updatePendingLaunch` defaults record (the JSON-encoded
>   `PendingUpdateLaunch`: `version`, `previousVersion`, `appPath`,
>   `previousAppPath`, `handshakePath`). Never rename or remove a key or field;
>   a new field must be optional. The new version uses `handshakePath` as
>   recorded, wherever it is (from 1.3.0, a `glance-update.*` folder in
>   `~/Library/Caches/com.glance.app`), and its leftover sweep must keep it;
> - the `updateFailedVersion` record (`FailedUpdate`: `version`, and
>   `retryAfter` in seconds since 2001). A version that was opened and didn't
>   start is skipped by every later version until a newer release (the
>   distant future); any other failure waits three days;
> - the `updateSiblingPaths` record (a JSON array of the hidden copies a swap
>   made, swept by the version after it) and the name prefixes
>   `glance-update.` (work and handshake folders), `.glance-update-` and
>   `.glance-old-` (hidden copies next to the app);
> - the handshake file names in that directory, and what renaming one to
>   another means: `pending` → `confirmed` (the new version stays);
>   `pending` → `rollback` (the old version's helper gave up waiting);
>   `rollback` → `restoring` (the previous version is putting itself back),
>   then `restoring` → `restored` (it's back: the new version quits) or
>   `restoring` → `pending` (it couldn't: the new version is reopened);
>   `rollback` → `confirmed` (a rollback claim nobody acted on within the
>   grace period) and `restoring` → `confirmed` (the restorer died: nobody
>   holds its lock and the new version is still in place);
> - the handshake lock: the restorer holds an exclusive `flock` on
>   `restoring` from before it claims it until it renames it again, so a new
>   version that can take that lock knows the restorer died, and one that
>   can't knows it's at work;
> - the shared bundle lock: every running copy, in any account, holds a
>   shared `flock` on the app bundle's directory, and a swap or restore takes
>   it exclusively, so the bundle is never replaced under a running copy;
> - the timing: the new version confirms after 10 seconds
>   (`launchConfirmationDelay`), well inside the 90 seconds the version being
>   replaced waits for it (`launchConfirmationWindow`), and a new version that
>   finds a rollback claim waits 30 seconds (`rollbackGrace`) to be stopped
>   before taking the claim back.
>
> The update helper's arguments, `--restore-previous-version` and the
> helper's `unopened` marker are *not* part of it: the helper, the restorer
> and the restored copy are all the version being replaced.
>
> Also never sandbox Glance or move its defaults domain (`com.glance.app`):
> the version after it would no longer see these records. And never add a
> "quit if another instance is running" guard: during an update the helper
> opens a new instance while the one that just quit may still be listed, and
> the previous version restores itself while the new one may still run.
>
> Changing any of these strands every installed copy on manual updates (or
> makes it roll back every update). The same goes for what older versions
> look for in a release: the `vX.Y.Z` tag, the asset named exactly
> `Glance-X.Y.Z.dmg`, the bundle id `com.glance.app`, a Developer ID
> signature from the **same team** as previous releases, and a build the
> Mac can run (older versions refuse one whose `LSMinimumSystemVersion` is
> newer than the Mac's macOS, or whose executable lacks the Mac's
> architecture, before swapping it in).

**Settings and stats migrations wait for the launch to be confirmed.** A
new version can still be rolled back in its first couple of minutes, and the
previous version then reads the same defaults. Run any migration through
`UpdateManager.afterLaunchConfirmed`, never straight from launch. Such work
runs only once the launch confirms: at least 10 seconds after a new
version's first launch, longer if it has to wait out a rollback claim. Until
then the app (and sync) run on the unmigrated settings, so a migration must
tolerate the new version running briefly on them.

### What 1.3.0's updater does with a release

The updater in 1.3.0 (and each later one, for the release after it) installs
your release unattended, so know how it behaves:

- It installs only the version the release feed offers right now: a
  downloaded update installs only if a check from the last 10 minutes (wall
  clock, so time asleep counts) returned exactly its version. With an older
  answer it checks again first (for automatic installs at most once every
  15 minutes) and installs only from that new answer. A check that returns
  any other version (a newer release, or an older one because yours was
  turned back into a draft) deletes the download. While GitHub can't be
  reached, nothing installs.
- Downloaded updates wait in `~/Library/Caches/com.glance.app`. A copy that
  went missing or got damaged there is downloaded again, not counted as a
  failure.
- It refuses a build the Mac can't run (macOS version or architecture),
  right after unpacking and again before swapping. That version is never
  tried again on that Mac and no failure is shown; clicking Update opens the
  release page instead. A newer release is tried as usual.
- The helper stops a copy that hasn't quit after 20 seconds (SIGKILL), opens
  the new version in the background (`open -n -g`), and logs each step
  (`log show --last 1h --predicate 'process == "logger"' | grep glance-update`).
  If `open` fails, it tries again, up to five times over about 30 seconds;
  a failure while the new version is running anyway counts as opened. If it
  never opens, the helper puts the previous version back at once (exit 3,
  an `unopened` marker in the handshake folder), and that version is retried
  after three days rather than skipped for good.
- A version that failed and may be retried is tried again as soon as its
  wait is over, without a relaunch.

## Every release

1. **Bump the version.** Edit `MARKETING_VERSION` in `project.yml` — strict
   [SemVer](https://semver.org/) (`MAJOR.MINOR.PATCH`, e.g. `1.0.3` → `1.0.4`
   for a fix, `1.1.0` for a backwards-compatible feature, `2.0.0` for a
   breaking change). Commit and push: `release.sh` refuses to start if the
   working tree has uncommitted or untracked changes, or if `HEAD` isn't on a
   remote branch.
2. **Build the draft:**
   ```bash
   ./release.sh
   ```
   This builds, signs, notarizes and checks the DMG (details below), then
   uploads it to a **draft** release `vX.Y.Z` targeting the exact commit it
   built. Nothing reaches users yet: the updater ignores drafts. Running it
   again for the same version replaces the draft's DMG; once `vX.Y.Z` is
   published, the script refuses to touch it.

   To build and check everything without uploading (e.g. to try a DMG
   locally), use:
   ```bash
   ./release.sh --no-upload
   ```
3. **Write the release notes** on the draft (GitHub → Releases → the draft →
   Edit). They're for users: what changed for them, in plain words. Nothing
   is generated for you.
4. **Run the update test** below. Don't skip it: a release the previous
   version can't install never reaches anyone automatically.
5. **Run the rollback rehearsal** below. It's a hard gate: don't publish (which
   tags the release) until it passes.
6. **Publish the draft** with "Set as the latest release" checked. GitHub
   creates the `vX.Y.Z` tag at the draft's commit. This starts the rollout:
   installed copies pick it up on their next update check.
7. **Update the Homebrew cask.** See "Updating the Homebrew cask" below.

**If a published release turns out broken,** never replace its DMG. Publish a
fixed `X.Y.Z+1` as soon as possible. Turning the broken release back into a
draft stops installs on any Mac that checks the feed before installing. From
1.3.0, every install needs an answer from the feed under 10 minutes old
offering exactly that version, and a Mac that already downloaded it deletes
it at that check. A Mac that got its answer in the 10 minutes before you
withdrew the release, or is already mid-install, can still finish. Copies
that already have it get the fix as a normal update.

### The update test

Installed copies run the *previous* version's updater, so that's what to
test: an older Glance must download the draft's DMG, install it, and hand
over to it.

A release build only reads GitHub's latest published release, which never
includes a draft. Use a Debug build instead: Debug builds have one extra
setting, `debugUpdateFeedURL`, which points the updater at a local feed. It
must be signed with your Developer ID Application identity, or it never
installs updates.

1. On a test Mac (or a spare user account), build the **previous release's
   tag** in the Debug configuration, signed with your Developer ID identity,
   and put it in `/Applications`. For 1.3.0, the first version that updates
   itself, there is no older updater: build 1.3.0's own commit instead, with
   a lower version (`MARKETING_VERSION=1.2.99` on the `xcodebuild` command
   line), which tests the updater that will install 1.3.1.
2. Serve the draft's DMG and a feed from a folder:
   ```bash
   mkdir feed && cp release/Glance-X.Y.Z.dmg feed/ && cd feed
   cat > latest.json <<'JSON'
   {"tag_name": "vX.Y.Z", "draft": false, "prerelease": false,
    "assets": [{"name": "Glance-X.Y.Z.dmg", "state": "uploaded",
                "browser_download_url": "http://localhost:8000/Glance-X.Y.Z.dmg",
                "size": SIZE_IN_BYTES}]}
   JSON
   python3 -m http.server 8000
   ```
   (`size` is the DMG's exact size, from `stat -f %z Glance-X.Y.Z.dmg`.)
3. Point the Debug build at it and start it:
   ```bash
   defaults write com.glance.app debugUpdateFeedURL http://localhost:8000/latest.json
   ```
4. Check for updates in Glance and let it install. Pass: it downloads and
   quits, version X.Y.Z opens on its own, and about 10 seconds later the
   hidden `.glance-old-*.app` next to it in `/Applications` is gone.
   `plutil -extract CFBundleShortVersionString raw /Applications/glance.app/Contents/Info.plist`
   prints X.Y.Z.
5. Clean up: `defaults delete com.glance.app debugUpdateFeedURL`.

From 1.3.1 on, run the test twice: once with the previous release as the old
side, and once with **this** release's commit as the old side (built as in
step 1 with a lower `MARKETING_VERSION`). The previous release's updater
installs this release; this release's updater will install the next one, and
can't be fixed once it ships.

### The rollback rehearsal

The rollback (the new version doesn't start, so the previous one puts itself
back) can't be unit tested end to end. Rehearse it on signed builds before
every release, the way users get Glance:

1. Create a fresh macOS user account and log in to it.
2. Build the old side as in the update test, step 1, put it in a DMG, serve
   it from the feed folder, and download it with Safari in the fresh account
   (so it carries the quarantine flag). Drag it to `/Applications`, open it,
   and point it at the feed (`debugUpdateFeedURL`).
3. Serve, in turn, two broken builds of the release, each Developer ID signed
   with the release's version, as `Glance-X.Y.Z.dmg` (reset the account's
   Glance between runs: `defaults delete com.glance.app`, then reinstall the
   old side):
   - (a) one that aborts at once (`abort()` first thing in `GlanceMain.main`);
   - (b) one that blocks its main thread (`while true { sleep(1) }` first
     thing in `applicationDidFinishLaunching`).
   Never commit these changes.
4. Check for updates and let it install. Pass, for each: within about two
   minutes the previous version is back in `/Applications` and running, as
   one instance (`pgrep -lf glance`), with no prompt; no hidden
   `.glance-old-*.app` is left behind for long; and the broken version isn't
   downloaded or installed again (`defaults read com.glance.app
   updateFailedVersion` names it, with a `retryAfter` far in the future).

### Manual checks for the update manager

The unit tests cover the updater's decisions, not `UpdateManager` wiring
them together. After changing the update manager, check these by hand with a
Debug build signed as in the update test (step 1) and `debugUpdateFeedURL`
pointing at a local feed. To get a staged copy, let an automatic install
download while you keep using the Mac, then quit Glance: the copy waits in
`~/Library/Caches/com.glance.app` (`defaults read com.glance.app
updateStagedVersion`). Watch `log stream --predicate 'subsystem ==
"com.glance.app"'`, and for the helper `log show --last 1h --predicate
'process == "logger"' | grep glance-update`.

- Relaunch with a staged copy and the feed offering (a) the same version:
  it installs shortly after launch; (b) nothing (server stopped): no install,
  and it asks the feed again every 15 minutes; (c) an older version: the
  staged copy is deleted and nothing installs.
- Delete the staged copy's `glance-update.*` folder while Glance runs, then
  leave the Mac idle for a quiet moment: it downloads again once and
  installs, with no failure shown.
- With a staged copy waiting, change the feed to an older version and put
  the Mac to sleep at once for more than 10 minutes. On waking, nothing
  installs before a fresh check, and that check deletes the staged copy.
- An `open` that fails: build the old side with `opener: "/usr/bin/false"`
  in `UpdateInstaller.spawnHelper` (never commit this). After about 30
  seconds the previous version is back; the helper logs "Opening Glance
  failed 5 times" and "Putting the previous version back" (it exits 3), the
  handshake folder holds an `unopened` marker. Open the previous version
  again: only then is `updateFailedVersion` written, with a `retryAfter`
  three days out.
- A build of the release with `LSMinimumSystemVersion` above this macOS
  (edit its Info.plist before signing): refused before the swap, with no
  failure shown, and `updateFailedVersion` names it with a `retryAfter` far
  in the future. Update opens the release page.

### Accepted trade-offs

- **Unwatched installs.** A restart, logout or power loss between the swap
  and the new version's confirmation leaves the new version in place with
  nobody watching it: it confirms the next time it runs for 10 seconds.
- **A normal quit confirms.** Quitting the new version within its first 10
  seconds counts as a successful start, and the previous version is deleted.

### What `release.sh` does under the hood

- **Before building** (skipped with `--no-upload`): refuses to start unless
  `gh` is installed, the working tree is clean (no uncommitted or untracked
  changes), `HEAD` is on a remote branch, any existing `vX.Y.Z` tag on origin
  points at `HEAD`, and `vX.Y.Z` isn't already a published release.
- Looks for a **"Developer ID Application"** codesigning identity via
  `security find-identity -v -p codesigning`. If there is more than one, it
  stops and asks you to choose with the `SIGN_IDENTITY` env var. Without
  one it stops before building, unless `--no-upload` is given.
- Always runs `xcodegen generate` (so a stale `glance.xcodeproj` can't build
  the previous version), then builds `glance.app` in Release configuration
  via `xcodebuild`.
- Aborts unless the built app's `CFBundleShortVersionString` equals
  `MARKETING_VERSION` in `project.yml` — the DMG and tag are named after it,
  and the updater rejects a download whose version doesn't match its release.
  - **Identity found:** codesigns the app (`--options runtime --timestamp`
    with the app's entitlements), reads the team from the signed app, and
    checks the app against the code requirement installed copies enforce
    before installing an update (see below). Then it builds the DMG,
    codesigns it (`--timestamp`), submits it to Apple's notary service with
    `xcrun notarytool submit --wait`, staples the ticket, verifies it with a
    Gatekeeper (`spctl`) assessment, and finally checks the stapled DMG and
    the one app inside it against the updater's requirements again. Any
    failure in this chain aborts the script loudly (non-zero exit,
    notarization log printed on rejection).
  - **No identity found (`--no-upload` only):** builds and packages the DMG
    ad-hoc signed by Xcode's default build settings, without notarization,
    for local testing, and prints a note pointing back here.
- Creates the DMG via `create-dmg` if installed, else falls back to
  `hdiutil`.
- Checks again that `HEAD` and the working tree didn't change during the
  build, then creates the **draft** `vX.Y.Z` release targeting `HEAD`'s
  commit with the DMG attached and empty notes (or, if a draft already
  exists, retargets it and replaces its DMG). It prints the next steps.
  Skipped entirely with `--no-upload`, and refused for any build that
  wasn't signed and notarized.

The updater's code requirement (`UpdateSignature.developerIDRequirement` in
`glance/Managers/UpdateLogic.swift`; `release.sh` must match it), checked
with `codesign --verify --deep --strict` for the app:

```
anchor apple generic
  and certificate 1[field.1.2.840.113635.100.6.2.6] exists
  and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
  and certificate leaf[subject.OU] = "<TEAM ID>"
  and identifier "com.glance.app"
```

The DMG is checked against the same requirement without the `identifier`
line. Installed copies use their own team as `<TEAM ID>`, so a release
signed by a different team is never installed.

## One-time Apple Developer setup

Do this once (per machine, and per developer if the team grows). Until it's
done, `release.sh` refuses to publish; `./release.sh --no-upload` still makes
an unsigned DMG for local testing.

1. **Enroll in the Apple Developer Program** ($99/year):
   https://developer.apple.com/programs/enroll/

2. **Create a "Developer ID Application" certificate.** Easiest via Xcode:
   - Xcode → Settings → Accounts → add your Apple ID → select your team →
     "Manage Certificates" → "+" → "Developer ID Application".

   Or via the [developer portal](https://developer.apple.com/account/resources/certificates/list)
   (Certificates, Identifiers & Profiles → Certificates → "+" →
   "Developer ID Application"), then double-click the downloaded `.cer` to
   install it into your keychain (the matching private key must already be
   in your keychain — it's created alongside the CSR).

   Verify it's visible with:
   ```bash
   security find-identity -v -p codesigning
   ```
   You should see a line like:
   `"Developer ID Application: Your Name (TEAMID1234)"`

   If you have more than one such identity in the keychain, `release.sh`
   stops and asks you to pin one with the `SIGN_IDENTITY` env var (its name,
   or its SHA-1 hash from the list above if two have the same name). Always
   use the team earlier releases were signed with:
   ```bash
   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID1234)" ./release.sh
   ```

3. **Create an app-specific password** for notarization at
   https://appleid.apple.com/account/manage (Sign-In and Security →
   App-Specific Passwords).

4. **Store notary credentials in the keychain**, so `release.sh` never needs
   secrets in the environment or on disk:
   ```bash
   xcrun notarytool store-credentials glance-notary \
       --apple-id "your-apple-id@example.com" \
       --team-id "TEAMID1234" \
       --password "xxxx-xxxx-xxxx-xxxx"   # the app-specific password from step 3
   ```
   `glance-notary` is the profile name `release.sh` looks for by default;
   override it with the `NOTARY_PROFILE` env var if you use a different name.

5. **Sanity check** with a dry run:
   ```bash
   ./release.sh --no-upload
   ```
   The script should now report a signed identity, sign the app and DMG,
   submit for notarization, staple, and pass the Gatekeeper (`spctl`) and
   updater-requirement checks — all without touching GitHub.

## Updating the Homebrew cask

After each release is published, `packaging/homebrew/glance.rb` needs its
`version` and `sha256` bumped to match the new DMG:

```bash
shasum -a 256 release/Glance-<version>.dmg
```

Copy the resulting hash into `sha256 "..."`, bump `version "..."` to match,
and push. See `packaging/homebrew/README.md` for the two distribution paths
(personal tap now vs. submitting to homebrew/homebrew-cask once notarized)
and what each requires.

From 1.3.0 the cask must say **`auto_updates true`** (it says `false` until
then): Glance updates itself, so `brew upgrade` should leave updating to the
app instead of replacing a copy that already updated.
