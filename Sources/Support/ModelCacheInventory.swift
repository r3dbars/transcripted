import Darwin
import Foundation

enum ModelCacheInventory {
    /// Retired Parakeet V2 folders in FluidAudio's shared cache. Because
    /// `~/Library/Application Support/FluidAudio/Models` is shared across
    /// FluidAudio apps, only treat these as stale when Transcripted itself
    /// migrated this user away from `"parakeet-tdt-v2"`.
    static let retiredParakeetV2ModelDirectories: Set<String> = [
        "parakeet-tdt-0.6b-v2",
        "parakeet-tdt-0.6b-v2-coreml",
    ]

    static let knownStaleFluidAudioModelDirectories: Set<String> = [
        // Legacy FluidAudio 0.7.9 -coreml v3 folder; 0.15+ uses parakeet-tdt-0.6b-v3.
        "parakeet-tdt-0.6b-v3-coreml",
        // The retired Nemotron streaming beta (removed 2026-08) downloaded
        // ~600 MB via FluidAudio; both folder-name derivations of its repo
        // (raw basename and suffix-stripped) are listed so whichever exists
        // becomes reclaimable. Nonexistent names cost nothing.
        "Nemotron-3.5-ASR-Streaming-Multilingual-0.6b-CoreML",
        "Nemotron-3.5-ASR-Streaming-Multilingual-0.6b",
        "nemotron-3.5-asr-streaming-multilingual-0.6b",
    ]

    static func staleFluidAudioModelDirectories(
        userDefaults: UserDefaults = .standard
    ) -> Set<String> {
        if TranscriptionModelPreferences.didMigrateFromParakeetV2(userDefaults: userDefaults) {
            return knownStaleFluidAudioModelDirectories.union(retiredParakeetV2ModelDirectories)
        }
        return knownStaleFluidAudioModelDirectories
    }

    /// Retired Whisper model directories/manifests under `cache/whisperkit/models`
    /// (Whisper Large V3 non-turbo was retired in favor of Whisper Large V3 Turbo).
    /// Reclaimable even while Whisper Turbo stays selected.
    static let knownStaleWhisperModelRelativePaths: [String] = [
        "argmaxinc/whisperkit-coreml/openai_whisper-large-v3-v20240930_626MB",
        "openai_whisper-large-v3-v20240930_626MB",
        ".transcripted/whisper-large-v3-v20240930_626MB.json",
    ]

    private static let sizeResourceKeys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
    private static let sizeResourceKeySet: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
    private final class LockedByteCountFormatter: @unchecked Sendable {
        private let lock = NSLock()
        private let formatter: ByteCountFormatter = {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            formatter.allowedUnits = [.useKB, .useMB, .useGB]
            return formatter
        }()

        func string(fromByteCount bytes: Int64) -> String {
            lock.lock()
            defer { lock.unlock() }
            return formatter.string(fromByteCount: bytes)
        }
    }

    private static let byteCountFormatter = LockedByteCountFormatter()

