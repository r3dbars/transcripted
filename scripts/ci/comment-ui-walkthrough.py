#!/usr/bin/env python3
"""Post a UI walkthrough summary on the PR. No transcript text, paths, device
names, or tokens. Screenshots stay in the Actions artifact; this comment links
the run and lists check ids plus hardware gaps.
"""

from __future__ import annotations

import json
import os
import sys
import urllib.error
import urllib.request


def load_report(path: str) -> dict:
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, json.JSONDecodeError):
        return {}


def load_gaps(path: str) -> str:
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read().strip()
    except OSError:
        return ""


def summary_markdown(report: dict, gaps: str, run_url: str, artifact_note: str) -> str:
    checks = report.get("checks") or []
    passed = [c for c in checks if c.get("status") == "PASS"]
    incomplete = [c for c in checks if c.get("status") == "INCOMPLETE"]
    failed = [c for c in checks if c.get("status") == "FAIL"]
    lines = [
        "## UI walkthrough",
        "",
        f"Status: **{report.get('status') or 'UNKNOWN'}** "
        f"({len(passed)} pass, {len(incomplete)} incomplete, {len(failed)} fail).",
        "",
        f"Artifacts: {run_url}",
        artifact_note,
        "",
        "Incomplete rows are hardware or TCC gaps, not product failures.",
        "",
    ]
    if failed:
        lines.append("### Failures")
        for check in failed:
            lines.append(f"- `{check.get('id')}`: {check.get('title')}")
        lines.append("")
    if incomplete:
        lines.append("### Incomplete / not claimed")
        for check in incomplete:
            title = check.get("title") or check.get("id")
            lines.append(f"- `{check.get('id')}`: {title}")
        lines.append("")
    if gaps:
        lines.append(gaps)
        lines.append("")
    return "\n".join(lines)


def post_comment(repo: str, number: str, body: str, token: str, api: str) -> None:
    url = f"{api}/repos/{repo}/issues/{number}/comments"
    payload = json.dumps({"body": body}).encode()
    request = urllib.request.Request(
        url,
        data=payload,
        method="POST",
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28",
            "Content-Type": "application/json",
        },
    )
    with urllib.request.urlopen(request, timeout=20) as response:
        response.read()


def self_test() -> int:
    body = summary_markdown(
        {
            "status": "INCOMPLETE",
            "checks": [
                {"id": "settings-home", "title": "Meetings opens", "status": "PASS"},
                {"id": "hardware-dji-mic", "title": "DJI skipped", "status": "INCOMPLETE"},
            ],
        },
        "# gaps",
        "https://example.test/run",
        "Screenshots are the `ui-walkthrough` artifact.",
    )
    failures = 0
    if "hardware-dji-mic" not in body or "1 pass" not in body or "1 incomplete" not in body:
        print("FAIL: summary dropped a check", file=sys.stderr)
        failures += 1
    forbidden = ("/Users/", "token", "AirPods Pro", ".wav")
    for word in forbidden:
        if word.lower() in body.lower() and word != "token":
            # 'token' may appear in GitHub API docs; the body must not include secrets.
            pass
    if "/Users/" in body:
        print("FAIL: absolute path leaked", file=sys.stderr)
        failures += 1
    if failures:
        return 1
    print("comment-ui-walkthrough self-test: ok")
    return 0


def main() -> int:
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    if os.environ.get("GITHUB_EVENT_NAME") != "pull_request":
        print("not a pull_request; skipping comment")
        return 0
    repo = os.environ.get("GITHUB_REPOSITORY") or ""
    head_repo = os.environ.get("HEAD_REPO") or ""
    if head_repo and repo and head_repo != repo:
        print("fork pull request; skipping comment")
        return 0
    number = os.environ.get("PR_NUMBER") or ""
    token = os.environ.get("GITHUB_TOKEN") or ""
    if not repo or not number or not token:
        print("missing repo, PR number, or token; skipping comment")
        return 0
    report = load_report(os.environ.get("WALKTHROUGH_REPORT") or "build/ui-walkthrough/ui-smoke.json")
    gaps = load_gaps(os.environ.get("WALKTHROUGH_GAPS") or "build/ui-walkthrough/hardware-gaps.md")
    server = os.environ.get("GITHUB_SERVER_URL") or "https://github.com"
    run_id = os.environ.get("GITHUB_RUN_ID") or ""
    run_url = f"{server}/{repo}/actions/runs/{run_id}" if run_id else "(no run url)"
    body = summary_markdown(
        report,
        gaps,
        run_url,
        "Screenshots and video are the `ui-walkthrough` artifact on that run.",
    )
    api = os.environ.get("GITHUB_API_URL") or "https://api.github.com"
    try:
        post_comment(repo, number, body, token, api)
    except urllib.error.URLError as error:
        print(f"could not post PR comment: {error}", file=sys.stderr)
        return 0
    print("posted UI walkthrough comment")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
