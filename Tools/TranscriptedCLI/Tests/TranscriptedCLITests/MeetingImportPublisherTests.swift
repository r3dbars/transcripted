import Foundation
import XCTest
@testable import transcripted_cli

final class MeetingImportPublisherTests: XCTestCase {
    private let captureID = UUID(uuidString: "3D7EDB0D-436A-449E-8B11-BA21416AF384")!
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - Atomic Publish & Retained Audio

    func testPublishesMarkdownAndRetainsIndependentAudioCopy() throws {
        try withRoot { root in
            let plainDir = root.appendingPathComponent("no-audio")
            let receipt = try publish(in: plainDir)
            XCTAssertEqual(try readUTF8(receipt.transcriptPath), "# Synthetic meeting\n")
            XCTAssertNil(receipt.audioPath)
            XCTAssertEqual(receipt.captureID, captureID.uuidString)
            XCTAssertFalse(FileManager.default.fileExists(atPath: plainDir.appendingPathComponent("audio").path))
            XCTAssertEqual(try children(plainDir).count, 1)
            XCTAssertEqual(try permissions(receipt.transcriptPath.asFileURL), 0o600)
            let decoded = try JSONDecoder().decode(MeetingImportReceipt.self, from: JSONEncoder().encode(receipt))
            XCTAssertEqual(decoded.transcriptPath, receipt.transcriptPath)
            XCTAssertNil(decoded.audioPath)

            let source = try makeSource(in: root)
            let original = try Data(contentsOf: source)
            let before = try FileManager.default.attributesOfItem(atPath: source.path)
            let withAudio = try publish(in: root.appendingPathComponent("meetings"), audio: source)
            let retained = try XCTUnwrap(withAudio.audioPath).asFileURL
            XCTAssertEqual(retained.lastPathComponent, "system_audio.wav")
            XCTAssertEqual(
                retained.deletingLastPathComponent().lastPathComponent,
                withAudio.transcriptPath.asFileURL.deletingPathExtension().lastPathComponent + "_audio"
            )
            XCTAssertEqual(try Data(contentsOf: retained), original)
            XCTAssertEqual(try Data(contentsOf: source), original)
            XCTAssertEqual(try permissions(retained), 0o600)
            let after = try FileManager.default.attributesOfItem(atPath: source.path)
            XCTAssertEqual(after[.posixPermissions] as? NSNumber, before[.posixPermissions] as? NSNumber)
            XCTAssertEqual(after[.modificationDate] as? Date, before[.modificationDate] as? Date)
            XCTAssertNotEqual(
                after[.systemFileNumber] as? NSNumber,
                try FileManager.default.attributesOfItem(atPath: retained.path)[.systemFileNumber] as? NSNumber
            )
        }
    }

    func testDuplicateIdentityRefusesOverwriteAndConcurrentPublishHasOneWinner() throws {
        try withRoot { root in
            let receipt = try publish(in: root)
            XCTAssertThrowsError(try publish(in: root, markdown: "replacement"))
            XCTAssertEqual(try readUTF8(receipt.transcriptPath), "# Synthetic meeting\n")
            XCTAssertEqual(try children(root).count, 1, "Failed publication must remove its staging file")

            let second = try MeetingImportPublisher.publish(
                markdown: "# Second synthetic meeting\n", normalizedAudioURL: nil,
                outputDirectory: root, title: "Synthetic", captureID: UUID(), date: date
            )
            XCTAssertNotEqual(receipt.transcriptPath, second.transcriptPath)
            XCTAssertEqual(try children(root).count, 2)
        }

        try assertConcurrentPublications(retainAudio: false)
        try assertConcurrentPublications(retainAudio: true)
    }

    // MARK: - Filename Sanitization & Collisions

