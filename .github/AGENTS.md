# .github

Workflows, the shared deps action and the public templates. Repo-wide rules live in the root `AGENTS.md`.

- **Keep the job names.** Branch protection requires `build-and-test` and `repo-hygiene`. The owner's Mac runner only accepts jobs named `checks`, `spm-tests` and `app-build`, and `scripts/ci/pick-ci-runner.py` finds runs by the file name `swift-ci.yml`. `build-and-test` aggregates those three plus `ui-walkthrough` with `if: always()`. `ui-walkthrough` never uses the `transcripted-mac` label.
- **Runner pick order.** Same-repo Swift jobs go to `grok-build-mac` when `GROK_BUILD_HEARTBEAT` is a fresh timestamp, else the owner's Mac when `MAC_RUNNER_HEARTBEAT` says it is free, else hosted `macos-26`. Fork PRs stay hosted. GitHub cannot boot Grok Build VMs; the heartbeat is how those VMs opt in. See `docs/grok-build-ci.md`.
- **App Swift jobs need macOS 26.** The sources target `arm64-apple-macos26.0`.
- **Secrets.** Only `release-candidate.yml` reads signing secrets. Never echo them, never pass them to a step that runs PR code, never add them to a PR-triggered workflow. Keep `permissions:` minimal; widen per job.
- **Release Candidate is trusted-input only.** It rejects a `source_ref` that lacks the current `origin/main` tip or differs from main in anything but `Info.plist` and the generated `Tools/TranscriptedMCP/Sources/TranscriptedMCP/BuildVersion.swift` (both written by `scripts/release/bump-release-version.py`), and rejects an existing `v<version>` release. Don't loosen those checks.
- **Don't push empty commits to retrigger CI.** Say which check is unproven instead.
- The sweep workflow does nothing until a Mac or Grok Build heartbeat exists. Keep that guard.
- **Re-running after a self-hosted Mac failure:** use "Re-run all jobs", not "Re-run failed jobs" — "Re-run failed jobs" reuses the old `pick-runner` output and routes right back to the Mac.
