#!/usr/bin/env python3
"""Pick where Swift CI's `checks`, `spm-tests` and `app-build` jobs run.

Order: Grok Build Mac VMs (label grok-build-mac) when their heartbeat says
they are free; else the owner's Mac (label transcripted-mac) when its
heartbeat says it is free; else hosted macos-26.

Grok Build is preferred so a burst of PRs can run the three jobs in parallel
on throwaway VMs instead of the owner's two Tart slots. Hosted macos-26 is
the fallback whenever those VMs are missing or stale. Fork PRs always stay
hosted.

The owner's Mac is used only when all of these hold:

  * Grok Build did not take the run
  * the MAC_RUNNER_MODE repo variable is not "off"
  * the run is a push, a workflow_dispatch, or a pull_request whose head
    branch lives in this repo
  * the MAC_RUNNER_HEARTBEAT repo variable is a bare Unix timestamp at most
    MAX_AGE_SECONDS old. The Mac writes a bare timestamp only while it is
    free, and "<word>:<timestamp>" (busy, paused, parked, battery, disk, vms,
    mic, offline) otherwise
  * other Swift CI runs have at most MAX_BUSY_MAC_JOBS transcripted-mac
    jobs queued or running (the Mac runs two job VMs at once)

Grok Build uses GROK_BUILD_HEARTBEAT the same way, but does not cap queue
depth (each VM is one job). GROK_BUILD_MODE=off skips Grok Build.

Anything else, including any GitHub API error, picks hosted macos-26.

MAC_RUNNER_MODE=always skips Grok Build and the Mac heartbeat freshness
and queue checks: every same-repo run waits for the owner's Mac. The one
exception is a heartbeat of "paused:<timestamp>". Fork PRs still stay hosted.

The UI walkthrough never runs on the owner's Mac (that runner only accepts
checks, spm-tests and app-build). It uses Grok Build when the three jobs
did, otherwise hosted macos-26.

With --reroute (run from main by .github/workflows/mac-runner-sweep.yml,
with an actions: write token), it instead sends stranded runs back to
GitHub: when a heartbeat has not changed for SERVICE_ALIVE_SECONDS and a
run's matching job has been queued for STRANDED_SECONDS, that run is
cancelled and re-run, and the re-run picks hosted because the heartbeat is
stale.

Env inputs: HEARTBEAT, MODE, GROK_BUILD_HEARTBEAT, GROK_BUILD_MODE, EVENT,
HEAD_REPO, REPO, GITHUB_TOKEN, GITHUB_RUN_ID, GITHUB_API_URL, and optionally
NOW and MAX_AGE_SECONDS.
Writes runs-on=<JSON> and walkthrough-runs-on=<JSON> to $GITHUB_OUTPUT.

Usage: python3 scripts/ci/pick-ci-runner.py [--self-test | --reroute]
"""

from __future__ import annotations

import calendar
import json
import os
import re
import sys
import time
import urllib.request

HOSTED = '"macos-26"'
MAC = '["transcripted-mac"]'
GROK = '["grok-build-mac"]'
MAC_LABEL = "transcripted-mac"
GROK_LABEL = "grok-build-mac"
ROUTED_EVENTS = {"push", "workflow_dispatch", "pull_request"}
SERVICE_ALIVE_SECONDS = 600
STRANDED_SECONDS = 900
# The Mac runs two job VMs at once, so one other job there still leaves room.
MAX_BUSY_MAC_JOBS = 1


def parse_heartbeat(heartbeat: str) -> tuple[str, int | None]:
    """("", ts) when free, (word, ts) when not, (heartbeat, None) if unreadable."""
    value = (heartbeat or "").strip()
    if re.fullmatch(r"[0-9]+", value):
        return "", int(value)
    match = re.fullmatch(r"([a-z]+):([0-9]+)", value)
    if match:
        return match.group(1), int(match.group(2))
    return value or "unset", None


