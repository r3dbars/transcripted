import Darwin
import XCTest
@testable import TranscriptedCaptureKit

/// Promises of `CapturePathSecurity`:
///   - missing names read as `.missing`, including under `/private/...` roots;
///   - existing regular files inside the root resolve under either `/private`
///     or non-`/private` spellings, with or without an appended extension;
///   - traversal (`..`), symlinks (in-root or out-of-root), symlinked parent
///     directories escaping the root, directories, and prefix-colliding sibling
///     roots are rejected as `.invalid`.
final class CapturePathSecurityTests: XCTestCase {
    private var root: URL!
    private var base: URL!
    private var outside: URL!

    override func setUpWithError() throws {
        let made = FileManager.default.temporaryDirectory
            .appendingPathComponent("capture-path-security-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        guard let real = realpath(made.path, nil) else {
            throw XCTSkip("Could not resolve the temporary folder")
        }
        defer { free(real) }
        root = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        try XCTSkipUnless(root.path.hasPrefix("/private/"), "Needs a temporary folder under /private")

        base = root.appendingPathComponent("captures", isDirectory: true)
        outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testMissingFileUnderPrivateIsMissing() {
        XCTAssertEqual(CapturePathSecurity.resolveReadableFile(named: "Planning_typo.md", in: base), .missing)
        XCTAssertEqual(
            CapturePathSecurity.resolveReadableFile(named: "Planning_typo", appendingExtension: "md", in: base),
            .missing
        )
        XCTAssertEqual(
            CapturePathSecurity.validateExistingFile(base.appendingPathComponent("Absent.md"), under: base),
            .missing
        )
    }

    func testExistingFileResolvesUnderEitherSpellingOfTheFolder() throws {
        try "# Planning".write(to: base.appendingPathComponent("Planning.md"), atomically: true, encoding: .utf8)
        let shortBase = URL(fileURLWithPath: String(base.path.dropFirst("/private".count)), isDirectory: true)

        for folder in [base!, shortBase] {
            for (name, ext) in [("Planning.md", nil as String?), ("Planning", "md"), ("Planning.md", "md")] {
                guard case .valid(let url) = CapturePathSecurity.resolveReadableFile(
                    named: name,
                    appendingExtension: ext,
                    in: folder
                ) else {
                    return XCTFail("Expected \(name) to resolve in \(folder.path)")
                }
                XCTAssertEqual(url.lastPathComponent, "Planning.md")
            }
        }
    }

    func testClimbingOutOfTheFolderIsInvalid() throws {
        try "# Secret".write(to: outside.appendingPathComponent("Secret.md"), atomically: true, encoding: .utf8)

        for name in [
            "../outside/Secret.md",
            "../nothing-here.md",
            "a/../../outside/Secret.md",
            "..",
            ".",
            "",
        ] {
            XCTAssertEqual(CapturePathSecurity.resolveReadableFile(named: name, in: base), .invalid, name)
        }
    }

    func testSymlinkEscapingRootIsInvalid() throws {
        let secret = outside.appendingPathComponent("Secret.md")
        try "# Secret".write(to: secret, atomically: true, encoding: .utf8)
        let link = base.appendingPathComponent("Escape.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secret)

        XCTAssertEqual(CapturePathSecurity.resolveReadableFile(named: "Escape.md", in: base), .invalid)
        XCTAssertEqual(CapturePathSecurity.resolveReadableFile(named: "Escape", appendingExtension: "md", in: base), .invalid)
        XCTAssertEqual(CapturePathSecurity.validateExistingFile(link, under: base), .invalid)
    }

    func testSymlinkStayingInsideRootIsStillInvalid() throws {
        let real = base.appendingPathComponent("Real.md")
        try "# Real".write(to: real, atomically: true, encoding: .utf8)
        let alias = base.appendingPathComponent("Alias.md")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)

        XCTAssertEqual(CapturePathSecurity.resolveReadableFile(named: "Alias.md", in: base), .invalid)
        XCTAssertEqual(CapturePathSecurity.validateExistingFile(alias, under: base), .invalid)
    }

    func testFileInsideSymlinkedSubdirectoryEscapingRootIsInvalid() throws {
        let secret = outside.appendingPathComponent("Secret.md")
        try "# Secret".write(to: secret, atomically: true, encoding: .utf8)
        let linkedSubdir = base.appendingPathComponent("linked-dir", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedSubdir, withDestinationURL: outside)

        XCTAssertEqual(CapturePathSecurity.resolveReadableFile(named: "linked-dir/Secret.md", in: base), .invalid)
        XCTAssertEqual(
            CapturePathSecurity.validateExistingFile(linkedSubdir.appendingPathComponent("Secret.md"), under: base),
            .invalid
        )
    }

    func testDirectoryAndPrefixCollidingSiblingRootAreInvalid() throws {
        let dirWithMdName = base.appendingPathComponent("Folder.md", isDirectory: true)
        try FileManager.default.createDirectory(at: dirWithMdName, withIntermediateDirectories: true)
        XCTAssertEqual(CapturePathSecurity.resolveReadableFile(named: "Folder.md", in: base), .invalid)
        XCTAssertEqual(CapturePathSecurity.validateExistingFile(dirWithMdName, under: base), .invalid)

        // Sibling directory sharing the base path prefix (`captures` vs `captures-other`)
        // must never pass the root-prefix containment check.
        let siblingPrefix = root.appendingPathComponent("captures-other", isDirectory: true)
        try FileManager.default.createDirectory(at: siblingPrefix, withIntermediateDirectories: true)
        let siblingFile = siblingPrefix.appendingPathComponent("Secret.md")
        try "# Secret".write(to: siblingFile, atomically: true, encoding: .utf8)

        XCTAssertEqual(CapturePathSecurity.validateExistingFile(siblingFile, under: base), .invalid)
    }
}