    func testPlainAndDatedFilenameSanitizationAndCollisionFallback() throws {
        let saved = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/Los_Angeles")!
        defer { NSTimeZone.default = saved }

        try withRoot { root in
            let dated = try publish(in: root.appendingPathComponent("dated"))
            XCTAssertTrue(dated.transcriptPath.asFileURL.lastPathComponent.hasPrefix("2023-11-14_14-13-20 "))

            let notes = root.appendingPathComponent("notes")
            let source = try makeSource(in: root)
            let plain = try MeetingImportPublisher.publish(
                markdown: "# Synthetic meeting\n", normalizedAudioURL: source, outputDirectory: notes,
                title: "Voice memo", captureID: captureID, date: date, plainFilename: true
            )
            XCTAssertEqual(plain.transcriptPath.asFileURL.lastPathComponent, "Voice memo.md")
            XCTAssertEqual(try XCTUnwrap(plain.audioPath).asFileURL.deletingLastPathComponent().lastPathComponent, "Voice memo_audio")

            let dotTitle = try MeetingImportPublisher.publish(
                markdown: "# Synthetic meeting\n", normalizedAudioURL: nil, outputDirectory: notes,
                title: "..", captureID: captureID, date: date, plainFilename: true
            )
            XCTAssertEqual(dotTitle.transcriptPath.asFileURL.lastPathComponent, "Meeting.md")

            let collidingDir = root.appendingPathComponent("collide")
            try FileManager.default.createDirectory(at: collidingDir, withIntermediateDirectories: true)
            let existing = collidingDir.appendingPathComponent("Voice memo.md")
            try Data("keep me\n".utf8).write(to: existing)
            let fallback = try MeetingImportPublisher.publish(
                markdown: "# Synthetic meeting\n", normalizedAudioURL: source, outputDirectory: collidingDir,
                title: "Voice memo", captureID: captureID, date: date, plainFilename: true
            )
            XCTAssertEqual(fallback.transcriptPath.asFileURL.lastPathComponent, "Voice memo_\(captureID.uuidString.lowercased()).md")
            XCTAssertEqual(try readUTF8(existing), "keep me\n")
            XCTAssertEqual(
                try children(collidingDir.appendingPathComponent("audio")).map(\.lastPathComponent),
                ["Voice memo_\(captureID.uuidString.lowercased())_audio"]
            )

            let unicodeDir = root.appendingPathComponent("unicode")
            let unicode = try publish(in: unicodeDir, title: "Café 東京 👩🏽‍💻 / .. \\ :\n" + String(repeating: "é", count: 300))
            let file = unicode.transcriptPath.asFileURL
            XCTAssertEqual(file.deletingLastPathComponent().path, unicodeDir.resolvingSymlinksInPath().path)
            XCTAssertTrue(file.lastPathComponent.contains("Café 東京 👩🏽‍💻"))
            XCTAssertTrue(file.lastPathComponent.contains(captureID.uuidString.lowercased()))
            XCTAssertFalse(file.lastPathComponent.contains("/"))
            XCTAssertFalse(file.lastPathComponent.contains("\\"))
            XCTAssertFalse(file.lastPathComponent.contains(":"))
            XCTAssertLessThan(file.lastPathComponent.decomposedStringWithCanonicalMapping.utf8.count, 255)
        }
    }

    // MARK: - Symlink Refusal

    func testSymlinkedRootResolvesCanonicallyWhileChildSymlinksAreRefused() throws {
        try withRoot { root in
            let real = root.appendingPathComponent("real")
            let alias = root.appendingPathComponent("alias")
            try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
            let receipt = try publish(in: alias)
            XCTAssertEqual(receipt.transcriptPath.asFileURL.deletingLastPathComponent().path, real.resolvingSymlinksInPath().path)

            let source = try makeSource(in: root)
            let output = root.appendingPathComponent("meetings")
            let outside = root.appendingPathComponent("outside")
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let sentinel = outside.appendingPathComponent("keep.txt")
            try Data("keep".utf8).write(to: sentinel)
            try FileManager.default.createSymbolicLink(at: output.appendingPathComponent("audio"), withDestinationURL: outside)
            XCTAssertThrowsError(try publish(in: output, audio: source))
            XCTAssertEqual(try readUTF8(sentinel), "keep")
            XCTAssertEqual(try children(outside).count, 1)

            let destination = receipt.transcriptPath.asFileURL
            try FileManager.default.removeItem(at: destination)
            try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: sentinel)
            XCTAssertThrowsError(try publish(in: real))
            XCTAssertEqual(try readUTF8(sentinel), "keep")
            XCTAssertTrue(try destination.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
        }
    }