    static func snapshot(
        fileManager: FileManager = .default,
        fluidAudioModelsDirectory: URL = defaultFluidAudioModelsDirectory(),
        transcriptedCacheDirectory: URL = defaultTranscriptedCacheDirectory(),
        whisperModelsDirectory: URL = defaultWhisperModelsDirectory(),
        meetingTitlesModelsDirectory: URL = defaultMeetingTitlesModelsDirectory(),
        writingModelsDirectory: URL = defaultWritingModelsDirectory(),
        agentSearchModelsDirectory: URL = defaultAgentSearchModelsDirectory(),
        userDefaults: UserDefaults = .standard
    ) -> ModelCacheSnapshot {
        let fluid = measureDirectoryWithTrackedPaths(
            at: fluidAudioModelsDirectory,
            relativePaths: staleFluidAudioModelDirectories(userDefaults: userDefaults).sorted(),
            fileManager: fileManager
        )
        let whisper = measureDirectoryWithTrackedPaths(
            at: whisperModelsDirectory,
            relativePaths: knownStaleWhisperModelRelativePaths,
            fileManager: fileManager
        )
        let transcriptedCacheBytes = measureTranscriptedCache(
            at: transcriptedCacheDirectory,
            whisperModelsDirectory: whisperModelsDirectory,
            whisperBytes: whisper.totalBytes,
            fileManager: fileManager
        )
        let tinyFolder = transcriptedCacheDirectory.appendingPathComponent("tinyasr", isDirectory: true)
        let tinyBytes = isSymbolicLink(at: tinyFolder, fileManager: fileManager)
            ? 0 : directorySize(at: tinyFolder, fileManager: fileManager)
        let cohereBytes = measureCohereModels(in: transcriptedCacheDirectory, fileManager: fileManager)
        let whisperBytesInAppCache = isInside(whisperModelsDirectory, transcriptedCacheDirectory) ? whisper.totalBytes : 0

        return ModelCacheSnapshot(
            fluidAudioModelsBytes: fluid.totalBytes,
            transcriptedCacheBytes: max(0, transcriptedCacheBytes - tinyBytes - cohereBytes.values.reduce(0, +)),
            whisperModelsBytes: whisper.totalBytes,
            staleFluidAudioModelBytes: fluid.trackedBytes,
            staleFluidAudioModelNames: fluid.trackedNames,
            staleWhisperModelBytes: whisper.trackedBytes,
            meetingTitlesModelBytes: directorySize(at: meetingTitlesModelsDirectory, fileManager: fileManager),
            writingModelBytes: directorySize(at: writingModelsDirectory, fileManager: fileManager),
            agentSearchModelBytes: directorySize(at: agentSearchModelsDirectory, fileManager: fileManager),
            tinyASRBytes: tinyBytes,
            cohereModelBytes: cohereBytes,
            whisperBytesInAppCache: whisperBytesInAppCache
        )
    }

    static func removeTinyASR(
        cache: URL = defaultTranscriptedCacheDirectory(), fileManager: FileManager = .default
    ) throws -> ModelCacheCleanupResult {
        let folder = cache.appendingPathComponent("tinyasr", isDirectory: true)
        guard !isSymbolicLink(at: cache, fileManager: fileManager),
              !isSymbolicLink(at: folder, fileManager: fileManager),
              folder.resolvingSymlinksInPath().deletingLastPathComponent().standardizedFileURL.path
                == cache.resolvingSymlinksInPath().standardizedFileURL.path,
              fileManager.fileExists(atPath: folder.path) else { return .empty }
        let bytes = directorySize(at: folder, fileManager: fileManager)
        try fileManager.removeItem(at: folder)
        return ModelCacheCleanupResult(removedBytes: bytes, removedNames: ["TinyASR"])
    }

    private static func isInside(_ directory: URL, _ root: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path
        let path = directory.standardizedFileURL.path
        return path == rootPath || path.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
    }

    static func formattedByteCount(_ bytes: Int64) -> String {
        byteCountFormatter.string(fromByteCount: bytes)
    }

