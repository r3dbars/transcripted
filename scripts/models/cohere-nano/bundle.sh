#!/bin/bash
# Bundle the pinned arm64 Metal runtime, alongside its redistribution notices.
set -euo pipefail

bundle="$1"
staging="$2"
script_dir="$(cd "$(dirname "$0")" && pwd)"
version="0.6.0"
revision="fcdf11ce393741db1bf7a84c9d3b6d74c6684866"
archive="transcribe-native-$version-macos-arm64-metal.tar.gz"
mkdir -p "$staging"

fetch_pinned() {
    local url="$1" file="$2" digest="$3"
    if [ ! -f "$file" ] || ! printf '%s  %s\n' "$digest" "$file" | shasum -a 256 -c --status; then
        curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 --max-time 180 "$url" -o "$file.part"
        printf '%s  %s\n' "$digest" "$file.part" | shasum -a 256 -c
        mv -f "$file.part" "$file"
    fi
}

fetch_pinned "https://github.com/handy-computer/transcribe.cpp/releases/download/v$version/$archive" \
    "$staging/$archive" fd0449374270bf29e38669dbb503d9ab646b0ee6f04a6fff208f2e76c41bde2a
fetch_pinned "https://raw.githubusercontent.com/handy-computer/transcribe.cpp/$revision/include/transcribe.h" \
    "$staging/transcribe.h" 0805c6208f32446bb9fea011861062c6557ca035c9d939146dd42b0c0a5b7312
fetch_pinned "https://www.apache.org/licenses/LICENSE-2.0.txt" \
    "$staging/APACHE-2.0.txt" cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30

tar -xzf "$staging/$archive" -C "$staging"
runtime="$staging/transcribe-native-macos-arm64-metal"

cp "$runtime"/*.dylib "$bundle/Contents/Helpers/"
xcrun clang -O2 -dynamiclib -arch arm64 -mmacosx-version-min=26.0 \
    -I "$staging" "$script_dir/bridge.c" -L "$runtime" -ltranscribe \
    -Wl,-rpath,@loader_path \
    -o "$bundle/Contents/Helpers/libTranscriptedCohereNano.dylib"

notices="$bundle/Contents/Resources/licenses/cohere-nano"
mkdir -p "$notices"
cp -R "$runtime/licenses/." "$notices/"
cp "$staging/APACHE-2.0.txt" "$notices/"
cat > "$notices/MODEL.txt" <<'NOTICE'
Cohere Labs Cohere Transcribe 2.0 Nano and Cohere Transcribe 2.0 (2B), licensed under Apache-2.0:
https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano
https://huggingface.co/CohereLabs/cohere-transcribe-2.0

Handy Computer converted the original weights to GGUF and quantized them to Q8_0:
https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/tree/e964315c3683c5c767418452ccce0819f455ac11
https://huggingface.co/handy-computer/cohere-transcribe-2.0-gguf/tree/c5ee570b152bafdede71a08da15a10526d889209

Transcripted downloads these weights on demand when the user selects either Cohere
model. The bundled transcribe.cpp v0.6.0 runtime is released under the MIT license:
https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0
NOTICE
