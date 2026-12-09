import Darwin
import XCTest
@testable import TranscriptedCaptureKit

/// Promises of `CapturePathSecurity.resolveReadableFile`:
///   - a name that isn't there reads as missing, also when the data folder is
///     written with its real `/private/...` path (a typo is not an escape);
///   - a name that climbs out of the folder is invalid, whether or not the
///     target exists;
///   - a file that is there resolves, under either spelling of the folder.
final class CapturePathSecurityTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        let made = FileManager.default.temporaryDirectory
            .appendingPathComponent("capture-path-security-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        guard let real = realpath(made.path, nil) else {
            throw XCTSkip("Could not resolve the temporary folder")
        }
        defer { free(real) }
        base = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        try XCTSkipUnless(base.path.hasPrefix("/private/"), "Needs a temporary folder under /private")
    }

    override func tearDown() {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    func testAMissingFileUnderPrivateIsMissing() {
        XCTAssertEqual(CapturePathSecurity.resolveReadableFile(named: "Planning_typo.md", in: base), .missing)
        XCTAssertEqual(
            CapturePathSecurity.resolveReadableFile(named: "Planning_typo", appendingExtension: "md", in: base),
            .missing
        )
    }

    func testAnExistingFileResolvesUnderEitherSpellingOfTheFolder() throws {
        try "# Planning".write(to: base.appendingPathComponent("Planning.md"), atomically: true, encoding: .utf8)
        let shortBase = URL(fileURLWithPath: String(base.path.dropFirst("/private".count)), isDirectory: true)

        for folder in [base!, shortBase] {
            guard case .valid(let url) = CapturePathSecurity.resolveReadableFile(named: "Planning.md", in: folder) else {
                return XCTFail("Expected Planning.md to resolve in \(folder.path)")
            }
            XCTAssertEqual(url.lastPathComponent, "Planning.md")
        }
    }

    func testClimbingOutOfTheFolderIsInvalid() throws {
        let sibling = base.appendingPathComponent("inside", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try "# Secret".write(to: base.appendingPathComponent("Secret.md"), atomically: true, encoding: .utf8)

        for name in ["../Secret.md", "../nothing-here.md", "a/../../Secret.md", "..", ".", ""] {
            XCTAssertEqual(CapturePathSecurity.resolveReadableFile(named: name, in: sibling), .invalid, name)
        }
    }
}