    func testAudioDirectorySwapBeforeCommitDoesNotFollowReplacementSymlink() throws {
        try withRoot { root in
            let source = try makeSource(in: root)
            let output = root.appendingPathComponent("meetings")
            let outside = root.appendingPathComponent("outside")
            let moved = root.appendingPathComponent("moved-audio")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let sentinel = outside.appendingPathComponent("keep.txt")
            try Data("keep".utf8).write(to: sentinel)
            XCTAssertThrowsError(try MeetingImportPublisher.publish(
                markdown: "# Synthetic meeting\n", normalizedAudioURL: source,
                outputDirectory: output, title: "Synthetic", captureID: captureID, date: date,
                beforeCommit: {
                    let audio = output.appendingPathComponent("audio")
                    try FileManager.default.moveItem(at: audio, to: moved)
                    try FileManager.default.createSymbolicLink(at: audio, withDestinationURL: outside)
                }
            ))
            XCTAssertEqual(try readUTF8(sentinel), "keep")
            XCTAssertEqual(try children(outside).count, 1)
            XCTAssertTrue(try children(moved).isEmpty, "Cleanup follows the owned directory descriptor")
            XCTAssertEqual(try children(output).map(\.lastPathComponent), ["audio"])
        }
    }

    // MARK: - Rollback, Permissions & Cancellation

    func testCollisionCopyFailureAndExistingPermissionsRollbackCleanly() throws {
        try withRoot { root in
            let source = try makeSource(in: root)
            let original = try Data(contentsOf: source)
            let output = root.appendingPathComponent("meetings")
            let existing = try publish(in: output)
            XCTAssertThrowsError(try publish(in: output, audio: source, markdown: "replacement"))
            XCTAssertEqual(try readUTF8(existing.transcriptPath), "# Synthetic meeting\n")
            XCTAssertTrue(try children(output.appendingPathComponent("audio")).isEmpty)
            XCTAssertFalse(try children(output).contains { $0.lastPathComponent.hasPrefix(".") })
            XCTAssertEqual(try Data(contentsOf: source), original)

            let copyFailDir = root.appendingPathComponent("copy-fail")
            XCTAssertThrowsError(try publish(in: copyFailDir, audio: root.appendingPathComponent("missing.wav")))
            XCTAssertEqual(try children(copyFailDir).map(\.lastPathComponent), ["audio"])
            XCTAssertTrue(try children(copyFailDir.appendingPathComponent("audio")).isEmpty)

            let permDir = root.appendingPathComponent("perms")
            let permAudio = permDir.appendingPathComponent("audio")
            try FileManager.default.createDirectory(at: permAudio, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: permDir.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: permAudio.path)
            _ = try publish(in: permDir, audio: source)
            XCTAssertEqual(try permissions(permDir), 0o755)
            XCTAssertEqual(try permissions(permAudio), 0o750)
        }
    }