    private static func canonicalPath(of url: URL) -> String {
        (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
            ?? url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func walkRegularFiles(
        rootPath: String,
        fileManager: FileManager,
        skipDirectoryPath: String? = nil,
        onSkippedDirectory: (() -> Void)? = nil,
        visit: (_ path: UnsafePointer<CChar>, _ pathLen: Int, _ size: Int64) -> Void
    ) {
        // A file with several names (a hard link) takes its space once.
        var seenLinked = Set<String>()
        func countedSize(_ size: Int64, links: UInt16, device: Int32, inode: UInt64) -> Int64 {
            guard links > 1 else { return size }
            return seenLinked.insert("\(device):\(inode)").inserted ? size : 0
        }
        if fileManager === FileManager.default {
            var cPath = Array(rootPath.utf8CString)
            let skipBytes = skipDirectoryPath.map { Array($0.utf8) }
            cPath.withUnsafeMutableBufferPointer { buf in
                var paths: [UnsafeMutablePointer<CChar>?] = [buf.baseAddress, nil]
                guard let tree = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return }
                defer { fts_close(tree) }
                while let entry = fts_read(tree) {
                    let info = Int32(entry.pointee.fts_info)
                    if info == FTS_F {
                        let st = entry.pointee.fts_statp.pointee
                        let size = countedSize(Int64(st.st_size), links: st.st_nlink, device: st.st_dev, inode: st.st_ino)
                        visit(entry.pointee.fts_path, Int(entry.pointee.fts_pathlen), size)
                    } else if info == FTS_D, let skipBytes, Int(entry.pointee.fts_pathlen) == skipBytes.count,
                              memcmp(entry.pointee.fts_path, skipBytes, skipBytes.count) == 0 {
                        fts_set(tree, entry, FTS_SKIP)
                        onSkippedDirectory?()
                    }
                }
            }
            return
        }
        guard let enumerator = fileManager.enumerator(
            at: URL(fileURLWithPath: rootPath, isDirectory: true),
            includingPropertiesForKeys: sizeResourceKeys,
            options: []
        ) else { return }
        for case let fileURL as URL in enumerator {
            if let skipDirectoryPath, fileURL.path == skipDirectoryPath {
                enumerator.skipDescendants()
                onSkippedDirectory?()
                continue
            }
            let values = try? fileURL.resourceValues(forKeys: sizeResourceKeySet)
            guard values?.isRegularFile == true else { continue }
            var st = stat()
            let size = lstat(fileURL.path, &st) == 0
                ? countedSize(Int64(values?.fileSize ?? 0), links: st.st_nlink, device: st.st_dev, inode: st.st_ino)
                : Int64(values?.fileSize ?? 0)
            fileURL.path.withCString { ptr in visit(ptr, strlen(ptr), size) }
        }
    }

    private static func measureDirectoryWithTrackedPaths(
        at url: URL,
        relativePaths: [String],
        fileManager: FileManager
    ) -> (totalBytes: Int64, trackedBytes: Int64, trackedNames: [String]) {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return (0, 0, []) }
        guard isDirectory.boolValue else { return (fileSize(at: url), 0, []) }

        let rootPath = canonicalPath(of: url)
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let matchBytes = relativePaths.map { rel -> (exact: [UInt8], dir: [UInt8]) in
            let exact = rootPrefix + rel
            return (Array(exact.utf8), Array((exact + "/").utf8))
        }
        var trackedTotals = [Int64](repeating: 0, count: matchBytes.count)
        var totalBytes: Int64 = 0
        walkRegularFiles(rootPath: rootPath, fileManager: fileManager) { pathPtr, pathLen, size in
            totalBytes += size
            for index in matchBytes.indices {
                let m = matchBytes[index]
                if (pathLen == m.exact.count && memcmp(pathPtr, m.exact, m.exact.count) == 0)
                    || (pathLen >= m.dir.count && memcmp(pathPtr, m.dir, m.dir.count) == 0) {
                    trackedTotals[index] += size
                    break
                }
            }
        }
        var trackedBytes: Int64 = 0
        var trackedNames: [String] = []
        for index in relativePaths.indices where trackedTotals[index] > 0 {
            trackedBytes += trackedTotals[index]
            let rel = relativePaths[index]
            trackedNames.append(rel)
        }
        return (totalBytes, trackedBytes, trackedNames)
    }

    private static func measureTranscriptedCache(
        at cacheDirectory: URL, whisperModelsDirectory: URL, whisperBytes: Int64, fileManager: FileManager
    ) -> Int64 {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: cacheDirectory.path, isDirectory: &isDirectory) else { return 0 }
        guard isDirectory.boolValue else { return fileSize(at: cacheDirectory) }

