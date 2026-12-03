import Foundation

func testDictationAudioRetentionPolicy() {
    runSuite("Live dictation retention honors a policy relaxation during inventory") {
        for current in [DictationAudioKeepWindow.thirtyDays, .forever] {
            do {
                let fixture = try DictationRetentionFixture()
                defer { fixture.close() }
                let policy = DictationRetentionPolicy(.sevenDays)
                let fm = DictationRetentionFileManager(audio: fixture.audioFolder, changeOnSecondFile: false) { policy.set(current) }
                let removed = DictationAudioArchive.prune(
                    window: .sevenDays, now: DictationRetentionFixture.now,
                    dictationsFolder: fixture.root, fileManager: fm,
                    currentKeepWindow: { policy.current }
                )
                assertTrue(fm.didInterleave, "the setting changed after the file inventory was read")
                assertEqual(removed, 0, "an obsolete seven-day window cannot delete a twenty-day take")
                assertTrue(FileManager.default.fileExists(atPath: fixture.audio.path))
            } catch { assertTrue(false, "owned dictation inventory fixture failed: \(error)") }
        }
    }
    runSuite("A policy relaxation protects remaining dictation files in the same sweep") {
        do {
            let fixture = try DictationRetentionFixture()
            defer { fixture.close() }
            let second = try fixture.addTake()
            let policy = DictationRetentionPolicy(.sevenDays)
            let fm = DictationRetentionFileManager(audio: fixture.audioFolder, changeOnSecondFile: true) { policy.set(.forever) }
            let removed = DictationAudioArchive.prune(
                window: .sevenDays, now: DictationRetentionFixture.now,
                dictationsFolder: fixture.root, fileManager: fm, currentKeepWindow: { policy.current }
            )
            assertTrue(fm.didInterleave, "the setting changed before the second file's decision")
            assertEqual(removed, 1, "the first authorized deletion does not freeze the remaining policy")
            assertEqual([fixture.audio, second].filter { FileManager.default.fileExists(atPath: $0.path) }.count, 1)
        } catch { assertTrue(false, "owned dictation sweep fixture failed: \(error)") }
    }
    runSuite("An explicit custom-library dictation purge keeps its fixed API window") {
        for window in [DictationAudioKeepWindow.sevenDays, .forever, .off] {
            do {
                let fixture = try DictationRetentionFixture()
                defer { fixture.close() }
                let removed = DictationAudioArchive.prune(
                    window: window, now: DictationRetentionFixture.now, dictationsFolder: fixture.root
                )
                assertEqual(removed, window == .forever ? 0 : 1)
                assertEqual(FileManager.default.fileExists(atPath: fixture.audio.path), window == .forever)
            } catch { assertTrue(false, "owned explicit dictation fixture failed: \(error)") }
        }
    }
    runSuite("Cancelling launch retention during inventory or deletion preserves the remaining takes") {
        for duringDeletion in [false, true] {
            do {
                let fixture = try DictationRetentionFixture()
                defer { fixture.close() }
                let second = try fixture.addTake()
                var cancelled = false
                let manager = DictationRetentionFileManager(
                    audio: fixture.audioFolder, changeOnSecondFile: duringDeletion
                ) { cancelled = true }
                let removed = DictationAudioArchive.prune(
                    window: .sevenDays, now: DictationRetentionFixture.now, dictationsFolder: fixture.root,
                    fileManager: manager, isCancelled: { cancelled }
                )
                let remaining = [fixture.audio, second].filter { FileManager.default.fileExists(atPath: $0.path) }
                assertTrue(manager.didInterleave)
                assertEqual(removed, duringDeletion ? 1 : 0)
                assertEqual(remaining.count, 2 - removed)
                let manuallyRemoved = DictationAudioArchive.prune(window: .off, dictationsFolder: fixture.root)
                assertEqual(manuallyRemoved, remaining.count)
            } catch { assertTrue(false, "owned launch cancellation fixture failed: \(error)") }
        }
    }
    runSuite("A tighter retention window after a clean inventory still prunes eligible takes") {
        do {
            let fixture = try DictationRetentionFixture()
            defer { fixture.close() }
            let policy = DictationRetentionPolicy(.thirtyDays)
            let manager = DictationRetentionFileManager(audio: fixture.audioFolder, changeOnSecondFile: false) { policy.set(.sevenDays) }
            let removed = DictationAudioArchive.prune(
                window: .thirtyDays, now: DictationRetentionFixture.now, dictationsFolder: fixture.root,
                fileManager: manager, currentKeepWindow: { policy.current }
            )
            assertTrue(manager.didInterleave)
            assertEqual(removed, 1)
            assertFalse(FileManager.default.fileExists(atPath: fixture.audio.path))
        } catch { assertTrue(false, "owned policy tightening fixture failed: \(error)") }
    }
    runSuite("Retention does not delete from a replacement archive directory") {
        for useSymlink in [false, true] {
            do {
                let fixture = try DictationRetentionFixture()
                defer { fixture.close() }
                let other = try DictationRetentionFixture()
                defer { other.close() }
                let fm = FileManager.default
                let otherTake = other.audioFolder.appendingPathComponent(fixture.audio.lastPathComponent)
                try fm.copyItem(at: fixture.audio, to: otherTake)
                let manager = DictationRetentionFileManager(audio: fixture.audioFolder, changeOnSecondFile: false) {
                    do {
                        try fm.moveItem(at: fixture.audioFolder, to: fixture.root.appendingPathComponent("previous"))
                        if useSymlink {
                            try fm.createSymbolicLink(at: fixture.audioFolder, withDestinationURL: other.audioFolder)
                        } else {
                            try fm.moveItem(at: other.audioFolder, to: fixture.audioFolder)
                        }
                    } catch { assertTrue(false, "fixture must swap the archive during inventory: \(error)") }
                }
                let removed = DictationAudioArchive.prune(window: .off, dictationsFolder: fixture.root, fileManager: manager)
                assertTrue(manager.didInterleave)
                assertEqual(removed, 0)
                assertTrue(fm.fileExists(atPath: fixture.audio.path))
            } catch { assertTrue(false, "owned archive replacement fixture failed: \(error)") }
        }
    }
    runSuite("Replacing an expired take preserves the new file") {
        do {
            let fixture = try DictationRetentionFixture()
            defer { fixture.close() }
            let replacement = fixture.root.appendingPathComponent("new-take")
            let bytes = Data("new capture".utf8)
            try bytes.write(to: replacement)
            let fm = FileManager.default
            var policyReads = 0
            let removed = DictationAudioArchive.prune(
                window: .sevenDays, now: DictationRetentionFixture.now, dictationsFolder: fixture.root,
                currentKeepWindow: {
                    policyReads += 1
                    if policyReads == 2 {
                        do {
                            try fm.removeItem(at: fixture.audio)
                            try fm.moveItem(at: replacement, to: fixture.audio)
                        } catch { assertTrue(false, "fixture must replace the expired take: \(error)") }
                    }
                    return .sevenDays
                }
            )
            assertEqual(removed, 0)
            assertEqual(try Data(contentsOf: fixture.audio), bytes)
        } catch { assertTrue(false, "owned replacement take fixture failed: \(error)") }
    }
    runSuite("Pending committed dictation retention rechecks policy after receipt inventory") {
        for (current, committed) in [(DictationAudioKeepWindow.thirtyDays, true), (.forever, true), (.sevenDays, true), (.off, false)] {
            do {
                let fixture = try DictationRetentionFixture()
                defer { fixture.close() }
                let pending = fixture.root.appendingPathComponent("recovery", isDirectory: true)
                let dictations = fixture.root.appendingPathComponent("pending-dictations", isDirectory: true)
                try FileManager.default.createDirectory(at: dictations, withIntermediateDirectories: true)
                guard let recovery = try DictationStoppedAudioRecoveryStore.persist(
                    samples16k: [0.1, -0.1], sessionID: UUID(),
                    createdAt: DictationRetentionFixture.now.addingTimeInterval(-20 * 86_400),
                    retentionRequested: true, directory: pending
                ) else { assertTrue(false, "the owned checkpoint must persist"); continue }
                // A blocked destination leaves a real committed-text receipt
                // and its protected checkpoint for maintenance to handle.
                try Data("owned archive blocker".utf8).write(to: dictations.appendingPathComponent("audio"))
                if committed {
                    let transcript = dictations.appendingPathComponent("day.md")
                    let saved = DictationTranscriptPersistenceResult.measure {
                        try Data("synthetic saved dictation".utf8).write(to: transcript)
                        return SavedDictationTranscript(url: transcript, title: "Synthetic")
                    }
                    let retired = DictationStoppedAudioRecoveryStore.retire(
                        recovery, afterSaving: saved,
                        keptAudioRelativePath: DictationAudioArchive.relativePath(for: recovery.sessionID),
                        dictationsFolder: dictations, compressKeptAudio: { _ in assertTrue(false, "the blocked archive cannot compress") }
                    )
                    assertFalse(retired, "the checkpoint remains pending after archive failure")
                }
                let policy = DictationRetentionPolicy(.sevenDays)
                if committed && current == .sevenDays {
                    var cancelled = false
                    let cancelling = DictationPendingPolicyFileManager(folder: pending) { cancelled = true }
                    let retired = DictationStoppedAudioRecoveryStore.retryPendingAudioRetention(
                        directory: pending, dictationsFolder: dictations, window: .sevenDays,
                        isCancelled: { cancelled }, now: DictationRetentionFixture.now, fileManager: cancelling,
                        onDiscard: { _ in assertTrue(false, "cancellation must preserve the committed checkpoint") }
                    )
                    assertTrue(cancelling.didInterleave)
                    assertEqual(retired, 0)
                    assertTrue(FileManager.default.fileExists(atPath: recovery.url.path))
                }
                let fm = DictationPendingPolicyFileManager(folder: pending) { policy.set(current) }
                var discarded = 0
                let removed = DictationStoppedAudioRecoveryStore.retryPendingAudioRetention(
                    directory: pending, dictationsFolder: dictations, window: .sevenDays,
                    currentKeepWindow: { policy.current }, now: DictationRetentionFixture.now,
                    fileManager: fm, onDiscard: { _ in discarded += 1 },
                    compressKeptAudio: { _ in assertTrue(false, "the blocked archive cannot compress") }
                )
                let shouldRemove = committed && current == .sevenDays
                assertTrue(fm.didInterleave, "the policy changes after the receipt inventory")
                assertEqual(removed, shouldRemove ? 1 : 0)
                assertEqual(discarded, shouldRemove ? 1 : 0)
                assertEqual(FileManager.default.fileExists(atPath: recovery.url.path), !shouldRemove,
                            "relaxed policy and uncommitted text keep the checkpoint")
                assertEqual(FileManager.default.fileExists(atPath: recovery.url.deletingPathExtension().appendingPathExtension("json").path), !shouldRemove,
                            "the matching receipt follows the protected checkpoint")
            } catch { assertTrue(false, "owned pending dictation fixture failed: \(error)") }
        }
    }
}