def decide(
    *,
    event: str,
    repo: str,
    head_repo: str,
    heartbeat: str,
    mode: str,
    now: int,
    max_age: int,
    busy_mac_jobs: int | None,
    grok_heartbeat: str = "",
    grok_mode: str = "",
) -> tuple[str, str]:
    """Return ("grok-build" | "mac" | "hosted", reason)."""
    if event not in ROUTED_EVENTS:
        return "hosted", f"event {event or 'unset'} is not routed to a private Mac"
    if event == "pull_request" and (not head_repo or head_repo != repo):
        return "hosted", "pull request comes from a fork"

    mac_mode = mode.strip().lower()
    if mac_mode != "always" and grok_mode.strip().lower() != "off":
        grok_word, grok_stamp = parse_heartbeat(grok_heartbeat)
        if grok_word == "" and grok_stamp is not None:
            age = now - grok_stamp
            if -30 <= age <= max_age:
                return "grok-build", f"Grok Build reported idle {age}s ago"
        # Missing, stale, or busy: fall through. Do not mention why in public logs
        # beyond a generic phrase.

    if mac_mode == "off":
        return "hosted", "MAC_RUNNER_MODE is off"
    if mac_mode == "always":
        if parse_heartbeat(heartbeat)[0] == "paused":
            return "hosted", "the Mac is paused"
        return "mac", "MAC_RUNNER_MODE is always"
    word, stamp = parse_heartbeat(heartbeat)
    if word or stamp is None:
        return "hosted", "the Mac is not free" if stamp is not None else "no Mac heartbeat"
    age = now - stamp
    if age < -30 or age > max_age:
        return "hosted", f"Mac heartbeat is {age}s old"
    if busy_mac_jobs is None:
        return "hosted", "could not count jobs already waiting for the Mac"
    if busy_mac_jobs > MAX_BUSY_MAC_JOBS:
        return "hosted", f"{busy_mac_jobs} job(s) already queued or running on the Mac"
    return "mac", f"Mac reported idle {age}s ago"


def runs_on_json(choice: str) -> str:
    if choice == "grok-build":
        return GROK
    if choice == "mac":
        return MAC
    return HOSTED


def walkthrough_runs_on_json(choice: str) -> str:
    # The owner's Mac runner refuses any job name other than the three Swift
    # jobs. Walkthrough follows Grok Build or hosted, never transcripted-mac.
    if choice == "grok-build":
        return GROK
    return HOSTED