        let cacheRoot = cacheDirectory.standardizedFileURL
        let whisperRoot = whisperModelsDirectory.standardizedFileURL
        if whisperRoot.path == cacheRoot.path { return whisperBytes }
        let cachePrefix = cacheRoot.path.hasSuffix("/") ? cacheRoot.path : cacheRoot.path + "/"
        let relativeWhisper = whisperRoot.path.hasPrefix(cachePrefix) ? String(whisperRoot.path.dropFirst(cachePrefix.count)) : ""
        guard !relativeWhisper.isEmpty,
              fileManager.fileExists(atPath: whisperRoot.path),
              !containsSymbolicLinkAlongRelativePath(relativeWhisper, from: cacheRoot, fileManager: fileManager) else {
            return directorySize(at: cacheDirectory, fileManager: fileManager)
        }
        var total: Int64 = 0
        walkRegularFiles(
            rootPath: canonicalPath(of: cacheRoot),
            fileManager: fileManager,
            skipDirectoryPath: canonicalPath(of: whisperRoot),
            onSkippedDirectory: { total += whisperBytes }
        ) { _, _, size in total += size }
        return total
    }

    static func activeParakeetModelDirectory(
        variant: ParakeetModelVariant = .v3,
        fileManager: FileManager = .default,
        fluidAudioModelsDirectory: URL = defaultFluidAudioModelsDirectory(),
        localModelsDirectory: URL = defaultLocalModelsDirectory()
    ) -> URL? {
        let candidate: URL
        if let relativePath = variant.localInstallRelativePath {
            // Local-install-only models never live in FluidAudio's shared
            // cache, where the v3-named folder is the stock download.
            candidate = localModelsDirectory
                .appendingPathComponent(relativePath, isDirectory: true)
                .standardizedFileURL
        } else {
            candidate = fluidAudioModelsDirectory
                .appendingPathComponent(variant.directoryName, isDirectory: true)
                .standardizedFileURL
        }

        guard hasCompleteParakeetModel(at: candidate, variant: variant, fileManager: fileManager) else {
            return nil
        }

        return candidate
    }

    /// FluidAudio 0.7.9 used the -coreml suffix for both variants; 0.15.x
    /// removed it. Preserve partial downloads too: FluidAudio fills in missing
    /// files after migration. This only renames a real directory and never
    /// merges, overwrites, or follows a linked source/destination/cache root.
    @discardableResult
    static func migrateLegacyParakeetModelDirectory(
        variant: ParakeetModelVariant,
        fileManager: FileManager = .default,
        fluidAudioModelsDirectory: URL = defaultFluidAudioModelsDirectory()
    ) throws -> Bool {
        let suppliedRoot = fluidAudioModelsDirectory.standardizedFileURL
        guard (try? fileManager.destinationOfSymbolicLink(atPath: suppliedRoot.path)) == nil else {
            return false
        }
        // Normalize system aliases such as /var -> /private/var before
        // constructing the two fixed, immediate child paths.
        let root = suppliedRoot.resolvingSymlinksInPath()
        let current = root.appendingPathComponent(variant.directoryName, isDirectory: true)
        let legacy = root.appendingPathComponent(variant.directoryName + "-coreml", isDirectory: true)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: legacy.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              (try? fileManager.destinationOfSymbolicLink(atPath: legacy.path)) == nil,
              !fileManager.fileExists(atPath: current.path),
              // fileExists returns false for dangling links; those are still
              // destination collisions and must remain untouched.
              (try? fileManager.destinationOfSymbolicLink(atPath: current.path)) == nil
        else { return false }
        try fileManager.moveItem(at: legacy, to: current)
        return true
    }

    static func removeKnownStaleFluidAudioModels(
        fileManager: FileManager = .default,
        fluidAudioModelsDirectory: URL = defaultFluidAudioModelsDirectory(),
        userDefaults: UserDefaults = .standard
    ) throws -> ModelCacheCleanupResult {
        let root = fluidAudioModelsDirectory.standardizedFileURL.resolvingSymlinksInPath()
        var removedBytes: Int64 = 0
        var removedNames: [String] = []

        for name in staleFluidAudioModelDirectories(userDefaults: userDefaults).sorted() {
            let candidate = root.appendingPathComponent(name, isDirectory: true)
                .standardizedFileURL
                .resolvingSymlinksInPath()

            guard candidate.path == root.appendingPathComponent(name, isDirectory: true).path,
                  candidate.path.hasPrefix(root.path + "/"),
                  fileManager.fileExists(atPath: candidate.path)
            else {
                continue
            }

            let bytes = directorySize(at: candidate, fileManager: fileManager)
            try fileManager.removeItem(at: candidate)
            removedBytes += bytes
            removedNames.append(name)
        }

        return ModelCacheCleanupResult(
            removedBytes: removedBytes,
            removedNames: removedNames
        )
    }

    static func removeWhisperModels(
        fileManager: FileManager = .default,
        transcriptedCacheDirectory: URL = defaultTranscriptedCacheDirectory(),
        whisperModelsDirectory: URL = defaultWhisperModelsDirectory()
    ) throws -> ModelCacheCleanupResult {
        let cacheRoot = transcriptedCacheDirectory.standardizedFileURL
        let directory = whisperModelsDirectory.standardizedFileURL
        let expectedDirectory = cacheRoot
            .appendingPathComponent("whisperkit", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
            .standardizedFileURL

        guard
            directory.path == expectedDirectory.path,
            resolvedDirectoryIsInsideAppCache(
                directory,
                cacheRoot: cacheRoot,
                fileManager: fileManager
            ),
            fileManager.fileExists(atPath: directory.path)
        else {
            return ModelCacheCleanupResult(removedBytes: 0, removedNames: [])
        }

        let bytes = directorySize(at: directory, fileManager: fileManager)
        try fileManager.removeItem(at: directory)
        return ModelCacheCleanupResult(
            removedBytes: bytes,
            removedNames: ["Whisper cache"]
        )
    }

    static func removeKnownStaleWhisperModels(
        fileManager: FileManager = .default,
        transcriptedCacheDirectory: URL = defaultTranscriptedCacheDirectory(),
        whisperModelsDirectory: URL = defaultWhisperModelsDirectory()
    ) throws -> ModelCacheCleanupResult {
        let cacheRoot = transcriptedCacheDirectory.standardizedFileURL
        let directory = whisperModelsDirectory.standardizedFileURL
        let expectedDirectory = cacheRoot
            .appendingPathComponent("whisperkit", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
            .standardizedFileURL

        guard
            directory.path == expectedDirectory.path,
            resolvedDirectoryIsInsideAppCache(
                directory,
                cacheRoot: cacheRoot,
                fileManager: fileManager
            ),
            fileManager.fileExists(atPath: directory.path)
        else {
            return .empty
        }

        let resolvedRoot = directory.resolvingSymlinksInPath()
        var removedBytes: Int64 = 0
        var removedNames: [String] = []

        for relativePath in knownStaleWhisperModelRelativePaths {
            let candidate = directory.appendingPathComponent(relativePath).standardizedFileURL
            guard fileManager.fileExists(atPath: candidate.path),
                  !containsSymbolicLinkAlongRelativePath(
                      relativePath,
                      from: directory,
                      fileManager: fileManager
                  )
            else {
                continue
            }

            let resolvedCandidate = candidate.resolvingSymlinksInPath()
            guard resolvedCandidate.path.hasPrefix(resolvedRoot.path + "/") else {
                continue
            }

            let bytes = directorySize(at: candidate, fileManager: fileManager)
            try fileManager.removeItem(at: candidate)
            removedBytes += bytes
            removedNames.append(candidate.lastPathComponent)
        }

        return ModelCacheCleanupResult(
            removedBytes: removedBytes,
            removedNames: removedNames
        )
    }

    private static func containsSymbolicLinkAlongRelativePath(
        _ relativePath: String,
        from baseDirectory: URL,
        fileManager: FileManager
    ) -> Bool {
        var current = baseDirectory.standardizedFileURL
        for component in relativePath.split(separator: "/").map(String.init) {
            current = current.appendingPathComponent(component)
            if isSymbolicLink(at: current, fileManager: fileManager) {
                return true
            }
        }
        return false
    }

    static func removeReclaimableCaches(
        includeWhisper: Bool,
        fileManager: FileManager = .default,
        fluidAudioModelsDirectory: URL = defaultFluidAudioModelsDirectory(),
        transcriptedCacheDirectory: URL = defaultTranscriptedCacheDirectory(),
        whisperModelsDirectory: URL = defaultWhisperModelsDirectory(),
        modelsRootDirectory: URL = defaultLocalModelsDirectory(),
        userDefaults: UserDefaults = .standard
    ) throws -> ModelCacheCleanupResult {
        var result = try removeKnownStaleFluidAudioModels(
            fileManager: fileManager,
            fluidAudioModelsDirectory: fluidAudioModelsDirectory,
            userDefaults: userDefaults
        )

        if includeWhisper {
            result = result.merging(try removeWhisperModels(
                fileManager: fileManager,
                transcriptedCacheDirectory: transcriptedCacheDirectory,
                whisperModelsDirectory: whisperModelsDirectory
            ))
        } else {
            result = result.merging(try removeKnownStaleWhisperModels(
                fileManager: fileManager,
                transcriptedCacheDirectory: transcriptedCacheDirectory,
                whisperModelsDirectory: whisperModelsDirectory
            ))
        }
        result = result.merging(try removeWritingModels(
            fileManager: fileManager,
            modelsRootDirectory: modelsRootDirectory
        ))
        return result
    }

    /// Leftover GGUF models downloaded by older builds that included local
    /// writing autocomplete. Kept inspectable and removable from Settings >
    /// Library > Free up space.
    static func defaultWritingModelsDirectory() -> URL {
        writingModelsDirectory(in: defaultLocalModelsDirectory())
    }

    static func writingModelsDirectory(in modelsRoot: URL) -> URL {
        modelsRoot.appendingPathComponent("writing", isDirectory: true)
    }

    /// Removes only `<models>/writing`, and only when neither it nor the
    /// models folder is a symlink pointing elsewhere.
    static func removeWritingModels(
        fileManager: FileManager = .default,
        modelsRootDirectory: URL = defaultLocalModelsDirectory()
    ) throws -> ModelCacheCleanupResult {
        let root = modelsRootDirectory.standardizedFileURL
        let directory = writingModelsDirectory(in: root).standardizedFileURL
        guard !isSymbolicLink(at: root, fileManager: fileManager),
              !isSymbolicLink(at: directory, fileManager: fileManager),
              directory.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/"),
              fileManager.fileExists(atPath: directory.path)
        else {
            return .empty
        }
        let bytes = directorySize(at: directory, fileManager: fileManager)
        try fileManager.removeItem(at: directory)
        return ModelCacheCleanupResult(removedBytes: bytes, removedNames: ["old writing models"])
    }

    /// Where the on-device meeting titles model lives. The model store in
    /// `Sources/Meeting` reads this too, so the path has one home.
    static func defaultMeetingTitlesModelsDirectory() -> URL {
        meetingTitlesModelsDirectory(in: defaultLocalModelsDirectory())
    }

    static func meetingTitlesModelsDirectory(in modelsRoot: URL) -> URL {
        modelsRoot.appendingPathComponent("meeting-titles", isDirectory: true)
    }

    /// Removes only `<models>/meeting-titles`, and only when neither it nor
    /// the models folder is a link that points somewhere else.
    static func removeMeetingTitlesModels(
        fileManager: FileManager = .default,
        modelsRootDirectory: URL = defaultLocalModelsDirectory()
    ) throws -> ModelCacheCleanupResult {
        let root = modelsRootDirectory.standardizedFileURL
        let directory = meetingTitlesModelsDirectory(in: root).standardizedFileURL
        guard !isSymbolicLink(at: root, fileManager: fileManager),
              !isSymbolicLink(at: directory, fileManager: fileManager),
              directory.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/"),
              fileManager.fileExists(atPath: directory.path)
        else {
            return .empty
        }
        let bytes = directorySize(at: directory, fileManager: fileManager)
        try fileManager.removeItem(at: directory)
        return ModelCacheCleanupResult(removedBytes: bytes, removedNames: ["meeting titles model"])
    }

    /// Where the agent search model lives. The path's one home is
    /// `AgentSearchPaths.modelsFolderPath`, which the helper shares.
    static func defaultAgentSearchModelsDirectory() -> URL {
        agentSearchModelsDirectory(in: defaultLocalModelsDirectory())
    }

    static func agentSearchModelsDirectory(in modelsRoot: URL) -> URL {
        modelsRoot.appendingPathComponent(
            (AgentSearchPaths.modelsFolderPath as NSString).lastPathComponent,
            isDirectory: true
        )
    }

    /// Removes only `<models>/agent-search`, and only when neither it nor
    /// the models folder is a link that points somewhere else.
    static func removeAgentSearchModels(
        fileManager: FileManager = .default,
        modelsRootDirectory: URL = defaultLocalModelsDirectory()
    ) throws -> ModelCacheCleanupResult {
        let root = modelsRootDirectory.standardizedFileURL
        let directory = agentSearchModelsDirectory(in: root).standardizedFileURL
        guard !isSymbolicLink(at: root, fileManager: fileManager),
              !isSymbolicLink(at: directory, fileManager: fileManager),
              directory.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/"),
              fileManager.fileExists(atPath: directory.path)
        else {
            return .empty
        }
        let bytes = directorySize(at: directory, fileManager: fileManager)
        try fileManager.removeItem(at: directory)
        return ModelCacheCleanupResult(removedBytes: bytes, removedNames: ["agent search model"])
    }

    static func directorySize(at url: URL, fileManager: FileManager = .default) -> Int64 {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        guard isDirectory.boolValue else { return fileSize(at: url) }
        var total: Int64 = 0
        walkRegularFiles(rootPath: canonicalPath(of: url), fileManager: fileManager) { _, _, size in
            total += size
        }
        return total
    }

    private static func fileSize(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: sizeResourceKeySet)
        guard values?.isRegularFile == true else { return 0 }
        return Int64(values?.fileSize ?? 0)
    }

    private static func hasCompleteParakeetModel(at directory: URL, variant: ParakeetModelVariant, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              !isSymbolicLink(at: directory, fileManager: fileManager)
        else {
            return false
        }

        // FluidAudio 0.15.x renamed the joint model directory. Checking the
        // legacy name here makes a complete current cache look incomplete and
        // can trigger the existing-install prefetch on every launch.
        for name in variant.requiredModelDirectoryNames {
            let modelDirectory = directory.appendingPathComponent(name, isDirectory: true)
            guard fileManager.fileExists(atPath: modelDirectory.path, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  !isSymbolicLink(at: modelDirectory, fileManager: fileManager)
            else {
                return false
            }

            let coreMLData = modelDirectory.appendingPathComponent("coremldata.bin")
            guard isRegularNonSymlinkFile(at: coreMLData, fileManager: fileManager) else {
                return false
            }
        }

        return variant.requiredFileNames.allSatisfy { name in
            isRegularNonSymlinkFile(at: directory.appendingPathComponent(name), fileManager: fileManager)
        }
    }

    private static func isRegularNonSymlinkFile(at url: URL, fileManager: FileManager) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        return values?.isRegularFile == true && values?.isSymbolicLink != true && (values?.fileSize ?? 0) > 0
    }

    private static func resolvedDirectoryIsInsideAppCache(
        _ directory: URL,
        cacheRoot: URL,
        fileManager: FileManager
    ) -> Bool {
        let whisperKitDirectory = cacheRoot
            .appendingPathComponent("whisperkit", isDirectory: true)
            .standardizedFileURL
        let checkedDirectories = [cacheRoot, whisperKitDirectory, directory]

        for url in checkedDirectories {
            if isSymbolicLink(at: url, fileManager: fileManager) {
                return false
            }
        }

        let resolvedRoot = cacheRoot.resolvingSymlinksInPath()
        let resolvedDirectory = directory.resolvingSymlinksInPath()
        let resolvedRootPath = resolvedRoot.path
        return resolvedDirectory.path == resolvedRootPath
            || resolvedDirectory.path.hasPrefix(resolvedRootPath + "/")
    }

    private static func isSymbolicLink(at url: URL, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey])
        return values?.isSymbolicLink == true
    }

    private static func defaultFluidAudioModelsDirectory() -> URL {
        applicationSupportDirectory()
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    /// Home of script-installed experimental models (Parakeet Ultra), kept
    /// out of FluidAudio's cache so its downloads and cleanups never touch them.
    static func defaultLocalModelsDirectory() -> URL {
        FileManager.default.transcriptedAppSupportRootURL
            .appendingPathComponent("models", isDirectory: true)
    }

    private static func defaultTranscriptedCacheDirectory() -> URL {
        FileManager.default.transcriptedAppSupportRootURL
            .appendingPathComponent("cache", isDirectory: true)
    }

    private static func defaultWhisperModelsDirectory() -> URL {
        defaultTranscriptedCacheDirectory()
            .appendingPathComponent("whisperkit", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
    }

    private static func applicationSupportDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
    }
}