private struct DictationRetentionFixture {
    static let now = Date(timeIntervalSince1970: 1_790_000_000)
    let root: URL
    let audioFolder: URL
    let audio: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("DictationRetentionPolicy-\(UUID().uuidString)", isDirectory: true)
        audioFolder = root.appendingPathComponent("audio", isDirectory: true)
        audio = audioFolder.appendingPathComponent("\(UUID().uuidString.lowercased()).m4a")
        try FileManager.default.createDirectory(at: audioFolder, withIntermediateDirectories: true)
        try writeTake(audio)
    }
    func addTake() throws -> URL {
        let url = audioFolder.appendingPathComponent("\(UUID().uuidString.lowercased()).m4a")
        try writeTake(url)
        return url
    }
    private func writeTake(_ url: URL) throws {
        try Data("synthetic retained take".utf8).write(to: url)
        let date = Self.now.addingTimeInterval(-20 * 86_400)
        try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
    }
    func close() {
        guard root.lastPathComponent.hasPrefix("DictationRetentionPolicy-"),
              root.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL else {
            preconditionFailure("refusing unowned dictation fixture cleanup")
        }
        try? FileManager.default.removeItem(at: root)
    }
}

private final class DictationRetentionPolicy {
    private var window: DictationAudioKeepWindow
    init(_ window: DictationAudioKeepWindow) { self.window = window }
    var current: DictationAudioKeepWindow { window }
    func set(_ window: DictationAudioKeepWindow) { self.window = window }
}

