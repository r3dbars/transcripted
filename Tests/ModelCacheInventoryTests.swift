import Foundation

func testModelCacheInventory() {
    runSuite("Retired Parakeet v2 caches stay untouched unless Transcripted migrated from Parakeet v2") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheV2Retired-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "ModelCacheV2GateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let v3 = root.appendingPathComponent(ParakeetModelVariant.v3.directoryName)
        for name in ParakeetModelVariant.v3.requiredModelDirectoryNames {
            writeTestFile(v3.appendingPathComponent("\(name)/coremldata.bin"), bytes: 1)
        }
        for name in ParakeetModelVariant.v3.requiredFileNames {
            writeTestFile(v3.appendingPathComponent(name), bytes: 1)
        }
        let v2 = root.appendingPathComponent("parakeet-tdt-0.6b-v2")
        let v2Legacy = root.appendingPathComponent("parakeet-tdt-0.6b-v2-coreml")
        writeTestFile(v2.appendingPathComponent("model.bin"), bytes: 13)
        writeTestFile(v2Legacy.appendingPathComponent("model.bin"), bytes: 19)

        // Without migration from parakeet-tdt-v2, shared FluidAudio V2 caches must NOT be flagged or deleted.
        let unmigratedSnapshot = ModelCacheInventory.snapshot(
            fluidAudioModelsDirectory: root,
            userDefaults: defaults
        )
        assertEqual(unmigratedSnapshot.staleFluidAudioModelBytes, 0, "shared Parakeet v2 caches must not count as stale when Transcripted did not migrate from v2")
        assertEqual(unmigratedSnapshot.staleFluidAudioModelNames, [])

        let unmigratedResult = try? ModelCacheInventory.removeKnownStaleFluidAudioModels(
            fluidAudioModelsDirectory: root,
            userDefaults: defaults
        )
        assertEqual(unmigratedResult?.removedBytes, 0)
        assertEqual(unmigratedResult?.removedNames, [])
        assertTrue(FileManager.default.fileExists(atPath: v2.path), "other FluidAudio apps' Parakeet v2 cache must stay untouched")
        assertTrue(FileManager.default.fileExists(atPath: v2Legacy.path), "other FluidAudio apps' Parakeet v2 legacy cache must stay untouched")

        // Once Transcripted migrates this user from parakeet-tdt-v2, V2 caches become reclaimable.
        defaults.set("parakeet-tdt-v2", forKey: "transcription-model-preference")
        assertEqual(TranscriptionModelPreferences.preferredModel(userDefaults: defaults), .parakeetTDTv3)
        assertTrue(TranscriptionModelPreferences.didMigrateFromParakeetV2(userDefaults: defaults))

        let migratedSnapshot = ModelCacheInventory.snapshot(
            fluidAudioModelsDirectory: root,
            userDefaults: defaults
        )
        assertEqual(migratedSnapshot.staleFluidAudioModelBytes, 32, "both retired Parakeet v2 folders should count as stale after v2 migration")
        assertEqual(migratedSnapshot.staleFluidAudioModelNames, ["parakeet-tdt-0.6b-v2", "parakeet-tdt-0.6b-v2-coreml"])

        let result = try? ModelCacheInventory.removeKnownStaleFluidAudioModels(
            fluidAudioModelsDirectory: root,
            userDefaults: defaults
        )
        assertEqual(result?.removedBytes, 32)
        assertEqual(result?.removedNames, ["parakeet-tdt-0.6b-v2", "parakeet-tdt-0.6b-v2-coreml"])
        assertTrue(FileManager.default.fileExists(atPath: v3.path), "active Parakeet v3 cache must stay")
        assertFalse(FileManager.default.fileExists(atPath: v2.path), "retired Parakeet v2 cache must be removed after v2 migration")
        assertFalse(FileManager.default.fileExists(atPath: v2Legacy.path), "retired Parakeet v2 legacy cache must be removed after v2 migration")

        let decoder = v3.appendingPathComponent("Decoder.mlmodelc")
        try! FileManager.default.removeItem(at: decoder)
        try! FileManager.default.createSymbolicLink(at: decoder, withDestinationURL: v3.appendingPathComponent("Encoder.mlmodelc"))
        assertNil(ModelCacheInventory.activeParakeetModelDirectory(variant: .v3, fluidAudioModelsDirectory: root),
                  "symlinked compiled model directories must not satisfy completeness")
    }

    runSuite("Parakeet Ultra resolves only from Transcripted's models folder, with its install marker") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheUltra-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fluid = root.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let local = root.appendingPathComponent("Transcripted/models", isDirectory: true)
        let ultra = ParakeetModelVariant.ultra

        // A complete stock v3 cache in FluidAudio's folder must never count as Ultra.
        let stockV3 = fluid.appendingPathComponent(ParakeetModelVariant.v3.directoryName)
        for name in ParakeetModelVariant.v3.requiredModelDirectoryNames {
            writeTestFile(stockV3.appendingPathComponent("\(name)/coremldata.bin"), bytes: 1)
        }
        for name in ParakeetModelVariant.v3.requiredFileNames {
            writeTestFile(stockV3.appendingPathComponent(name), bytes: 1)
        }
        assertNotNil(ModelCacheInventory.activeParakeetModelDirectory(
            variant: .v3, fluidAudioModelsDirectory: fluid, localModelsDirectory: local
        ))
        assertNil(ModelCacheInventory.activeParakeetModelDirectory(
            variant: .ultra, fluidAudioModelsDirectory: fluid, localModelsDirectory: local
        ), "stock v3 is not Ultra")

        let installed = local.appendingPathComponent("parakeet-ultra/parakeet-tdt-0.6b-v3")
        for name in ultra.requiredModelDirectoryNames {
            writeTestFile(installed.appendingPathComponent("\(name)/coremldata.bin"), bytes: 1)
        }
        for name in ParakeetModelVariant.v3.requiredFileNames {
            writeTestFile(installed.appendingPathComponent(name), bytes: 1)
        }
        assertNil(ModelCacheInventory.activeParakeetModelDirectory(
            variant: .ultra, fluidAudioModelsDirectory: fluid, localModelsDirectory: local
        ), "a folder without the install marker (a FluidAudio re-download) is not Ultra")
        writeTestFile(installed.appendingPathComponent(ParakeetModelVariant.localInstallMarkerFileName), bytes: 1)
        assertEqual(ModelCacheInventory.activeParakeetModelDirectory(
            variant: .ultra, fluidAudioModelsDirectory: fluid, localModelsDirectory: local
        )?.lastPathComponent, "parakeet-tdt-0.6b-v3", "FluidAudio loads <parent>/parakeet-tdt-0.6b-v3")
        assertEqual(ModelCacheInventory.activeParakeetModelDirectory(
            variant: .ultra, fluidAudioModelsDirectory: fluid, localModelsDirectory: local
        )?.deletingLastPathComponent().lastPathComponent, "parakeet-ultra")
    }

    runSuite("ModelCacheInventory totals model cache directories") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheInventoryTests-\(UUID().uuidString)", isDirectory: true)
        let fluid = root.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let transcriptedCache = root.appendingPathComponent("Transcripted/cache", isDirectory: true)
        let whisper = transcriptedCache.appendingPathComponent("whisperkit/models", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        writeTestFile(fluid.appendingPathComponent("parakeet-tdt-0.6b-v3/Encoder.mlmodelc/data.bin"), bytes: 11)
        writeTestFile(fluid.appendingPathComponent("parakeet-tdt-0.6b-v3-coreml/Encoder.mlmodelc/data.bin"), bytes: 17)
        writeTestFile(whisper.appendingPathComponent("openai_whisper-large-v3-v20240930_turbo_632MB/model.bin"), bytes: 23)

        let snapshot = ModelCacheInventory.snapshot(
            fluidAudioModelsDirectory: fluid,
            transcriptedCacheDirectory: transcriptedCache,
            whisperModelsDirectory: whisper
        )

        assertEqual(snapshot.fluidAudioModelsBytes, 28, "FluidAudio total should include active and known stale model files")
        assertEqual(snapshot.transcriptedCacheBytes, 23, "Transcripted cache should include Whisper model files")
        assertEqual(snapshot.whisperModelsBytes, 23, "Whisper total should be broken out separately")
        assertEqual(snapshot.staleFluidAudioModelBytes, 17, "known stale Parakeet v3 non-CoreML cache should be counted")
        assertEqual(snapshot.staleFluidAudioModelNames, ["parakeet-tdt-0.6b-v3-coreml"], "known stale model names should be stable and sorted")
        assertEqual(snapshot.reclaimableBytes(includeWhisper: false), 17, "reclaimable total without Whisper should include stale models only")
        assertEqual(snapshot.reclaimableBytes(includeWhisper: true), 40, "reclaimable total with Whisper should include stale and optional Whisper models")
    }

    runSuite("ModelCacheInventory lists Whisper and each Cohere model apart from the rest of the app cache") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheInventoryTests-\(UUID().uuidString)", isDirectory: true)
        let fluid = root.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let transcriptedCache = root.appendingPathComponent("Transcripted/cache", isDirectory: true)
        let whisper = transcriptedCache.appendingPathComponent("whisperkit/models", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        writeTestFile(whisper.appendingPathComponent("openai_whisper-large-v3-v20240930_turbo_632MB/model.bin"), bytes: 23)
        writeTestFile(transcriptedCache.appendingPathComponent("cohere-nano/cohere-transcribe-2.0-nano-Q8_0.gguf"), bytes: 31)
        writeTestFile(transcriptedCache.appendingPathComponent("cohere-transcribe-2b/model.gguf"), bytes: 11)
        writeTestFile(transcriptedCache.appendingPathComponent("other/state.bin"), bytes: 5)
        let models = root.appendingPathComponent("Transcripted/models", isDirectory: true)

        let snapshot = ModelCacheInventory.snapshot(
            fluidAudioModelsDirectory: fluid,
            transcriptedCacheDirectory: transcriptedCache,
            whisperModelsDirectory: whisper,
            meetingTitlesModelsDirectory: models.appendingPathComponent("meeting-titles", isDirectory: true),
            writingModelsDirectory: models.appendingPathComponent("writing", isDirectory: true),
            agentSearchModelsDirectory: models.appendingPathComponent("agent-search", isDirectory: true)
        )

        assertEqual(snapshot.transcriptedCacheBytes, 28, "the cache total leaves out Cohere but still holds Whisper")
        assertEqual(snapshot.whisperModelsBytes, 23)
        assertEqual(snapshot.cohereBytes(for: .nano), 31, "Cohere Nano's download is measured on its own")
        assertEqual(snapshot.cohereBytes(for: .transcribe2B), 11, "Cohere Transcribe 2B's download is measured on its own")
        assertEqual(snapshot.appCacheOnlyBytes, 5, "App cache leaves out the models listed on their own lines")
        assertEqual(snapshot.totalKnownBytes, 70, "the total still counts every byte once")
        assertEqual(snapshot.reclaimableBytes(includeWhisper: false), 0, "a selected Cohere model stays")
        assertEqual(snapshot.reclaimableBytes(includeWhisper: false, includeCohere: [.nano]), 31, "an unused Cohere Nano can go")
        assertEqual(snapshot.reclaimableBytes(includeWhisper: false, includeCohere: [.transcribe2B]), 11, "an unused Cohere Transcribe 2B can go while Nano stays")
        assertEqual(snapshot.reclaimableBytes(includeWhisper: true, includeCohere: [.nano, .transcribe2B]), 65)
    }

    runSuite("ModelCacheInventory active Parakeet cache uses the current FluidAudio layout") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheInventoryTests-\(UUID().uuidString)", isDirectory: true)
        let fluid = root.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let active = fluid.appendingPathComponent("parakeet-tdt-0.6b-v3", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        assertNil(
            ModelCacheInventory.activeParakeetModelDirectory(fluidAudioModelsDirectory: fluid),
            "missing active Parakeet cache should not be treated as cached"
        )

        writeTestFile(active.appendingPathComponent("Encoder.mlmodelc/coremldata.bin"), bytes: 11)
        writeTestFile(active.appendingPathComponent("JointDecision.mlmodelc/coremldata.bin"), bytes: 11)
        writeTestFile(active.appendingPathComponent("Decoder.mlmodelc/coremldata.bin"), bytes: 11)
        writeTestFile(active.appendingPathComponent("Preprocessor.mlmodelc/coremldata.bin"), bytes: 11)
        writeTestFile(active.appendingPathComponent("config.json"), bytes: 2)
        writeTestFile(active.appendingPathComponent("parakeet_v3_vocab.json"), bytes: 2)
        writeTestFile(active.appendingPathComponent("parakeet_vocab.json"), bytes: 2)

        assertNil(
            ModelCacheInventory.activeParakeetModelDirectory(fluidAudioModelsDirectory: fluid),
            "legacy JointDecision filename should not satisfy the current FluidAudio cache layout"
        )

        writeTestFile(active.appendingPathComponent("JointDecisionv3.mlmodelc/coremldata.bin"), bytes: 11)

        assertEqual(
            ModelCacheInventory.activeParakeetModelDirectory(fluidAudioModelsDirectory: fluid)?.path,
            active.standardizedFileURL.path,
            "complete active Parakeet cache should be reusable without showing a new download"
        )
    }

    runSuite("ModelCacheInventory diagnostics avoid raw paths") {
        let snapshot = ModelCacheSnapshot(
            fluidAudioModelsBytes: 10,
            transcriptedCacheBytes: 20,
            whisperModelsBytes: 5,
            staleFluidAudioModelBytes: 7,
            staleFluidAudioModelNames: ["parakeet-tdt-0.6b-v2-coreml"]
        )

        let fields = snapshot.diagnosticsFields

        assertEqual(fields["known_stale_model_count"], "1", "diagnostics should expose stale model count")
        assertEqual(fields["known_stale_models"], "parakeet-tdt-0.6b-v2-coreml", "diagnostics should name coarse model folders only")
        assertFalse(
            fields.values.contains { $0.contains("/Users/") || $0.contains("Application Support") },
            "model cache diagnostics should not include raw local paths"
        )
    }

    runSuite("ModelCacheInventory cleanup removes only known stale FluidAudio models") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheInventoryTests-\(UUID().uuidString)", isDirectory: true)
        let fluid = root.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let active = fluid.appendingPathComponent("parakeet-tdt-0.6b-v3/Encoder.mlmodelc/data.bin")
        let stale = fluid.appendingPathComponent("parakeet-tdt-0.6b-v3-coreml/Encoder.mlmodelc/data.bin")
        let unknown = fluid.appendingPathComponent("some-other-model/model.bin")
        writeTestFile(active, bytes: 11)
        writeTestFile(stale, bytes: 17)
        writeTestFile(unknown, bytes: 19)

        let result = try? ModelCacheInventory.removeKnownStaleFluidAudioModels(
            fluidAudioModelsDirectory: fluid
        )

        assertEqual(result?.removedBytes, 17, "cleanup should report the stale directory size")
        assertEqual(result?.removedNames, ["parakeet-tdt-0.6b-v3-coreml"], "cleanup should name removed stale directories")
        assertTrue(FileManager.default.fileExists(atPath: active.path), "active CoreML Parakeet should stay")
        assertFalse(FileManager.default.fileExists(atPath: stale.path), "known stale Parakeet cache should be removed")
        assertTrue(FileManager.default.fileExists(atPath: unknown.path), "unknown model directories should not be touched")
    }

    runSuite("ModelCacheInventory cleanup reclaims the retired Nemotron beta cache") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheInventoryTests-\(UUID().uuidString)", isDirectory: true)
        let fluid = root.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let active = fluid.appendingPathComponent("parakeet-tdt-0.6b-v3/Encoder.mlmodelc/data.bin")
        let nemotron = fluid.appendingPathComponent("Nemotron-3.5-ASR-Streaming-Multilingual-0.6b-CoreML/Encoder.mlmodelc/data.bin")
        writeTestFile(active, bytes: 11)
        writeTestFile(nemotron, bytes: 29)

        let result = try? ModelCacheInventory.removeKnownStaleFluidAudioModels(
            fluidAudioModelsDirectory: fluid
        )

        assertEqual(result?.removedBytes, 29, "the retired Nemotron download should be reclaimable")
        assertEqual(result?.removedNames, ["Nemotron-3.5-ASR-Streaming-Multilingual-0.6b-CoreML"], "cleanup should name the removed Nemotron directory")
        assertTrue(FileManager.default.fileExists(atPath: active.path), "active Parakeet cache should stay")
        assertFalse(FileManager.default.fileExists(atPath: nemotron.path), "the orphaned Nemotron cache should be removed")
    }

    runSuite("ModelCacheInventory cleanup removes only the Whisper models directory") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheInventoryTests-\(UUID().uuidString)", isDirectory: true)
        let whisperRoot = root.appendingPathComponent("cache/whisperkit", isDirectory: true)
        let whisperModels = whisperRoot.appendingPathComponent("models", isDirectory: true)
        let unrelatedCacheFile = whisperRoot.appendingPathComponent("state.json", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: root) }

        writeTestFile(whisperModels.appendingPathComponent("openai_whisper-large-v3-v20240930_626MB/model.bin"), bytes: 31)
        writeTestFile(unrelatedCacheFile, bytes: 11)

        let result = try? ModelCacheInventory.removeWhisperModels(
            transcriptedCacheDirectory: root.appendingPathComponent("cache", isDirectory: true),
            whisperModelsDirectory: whisperModels
        )

        assertEqual(result?.removedBytes, 31, "cleanup should report the Whisper models directory size")
        assertEqual(result?.removedNames, ["Whisper cache"], "cleanup should name the removed cache")
        assertFalse(FileManager.default.fileExists(atPath: whisperModels.path), "Whisper models directory should be removed")
        assertTrue(FileManager.default.fileExists(atPath: unrelatedCacheFile.path), "non-model Whisper cache files should stay")
    }

    runSuite("ModelCacheInventory combined cleanup removes stale models and optional Whisper") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheInventoryTests-\(UUID().uuidString)", isDirectory: true)
        let fluid = root.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let whisperRoot = root.appendingPathComponent("cache/whisperkit", isDirectory: true)
        let whisperModels = whisperRoot.appendingPathComponent("models", isDirectory: true)
        let active = fluid.appendingPathComponent("parakeet-tdt-0.6b-v3/Encoder.mlmodelc/data.bin")
        let stale = fluid.appendingPathComponent("parakeet-tdt-0.6b-v3-coreml/Encoder.mlmodelc/data.bin")
        let whisper = whisperModels.appendingPathComponent("openai_whisper-large-v3-v20240930_626MB/model.bin")
        defer { try? FileManager.default.removeItem(at: root) }

        writeTestFile(active, bytes: 11)
        writeTestFile(stale, bytes: 17)
        writeTestFile(whisper, bytes: 23)

        let result = try? ModelCacheInventory.removeReclaimableCaches(
            includeWhisper: true,
            fluidAudioModelsDirectory: fluid,
            transcriptedCacheDirectory: root.appendingPathComponent("cache", isDirectory: true),
            whisperModelsDirectory: whisperModels
        )

        assertEqual(result?.removedBytes, 40, "combined cleanup should report stale plus Whisper model bytes")
        assertEqual(result?.removedNames, ["parakeet-tdt-0.6b-v3-coreml", "Whisper cache"], "combined cleanup should name every removed cache")
        assertTrue(FileManager.default.fileExists(atPath: active.path), "combined cleanup should keep active Parakeet")
        assertFalse(FileManager.default.fileExists(atPath: stale.path), "combined cleanup should remove stale Parakeet")
        assertFalse(FileManager.default.fileExists(atPath: whisperModels.path), "combined cleanup should remove optional Whisper models")
    }

    runSuite("ModelCacheInventory combined cleanup can preserve active Whisper Turbo while reclaiming retired Whisper Large V3") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheInventoryTests-\(UUID().uuidString)", isDirectory: true)
        let fluid = root.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let cache = root.appendingPathComponent("cache", isDirectory: true)
        let whisperModels = cache.appendingPathComponent("whisperkit/models", isDirectory: true)
        let stale = fluid.appendingPathComponent("parakeet-tdt-0.6b-v3-coreml/Encoder.mlmodelc/data.bin")
        let activeWhisperTurbo = whisperModels.appendingPathComponent("argmaxinc/whisperkit-coreml/openai_whisper-large-v3-v20240930_turbo_632MB/model.bin")
        let retiredWhisperLargeV3 = whisperModels.appendingPathComponent("argmaxinc/whisperkit-coreml/openai_whisper-large-v3-v20240930_626MB/model.bin")
        let retiredWhisperManifest = whisperModels.appendingPathComponent(".transcripted/whisper-large-v3-v20240930_626MB.json")
        defer { try? FileManager.default.removeItem(at: root) }

        writeTestFile(stale, bytes: 17)
        writeTestFile(activeWhisperTurbo, bytes: 23)
        writeTestFile(retiredWhisperLargeV3, bytes: 31)
        writeTestFile(retiredWhisperManifest, bytes: 5)

        let snapshot = ModelCacheInventory.snapshot(
            fluidAudioModelsDirectory: fluid,
            transcriptedCacheDirectory: cache,
            whisperModelsDirectory: whisperModels
        )
        assertEqual(snapshot.staleWhisperModelBytes, 36, "retired Whisper Large V3 folder and manifest should count as reclaimable")
        assertEqual(snapshot.reclaimableBytes(includeWhisper: false), 53, "reclaimable bytes while on Whisper Turbo should include stale FluidAudio plus retired Whisper Large V3")
        assertEqual(snapshot.reclaimableBytes(includeWhisper: true), 76, "reclaimable bytes while on Parakeet should not double-count retired Whisper inside whisperModelsBytes")

        let result = try? ModelCacheInventory.removeReclaimableCaches(
            includeWhisper: false,
            fluidAudioModelsDirectory: fluid,
            transcriptedCacheDirectory: cache,
            whisperModelsDirectory: whisperModels
        )

        assertEqual(result?.removedBytes, 53, "combined cleanup should remove stale FluidAudio and retired Whisper Large V3 while keeping Turbo")
        assertEqual(result?.removedNames, [
            "parakeet-tdt-0.6b-v3-coreml",
            "openai_whisper-large-v3-v20240930_626MB",
            "whisper-large-v3-v20240930_626MB.json",
        ])
        assertFalse(FileManager.default.fileExists(atPath: stale.path), "stale Parakeet should be removed")
        assertFalse(FileManager.default.fileExists(atPath: retiredWhisperLargeV3.path), "retired Whisper Large V3 should be removed")
        assertFalse(FileManager.default.fileExists(atPath: retiredWhisperManifest.path), "retired Whisper Large V3 manifest should be removed")
        assertTrue(FileManager.default.fileExists(atPath: activeWhisperTurbo.path), "active Whisper Turbo should stay when Whisper is in use")
    }

    runSuite("ModelCacheInventory cleanup refuses non-Whisper model paths") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheInventoryTests-\(UUID().uuidString)", isDirectory: true)
        let nonWhisperModels = root.appendingPathComponent("other/models", isDirectory: true)
        let modelFile = nonWhisperModels.appendingPathComponent("model.bin")
        defer { try? FileManager.default.removeItem(at: root) }

        writeTestFile(modelFile, bytes: 31)

        let result = try? ModelCacheInventory.removeWhisperModels(
            transcriptedCacheDirectory: root.appendingPathComponent("cache", isDirectory: true),
            whisperModelsDirectory: nonWhisperModels
        )

        assertEqual(result?.removedBytes, 0, "cleanup should refuse model folders outside whisperkit")
        assertTrue(FileManager.default.fileExists(atPath: modelFile.path), "non-Whisper model paths should stay untouched")
    }

    runSuite("ModelCacheInventory cleanup refuses Whisper symlink escapes") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheInventoryTests-\(UUID().uuidString)", isDirectory: true)
        let cache = root.appendingPathComponent("cache", isDirectory: true)
        let cacheWhisperKit = cache.appendingPathComponent("whisperkit", isDirectory: true)
        let outsideWhisperKit = root.appendingPathComponent("outside/whisperkit", isDirectory: true)
        let outsideModelFile = outsideWhisperKit
            .appendingPathComponent("models/openai_whisper-large-v3-v20240930_626MB/model.bin")
        let symlinkedWhisperModels = cacheWhisperKit.appendingPathComponent("models", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        writeTestFile(outsideModelFile, bytes: 31)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(
            at: cacheWhisperKit,
            withDestinationURL: outsideWhisperKit
        )

        let result = try? ModelCacheInventory.removeWhisperModels(
            transcriptedCacheDirectory: cache,
            whisperModelsDirectory: symlinkedWhisperModels
        )

        assertEqual(result?.removedBytes, 0, "cleanup should refuse symlinked Whisper cache paths")
        assertTrue(FileManager.default.fileExists(atPath: outsideModelFile.path), "symlink targets outside the app cache must stay untouched")
        assertTrue(FileManager.default.fileExists(atPath: cacheWhisperKit.path), "cleanup should not remove the symlink escape")
    }

    runSuite("ModelCacheInventory cleanup refuses symlinked cache roots") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheInventoryTests-\(UUID().uuidString)", isDirectory: true)
        let cacheLink = root.appendingPathComponent("cache", isDirectory: true)
        let outsideCache = root.appendingPathComponent("outside-cache", isDirectory: true)
        let outsideModelFile = outsideCache
            .appendingPathComponent("whisperkit/models/openai_whisper-large-v3-v20240930_626MB/model.bin")
        let symlinkedWhisperModels = cacheLink.appendingPathComponent("whisperkit/models", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        writeTestFile(outsideModelFile, bytes: 31)
        try? FileManager.default.createSymbolicLink(
            at: cacheLink,
            withDestinationURL: outsideCache
        )

        let result = try? ModelCacheInventory.removeWhisperModels(
            transcriptedCacheDirectory: cacheLink,
            whisperModelsDirectory: symlinkedWhisperModels
        )

        assertEqual(result?.removedBytes, 0, "cleanup should refuse a symlinked Transcripted cache root")
        assertTrue(FileManager.default.fileExists(atPath: outsideModelFile.path), "symlinked cache targets outside the app cache must stay untouched")
        assertTrue(FileManager.default.fileExists(atPath: cacheLink.path), "cleanup should not remove the cache-root symlink")
    }

    runSuite("ModelCacheInventory measures and reclaims leftover writing autocomplete models safely") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheWriting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fluid = root.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let cache = root.appendingPathComponent("Transcripted/cache", isDirectory: true)
        let whisper = cache.appendingPathComponent("whisperkit/models", isDirectory: true)
        let modelsRoot = root.appendingPathComponent("Transcripted/models", isDirectory: true)
        let writingDir = ModelCacheInventory.writingModelsDirectory(in: modelsRoot)
        let gguf = writingDir.appendingPathComponent("gemma-4-E2B-it-Q4_K_M.gguf")
        let otherModel = modelsRoot.appendingPathComponent("parakeet-ultra/keep.bin")
        writeTestFile(gguf, bytes: 47)
        writeTestFile(otherModel, bytes: 19)

        let before = ModelCacheInventory.snapshot(
            fluidAudioModelsDirectory: fluid,
            transcriptedCacheDirectory: cache,
            whisperModelsDirectory: whisper,
            meetingTitlesModelsDirectory: ModelCacheInventory.meetingTitlesModelsDirectory(in: modelsRoot),
            writingModelsDirectory: writingDir
        )
        assertEqual(before.writingModelBytes, 47, "leftover writing models are measured")
        assertEqual(before.reclaimableBytes(includeWhisper: false), 47, "leftover writing models are always reclaimable")

        let result = try? ModelCacheInventory.removeReclaimableCaches(
            includeWhisper: false,
            fluidAudioModelsDirectory: fluid,
            transcriptedCacheDirectory: cache,
            whisperModelsDirectory: whisper,
            modelsRootDirectory: modelsRoot
        )
        assertEqual(result?.removedBytes, 47)
        assertEqual(result?.removedNames, ["old writing models"])
        assertFalse(FileManager.default.fileExists(atPath: writingDir.path), "leftover writing models directory is removed")
        assertTrue(FileManager.default.fileExists(atPath: otherModel.path), "other local models stay untouched")

        // Refuse symlinks pointing outside modelsRoot.
        let outside = root.appendingPathComponent("outside/model.gguf")
        writeTestFile(outside, bytes: 13)
        try? FileManager.default.createSymbolicLink(at: writingDir, withDestinationURL: outside.deletingLastPathComponent())
        let linkResult = try? ModelCacheInventory.removeWritingModels(modelsRootDirectory: modelsRoot)
        assertEqual(linkResult?.removedBytes, 0, "symlinked writing models dir must not be deleted")
        assertTrue(FileManager.default.fileExists(atPath: outside.path), "symlink target stays untouched")
    }

    runSuite("Cohere downloads show by name, not as app cache, and only the unselected ones can go") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ModelCacheCohere-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fluid = root.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let cache = root.appendingPathComponent("Transcripted/cache", isDirectory: true)
        let whisper = cache.appendingPathComponent("whisperkit/models", isDirectory: true)
        let modelsRoot = root.appendingPathComponent("Transcripted/models", isDirectory: true)
        writeTestFile(cache.appendingPathComponent("cohere-nano/model.gguf"), bytes: 11)
        writeTestFile(cache.appendingPathComponent("cohere-transcribe-2b/model.gguf.partial"), bytes: 23)
        writeTestFile(cache.appendingPathComponent("cohere-transcribe-2b/.load-left-by-a-crash"), bytes: 5)
        writeTestFile(cache.appendingPathComponent("other/thing.bin"), bytes: 7)

        let snapshot = ModelCacheInventory.snapshot(
            fluidAudioModelsDirectory: fluid,
            transcriptedCacheDirectory: cache,
            whisperModelsDirectory: whisper,
            meetingTitlesModelsDirectory: ModelCacheInventory.meetingTitlesModelsDirectory(in: modelsRoot),
            writingModelsDirectory: ModelCacheInventory.writingModelsDirectory(in: modelsRoot),
            agentSearchModelsDirectory: ModelCacheInventory.agentSearchModelsDirectory(in: modelsRoot)
        )
        assertEqual(snapshot.cohereBytes(for: .nano), 11)
        assertEqual(snapshot.cohereBytes(for: .transcribe2B), 28, "partials and leftover load links count, so they can be found and removed")
        assertEqual(snapshot.transcriptedCacheBytes, 7, "App cache no longer hides the Cohere downloads")
        assertEqual(snapshot.totalKnownBytes, 46, "the total still counts every byte once")

        assertEqual(snapshot.reclaimableCohereVariants(selected: .nano), [.transcribe2B])
        assertEqual(snapshot.reclaimableCohereVariants(selected: nil), [.nano, .transcribe2B])
        assertEqual(snapshot.cohereStorageLine(for: .nano, selected: .nano)?.hasSuffix(", in use"), true)
        assertEqual(snapshot.cohereStorageLine(for: .transcribe2B, selected: .nano)?.hasSuffix(", can go"), true)
        assertEqual(
            snapshot.reclaimableBytes(includeWhisper: false, includeCohere: snapshot.reclaimableCohereVariants(selected: .nano)),
            28,
            "Free up space counts the unselected Cohere download and never the selected one"
        )

        // A load link a crash left next to the installed model is a second
        // name for the same file, so it takes no extra space.
        let nanoModel = cache.appendingPathComponent("cohere-nano/model.gguf")
        try? FileManager.default.linkItem(at: nanoModel, to: cache.appendingPathComponent("cohere-nano/.load-same-file"))
        let linked = ModelCacheInventory.snapshot(
            fluidAudioModelsDirectory: fluid,
            transcriptedCacheDirectory: cache,
            whisperModelsDirectory: whisper,
            meetingTitlesModelsDirectory: ModelCacheInventory.meetingTitlesModelsDirectory(in: modelsRoot),
            writingModelsDirectory: ModelCacheInventory.writingModelsDirectory(in: modelsRoot),
            agentSearchModelsDirectory: ModelCacheInventory.agentSearchModelsDirectory(in: modelsRoot)
        )
        assertEqual(linked.cohereBytes(for: .nano), 11, "a hard link to the model isn't counted twice")
        assertEqual(linked.transcriptedCacheBytes, 7, "App cache stays right with the link there")
        assertEqual(linked.totalKnownBytes, 46)

        // Removing the model and a load link to it frees its size once.
        let nanoFolder = cache.appendingPathComponent("cohere-nano", isDirectory: true)
        let freed = ModelCacheInventory.bytesFreed(in: nanoFolder) {
            try? FileManager.default.removeItem(at: nanoModel)
            try? FileManager.default.removeItem(at: nanoFolder.appendingPathComponent(".load-same-file"))
        }
        assertEqual(freed, 11, "a model with a leftover hard link is credited once, not twice")
        let nothing = ModelCacheInventory.bytesFreed(in: nanoFolder) {}
        assertEqual(nothing, 0, "a removal with nothing there frees nothing")
        let keptLink = cache.appendingPathComponent("cohere-transcribe-2b/model.gguf.partial")
        try? FileManager.default.linkItem(at: keptLink, to: cache.appendingPathComponent("cohere-transcribe-2b/.load-kept"))
        let unlinkedOnly = ModelCacheInventory.bytesFreed(in: cache.appendingPathComponent("cohere-transcribe-2b")) {
            try? FileManager.default.removeItem(at: keptLink)
        }
        assertEqual(unlinkedOnly, 0, "removing one name while another link keeps the file frees nothing")

        let empty = ModelCacheInventory.snapshot(
            fluidAudioModelsDirectory: fluid,
            transcriptedCacheDirectory: root.appendingPathComponent("missing", isDirectory: true),
            whisperModelsDirectory: whisper
        )
        assertNil(empty.cohereStorageLine(for: .nano, selected: nil), "no line when nothing is on disk")
        assertEqual(empty.reclaimableCohereVariants(selected: nil), [])
    }
}

private func writeTestFile(_ url: URL, bytes: Int) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 1, count: bytes))
}
