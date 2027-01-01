#!/usr/bin/env python3
"""Reject app-launch smokes that could use the owner's macOS preferences.

Allowed: a separate OS account from the console user, a verified hosted CI
runner, a CI job inside the owner's Mac runner's throwaway VM
(scripts/ci/mac-runner.sh), or a Grok Build throwaway VM. The Mac runner and
Grok Build install both write a root-owned marker during setup. Those VMs are
deleted after the job or agent, so their desktop user's preferences are their
own.

HOME and CFFIXED_USER_HOME are insufficient: CFPreferences may still resolve
UserDefaults.standard through the real account's cfprefsd session.
"""

from __future__ import annotations

import os
import pwd
import subprocess
import sys

CI_VM_MARKER = "/Library/TranscriptedCI/throwaway-ci-vm"
CI_VM_RUNNER_PREFIX = "transcripted-mac-"
GROK_BUILD_RUNNER_PREFIX = "grok-build-"
GROK_BUILD_HARDWARE = "VirtualMac2,1"


def allowed(
    *,
    uid: int,
    euid: int,
    console_uid: int | None,
    ci: bool,
    github_actions: bool,
    github_hosted: bool,
    hosted_runner_account: bool,
    throwaway_ci_vm: bool = False,
    grok_build_ci_vm: bool = False,
) -> bool:
    if uid == 0 or euid != uid or console_uid is None:
        return False
    if ci and github_actions and github_hosted and hosted_runner_account:
        return True
    if ci and github_actions and throwaway_ci_vm:
        return True
    if grok_build_ci_vm:
        return True
    return console_uid != 0 and uid != console_uid


def root_only(path: str) -> bool:
    """Owned by root and writable by nobody else, for the path and its folders."""
    current = path
    while current and current != "/":
        try:
            info = os.lstat(current)
        except OSError:
            return False
        if info.st_uid != 0 or info.st_mode & 0o022:
            return False
        current = os.path.dirname(current)
    return True


def marker_ok() -> bool:
    return os.path.isfile(CI_VM_MARKER) and root_only(CI_VM_MARKER)


def hardware_model() -> str:
    try:
        return subprocess.check_output(
            ["/usr/sbin/sysctl", "-n", "hw.model"],
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
    except (OSError, subprocess.CalledProcessError):
        return ""


def in_throwaway_ci_vm() -> bool:
    return (
        os.environ.get("RUNNER_ENVIRONMENT") == "self-hosted"
        and os.environ.get("RUNNER_NAME", "").startswith(CI_VM_RUNNER_PREFIX)
        and marker_ok()
    )


def in_grok_build_ci_vm() -> bool:
    """Grok Build Mac VM: root-owned marker plus GitHub runner or Cloud Agent."""
    if not marker_ok():
        return False
    runner_name = os.environ.get("RUNNER_NAME", "")
    if (
        os.environ.get("GITHUB_ACTIONS") == "true"
        and os.environ.get("RUNNER_ENVIRONMENT") == "self-hosted"
        and runner_name.startswith(GROK_BUILD_RUNNER_PREFIX)
    ):
        return True
    if os.environ.get("CURSOR_AGENT") and hardware_model() == GROK_BUILD_HARDWARE:
        return True
    return False


def current_state() -> dict[str, object]:
    try:
        console_uid = os.stat("/dev/console").st_uid
    except OSError:
        console_uid = None
    try:
        account = pwd.getpwuid(os.getuid())
        hosted_runner_account = account.pw_name == "runner" and account.pw_dir == "/Users/runner"
    except KeyError:
        hosted_runner_account = False
    return {
        "uid": os.getuid(),
        "euid": os.geteuid(),
        "console_uid": console_uid,
        "ci": os.environ.get("CI") == "true",
        "github_actions": os.environ.get("GITHUB_ACTIONS") == "true",
        "github_hosted": os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted",
        "hosted_runner_account": hosted_runner_account,
        "throwaway_ci_vm": in_throwaway_ci_vm(),
        "grok_build_ci_vm": in_grok_build_ci_vm(),
    }


def self_test() -> int:
    base = dict(
        uid=501,
        euid=501,
        console_uid=501,
        ci=False,
        github_actions=False,
        github_hosted=False,
        hosted_runner_account=False,
        throwaway_ci_vm=False,
        grok_build_ci_vm=False,
    )
    cases = [
        (False, {}),
        (False, dict(uid=0)),
        (False, dict(euid=502)),
        (False, dict(console_uid=None)),
        (True, dict(ci=True, github_actions=True, github_hosted=True, hosted_runner_account=True)),
        (False, dict(ci=True, github_actions=True, github_hosted=True)),
        (True, dict(ci=True, github_actions=True, throwaway_ci_vm=True)),
        (False, dict(throwaway_ci_vm=True)),
        (False, dict(ci=True, throwaway_ci_vm=True)),
        (True, dict(grok_build_ci_vm=True)),
        (True, dict(ci=False, github_actions=False, grok_build_ci_vm=True)),
        (True, dict(uid=502, euid=502, console_uid=501)),
        (False, dict(uid=501, console_uid=0)),
    ]
    failures = 0
    for want, overrides in cases:
        args = {**base, **overrides}
        got = allowed(**args)
        if got != want:
            print(f"FAIL: {overrides} -> {got}, want {want}", file=sys.stderr)
            failures += 1
    if failures:
        print(f"native-smoke-isolation self-test: {failures} failure(s)", file=sys.stderr)
        return 1
    print("native-smoke-isolation self-test: ok")
    return 0


def main() -> int:
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    if allowed(**current_state()):
        return 0
    print(
        "Native Transcripted smoke blocked: this macOS account may share "
        "the owner's UserDefaults and TCC state. Run in a separate OS account "
        "or a verified hosted CI runner. HOME overrides do not isolate preferences.",
        file=sys.stderr,
    )
    return 3


if __name__ == "__main__":
    raise SystemExit(main())
