# llama-server provenance

The app's inference helper (`Contents/Helpers/llama-server`) serves Meeting Titles and agent search. Since 2026-11-29 it is an owned build of llama.cpp `b11452` with one patch and no web UI; the section "Owned build for agent search: b11452" below has its recipe and checks.

- **Where build-deps gets it:** `build-deps.sh` fetches the asset `llama-server-b11452-park-arm64` from the r3dbars/tilde v0.1.0-beta.1 release (asset SHA-256 `281d6438065699bda4a5a86f8df044fdcb98023e19caff93af16715d70c60930`, ad-hoc signed). It sits on that release, next to the zip the earlier pin came from, because a new release in this repo would trigger the MCP registry workflow and become the update feed's "latest".
- **How it's pinned:** by the asset's hash and by its code bytes with the signature removed, SHA-256 `f49f671709a9a5567870a6848873510ab25f71bd5cd21f93d5daf4c04b062ada`.
- **Signing:** the build re-signs it with Transcripted's identity.

## Earlier helper: Tilde 0.1.0 beta 1's (through 2026-11-29)

Until the move, the helper was the one Tilde 0.1.0 beta 1 shipped, lifted out of `Tilde.zip` on the same release (zip SHA-256 `12b7f14ae31abea7d5cecf236d2e4de3b0facad89fa580877dec391336b26a50`) and pinned by its code bytes with the signature removed, SHA-256 `3f6895ab8d077b02803761fb8cc254073d2c7b4006fbacbef4c844879333fffc`. The rest of this section, and the two after it, are about that helper.

### Verified from source (2026-09-25)

The pinned bytes were rebuilt independently and matched exactly, twice, from fresh clones:

- **Source:** `ggml-org/llama.cpp` at `2115b73d8ebdbd659075cce66c609506863bc826` (2026-08-22, "model : support DSpark for bailingmoe3 (#27508)"). A shallow clone without tags gives `version: 0.2.0-dev (build 1, commit 2115b73)`.
- **Toolchain:** Command Line Tools 26.6 (AppleClang 21.0.0.21000101, ld-1267, macOS SDK 26.5). Xcode 27 produces different bytes.
- **Configure:** `cmake -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DLLAMA_OPENSSL=OFF -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0`, with `-ffile-prefix-map` mapping the source path onto Tilde's original temporary build path (235 absolute paths are embedded).
- **Build:** `cmake --build build --target llama-server`, then `strip -S -x`.
- **Web UI:** the embedded web UI assets (70 gzipped files) came from Hugging Face's `ggml-org/llama-ui` "latest" at build time (built 2026-08-24). They aren't pinned by the llama.cpp commit. Confirmed 2026-11-12 as release b10612 (llama.cpp commit `7584430716ee229751771ed0d6bbcb780d105eeb`): every one of the 70 assets in the pinned helper decompresses to a file whose SHA-256 matches the same file in `https://huggingface.co/buckets/ggml-org/llama-ui/resolve/b10612/dist.tar.gz` (archive SHA-256 `3f7a482b86620b5dfbaf3432927bd357e679440237d3d83c27c07423cecf1f6d`).
- **Hash comparison:** `codesign --remove-signature` leaves `__LINKEDIT` sized for the removed signature. To compare, ad-hoc sign with `--digest-algorithm=sha1,sha256`, then remove the signature again. That yields `3f6895ab…`.

Conclusion: the shipped helper is upstream llama.cpp `2115b73` plus that web UI snapshot, and nothing else.

### Notices (what that helper had to ship with)

`THIRD_PARTY_LICENSES.md` carried the notices for that helper; it now lists the b11452 build's. At `2115b73`, llama-server is built from llama.cpp's own code plus the vendored nlohmann/json, cpp-httplib, xxHash, rotate-bits, subprocess.h, stb_image, miniaudio and base64 sources, Mozilla's llamafile `sgemm`, and YaRN-derived rotary code (see that section's table for the files and licenses). Upstream's `licenses/` directory holds only `LICENSE-jsonhpp`; the other texts sit next to their code, for example `vendor/cpp-httplib/LICENSE` and `vendor/hash/xxhash/LICENSE`.

Open gap: the embedded web UI is minified JavaScript from the npm dependencies of `tools/ui` (about 1,200 packages in its lockfile, build tooling included), and the shipped bytes carry no notices for them. `THIRD_PARTY_LICENSES.md` marks this as a gap. An owned build (below) without the embedded UI would close it, but `LLAMA_BUILD_UI=OFF` alone may not be enough: at `2115b73`, llama.cpp's UI provisioning script (`ui-assets.cmake`) still downloads the prebuilt UI when `LLAMA_USE_PREBUILT_UI` stays ON, so set both to OFF and check the resulting binary for embedded assets. If the helper moves to a new llama.cpp commit or a new UI snapshot, redo the vendored-component list from `vendor/CMakeLists.txt`, `common/CMakeLists.txt` and `tools/mtmd/CMakeLists.txt` at that commit.