private final class DictationRetentionFileManager: FileManager, @unchecked Sendable {
    private let audio: URL
    private let changeOnSecondFile: Bool
    private let action: () -> Void
    private var fileReads = 0
    private(set) var didInterleave = false
    init(audio: URL, changeOnSecondFile: Bool, action: @escaping () -> Void) {
        self.audio = audio
        self.changeOnSecondFile = changeOnSecondFile
        self.action = action
    }
    override func contentsOfDirectory(atPath path: String) throws -> [String] {
        let names = try super.contentsOfDirectory(atPath: path)
        if path == audio.path, !changeOnSecondFile { didInterleave = true; action() }
        return names
    }
    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        let attributes = try super.attributesOfItem(atPath: path)
        if changeOnSecondFile, URL(fileURLWithPath: path).deletingLastPathComponent() == audio,
           URL(fileURLWithPath: path).pathExtension == "m4a" {
            fileReads += 1
            if fileReads == 2 { didInterleave = true; action() }
        }
        return attributes
    }
}

private final class DictationPendingPolicyFileManager: FileManager, @unchecked Sendable {
    private let folder: URL
    private let action: () -> Void
    private(set) var didInterleave = false
    init(folder: URL, action: @escaping () -> Void) { self.folder = folder; self.action = action }
    override func contentsOfDirectory(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?, options: FileManager.DirectoryEnumerationOptions = []) throws -> [URL] {
        let contents = try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: options)
        if url == folder { didInterleave = true; action() }
        return contents
    }
}
