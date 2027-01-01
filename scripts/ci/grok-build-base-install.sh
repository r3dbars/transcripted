#!/bin/bash
# Grok Build environment baseInstall: pin Rust and mark this throwaway VM so
# launch smokes may run. Safe to re-run. Does not install Xcode (the
# environment pin does that) and does not touch the owner's desktop.
set -euo pipefail

cd /tmp

export PATH="${HOME:-/Users/lume}/.cargo/bin:/opt/homebrew/opt/rustup/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

if command -v rustup >/dev/null 2>&1; then
    rustup toolchain install 1.99.0 --profile minimal --no-self-update
else
    echo "grok-build-base-install: rustup is missing" >&2
    exit 1
fi

if [ "$(/usr/sbin/sysctl -n hw.model 2>/dev/null || true)" != "VirtualMac2,1" ]; then
    echo "grok-build-base-install: refusing to write the CI marker on $(/usr/sbin/sysctl -n hw.model 2>/dev/null || echo unknown)" >&2
    exit 1
fi

if [ -f /Library/TranscriptedCI/throwaway-ci-vm ]; then
    owner="$(stat -f %u /Library/TranscriptedCI/throwaway-ci-vm 2>/dev/null || echo)"
    if [ "$owner" = 0 ]; then
        exit 0
    fi
fi

MARKER_SRC="$(mktemp /tmp/throwaway-ci-vm.XXXXXX)"
printf 'grok-build-macos\n' > "$MARKER_SRC"
if ! sudo -n mkdir -p /Library/TranscriptedCI; then
    echo "grok-build-base-install: passwordless sudo is required to write /Library/TranscriptedCI/throwaway-ci-vm" >&2
    rm -f "$MARKER_SRC"
    exit 1
fi
sudo -n install -o root -g wheel -m 755 -d /Library/TranscriptedCI
sudo -n install -o root -g wheel -m 644 "$MARKER_SRC" /Library/TranscriptedCI/throwaway-ci-vm
rm -f "$MARKER_SRC"