    func testCancellationBeforeAndAtCommitRollsBackWithoutSideEffects() async throws {
        try await withAsyncRoot { root in
            let preOutput = root.appendingPathComponent("pre-cancel")
            let id = captureID
            let preCancelled = await Task.detached { () -> Bool in
                withUnsafeCurrentTask { $0?.cancel() }
                do {
                    _ = try MeetingImportPublisher.publish(markdown: "# Cancelled\n", normalizedAudioURL: nil, outputDirectory: preOutput, title: "Cancelled", captureID: id)
                    return false
                } catch is CancellationError { return true } catch { return false }
            }.value
            XCTAssertTrue(preCancelled)
            XCTAssertFalse(FileManager.default.fileExists(atPath: preOutput.path))

            let source = try makeSource(in: root)
            let original = try Data(contentsOf: source)
            let commitOutput = root.appendingPathComponent("commit-cancel")
            let existing = try publish(in: commitOutput, title: "Keep this meeting")
            let recorded = date
            let commitCancelled = await Task.detached { () -> Bool in
                do {
                    _ = try MeetingImportPublisher.publish(
                        markdown: "# Cancelled\n", normalizedAudioURL: source, outputDirectory: commitOutput,
                        title: "Cancelled", captureID: id, date: recorded,
                        beforeCommit: { withUnsafeCurrentTask { $0?.cancel() } }
                    )
                    return false
                } catch is CancellationError { return true } catch { return false }
            }.value
            XCTAssertTrue(commitCancelled)
            XCTAssertEqual(try Data(contentsOf: source), original)
            XCTAssertEqual(try readUTF8(existing.transcriptPath), "# Synthetic meeting\n")
            XCTAssertEqual(try children(commitOutput).filter { $0.pathExtension == "md" }.count, 1)
            XCTAssertTrue(try children(commitOutput.appendingPathComponent("audio")).isEmpty)
            XCTAssertFalse(try children(commitOutput).contains { $0.lastPathComponent.hasPrefix(".") })
        }
    }

    // MARK: - Helpers

    private func assertConcurrentPublications(retainAudio: Bool) throws {
        try withRoot { root in
            let source = retainAudio ? try makeSource(in: root) : nil
            let output = root.appendingPathComponent("meetings")
            let results = PublisherResults()
            let id = captureID
            let recorded = date
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                do {
                    let receipt = try MeetingImportPublisher.publish(
                        markdown: "# Concurrent synthetic meeting\n", normalizedAudioURL: source,
                        outputDirectory: output, title: "Concurrent", captureID: id, date: recorded
                    )
                    results.record(receipt)
                } catch { results.recordFailure() }
            }
            XCTAssertEqual(results.receipts.count, 1)
            XCTAssertEqual(results.failures, 7)
            let winner = try XCTUnwrap(results.receipts.first)
            XCTAssertEqual(try readUTF8(winner.transcriptPath), "# Concurrent synthetic meeting\n")
            XCTAssertFalse(try children(output).contains { $0.lastPathComponent.hasPrefix(".") })
            if let source {
                XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(winner.audioPath).asFileURL), try Data(contentsOf: source))
                XCTAssertEqual(try children(output.appendingPathComponent("audio")).count, 1)
            }
        }
    }

    private func publish(in directory: URL, audio: URL? = nil, title: String = "Synthetic", markdown: String = "# Synthetic meeting\n") throws -> MeetingImportReceipt {
        try MeetingImportPublisher.publish(markdown: markdown, normalizedAudioURL: audio, outputDirectory: directory, title: title, captureID: captureID, date: date)
    }

    private func withRoot(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MeetingImportPublisherTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func withAsyncRoot(_ body: (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MeetingImportPublisherTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root)
    }

    private func makeSource(in directory: URL) throws -> URL {
        let source = directory.appendingPathComponent("synthetic-normalized.wav")
        try Data((0..<4096).map { UInt8($0 % 256) }).write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o644, .modificationDate: date], ofItemAtPath: source.path)
        return source
    }

    private func readUTF8(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }
    private func readUTF8(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
    private func children(_ directory: URL) throws -> [URL] { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
    private func permissions(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber).intValue
    }
}

private extension String { var asFileURL: URL { URL(fileURLWithPath: self) } }

private final class PublisherResults: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var receipts: [MeetingImportReceipt] = []
    private(set) var failures = 0
    func record(_ receipt: MeetingImportReceipt) { lock.lock(); defer { lock.unlock() }; receipts.append(receipt) }
    func recordFailure() { lock.lock(); defer { lock.unlock() }; failures += 1 }
}
