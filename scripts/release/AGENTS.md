# scripts/release

Packaging helpers for shipping a build: version bump, Sparkle appcast, DMG signing, Homebrew cask, Sentry release. Release flow: `docs/release-packaging.md`, `docs/sparkle-updates.md`. Root rules still apply.

- **Never publish, tag, notarize, upload the appcast, or touch the cask without the owner saying so.** A DMG alone is not a release. The release, its `appcast.xml` asset (the Sparkle feed), the download redirect, and `Casks/transcripted.rb` must agree. `docs/appcast.xml` is the frozen legacy feed: never change it.
- **Notarized builds come from `.github/workflows/release-candidate.yml`**, not this Mac. A local `build-beta.sh` makes un-notarized test DMGs only.
- **Never print or write secrets** (`SPARKLE_PRIVATE_KEY`, `SENTRY_AUTH_TOKEN`, signing identities).
- **The signing job (the only one with secrets) runs only these scripts plus notarytool**: `sign-release.sh`, `fetch-sparkle-tools.sh`, `verify-sparkle-appcast.mjs`, `generate-sparkle-appcast.sh`, `mark-appcast-critical.py`, `sign-appcast.sh`. Anything that compiles belongs in the unsigned build job.
- `generate-sparkle-appcast.sh` merges into the feed copy named by `REPO_APPCAST_PATH`, never `docs/appcast.xml`. `sign-appcast.sh` is always the last edit to the feed.
- `mark-appcast-critical.py` marks the newest item critical for builds 1.1.22 to 1.1.62, whose reminder window can't install. Don't drop it without checking those builds.
- `provision-release-models.sh` places the Nemotron diarizer and ReDimNet2 models exactly where `build-beta.sh` bundles them; release builds fail or ship without models if this drifts.
- `update-cask.sh <version>` runs only after the release is public; then commit the cask.
- `Info.plist` `SUFeedURL` and `SUPublicEDKey` must keep matching the real feed. Several scripts have a live-feed or installed-app side: say what you did not verify.
- **Third-party notices gap:** `Resources/THIRD_PARTY_LICENSES.md` ships inside the app bundle, while the `.mcpb` archive zipped by `.github/workflows/publish-mcp-registry.yml` still does not bundle MCP-side third-party notices.
