#!/bin/bash
# Make SwiftPM and launch smokes work on throwaway Mac VMs (Grok Build and
# GitHub-hosted). No-op on the owner's interactive Mac.
#
# SwiftPM talks to github.com through URLSession, which reads the login
# keychain. Grok Build stores an x-access-token there; the ACL prompt hangs
# a headless resolve and fails with status -128 if denied. Public packages
# do not need that token. Git still uses url.insteadof. Never print the
# item, and never touch the keychain on a real desktop.
#
# Source this from build-deps.sh so GIT_CONFIG_* applies to SwiftPM in the
# same process. Executing it still clears the keychain (that persists).

_transcripted_is_virtual_mac() {
    [ "$(/usr/sbin/sysctl -n hw.model 2>/dev/null || true)" = "VirtualMac2,1" ]
}

_transcripted_is_throwaway_vm() {
    if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
        return 0
    fi
    if [ -f /Library/TranscriptedCI/throwaway-ci-vm ]; then
        return 0
    fi
    if [ -n "${CURSOR_AGENT:-}" ] && _transcripted_is_virtual_mac; then
        return 0
    fi
    return 1
}

_transcripted_clear_github_keychain() {
    local i
    for i in 1 2 3 4 5; do
        perl -e 'alarm 5; exec @ARGV' /usr/bin/security delete-internet-password -s github.com \
            >/dev/null 2>&1 || return 0
    done
}

_transcripted_prepare_macos_ci() {
    if ! _transcripted_is_throwaway_vm; then
        return 0
    fi

    export GIT_TERMINAL_PROMPT=0
    export GIT_ASKPASS=/usr/bin/true
    export GIT_CONFIG_COUNT=1
    export GIT_CONFIG_KEY_0=credential.helper
    export GIT_CONFIG_VALUE_0=

    _transcripted_clear_github_keychain || true
    return 0
}

if [ "${BASH_SOURCE[0]-}" = "$0" ]; then
    set -euo pipefail
    _transcripted_prepare_macos_ci
fi
