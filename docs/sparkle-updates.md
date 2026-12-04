# Sparkle Updates

Transcripted now uses Sparkle for in-app update checks.

The live app now targets macOS 26+ only. When cutting a new release, the
generated appcast entry for that release should advertise the same 26+ floor.

Future agents should treat this as a release requirement:

- if a build is meant to reach existing users through the app's updater, the
  release is not done until its signed `appcast.xml` is an asset of the GitHub
  release that is marked latest. Nothing commits an appcast to main any more;
  `docs/appcast.xml` is the frozen legacy feed ("Legacy feed" below)
- uploading a DMG to GitHub Releases by itself is not enough for current
  installs to discover the update

## What is configured in the app

- `Info.plist` points Sparkle at `https://github.com/r3dbars/transcripted/releases/latest/download/appcast.xml`
  (see "Feed hosting" below)
- `SUVerifyUpdateBeforeExtraction` is on, so Sparkle checks an update archive's
  EdDSA signature before it unpacks anything
- `SURequireSignedFeed` is on for future builds from this source. Published
  1.1.75 and 1.1.76 builds use the same feed URL and verify downloads
- `SUEnableAutomaticChecks` is enabled by default
- `SUScheduledCheckInterval` is set to 4 hours so automatic checks happen
  more often than Sparkle's default daily cadence
- `SUAllowsAutomaticUpdates` is enabled so background downloads are allowed
- `SUAutomaticallyUpdate` is enabled, so by default Sparkle downloads a found
  update in the background and installs it when the app quits. This is only the
  default: anyone who picked a setting in About keeps their choice, because
  Sparkle reads the saved user default before `Info.plist`
- with automatic downloads on, Sparkle's background checks (scheduled and
  launch) don't start while the Mac is busy (meeting capture, dictation,
  transcription or imports in the queue) or on an expensive or constrained
  network (phone hotspot, Low Data Mode). The rule is
  `BackgroundUpdateDeferralPolicy`. A deferred check still reads the feed with
  a small probe, so a waiting update shows as `Install` with the badge; only
  the automatic download waits, until Sparkle's next interval. Sparkle cannot
  pause a download that already started, so a meeting that starts mid-download
  does not stop it. `Check for Updates` is never deferred. Until macOS reports
  the network, it counts as expensive, so a launch-time download never starts
  on a hotspot by racing that report. A deferred check skips the probe when a
  downloaded update is already waiting as `Restart to Update`
- Sparkle doesn't start at launch, so nothing reads the feed while the app
  starts (`UpdaterLaunchStartPlan`). It starts 30 seconds after launch when the
  last automatic check is overdue (over 4 hours old, or never), so someone who
  only opens the app for a few minutes at a time still gets updates; otherwise
  5 minutes after launch (`LaunchNetworkQuietPeriod`). Once started with
  automatic checks on, the app triggers a background update check right away.
  It waits up to 3 seconds for the first network report first, so a normal
  network downloads right away instead of deferring. Check for Updates (or any
  update click) before then starts Sparkle on the spot. Turning automatic
  checks off while a background check is queued stops it without a feed read
  (`BackgroundUpdateDeferralPolicy.Reason.automaticChecksOff`). With
  automatic checks off, Sparkle starts at launch (it schedules nothing then)
  and the feed is read only when the person asks
- scheduled update reminders are handled quietly inside Transcripted instead of
  showing automatic Sparkle pop-ups
- the orange menubar badge shows whenever an update needs a click: a
  downloaded update waiting for a restart, or a found update Sparkle will not
  download on its own (automatic downloads off, a failed background download,
  or an update Sparkle hands back as a reminder). The rule lives in
  `UpdateAttentionPolicy`
- when automatic downloads are enabled, Transcripted keeps available/downloading
  states quiet; the user-facing action appears only when the update is ready as
  `Restart to Update`. If a background download fails, or the install prep
  after it fails (unpacking, signature, disk space), the update switches to
  the normal `Install` action instead of showing `Preparing Update` until the
  next scheduled check. The same happens when a probe (not a background
  check) finds the update, since nothing downloads after a probe
