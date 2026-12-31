# Grok Build CI

Swift CI (`checks`, `spm-tests`, `app-build`) prefers throwaway Grok Build
Mac VMs, then the owner's Mac, then hosted `macos-26`. The UI walkthrough
follows Grok Build or hosted; it never runs on the owner's Mac (that runner
only accepts the three Swift job names).

This is not a release, signing, or notarization path.

## Xcode 27.2

Grok Build's macOS image defaults to Xcode 27.2 (`macosDefaultXcodeMajor` 27).
Transcripted targets `arm64-apple-macos26.0` and already builds there. Pinning
27.2 avoids a catalog download of 26.6 on every environment build, matches the
image the walkthrough was proven on, and keeps `xcodebuild` in the GUI app
(an older major on a newer macOS image is CLI-only).

Hosted `macos-26` keeps GitHub's image Xcode. Do not install another Xcode in
CI: that needs an Apple ID. The owner's Tart guests stay on their golden
image. `.xcode-version` records 27.2 for Grok Build and humans.

## Image blockers this repo now clears

1. **SwiftPM GitHub keychain prompt.** `scripts/ci/prepare-macos-ci.sh` runs
   on throwaway VMs only. It turns off the credential helper for the process
   and deletes `github.com` internet passwords so URLSession does not pop
   SecurityAgent (status `-128`). The owner's interactive Mac is a no-op.
2. **Rust 1.99.0.** TinyASR always installs that toolchain when `rustup` is
   present, not only when `CI=true`. Grok Build `baseInstall` pins it too.
3. **Launch smoke isolation.** `/Library/TranscriptedCI/throwaway-ci-vm` is
   root-owned. Grok Build Cloud Agents (`CURSOR_AGENT` on VirtualMac2,1) and
   `grok-build-*` GitHub runners may launch the app once that marker exists.
   The owner's desktop account still fails isolation.
4. **Xcode** as above.

## Turning on Grok Build GitHub runners

GitHub cannot boot Grok Build VMs. To send the three Swift jobs there:

1. Boot throwaway Grok Build Macs (Cloud Agent environment or dashboard).
2. On each VM: `bash scripts/ci/grok-build-runner.sh --ensure-marker`.
3. Register ephemeral runners labelled `grok-build-mac` from a **trusted**
   host (never from a PR job). `GROK_BUILD_RUNNER_TOKEN` is a registration
   token you mint yourself.
4. Set repo variable `GROK_BUILD_HEARTBEAT` to a bare Unix timestamp, and
   refresh it while VMs are free (same shape as `MAC_RUNNER_HEARTBEAT`).
   `GROK_BUILD_MODE=off` skips Grok Build.

With no heartbeat, pick-runner uses the owner's Mac if it is free, otherwise
hosted `macos-26`. Fork PRs always stay hosted.

## UI walkthrough

`ui-walkthrough` downloads a `ditto --keepParent` zip of the app from
`app-build` (`scripts/ci/stage-ci-app.sh` — a raw `.app` upload would flatten
to `build/Contents` and miss the bundle), runs `scripts/ci/ui-walkthrough.sh`,
uploads screenshots, a short video when Screen Recording TCC allows it, and
`hardware-gaps.md`. It comments on same-repo PRs.
Incomplete rows are hardware or TCC, not a red `build-and-test` unless the
app failed to launch or isolation was missing.

Not claimed without hardware: DJI / wireless mic HID, Bluetooth / AirPods,
a real microphone, Neural Engine quality, meeting system-audio TCC, signing.
