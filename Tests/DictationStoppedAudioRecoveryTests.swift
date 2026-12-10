import Foundation

// Runs DictationStoppedAudioRecoveryStore against real temp directories: the stopped
// take is saved as a private WAV, stays on disk when its transcript fails to save, and
// launch cleanup only ever deletes the store's own leftovers.

@MainActor
func testDictationStoppedAudioRecovery() async {
    runSuite("Dictation stopped audio recovery writes a valid private WAV") {
        let directory = makeRecoveryTestDirectory("wav")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessionID = UUID(uuidString: "00000000-0000-0000-0000-000000000123")!

        do {
            let recovery = try DictationStoppedAudioRecoveryStore.persist(
                samples16k: [-1, -0.5, 0, 0.5, 1],
                sessionID: sessionID,
                directory: directory
            )
            assertNotNil(recovery, "non-empty stopped audio should be checkpointed")
            guard let recovery else { return }
            let data = try Data(contentsOf: recovery.url)
            assertEqual(String(data: data[0..<4], encoding: .ascii), "RIFF", "recovery audio should use a WAV container")
            assertEqual(String(data: data[8..<12], encoding: .ascii), "WAVE", "recovery audio should identify the WAV format")
            assertEqual(readUInt32LE(data, offset: 24), 16_000, "recovery audio should be stored at the inference sample rate")
            assertEqual(readUInt16LE(data, offset: 34), 16, "recovery audio should use 16-bit PCM")
            assertEqual(readUInt32LE(data, offset: 40), 10, "WAV data length should match the sample count")
            let attributes = try FileManager.default.attributesOfItem(atPath: recovery.url.path)
            let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
            assertEqual(permissions, 0o600, "recovery audio should be owner-only")
            assertEqual(
                DictationStoppedAudioRecoveryStore.recovery(forAudioURL: recovery.url, directory: directory),
                recovery,
                "direct lookup returns the checkpoint that was written"
            )
            let externalURL = directory.appendingPathComponent("imports").appendingPathComponent(recovery.url.lastPathComponent)
            try FileManager.default.createDirectory(at: externalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: recovery.url, to: externalURL)
            assertNil(
                DictationStoppedAudioRecoveryStore.recovery(forAudioURL: externalURL, directory: directory),
                "an imported copy outside the recovery folder must not own the checkpoint"
            )
        } catch {
            assertTrue(false, "recovery WAV should persist: \(error)")
        }
    }

    runSuite("Dictation stopped audio recovery survives failed transcript persistence") {
        let directory = makeRecoveryTestDirectory("retain")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let recovery = try DictationStoppedAudioRecoveryStore.persist(
                samples16k: [0.25, -0.25],
                sessionID: UUID(),
                directory: directory
            )
            let cleaned = DictationStoppedAudioRecoveryStore.cleanup(
                recovery,
                transcriptPersisted: false,
                explicitDiscard: false
            )
            assertFalse(cleaned, "failed transcript persistence must not clean recovery audio")
            assertTrue(FileManager.default.fileExists(atPath: recovery!.url.path), "recovery audio must remain durable")
        } catch {
            assertTrue(false, "recovery audio should persist: \(error)")
        }
    }

    runSuite("Launch cleanup removes half-written leftovers and nothing outside its own files") {
        let parent = makeRecoveryTestDirectory("purge-scope")
        let directory = parent.appendingPathComponent("dictation-audio-recovery", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let fileManager = FileManager.default
        let earlier = Date(timeIntervalSinceReferenceDate: 500)
        let later = Date(timeIntervalSinceReferenceDate: 2_000)
        let launchedAt = Date(timeIntervalSinceReferenceDate: 1_000)
        let shortAudio = recoveryTestWAV(seconds: 2)
        func write(_ name: String, in folder: URL, modified: Date, contents: Data) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try contents.write(to: url)
            try fileManager.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            return url
        }
        func writeText(_ name: String, in folder: URL, modified: Date, contents: String) throws -> URL {
            try write(name, in: folder, modified: modified, contents: Data(contents.utf8))
        }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            // A WAV whose metadata was never written: crash between the two writes.
            let orphanEarlier = try write("dictation_orphan-old.wav", in: directory, modified: earlier, contents: shortAudio)
            // The same, but written after launch: this run's take mid-save.
            let orphanThisRun = try write("dictation_orphan-new.wav", in: directory, modified: later, contents: shortAudio)
            // Unreadable metadata from an earlier run, with its WAV.
            let brokenMetadata = try writeText("dictation_broken.json", in: directory, modified: earlier, contents: "{")
            let brokenAudio = try write("dictation_broken.wav", in: directory, modified: earlier, contents: shortAudio)
            // Metadata that names a file outside the folder.
            let outside = try write("dictation_outside.wav", in: parent, modified: earlier, contents: shortAudio)
            let escaping = try writeText(
                "dictation_escaping.json",
                in: directory,
                modified: earlier,
                contents: #"{"version":1,"sessionID":"00000000-0000-0000-0000-000000000009","createdAt":500,"audioFilename":"../dictation_outside.wav"}"#
            )
            // Not the store's files.
            let unrelated = try write("notes.wav", in: directory, modified: earlier, contents: shortAudio)
            let nestedFolder = directory.appendingPathComponent("dictation_folder.wav", isDirectory: true)
            try fileManager.createDirectory(at: nestedFolder, withIntermediateDirectories: true)

            let removed = DictationStoppedAudioRecoveryStore.purgeLeftovers(createdBefore: launchedAt, directory: directory)

            assertEqual(removed, 3, "the orphan WAV, the broken pair, and the escaping metadata each count once")
            assertFalse(fileManager.fileExists(atPath: orphanEarlier.path), "an earlier run's WAV without metadata is deleted")
            assertTrue(fileManager.fileExists(atPath: orphanThisRun.path), "a WAV written after launch is kept even without metadata")
            assertFalse(fileManager.fileExists(atPath: brokenMetadata.path), "unreadable earlier metadata is deleted")
            assertFalse(fileManager.fileExists(atPath: brokenAudio.path), "with the WAV of the same name")
            assertFalse(fileManager.fileExists(atPath: escaping.path), "metadata pointing outside the folder is itself removed")
            assertTrue(fileManager.fileExists(atPath: outside.path), "but the file it names outside the folder is never deleted")
            assertTrue(fileManager.fileExists(atPath: unrelated.path), "files without the dictation_ prefix are left alone")
            assertTrue(fileManager.fileExists(atPath: nestedFolder.path), "folders are never deleted")
        } catch {
            assertTrue(false, "purge scope fixtures should be written: \(error)")
        }
    }
}

private func makeRecoveryTestDirectory(_ suffix: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("DictationStoppedAudioRecoveryTests-\(suffix)-\(UUID().uuidString)", isDirectory: true)
}

/// A 16 kHz mono 16-bit WAV of silence, shaped like the store's own files.
private func recoveryTestWAV(seconds: Double) -> Data {
    let sampleRate: UInt32 = 16_000
    let dataByteCount = UInt32(seconds * Double(sampleRate)) * 2
    var data = Data()
    func append<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    data.append(contentsOf: "RIFF".utf8)
    append(UInt32(36) + dataByteCount)
    data.append(contentsOf: "WAVEfmt ".utf8)
    append(UInt32(16))
    append(UInt16(1))
    append(UInt16(1))
    append(sampleRate)
    append(sampleRate * 2)
    append(UInt16(2))
    append(UInt16(16))
    data.append(contentsOf: "data".utf8)
    append(dataByteCount)
    data.append(Data(count: Int(dataByteCount)))
    return data
}

private func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
    UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
}

private func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
    UInt32(data[offset])
        | (UInt32(data[offset + 1]) << 8)
        | (UInt32(data[offset + 2]) << 16)
        | (UInt32(data[offset + 3]) << 24)
}