- "Skip This Version" clears the badge (`updater(_:userDidMake:...)`), and a
  later check that no longer offers a found update clears it too. "Remind Me
  Later" keeps the badge; that is the reminder. Dismissing an already
  downloaded update reads as `Restart to Update`, since Sparkle keeps it and
  installs it on quit
- an `Install` click that lands while Sparkle is still reading the feed is
  kept and runs when Sparkle holds the update or finishes that check, instead
  of doing nothing
- the menu bar popover has no update row while idle; a `Downloading update`
  row shows while one downloads, and without automatic downloads a filled
  callout (`Update to X` / `Install`) still appears when Sparkle finds a newer
  release. The manual check is Settings › Advanced › About and a click on the
  sidebar's version line
- the settings sidebar's version line becomes an update action under the same
  rule as the badge: `X is ready` once Sparkle has staged the update, `Update
  to X` when the person has to start the install (words from
  `Sources/UI/Shared/UpdateStatusWords.swift`)
- the About settings page exposes one `Automatic updates` control with three
  positions — `Off` / `Notify me` / `Download automatically` —
  backed by the same two Sparkle booleans (`Download automatically` is hidden
  when Sparkle reports automatic downloads unavailable). `Off`
  disables Sparkle's scheduled checks while keeping manual checks available. If Sparkle has already downloaded
  an update, the primary action becomes `Restart to Update`
