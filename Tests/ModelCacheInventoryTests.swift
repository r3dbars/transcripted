// ModelCacheInventoryTests.swift
// Model cache discovery, completeness validation, Parakeet v2 retirement gate,
// Cohere hard-link accounting, and safe owned-directory cleanup boundaries.

import Foundation

func testModelCacheInventory() {
    runSuite("Voice model — TinyASR is opt-in for both uses and scoped to its pack") {
        let suite = "TinyASRTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        assertEqual(TranscriptionModelPreferences.defaultModel, .parakeetTDTv3)
        func checkParakeet() {
            let route = TranscriptionModelPreferences.preferredModels(userDefaults: defaults)
            assertEqual(route.dictation, .parakeetTDTv3)
            assertEqual(route.meeting, .parakeetTDTv3)
            assertEqual(route.dictation.usesTinyASRPreview, false)
            assertEqual(TranscriptionLanguagePreferences.effectiveLanguageCode(for: route.meeting, userDefaults: defaults), "auto")
        }
        for language in ["en", "auto", "es"] {
            defaults.set(language, forKey: TranscriptionLanguagePreferences.preferenceKey)
            checkParakeet()
        }
        TranscriptionModelPreferences.setPreferredModel(.tinyASR, userDefaults: defaults)
        let selected = TranscriptionModelPreferences.preferredModels(userDefaults: defaults)
        assertEqual(selected.dictation, .tinyASR)
        assertEqual(selected.meeting, .tinyASR)
        assertEqual(selected.dictation.usesTinyASRPreview, true)
        assertEqual(TranscriptionLanguagePreferences.effectiveLanguageCode(for: selected.meeting, userDefaults: defaults), "es")
        var ownership = TranscriptionRecordingModelOwnership()
        func beginTake() -> TranscriptionRecordingModelLease {
            ownership.replace(with: selected.dictation, tinyASRHint: TranscriptionLanguagePreferences.tinyASRHint(userDefaults: defaults)).lease
        }
        let spanish = beginTake()
        defaults.set("it", forKey: TranscriptionLanguagePreferences.preferenceKey)
        assertEqual(spanish.tinyASRHint, "es")
        assertEqual(beginTake().tinyASRHint, "it")
        defaults.set("auto", forKey: TranscriptionLanguagePreferences.preferenceKey)
        let automatic = beginTake()
        defaults.set("es", forKey: TranscriptionLanguagePreferences.preferenceKey)
        assertEqual(automatic.tinyASRHint, nil)
        TranscriptionModelPreferences.setPreferredModel(.parakeetTDTv3, userDefaults: defaults)
        checkParakeet()
        assertEqual(Set(TranscriptionLanguagePreferences.languages(for: .tinyASR).map(\.code)), ["en", "es", "it", "pt"])
        assertEqual(TranscriptionLanguagePreferences.effectiveLanguageCode(for: .tinyASR, preferredLanguageCode: "ru"), "auto")
        assertEqual(TranscriptionLanguagePreferences.effectiveLanguageCode(for: .tinyASR, preferredLanguageCode: "es"), "es")
    }

    runSuite("TinyASR — the pinned downloader checks the gzip signature and digest, and GGUF remains the default") {
        let root = makeCacheTestRoot("TinyASR")
        defer { try? FileManager.default.removeItem(at: root) }
        let asset = PinnedModelAsset(identifier: "fixture", repository: "local", revision: "fixture",
                                     fileName: "pack.gz", expectedBytes: 4,
                                     sha256: "fd72d30440b0bae1b1c6db6c8ad807f238ef3ca613aa7e8d5329e1e8ddf7da72")
        let gzip = PinnedModelStore(asset: asset, rootDirectory: root, modelDirectory: root,
                                    modelFileName: asset.fileName, magic: Data([0x1f, 0x8b, 8]))
        let gguf = PinnedModelStore(asset: asset, rootDirectory: root, modelDirectory: root,
                                    modelFileName: asset.fileName)
        do {
            try Data([0x1f, 0x8b, 8, 0]).write(to: gzip.modelURL)
            let file = try FileHandle(forReadingFrom: gzip.modelURL)
            defer { try? file.close() }
            assertEqual(try? gzip.verify(file), .valid)
            assertEqual(try? gguf.verify(file), .invalid)
            try Data([0x1f, 0x8b, 8, 1]).write(to: gzip.modelURL)
            let changed = try FileHandle(forReadingFrom: gzip.modelURL)
            defer { try? changed.close() }
            assertEqual(try? gzip.verify(changed), .checksumMismatch)
        } catch { assertTrue(false, "Could not prepare pinned download fixture") }
    }

    runSuite("ModelCacheInventory — measures caches without double-counting Whisper or Cohere and keeps diagnostics path-free") {
        let root = makeCacheTestRoot("Snapshot")
        defer { try? FileManager.default.removeItem(at: root) }

        let fluid = root.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let cache = root.appendingPathComponent("cache", isDirectory: true)
        let whisper = cache.appendingPathComponent("whisperkit/models", isDirectory: true)
        let modelsRoot = root.appendingPathComponent("models", isDirectory: true)

        writeCacheFile(fluid.appendingPathComponent("parakeet-tdt-0.6b-v3/model.bin"), bytes: 100)
        writeCacheFile(fluid.appendingPathComponent("parakeet-tdt-0.6b-v3-coreml/model.bin"), bytes: 40)
        writeCacheFile(whisper.appendingPathComponent("argmaxinc/whisperkit-coreml/openai_whisper-large-v3-v20240930_turbo_632MB/model.bin"), bytes: 50)
        writeCacheFile(whisper.appendingPathComponent("argmaxinc/whisperkit-coreml/openai_whisper-large-v3-v20240930_626MB/model.bin"), bytes: 30)
        writeCacheFile(cache.appendingPathComponent("cohere-nano/model.gguf"), bytes: 11)
        writeCacheFile(cache.appendingPathComponent("cohere-transcribe-2b/model.gguf.partial"), bytes: 23)
        writeCacheFile(cache.appendingPathComponent("tinyasr/pack.gz"), bytes: 17)
        writeCacheFile(cache.appendingPathComponent("other/state.bin"), bytes: 7)
        writeCacheFile(ModelCacheInventory.writingModelsDirectory(in: modelsRoot).appendingPathComponent("old.gguf"), bytes: 19)

        let snapshot = ModelCacheInventory.snapshot(
            fluidAudioModelsDirectory: fluid,
            transcriptedCacheDirectory: cache,
            whisperModelsDirectory: whisper,
            meetingTitlesModelsDirectory: ModelCacheInventory.meetingTitlesModelsDirectory(in: modelsRoot),
            writingModelsDirectory: ModelCacheInventory.writingModelsDirectory(in: modelsRoot),
            agentSearchModelsDirectory: ModelCacheInventory.agentSearchModelsDirectory(in: modelsRoot)
        )

        assertEqual(snapshot.fluidAudioModelsBytes, 140)
        assertEqual(snapshot.staleFluidAudioModelBytes, 40)
        assertEqual(snapshot.whisperModelsBytes, 80)
        assertEqual(snapshot.staleWhisperModelBytes, 30)
        assertEqual(snapshot.cohereBytes(for: .nano), 11)
        assertEqual(snapshot.cohereBytes(for: .transcribe2B), 23)
        assertEqual(snapshot.appCacheOnlyBytes, 7, "app cache excludes Whisper and Cohere downloads")
        assertEqual(snapshot.writingModelBytes, 19)
        assertEqual(snapshot.tinyASRBytes, 17)
        assertEqual(try? ModelCacheInventory.removeTinyASR(cache: cache).removedBytes, 17)
        assertEqual(snapshot.totalKnownBytes, 297, "every byte is counted once")

        assertEqual(snapshot.reclaimableCohereVariants(selected: [.nano]), [.transcribe2B])
        assertEqual(snapshot.cohereStorageLine(for: .nano, selected: [.nano])?.hasSuffix(", in use"), true)
        assertEqual(snapshot.cohereStorageLine(for: .transcribe2B, selected: [.nano])?.hasSuffix(", can go"), true)
        assertEqual(
            snapshot.reclaimableBytes(includeWhisper: false, includeCohere: [.transcribe2B]),
            40 + 30 + 19 + 23
        )

        // Hard link to an installed model must not double-count or double-credit bytes freed.
        let nanoModel = cache.appendingPathComponent("cohere-nano/model.gguf")
        let nanoLink = cache.appendingPathComponent("cohere-nano/.load-link")
        try? FileManager.default.linkItem(at: nanoModel, to: nanoLink)
        let freed = ModelCacheInventory.bytesFreed(in: cache.appendingPathComponent("cohere-nano")) {
            try? FileManager.default.removeItem(at: nanoModel)
            try? FileManager.default.removeItem(at: nanoLink)
        }
        assertEqual(freed, 11, "removing a model and its hard link frees its size once")

        let fields = snapshot.diagnosticsFields
        assertEqual(fields["known_stale_model_count"], "1")
        assertEqual(fields["known_stale_models"], "parakeet-tdt-0.6b-v3-coreml")
        assertFalse(fields.values.contains { $0.contains("/Users/") || $0.contains("/var/") }, "diagnostics must omit raw paths")
    }

    runSuite("ModelCacheInventory — validates active Parakeet completeness and rejects symlinked model dirs") {
        let root = makeCacheTestRoot("Complete")
        defer { try? FileManager.default.removeItem(at: root) }

        let fluid = root.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let active = fluid.appendingPathComponent(ParakeetModelVariant.v3.directoryName, isDirectory: true)
        for name in ParakeetModelVariant.v3.requiredModelDirectoryNames {
            writeCacheFile(active.appendingPathComponent("\(name)/coremldata.bin"), bytes: 8)
        }
        for name in ParakeetModelVariant.v3.requiredFileNames {
            writeCacheFile(active.appendingPathComponent(name), bytes: 4)
        }

        assertEqual(
            ModelCacheInventory.activeParakeetModelDirectory(variant: .v3, fluidAudioModelsDirectory: fluid)?.path,
            active.standardizedFileURL.path,
            "complete Parakeet v3 cache should resolve"
        )

        let decoder = active.appendingPathComponent("Decoder.mlmodelc")
        try? FileManager.default.removeItem(at: decoder)
        try? FileManager.default.createSymbolicLink(at: decoder, withDestinationURL: active.appendingPathComponent("Encoder.mlmodelc"))
        assertNil(
            ModelCacheInventory.activeParakeetModelDirectory(variant: .v3, fluidAudioModelsDirectory: fluid),
            "symlinked compiled model directory must fail completeness"
        )
    }

    runSuite("ModelCacheInventory — Parakeet v2 stays untouched unless migrated, and cleanup respects FluidAudio boundaries") {
        let root = makeCacheTestRoot("V2Gate")
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "ModelCacheInventoryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let v3 = root.appendingPathComponent("parakeet-tdt-0.6b-v3/Encoder.mlmodelc/data.bin")
        let v2 = root.appendingPathComponent("parakeet-tdt-0.6b-v2/model.bin")
        let nemotron = root.appendingPathComponent("Nemotron-3.5-ASR-Streaming-Multilingual-0.6b-CoreML/model.bin")
        let unknown = root.appendingPathComponent("third-party-model/model.bin")
        writeCacheFile(v3, bytes: 11)
        writeCacheFile(v2, bytes: 13)
        writeCacheFile(nemotron, bytes: 29)
        writeCacheFile(unknown, bytes: 19)

        let beforeMigration = try? ModelCacheInventory.removeKnownStaleFluidAudioModels(
            fluidAudioModelsDirectory: root,
            userDefaults: defaults
        )
        assertEqual(beforeMigration?.removedBytes, 29, "only retired Nemotron is removed before v2 migration")
        assertEqual(beforeMigration?.removedNames, ["Nemotron-3.5-ASR-Streaming-Multilingual-0.6b-CoreML"])
        assertTrue(FileManager.default.fileExists(atPath: v2.path), "shared FluidAudio v2 cache stays untouched before migration")
        assertTrue(FileManager.default.fileExists(atPath: v3.path), "active Parakeet v3 stays")
        assertTrue(FileManager.default.fileExists(atPath: unknown.path), "unknown model directory stays")

        defaults.set("parakeet-tdt-v2", forKey: "transcription-model-preference")
        assertEqual(TranscriptionModelPreferences.preferredModel(userDefaults: defaults), .parakeetTDTv3)
        let afterMigration = try? ModelCacheInventory.removeKnownStaleFluidAudioModels(
            fluidAudioModelsDirectory: root,
            userDefaults: defaults
        )
        assertEqual(afterMigration?.removedBytes, 13, "migrated user reclaims retired Parakeet v2")
        assertFalse(FileManager.default.fileExists(atPath: v2.path))
        assertTrue(FileManager.default.fileExists(atPath: unknown.path))
    }

    runSuite("ModelCacheInventory — cleanup preserves active Whisper Turbo, removes owned caches, and refuses outside or symlinked paths") {
        let root = makeCacheTestRoot("Boundaries")
        defer { try? FileManager.default.removeItem(at: root) }

        let fluid = root.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let cache = root.appendingPathComponent("cache", isDirectory: true)
        let whisperModels = cache.appendingPathComponent("whisperkit/models", isDirectory: true)
        let whisperSibling = cache.appendingPathComponent("whisperkit/state.json")
        let modelsRoot = root.appendingPathComponent("models", isDirectory: true)
        let writingModel = ModelCacheInventory.writingModelsDirectory(in: modelsRoot).appendingPathComponent("legacy.gguf")
        let activeTurbo = whisperModels.appendingPathComponent("argmaxinc/whisperkit-coreml/openai_whisper-large-v3-v20240930_turbo_632MB/model.bin")
        let retiredV3 = whisperModels.appendingPathComponent("argmaxinc/whisperkit-coreml/openai_whisper-large-v3-v20240930_626MB/model.bin")
        let retiredManifest = whisperModels.appendingPathComponent(".transcripted/whisper-large-v3-v20240930_626MB.json")
        let staleFluid = fluid.appendingPathComponent("parakeet-tdt-0.6b-v3-coreml/data.bin")

        writeCacheFile(staleFluid, bytes: 17)
        writeCacheFile(activeTurbo, bytes: 23)
        writeCacheFile(retiredV3, bytes: 31)
        writeCacheFile(retiredManifest, bytes: 5)
        writeCacheFile(whisperSibling, bytes: 9)
        writeCacheFile(writingModel, bytes: 15)

        let selective = try? ModelCacheInventory.removeReclaimableCaches(
            includeWhisper: false,
            fluidAudioModelsDirectory: fluid,
            transcriptedCacheDirectory: cache,
            whisperModelsDirectory: whisperModels,
            modelsRootDirectory: modelsRoot
        )
        assertEqual(selective?.removedBytes, 17 + 31 + 5 + 15)
        assertTrue(FileManager.default.fileExists(atPath: activeTurbo.path), "active Whisper Turbo stays when includeWhisper is false")
        assertFalse(FileManager.default.fileExists(atPath: retiredV3.path), "retired Whisper Large V3 is reclaimed")
        assertFalse(FileManager.default.fileExists(atPath: writingModel.path), "leftover writing models are reclaimed")
        assertTrue(FileManager.default.fileExists(atPath: whisperSibling.path), "sibling non-model cache files stay")

        // Non-Whisper path is refused.
        let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
        let outsideFile = outsideDir.appendingPathComponent("keep.txt")
        writeCacheFile(outsideFile, bytes: 12)
        let refusedOutside = try? ModelCacheInventory.removeWhisperModels(
            transcriptedCacheDirectory: cache,
            whisperModelsDirectory: outsideDir
        )
        assertEqual(refusedOutside, .empty, "non-Whisper directory must never be deleted")
        assertTrue(FileManager.default.fileExists(atPath: outsideFile.path))

        // Symlinked whisperkit/models escaping cache is refused.
        let escapeCache = root.appendingPathComponent("escape-cache", isDirectory: true)
        let escapeModels = escapeCache.appendingPathComponent("whisperkit/models", isDirectory: true)
        try? FileManager.default.createDirectory(at: escapeModels.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(at: escapeModels, withDestinationURL: outsideDir)
        let refusedEscape = try? ModelCacheInventory.removeWhisperModels(
            transcriptedCacheDirectory: escapeCache,
            whisperModelsDirectory: escapeModels
        )
        assertEqual(refusedEscape, .empty, "symlinked Whisper models dir must never be deleted")
        assertTrue(FileManager.default.fileExists(atPath: outsideFile.path))

        // Symlinked writing models folder is refused.
        let linkedModelsRoot = root.appendingPathComponent("linked-models", isDirectory: true)
        try? FileManager.default.createDirectory(at: linkedModelsRoot, withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(
            at: ModelCacheInventory.writingModelsDirectory(in: linkedModelsRoot),
            withDestinationURL: outsideDir
        )
        let refusedWriting = try? ModelCacheInventory.removeWritingModels(modelsRootDirectory: linkedModelsRoot)
        assertEqual(refusedWriting, .empty, "symlinked writing models folder must never be deleted")
        assertTrue(FileManager.default.fileExists(atPath: outsideFile.path))
    }
}

private func makeCacheTestRoot(_ label: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("ModelCacheInventoryTests-\(label)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeCacheFile(_ url: URL, bytes: Int) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 1, count: bytes))
}
