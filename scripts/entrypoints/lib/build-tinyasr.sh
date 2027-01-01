#!/bin/bash
# Both app builds link this archive into the arm64 executable before signing.
set -euo pipefail

version=1.99.0
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:$PATH"
if ! command -v rustup >/dev/null; then
    if [ "${CI:-}" = true ]; then
        # Hosted and throwaway Macs may have no Rust installation.
        installer="$(mktemp -d)/rustup-init"
        trap 'rm -f "$installer"; rmdir "$(dirname "$installer")"' EXIT
        curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 \
            https://static.rust-lang.org/rustup/archive/1.28.2/aarch64-apple-darwin/rustup-init -o "$installer"
        echo "20ef5516c31b1ac2290084199ba77dbbcaa1406c45c1d978ca68558ef5964ef5  $installer" | shasum -a 256 -c -
        chmod +x "$installer"
        "$installer" -y --no-modify-path --profile minimal --default-toolchain none
    fi
fi
if command -v rustup >/dev/null; then
    rustup toolchain install "$version" --profile minimal --no-self-update
fi
if ! command -v rustup >/dev/null || ! rustup run "$version" cargo --version >/dev/null; then
    echo "TinyASR requires rustup and Rust $version. Run rustup toolchain install $version --profile minimal." >&2
    exit 1
fi
MACOSX_DEPLOYMENT_TARGET=26.0 rustup run "$version" cargo build \
    --manifest-path Vendor/TinyASR/Cargo.toml --target-dir build/tinyasr \
    --target aarch64-apple-darwin --release --offline --locked --features c-api