Reproduced again on 2026-10-03 (CLT 26.6, CMake 4.4.3 from PyPI, `npm` kept off `PATH` so the UI comes from Hugging Face, `HF_UI_VERSION=b10612`, `DEVELOPER_DIR=/Library/Developer/CommandLineTools`, `-ffile-prefix-map=<src>=/var/folders/rm/99g7pxgn6d72plzypdcy18j40000gn/T/tilde-llama-static.ZlYSXG/llama.cpp` in the C, C++, ObjC and ASM flags). The normalized hash came out `3f6895ab…` again.

## Owned build: parked residency heartbeat (verified on `2115b73`, never shipped)

Upstream's Metal backend keeps a heartbeat thread that wakes every 5 ms for the life of the process, including after the 180 s keep-alive window has lapsed and it has nothing to do. On the idle helper that's about 145 interrupt wakeups a second, the biggest idle energy item in Transcripted's process tree.

[`llama-server-patches/ggml-metal-rsets-park.patch`](llama-server-patches/ggml-metal-rsets-park.patch) changes only `ggml/src/ggml-metal/ggml-metal-device.m`:

- When the window has lapsed (`d_loop <= 0`), the heartbeat blocks on a dispatch semaphore instead of sleeping 5 ms and checking again.
- `ggml_metal_device_rsets_keep_alive` signals it only on the idle-to-armed edge.
- `ggml_metal_rsets_free` signals it after setting `d_stop`. That signal is required: without it, a parked heartbeat never returns and shutdown hangs.

While armed, the cadence, the `requestResidency` calls and the window length are unchanged, so memory stays wired exactly as long as before. No env var changes (`GGML_METAL_NO_RESIDENCY` stays unset).

Built from `2115b73` plus that patch with the same recipe as above (2026-10-03). Results against the reproduced upstream binary, Qwen 3.5 9B, the host's launch arguments:

- **Code:** only `_ggml_metal_rsets_init` (with its block), `_ggml_metal_rsets_free` and `_ggml_metal_device_rsets_keep_alive` differ; everything else is address shifts.
- **Output:** 7 of 7 greedy `/completion` requests identical (`content`, `tokens`, `prompt_n`, `cache_n`), including a cached-restore pair (`cache_n` 177).
- **Idle wakeups after the window lapses:** 164/s upstream, 1.3/s patched. `sample` shows the heartbeat in `semaphore_wait_trap`; upstream sits in `usleep`.
- **Re-arm:** after one more request the patched heartbeat runs again (about 163 wakeups/s, same as upstream while armed).
- **Shutdown:** SIGTERM exits with status 0 within 1 s, both inside the armed window and after it lapsed, for both binaries.

The host's launch arguments include a RAM-tiered `--cache-ram` (no flag at 64 GiB and up, so the build's 8 GiB default; 4096 MiB at 32 GiB and up; 1024 MiB below). Small Macs avoid swap; big Macs keep today's revisit speed (a cache hit restores in 0.08-0.6 s where a re-prefill takes about 1.2 s).

Pins that build would have had (ad-hoc signed with `--digest-algorithm=sha1,sha256`, so `codesign --remove-signature` in `build-deps.sh` works on it unchanged):

- Ad-hoc signed asset: `dc5e138a9c7a0ea949084e16e92cd1c13da549d5f4f176358a8202428531f0cf`
- Signature removed (the `LLAMA_SERVER_UNSIGNED_SHA256` value): `5ad7c05f1eb4529e48539afae09085fb156ada9beb2cc0d034953c240d90f255`

This build was never hosted: the b11452 build below carries the same patch and is the one that shipped. The patch should also go upstream; master still polls.

## Owned build for agent search: b11452 (the pinned helper since 2026-11-29)

Agent search's embedding model, EmbeddingGemma 2, needs a newer llama.cpp. The pinned `2115b73` stops at `unknown model architecture: 'gemma-embedding2'`. Support landed in llama.cpp PR 30054 on 2026-10-06.

- **Source:** `ggml-org/llama.cpp` tag `b11452`, commit `4fbc76dec51d0add466f0210855c0596589b60d4` (2026-10-06, "model: support embeddinggemma2 (text+vision+audio) (#30054)"). It's the PR's own merge commit and the oldest tag that loads the model. Clone with full history (`--filter=blob:none` is fine). The build number in the binary comes from `git rev-list --count HEAD`, so a shallow clone gives other bytes. `--version` reads `0.6.0-dev (build 11452, commit 4fbc76dec)`.
- **Patch:** [`ggml-metal-rsets-park.patch`](llama-server-patches/ggml-metal-rsets-park.patch) applies to this commit unchanged (`git apply`, all six hunks at offsets of 383-422 lines). No rebase needed. The heartbeat code it touches is the same as at `2115b73`. Upstream has since added `GGML_METAL_RESIDENCY_KEEP_ALIVE_S` (the window length, 180 s by default); leave it unset.
- **Toolchain:** Command Line Tools 26.6 (AppleClang 21.0.0.21000101, ld-1267, macOS SDK 26.5), CMake 4.4.4, `DEVELOPER_DIR=/Library/Developer/CommandLineTools`.
- **Configure:** `cmake -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DLLAMA_OPENSSL=OFF -DLLAMA_BUILD_UI=OFF -DLLAMA_USE_PREBUILT_UI=OFF -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0`, with `-ffile-prefix-map=<src>=/llama.cpp` in the C, C++, ObjC and ASM flags.
- **Build:** `cmake --build build --target llama-server`, then `strip -S -x`, then `codesign -s - -f -i llama-server --digest-algorithm=sha1,sha256`. The `-i` keeps the signed hash the same whatever the file is called.
- **Reproducible:** two source trees at different paths gave the same stripped bytes. All 247 embedded source paths start with `/llama.cpp`; no local path is left in the binary.
- **No web UI:** configure prints `UI: embedded 0 assets`, the generated asset table is empty, and `GET /` returns 404. The source tree must not have a `tools/ui/dist/` folder: `ui-assets.cmake` embeds whatever is there as stale assets. With no UI, the npm notice gap above goes away.
- **Size:** 15,349,440 bytes signed, 15,300,472 with the signature removed. The `2115b73` helper is 13.7 MB with its UI; the new code outweighs the UI it drops.