def _get(url: str, token: str) -> dict:
    request = urllib.request.Request(
        url,
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    with urllib.request.urlopen(request, timeout=20) as response:
        return json.load(response)


def _post(url: str, token: str) -> None:
    request = urllib.request.Request(
        url,
        method="POST",
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    with urllib.request.urlopen(request, timeout=20):
        pass


def list_labeled_jobs(
    api: str, repo: str, token: str, this_run: str, now: int, label: str
) -> list[dict] | None:
    """Jobs in other Swift CI runs queued or running on `label`.

    Each is {"run": id, "status": ..., "age": seconds since it was queued}.
    None means the lookup failed.
    """
    if not token:
        return None
    try:
        found = []
        runs = []
        for page in range(1, 6):
            batch = _get(
                f"{api}/repos/{repo}/actions/workflows/swift-ci.yml/runs"
                f"?status=in_progress&per_page=100&page={page}",
                token,
            ).get("workflow_runs", [])
            runs.extend(batch)
            if len(batch) < 100:
                break
        for run in runs:
            if str(run.get("id")) == this_run:
                continue
            jobs = _get(f"{api}/repos/{repo}/actions/runs/{run['id']}/jobs?filter=latest&per_page=100", token)
            for job in jobs.get("jobs", []):
                if job.get("status") not in ("queued", "in_progress") or label not in (job.get("labels") or []):
                    continue
                created = job.get("created_at") or ""
                try:
                    age = now - calendar.timegm(time.strptime(created, "%Y-%m-%dT%H:%M:%SZ"))
                except ValueError:
                    age = 0
                found.append({"run": run["id"], "status": job.get("status"), "age": age})
        return found
    except Exception as error:  # noqa: BLE001 - any failure means "use hosted"
        print(f"job lookup failed: {error}", file=sys.stderr)
        return None


def list_mac_jobs(api: str, repo: str, token: str, this_run: str, now: int) -> list[dict] | None:
    return list_labeled_jobs(api, repo, token, this_run, now, MAC_LABEL)


def runs_to_reroute(jobs: list[dict], heartbeat: str, now: int) -> list[int]:
    """Runs whose job is stuck because that runner pool stopped answering."""
    _, stamp = parse_heartbeat(heartbeat)
    if stamp is not None and now - stamp <= SERVICE_ALIVE_SECONDS:
        return []
    return sorted({job["run"] for job in jobs if job["status"] == "queued" and job["age"] > STRANDED_SECONDS})


def reroute(api: str, repo: str, token: str, run: int) -> None:
    """Cancel a run, wait for it to stop, and re-run all of its jobs."""
    try:
        print(f"run {run} has waited too long for a private Mac; re-running it on GitHub's runners")
        _post(f"{api}/repos/{repo}/actions/runs/{run}/cancel", token)
        for attempt in range(30):
            if _get(f"{api}/repos/{repo}/actions/runs/{run}", token).get("status") == "completed":
                break
            if attempt == 11:
                try:
                    _post(f"{api}/repos/{repo}/actions/runs/{run}/force-cancel", token)
                except Exception:  # noqa: BLE001 - e.g. 409 once it already stopped
                    pass
            time.sleep(5)
        for attempt in range(3):
            try:
                _post(f"{api}/repos/{repo}/actions/runs/{run}/rerun", token)
                return
            except Exception:  # noqa: BLE001 - the run may still be finishing
                if attempt == 2:
                    raise
                time.sleep(10)
    except Exception as error:  # noqa: BLE001 - never fail this run over another one
        print(f"could not re-run {run}: {error}", file=sys.stderr)


def self_test() -> int:
    now = 1_000_000
    r = "r3dbars/transcripted"
    base = dict(
        event="pull_request",
        repo=r,
        head_repo=r,
        heartbeat=str(now - 10),
        mode="",
        now=now,
        max_age=60,
        busy_mac_jobs=0,
        grok_heartbeat="",
        grok_mode="",
    )
    cases = [
        ("mac", {}),
        ("mac", dict(event="push", head_repo="")),
        ("mac", dict(event="workflow_dispatch", head_repo="")),
        ("mac", dict(heartbeat=str(now - 60))),
        ("mac", dict(heartbeat=str(now + 30))),
        ("hosted", dict(head_repo="someone/fork")),
        ("hosted", dict(head_repo="")),
        ("hosted", dict(event="pull_request_target")),
        ("hosted", dict(event="workflow_run")),
        ("hosted", dict(event="merge_group", head_repo="")),
        ("hosted", dict(event="")),
        ("hosted", dict(heartbeat=str(now - 61))),
        ("hosted", dict(heartbeat=str(now + 31))),
        ("hosted", dict(heartbeat="")),
        ("hosted", dict(heartbeat="busy")),
        ("hosted", dict(heartbeat=f"busy:{now}")),
        ("hosted", dict(heartbeat=f"mic:{now}")),
        ("hosted", dict(heartbeat=f"paused:{now - 5}")),
        ("hosted", dict(heartbeat="12 34")),
        ("hosted", dict(heartbeat="-5")),
        ("hosted", dict(mode="off")),
        ("hosted", dict(mode="OFF")),
        ("mac", dict(busy_mac_jobs=MAX_BUSY_MAC_JOBS)),
        ("hosted", dict(busy_mac_jobs=MAX_BUSY_MAC_JOBS + 1)),
        ("hosted", dict(busy_mac_jobs=None)),
        ("mac", dict(mode="always", heartbeat=f"busy:{now}", busy_mac_jobs=3)),
        ("mac", dict(mode="Always", heartbeat="", busy_mac_jobs=None)),
        ("mac", dict(mode="always", event="push", head_repo="")),
        ("hosted", dict(mode="always", heartbeat=f"paused:{now}")),
        ("hosted", dict(mode="always", heartbeat=f"paused:{now - 10_000}")),
        ("mac", dict(mode="always", heartbeat=f"parked:{now}")),
        ("hosted", dict(heartbeat=f"parked:{now}")),
        ("hosted", dict(mode="always", head_repo="evil/fork")),
        ("hosted", dict(mode="always", event="schedule")),
        # Grok Build wins when its heartbeat is a fresh timestamp.
        ("grok-build", dict(grok_heartbeat=str(now - 5))),
        ("grok-build", dict(grok_heartbeat=str(now - 5), heartbeat="")),
        ("grok-build", dict(grok_heartbeat=str(now - 5), busy_mac_jobs=None)),
        ("grok-build", dict(grok_heartbeat=str(now + 30))),
        ("mac", dict(grok_heartbeat=str(now - 61))),
        ("mac", dict(grok_heartbeat=f"busy:{now}")),
        ("mac", dict(grok_heartbeat=str(now - 5), grok_mode="off")),
        ("hosted", dict(head_repo="someone/fork", grok_heartbeat=str(now - 5))),
        ("mac", dict(mode="always", grok_heartbeat=str(now - 5))),
        ("hosted", dict(mode="off", grok_heartbeat="")),
        ("grok-build", dict(mode="off", grok_heartbeat=str(now - 5))),
    ]
    failures = 0
    for want, overrides in cases:
        args = {**base, **overrides}
        got, reason = decide(**args)
        if got != want:
            print(f"FAIL: {overrides} -> {got} ({reason}), want {want}", file=sys.stderr)
            failures += 1

    if walkthrough_runs_on_json("grok-build") != GROK:
        print("FAIL: walkthrough should follow Grok Build", file=sys.stderr)
        failures += 1
    if walkthrough_runs_on_json("mac") != HOSTED:
        print("FAIL: walkthrough must not use the owner's Mac", file=sys.stderr)
        failures += 1
    if walkthrough_runs_on_json("hosted") != HOSTED:
        print("FAIL: walkthrough hosted fallback", file=sys.stderr)
        failures += 1

    stuck = [
        {"run": 7, "status": "queued", "age": STRANDED_SECONDS + 1},
        {"run": 7, "status": "queued", "age": STRANDED_SECONDS + 5},
        {"run": 8, "status": "queued", "age": STRANDED_SECONDS - 1},
        {"run": 9, "status": "in_progress", "age": STRANDED_SECONDS * 3},
    ]
    reroutes = [
        ([7], stuck, f"busy:{now - SERVICE_ALIVE_SECONDS - 1}"),
        ([7], stuck, str(now - SERVICE_ALIVE_SECONDS - 1)),
        ([7], stuck, "garbled"),
        ([], stuck, f"busy:{now - 30}"),
        ([], stuck, str(now - 5)),
        ([], [], f"busy:{now - 10_000}"),
    ]
    for want, jobs, heartbeat in reroutes:
        got = runs_to_reroute(jobs, heartbeat, now)
        if got != want:
            print(f"FAIL: reroute with heartbeat {heartbeat!r} -> {got}, want {want}", file=sys.stderr)
            failures += 1
    if list_mac_jobs("https://api.github.invalid", r, "", "1", now) is not None:
        print("FAIL: missing token should mean the lookup failed", file=sys.stderr)
        failures += 1
    if failures:
        print(f"pick-ci-runner self-test: {failures} failure(s)", file=sys.stderr)
        return 1
    print("pick-ci-runner self-test: ok")
    return 0


def main() -> int:
    if sys.argv[1:] == ["--self-test"]:
        return self_test()

    env = os.environ.get
    repo = env("REPO", "")
    heartbeat = env("HEARTBEAT", "")
    grok_heartbeat = env("GROK_BUILD_HEARTBEAT", "")
    grok_mode = env("GROK_BUILD_MODE", "")
    now = int(env("NOW") or time.time())
    api = env("GITHUB_API_URL", "https://api.github.com")
    token = env("GITHUB_TOKEN", "")

    if sys.argv[1:] == ["--reroute"]:
        if env("MODE", "").strip().lower() == "always":
            print("MAC_RUNNER_MODE is always; runs wait for the Mac, nothing to re-run")
            return 0
        stuck_runs = []
        if heartbeat:
            jobs = list_mac_jobs(api, repo, token, "", now)
            stuck = runs_to_reroute(jobs or [], heartbeat, now)
            print(f"{len(jobs or [])} Mac job(s) queued or running; {len(stuck)} run(s) stuck")
            stuck_runs.extend(stuck)
        else:
            print("no Mac heartbeat; nothing Mac-side to do")
        if grok_heartbeat:
            jobs = list_labeled_jobs(api, repo, token, "", now, GROK_LABEL)
            stuck = runs_to_reroute(jobs or [], grok_heartbeat, now)
            print(f"{len(jobs or [])} Grok Build job(s) queued or running; {len(stuck)} run(s) stuck")
            stuck_runs.extend(stuck)
        elif env("GROK_BUILD_HEARTBEAT") is None:
            pass
        else:
            print("no Grok Build heartbeat; nothing Grok-side to do")
        # Unique, a few per sweep, so this job stays well inside its time limit.
        seen = []
        for run in stuck_runs:
            if run not in seen:
                seen.append(run)
        for run in seen[:3]:
            reroute(api, repo, token, run)
        return 0

    event = env("EVENT", "")
    head_repo = env("HEAD_REPO", "")
    mode = env("MODE", "")
    max_age = int(env("MAX_AGE_SECONDS") or 60)

    choice, reason = decide(
        event=event,
        repo=repo,
        head_repo=head_repo,
        heartbeat=heartbeat,
        mode=mode,
        now=now,
        max_age=max_age,
        busy_mac_jobs=0,
        grok_heartbeat=grok_heartbeat,
        grok_mode=grok_mode,
    )
    if choice == "mac" and mode.strip().lower() != "always":
        jobs = list_mac_jobs(api, repo, token, env("GITHUB_RUN_ID", ""), now)
        busy = None if jobs is None else len(jobs)
        choice, reason = decide(
            event=event,
            repo=repo,
            head_repo=head_repo,
            heartbeat=heartbeat,
            mode=mode,
            now=now,
            max_age=max_age,
            busy_mac_jobs=busy,
            grok_heartbeat=grok_heartbeat,
            grok_mode=grok_mode,
        )

    runs_on = runs_on_json(choice)
    walkthrough = walkthrough_runs_on_json(choice)
    print(f"checks + spm-tests + app-build -> {runs_on} ({reason})")
    print(f"ui-walkthrough -> {walkthrough}")
    if env("GITHUB_OUTPUT"):
        with open(env("GITHUB_OUTPUT"), "a", encoding="utf-8") as handle:
            handle.write(f"runs-on={runs_on}\n")
            handle.write(f"walkthrough-runs-on={walkthrough}\n")
    if env("GITHUB_STEP_SUMMARY"):
        with open(env("GITHUB_STEP_SUMMARY"), "a", encoding="utf-8") as handle:
            handle.write(f"checks + spm-tests + app-build run on `{runs_on}`: {reason}\n")
            handle.write(f"ui-walkthrough runs on `{walkthrough}`\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