- every update click goes through `UpdateClickRoutingPolicy` and must do
  something visible (#1830). A downloaded update with Sparkle's immediate
  install callback installs right away. An update Sparkle already holds or
  shows (a quiet reminder, or its window hidden behind other apps) is brought
  forward through Sparkle's standard update controller. With no session open,
  the click starts Sparkle's own check. Before handing off, the app activates
  itself with `NSApp.activate(ignoringOtherApps:)`, because Sparkle's
  cooperative `NSApp.activate()` can leave its window behind the frontmost
  app. In any case Sparkle would silently ignore (no valid feed, or a
  session that isn't showing anything), the app shows an alert with the
  download page and the `brew upgrade --cask transcripted` command instead

## In-app update prompt surfaces (inventory)

Transcripted suppresses Sparkle's own automatic pop-ups (only critical updates
hand back to the standard Sparkle UI), so every routine "an update is available"
prompt is native Transcripted copy. Each surface must show the version and read
unmistakably as *an update is available to install* — never as "you're done" or
"shipped". The surfaces are:

| Surface | Where | "Update available" copy | "Ready to install" copy |
|---------|-------|-------------------------|-------------------------|
| Menu bar footer row | `MenuBarPanelController.menuUpdatePresentation` | title `Update available: <version>`, detail `A new version is ready to install`, trailing `Install` | title `Restart to Update`, detail `Version <version> downloaded`, trailing `Restart` |
| Settings → About status card | `TranscriptedSettingsView.aboutUpdateStatus*` | title `Update available (<version>)`, detail `Version <version> is ready to install.` | title `Ready to restart (<version>)`, detail `Version <version> is downloaded.` |
| Settings → About primary button | `TranscriptedSettingsView.aboutUpdateButtonTitle` | `Install <version>` | `Restart to Update` |
| Menu bar status-item badge + tooltip | `TranscriptedApp.updateStatusItemBadge` | badge shown when the update needs a click, tooltip `Transcripted - update <version> available` | tooltip `Transcripted - restart to update to <version>` |
| Settings sidebar footer | `TranscriptedSettingsView.settingsFooterShowsUpdateBadge` | `Update available` (same rule as the badge) | `Update ready` |

When automatic downloads are enabled the available/downloading states stay quiet
(`Preparing Update` / `Downloading…`) and the only user-facing action is the
ready-to-install restart, unless the background download failed, in which case
the available copy and `Install` action come back. The failure taxonomy behind these states lives in
`Sources/Observability/UpdateFailureKind.swift`.

If you add or rename an update prompt surface, update this table in the same
change so the inventory stays complete.

## Local tooling

`bash build-deps.sh --force` now downloads Sparkle's official pinned distribution and installs:

- `deps-frameworks/Sparkle.framework`
- `deps-tools/sparkle/bin/generate_appcast`
- `deps-tools/sparkle/bin/sign_update`
- `deps-tools/sparkle/bin/generate_keys`

For a no-publish UI smoke of the native Transcripted update surfaces, build the
app and run:

```bash
bash build.sh --no-open
swift run --package-path Tools/TranscriptedQA transcripted-qa sparkle-update-smoke --app build/Transcripted.app --output /tmp/transcripted-sparkle-update-smoke
```

Or through the QA bench:

```bash
bash scripts/ops/transcripted-qa-bench.sh --mode sparkle-update
```

This launches the built app in the existing launch-smoke harness with a fake
Sparkle `updateAvailable` state and a fake `downloading` state. It verifies the
menu update-available callout and the download-progress row from the app's own
menu snapshot, and writes local JSON evidence plus a fake appcast fixture under
the output directory. It does not contact the live feed, download an update,
verify a signature, install, relaunch, publish, update Homebrew, or prove an
existing installed app can upgrade.

## Feed hosting

The feed installed apps read is the `appcast.xml` asset of the latest GitHub
release. GitHub answers `releases/latest/download/appcast.xml` with a 302 to
`releases/download/v<latest>/appcast.xml`, which answers with another 302 to its
asset host (`release-assets.githubusercontent.com` as of 2026-10-17; checked
with `curl -sIL` against the 1.1.72 DMG). Sparkle fetches feeds and archives
through `URLSession`, whose default is to follow redirects, and the app sets
nothing that turns that off. Every shipped update already downloads its DMG or
delta from a `releases/download/...` URL through that second redirect, so that
hop is proven for Sparkle's download path; the feed fetch and the extra
`latest` hop are the new part.
`verify-sparkle-release.sh` fetches the feed with `curl -L`, which follows it the
same way. Published builds from 1.1.75 configure this release-asset feed in
`SUFeedURL`. Installed-app upgrade behavior is verified separately with the
staged-upgrade workflow (`docs/staged-sparkle-update-test.md`).

Why not main: a feed on main is edited by a normal commit, so anyone who can
land a commit there can redirect every install to a different archive. A release
asset only changes when someone with release permissions uploads one, and the
file is signed.

What the release flow does with it:

- the Release Candidate workflow downloads the `appcast.xml` of the current
  latest release (the first release on this feed starts from the legacy
  `docs/appcast.xml` instead), merges the new item into it with
  `generate-sparkle-appcast.sh`, optionally marks it critical, signs it with
  `sign-appcast.sh`, and uploads it in the candidate artifact as
  `build/appcast.xml`
- the owner uploads it to the release with the DMG and deltas, as a draft that
  is flipped to published and latest afterwards, so `releases/latest` never
  holds a release with no feed
- every release carries the full history, so the latest release's file is the
  whole feed. Items are never edited after publishing; a bad item is fixed by a
  new release

Prereleases and betas: `releases/latest` skips prereleases and drafts, so a
build published as a prerelease is invisible to this feed. Transcripted has no
separate Sparkle beta channel (no `allowedChannels`, no channel tags in the
feed), so there is nothing to lose today. Do not publish a shipping release as a
prerelease. If a beta channel is wanted later, put it in the same feed with
`<sparkle:channel>` on the beta items and set `allowedChannels` in the app's
updater delegate for opted-in users; that keeps one URL and needs no second
feed.

## Signed feed

`sign-appcast.sh` runs `sign_update` on the finished `appcast.xml`, which embeds
an EdDSA signature as a trailing `<!-- sparkle-signatures: ... -->` comment (and
a warning comment), then reads it back with the same key. Any edit after that,
including `mark-appcast-critical.py`, invalidates it, so signing is the last
step. The signature is made with the same key whose public half is
`SUPublicEDKey`. The Release Candidate job verifies the previous release's
feed with that public key before inheriting any items. A missing or invalid
feed stops the run. The frozen legacy feed stays separate. The job also
verifies the new signature after signing, and candidate verification reads
the public key from the packaged app.

With `SURequireSignedFeed`, pinned Sparkle 2.9.1 verifies the feed against
`SUPublicEDKey` before using it. It also verifies release notes fetched through
`sparkle:releaseNotesLink`. New items embed a short notice in `description`
covered by the feed signature. The notice links to the full GitHub notes in
the user's browser. `sparkle:fullReleaseNotesLink` also makes that page
available from Sparkle's Version History action. Sparkle displays the
embedded notice without fetching GitHub's HTML as release notes.
[Feed verification source][sparkle-feed-source] ·
[Release notes verification source][sparkle-notes-source] ·
[Sparkle publishing docs][sparkle-publishing]

The feed URL, public key, and signed DMG and delta checks carry forward.
Historical entries on the release-asset feed retain their metadata, including
their original notes links. Sparkle checks those links only if it downloads
the notes for a selected update. Builds with enforcement start above those
historical versions, so Sparkle never offers those entries to them as updates.
1.1.75 and 1.1.76 already read the release-asset feed. Earlier builds use
the frozen legacy feed to reach 1.1.75.

Sparkle's default 20-day key-rotation recovery remains available if feed
verification keeps failing. Recovery omits untrusted release notes and allows
the same-team Developer ID fallback for a full DMG during key rotation. Under
normal conditions, a missing or invalid feed signature fails the update check.
[Sparkle security settings][sparkle-configuration] ·
[Feed verification source][sparkle-feed-source]

### Staged proof before the first enforcing release

- On a disposable hosted Mac or isolated macOS account, use the published
  1.1.76 DMG and the approved, unchanged signed candidate to verify the full
  upgrade and any offered delta independently. Confirm the installed app
  relaunches at the candidate version and carries both verification flags.
- Start a separate pass with the enforcing candidate as the installed app.
  Use a temporary `SUFeedURL` preference in the isolated account to point the
  unchanged app at the staged feed. Offer a newer staged build via a valid
  signed feed and exercise the manual update window. Confirm the embedded
  notice renders and its link opens the full notes in the browser. Verify
  that fresh checks with the signature absent or invalid reject the feed
  before requesting an archive.
- Serve signed feed bytes unchanged in the positive case. If staging needs
  different asset URLs, set them in a separate feed before signing it through
  the approved release signing path. The
  [1.1.75 → 1.1.76 harness](staged-sparkle-update-test.md) rewrites its feed
  for loopback and uses a client without enforcement. Its receipts cannot
  establish signed-feed enforcement.

[sparkle-feed-source]: https://github.com/sparkle-project/Sparkle/blob/066e75a8b3e99962685d6a90cdd5293ebffd9261/Sparkle/SUAppcastDriver.m
[sparkle-notes-source]: https://github.com/sparkle-project/Sparkle/blob/066e75a8b3e99962685d6a90cdd5293ebffd9261/Sparkle/SPUUIBasedUpdateDriver.m
[sparkle-publishing]: https://sparkle-project.org/documentation/publishing/#embedded-release-notes
[sparkle-configuration]: https://sparkle-project.org/documentation/customization/#security-settings

## Legacy feed

Installs older than the first build with the new `SUFeedURL` still read
`https://raw.githubusercontent.com/r3dbars/transcripted/main/docs/appcast.xml`.
Their final bridge is 1.1.75. The committed
`config/release/legacy-appcast-freeze.json` records that version and the legacy
feed's immutable hash. [1.1.75](https://github.com/r3dbars/transcripted/releases/tag/v1.1.75)
shipped on 2026-11-03 as the first release with the new `SUFeedURL`;
[1.1.76](https://github.com/r3dbars/transcripted/releases/tag/v1.1.76) followed on
2026-11-05. The following steps document the completed one-time transition:

1. publish it as above, with its signed `appcast.xml`
2. run, once, from a checkout whose `Info.plist` is that release's:

```bash
python3 scripts/release/freeze-legacy-appcast.py \
    --new-appcast build/appcast.xml --info-plist Info.plist [--mark-critical]
```

   It copies the release's feed item to the top of `docs/appcast.xml`, optionally
   marks it critical for 1.1.22-1.1.62 (same owner decision as "Reaching people
   on old versions"), and writes `config/release/legacy-appcast-freeze.*`
   with the file's sha256. It refuses unless the item is the version in that
   `Info.plist`, that `Info.plist` has the new `SUFeedURL`, the item is signed,
   and the freeze file does not exist yet. `--dry-run` shows the plan.
3. commit both files and land them on main in the same change as that release's
   `Info.plist` version bump and cask (release step 4 in
   `docs/release-packaging.md`); `ReleaseMetadataContractTests` expect the
   legacy feed's newest item to match `Info.plist` until the freeze record
   exists. That push is publishing and needs the owner's explicit go. Old installs see the new item on their next check,
   update to the build that reads the new feed, and never read the legacy file
   again.

After that nothing may edit `docs/appcast.xml`. `scripts/dev/check-known-traps.py`
(`legacy-appcast`) fails if its hash no longer matches the freeze file or if the
freeze file differs from `origin/main`. `generate-sparkle-appcast.sh` and
`sign-appcast.sh` refuse to write to it. Deleting the file would strand every
install that has not updated yet, so it stays.

## Transition status and remaining verification

As checked on 2026-11-10, both the GitHub release-asset feed and
`https://transcripted.app/appcast.xml` serve 1.1.76 as their newest item. The
website route belongs to the separate `r3dbars/transcripted-webapp` repository.
Use the staged-upgrade receipts to establish installed-app bridge behavior;
publication and feed metadata alone do not establish that result.

`nightly-security-check.py` selects the active feed from `SUFeedURL` with
`--live-release-surfaces`. Offline checks after the freeze require an explicit
`--appcast` snapshot or an integrity-bound same-version GitHub release fixture.
The legacy hash guard runs separately; the frozen entry is not treated as the
active release.

`release-health-card.py` and `release-watch.py` read the same active feed: they
fetch `SUFeedURL` from `Info.plist`, or read a local `--appcast` snapshot. The
health card's `appcast` line shows the active feed's newest version, and prints
an `unavailable` line naming the frozen legacy version when the feed can't be
read. release-watch takes its default window start from the new version's
pubDate in the active feed. It falls back to the frozen `docs/appcast.xml` only
for versions in it (1.1.75 and older). Offline, or for a version in neither,
it exits with a usage error that asks for `--appcast`, `--since` or `--hours`.

## Release flow

1. Build a signed/notarized Transcripted archive with the Release Candidate
   workflow (`docs/release-packaging.md`). A local `build-beta.sh` only makes
   un-notarized test DMGs.
2. Before publishing, run the local packaged app smoke:

```bash
swift run --package-path Tools/TranscriptedQA transcripted-qa packaged-app-smoke --app build/Transcripted.app --dsym build/Transcripted.app.dSYM --run-ui-smoke
```

This checks the built app's Sparkle feed URL, public key, automatic update
flags, dSYM, DMG, optional menu bar launch, and local log privacy without
uploading an appcast.
3. Run the read-only post-DMG audit so the expected GitHub asset URL, appcast,
   Homebrew cask, website/download routes, and release-health follow-ups are
   visible before anything is published:

```bash
python3 scripts/release/post-dmg-release-audit.py --version <version> --artifact build/Transcripted-<version>.dmg --appcast build/appcast.xml
```

Pre-publish GitHub, appcast, Homebrew, Sentry, and website rows may be
`PENDING`. That is the point: they stay explicit until the release surface is
actually live.
4. The workflow's signing job puts the release archive and the DMGs of the
   last few releases (see "Delta updates" below) in an updates folder.
5. It runs, against a scratch copy of the current feed:

```bash
REPO_APPCAST_PATH=/path/to/feed-copy/appcast.xml INFO_PLIST_PATH=<shipped Info.plist> \
    bash scripts/release/generate-sparkle-appcast.sh /path/to/updates-folder
```

6. The script keeps the current feed history, takes the newest generated item,
   checks it is the version in `Info.plist`, rewrites its enclosure and delta
   URLs to the matching GitHub release assets, aligns the minimum macOS version
   with `Info.plist`, points the feed's self link at the release-asset URL, and
   then writes the merged result back to the scratch copy. It has no default
   feed path and refuses `docs/appcast.xml` once that is frozen. It lists the
   delta files to upload in `<updates-folder>/sparkle-deltas.txt`.
   - The newest item embeds the release-notes notice before the feed is signed.
   - If the owner said yes to reaching old versions (see "Reaching people on old
     versions" below), dispatch with `mark_critical_for_old_builds=true`; the
     workflow runs `python3 scripts/release/mark-appcast-critical.py --appcast <feed>`.
     Either way it runs `--check` and warns if the previous release was marked
     and this one is not.
   - `scripts/release/sign-appcast.sh <feed>` signs the feed last.
7. Upload the release archive, every delta file and the signed feed to the same
   GitHub release. The Release Candidate workflow artifact holds the deltas under
   `build/sparkle-deltas/` and the feed at `build/appcast.xml`. From the
   downloaded artifact folder, create the release as a draft, then publish it:
   `gh release create v<version> --draft build/Transcripted-<version>.dmg build/appcast.xml $(find build/sparkle-deltas -name '*.delta')`
   then `gh release edit v<version> --draft=false --latest` (the `find` keeps the
   command working in bash and zsh when there are no deltas). Any publish helper
   script must upload the deltas and the feed too; a DMG-only upload leaves
   every delta URL a 404 and the feed on the previous release.
8. Verify the published update path. It follows the feed redirect, checks its
   signature with `SUPublicEDKey`, and checks that the release assets are live.

```bash
bash scripts/release/verify-sparkle-release.sh <version>
```

   Before publishing, use the artifact feed and the packaged app's plist for
   an offline signature and entry check.

```bash
VERIFY_APPCAST_FILE=build/appcast.xml \
VERIFY_INFO_PLIST=build/Transcripted.app/Contents/Info.plist \
  bash scripts/release/verify-sparkle-release.sh <version>
```

9. After the release is published and any expected Homebrew/Sentry release
   surfaces are live, run the strict live-surface gate:

```bash
python3 scripts/release/post-dmg-release-audit.py --version <version>
python3 scripts/ops/nightly-security-check.py --strict --live-release-surfaces
```

That live gate also checks the GitHub release asset size/digest against the
feed and Homebrew cask.

If the release is not the latest one, or has no `appcast.xml` asset, Sparkle
clients keep seeing the previous version.

Do not replace the feed wholesale with Sparkle's raw generated output.
That can drop older feed history and leave the latest item pointing at the wrong
URL shape instead of the real GitHub release asset.

Sparkle will then discover the new version from the appcast URL on the next app launch.

## Reaching people on old versions

Builds 1.1.22 through 1.1.62 answer `standardUserDriverShouldHandleShowingScheduledUpdate`
with `update.isCriticalUpdate`, ship without automatic downloads, and their own
Install action does nothing while Sparkle's held reminder is open. On those
installs a check that finds a normal update shows nothing useful (PostHog,
2026-09-24: 1.1.56 installs clicked Install Update 105 times on 14 devices in 21
days and almost none downloaded). Installed apps can't be patched, but the feed
can mark the newest item critical for anything older:

```bash
python3 scripts/release/mark-appcast-critical.py --appcast build/appcast.xml --dry-run
python3 scripts/release/mark-appcast-critical.py --appcast build/appcast.xml
python3 scripts/release/mark-appcast-critical.py --appcast build/appcast.xml --check
python3 scripts/release/mark-appcast-critical.py --appcast build/appcast.xml --remove
```

Use an existing scratch feed prepared for the release, before signing it.
The default `docs/appcast.xml` is the frozen legacy feed. `--check` and
`--dry-run` may inspect it, but marking or removing its marker is refused after
the freeze record exists. Uploading a changed release feed still needs the
owner's explicit go.

It adds `<sparkle:criticalUpdate sparkle:version="X" />` to the newest item, and
refuses to write a feed that ElementTree wouldn't round-trip byte for byte (a
comment or CDATA), so the published diff is always that one line. Apps
whose `CFBundleVersion` is below X then get Sparkle's own update window on the
next check (at launch if the last check was over 4 hours ago, then every 4 hours).
Right after launch it shows with focus. Later in a session it waits until the app
is next brought to the front (Dock icon shown), or shows right away behind any
focused window (Dock icon hidden). Builds with the launch quiet period start Sparkle late
(30 seconds or 5 minutes after launch). Sparkle 2.9.1 times its "right after launch"
focus window, about 3 seconds, from its own start, so a critical update can still get
focus, but only when that first check reads the feed within those seconds; a slow
network falls back to the later-in-session behavior. The window has Install Update, the
"Automatically download and install" checkbox, and no Skip or Remind Me Later
button; closing it brings it back on the next check. People who turned automatic
downloads on get a silent download and install on quit instead, and people who
turned automatic checks off never see it.

Who it reaches: 1.1.22 to 1.1.62. Builds 1.1.17 to 1.1.21 hard-code `false` in
that delegate, so nothing in the feed can make them prompt. Builds up to 1.1.16
have no such delegate and already show Sparkle's normal window.

X defaults to the newest item's version, capped at 1.1.63. 1.1.63 is the first
build with automatic downloads on and a working Install action, so later releases
stay quiet for anyone already on 1.1.63 or newer. Don't raise `--below` past 1.1.63
without a reason: those builds still hand critical updates to Sparkle's no-Skip
window.

Only the newest item counts, and `generate-sparkle-appcast.sh` adds each new item
unmarked. So it is part of release step 6 above, repeated each release
while builds older than 1.1.63 are still active. Markers left on older items are
inert (the feed still has bare ones on 1.1.22 and 1.1.23 from April). Pushing the
marked appcast is publishing and needs the owner's explicit go, like the rest of
the appcast.

Old builds don't guard Sparkle-driven installs during a recording. If someone
opens the menu mid-meeting, the pending window can come up then, and Install
starts the full download. Install and Relaunch still goes through the app's quit
confirmation (Keep Recording is the default), so a recording isn't lost.

## Delta updates

A full update is the whole ~510 MB DMG, and about 505 MB of that is the
bundled speech models (Parakeet alone is ~483 MB). The models are byte-for-byte
the same from release to release, because the Release Candidate workflow
copies them out of the previous release's DMG. So Sparkle delta updates, which
carry only the files that changed, are about 1-3 MB for someone on a recent
version.

How it works:

- the Release Candidate workflow downloads the DMGs of the last
  `SPARKLE_MAXIMUM_DELTAS` (5) published releases into the updates folder next
  to the new DMG
- `generate_appcast` builds and signs one `Transcripted<new>-<old>.delta` per
  older DMG and adds a `<sparkle:deltas>` block to the new item, after the
  full-DMG enclosure
- `generate-sparkle-appcast.sh` points each delta URL at the same GitHub
  release as the DMG and refuses to write the appcast if a listed delta file is
  missing or unsigned
- the workflow copies the listed deltas to `build/sparkle-deltas/` in its
  artifact and lists them in the run summary; they are uploaded to the release
  with the DMG
- `verify-sparkle-release.sh` HEAD-checks each delta URL, and the post-DMG
  audit checks each delta is on the release with the right size

No app change is needed: Sparkle 2 clients pick a delta whose
`sparkle:deltaFrom` matches their installed version. Anyone older than the
last five releases gets the full DMG. If a delta 404s or fails to apply (for
example, the installed app was modified), Sparkle falls back to the full DMG,
so a missed delta upload costs download size, not a broken update. If building
deltas fails in CI, the workflow warns and publishes full-download metadata
instead, exactly like releases before deltas.

The metadata step deletes the old DMGs and Sparkle's unpack cache when it is
done (they add several GB on the runner), prints `df -h`, and gives up on
deltas after 45 minutes when `timeout` is available.

Update analytics can't tell a delta from a full download. When a delta fails
and Sparkle falls back, `update_download_started` fires twice for one update,
and GitHub asset download counts now include delta files.

Keep the models copied from the previous release. If the model bytes ever
change (a new model version), that one update's deltas grow to the size of the
changed model files.

## Signing key

The current public EdDSA key in `Info.plist` is:

```xml
<key>SUPublicEDKey</key>
<string>Ib6MHm4eeZYjhsZblNT0DEo3LzK9fYvBLkmqvw/Vo7Q=</string>
```

The matching private key stays in the local macOS keychain and is not stored in this repo.

## Install telemetry

`update_installed` fires once, on the first launch of a newer version, and
carries `install_kind`:

- `restart`: the in-app `Restart to Update`, or Sparkle's own install-and-relaunch
- `quit`: Sparkle installed a background-downloaded update when the app quit
- `unattributed`: the version went up with no in-app install on record (a new
  DMG, Homebrew, or an older build's updater)

The highest launched version is stored under `Transcripted.LastLaunchedAppVersion`
(so switching between an old stray copy and a new one counts the upgrade once),
so the first launch of the build that adds this has no baseline and only counts
installs recorded by the old relaunch marker. Counts are complete from the next
update onward. The decision logic is `UpdateInstallDetection`.