Pins:

- Ad-hoc signed asset: `281d6438065699bda4a5a86f8df044fdcb98023e19caff93af16715d70c60930`
- Signature removed (the `LLAMA_SERVER_UNSIGNED_SHA256` value): `f49f671709a9a5567870a6848873510ab25f71bd5cd21f93d5daf4c04b062ada`

Checked on 2026-11-28 (M5 Max, 128 GB, other builds running on the same Mac, so speeds are rough):

- **Embeddings:** loads `embeddinggemma-2-Q8_0.gguf` (SHA-256 `2188ac1d…`) from `/dev/fd/0` with `--embedding -c 2048 -ub 512 -np 1`. `/v1/embeddings` returns 768 finite values of length 1.0. Two paraphrase pairs score 0.807 and 0.814; the unrelated pairs score 0.618 and 0.581. A warm single query takes about 5 ms; 32 short documents take about 0.37 s. Ready in 0.75-0.9 s, with an occasional 4 s first launch on either build. RSS about 500-630 MB, footprint about 110 MB. A request without the key gets 401.
- **Meeting Titles:** the app's own launch arguments (`-m /dev/fd/0 --host 127.0.0.1 --port N -c 40960 -np 1 -ngl 99 -fa on --jinja --no-webui`, key in `LLAMA_API_KEY`) and request bodies, Gemma 4 E2B Q4_K_M, four fictional transcripts (120 to 4,319 tokens), three passes each, five launches per build, against the `2115b73` helper. Every flag is still accepted. `--no-webui` is a deprecated alias of `--no-ui` in both builds. `/tokenize` counts, prompt and completion token counts and all 120 replies are byte-identical across both builds. `scripts/dev/meeting-titles-live-check.sh` gives the same title, line and summary with both. Speed is about the same: median decode 150 vs 155 tokens/s, short replies 0.70 vs 0.67 s, the long one 1.78 vs 1.75 s. RSS 3.58 GB vs 3.54 GB. Ready time swung from 0.8 to 9 s on both builds as the 3.1 GB model fell in and out of the page cache.
- **Shutdown:** SIGTERM exits with status 0 in under 0.13 s, inside the window and after it lapsed, for both patched and unpatched builds.
- **Idle wakeups,** embedding flags, one request, then 320 s idle: 142/s unpatched, 1.3/s patched (two patched processes, same number). While armed, both run at about 142/s. One more request re-arms the patched heartbeat (141/s) and embeds normally. At 195 s both builds were still armed: each heartbeat loop takes about 7 ms, not 5, so the 180 s window lasts about 250 s of wall time. Measure past that.

The build was also run end to end by the MCP helper on 2026-11-28, with the helper's own launch arguments (`EmbeddingServerFlags` in `Tools/TranscriptedMCP/Sources/TranscriptedMCP/EmbeddingConfiguration.swift`: `-m /dev/fd/0 --embedding --host 127.0.0.1 --port N -c 2048 -b 512 -ub 512 -np 4 -ngl 99 --no-webui --no-slots -lv 1`, key in `LLAMA_API_KEY`). It loaded the model, indexed a library of about 6,100 passages in about 41 s, and answered three question sets. At `-lv 1` this build wrote nothing to stderr during those runs.

Moved on 2026-11-29: the ad-hoc signed binary went up as the release asset named at the top, and it was downloaded back and hashed (`281d6438…`). `build-deps.sh` fetches it and checks both SHAs, and `THIRD_PARTY_LICENSES.md`, the llama-server row in `docs/writing-port-ledger.md` and decision 9 in `docs/writing-plan.md` say so. `build-deps.sh` is a deps stamp input, so every worktree rebuilds its deps after that change.

## Recommendation

Don't build from source in `build-deps.sh`. It would break on the next Command Line Tools update, on any machine without CLT 26.6, and whenever the web UI source can't be pinned. Ship prebuilt bytes instead: the owned b11452 build above. Any later owned build should also use `LLAMA_BUILD_UI=OFF` and `LLAMA_USE_PREBUILT_UI=OFF` (the host passes `--no-webui`; see "Notices" above for why both) and pin its own hash of the stripped output.
