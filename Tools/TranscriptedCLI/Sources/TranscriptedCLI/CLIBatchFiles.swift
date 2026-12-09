import Foundation

/// Multi-file runs for `transcribe` and `batch`: one bad input never costs the
/// files that finished, and the run still exits nonzero.
enum CLIBatchFiles {
    /// `--ext` as a bare lowercase extension, so `.wav`, `WAV` and `wav` match alike.
    static func normalizedExtension(_ ext: String) -> String {
        String(ext.trimmingCharacters(in: .whitespaces).drop(while: { $0 == "." })).lowercased()
    }

    /// Files in `directory` with extension `ext` (any case, leading dot optional),
    /// sorted by name.
    /// Skips hidden files, such as the `._name.wav` AppleDouble files macOS
    /// leaves on exFAT and FAT cards, and folders.
    static func audioFiles(
        in directory: URL,
        ext: String,
        fileManager: FileManager = .default
    ) throws -> [URL] {
        let contents = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let wanted = normalizedExtension(ext)
        return contents
            .filter { url in
                var isDirectory: ObjCBool = false
                return url.pathExtension.lowercased() == wanted
                    && fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
                    && !isDirectory.boolValue
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    struct Failure {
        let index: Int
        let error: Error
    }

    struct Outcome<Output> {
        var outputs: [Output] = []
        var failures: [Failure] = []
    }

    /// Runs `body` for each item in order. A failure is reported through
    /// `onFailure` and recorded, and the remaining items still run.
    /// Cancellation stops the whole run.
    static func runEach<Item, Output>(
        _ items: [Item],
        onFailure: (Int, Error) -> Void,
        body: (Int, Item) async throws -> Output
    ) async throws -> Outcome<Output> {
        var outcome = Outcome<Output>()
        for (index, item) in items.enumerated() {
            do {
                outcome.outputs.append(try await body(index, item))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                outcome.failures.append(Failure(index: index, error: error))
                onFailure(index, error)
            }
        }
        return outcome
    }

    /// Thrown after the successes are written, so the exit code is nonzero.
    struct SomeFilesFailed: Error, LocalizedError, CustomStringConvertible {
        let failed: Int
        let total: Int

        var description: String {
            "\(failed) of \(total) \(total == 1 ? "file" : "files") failed."
        }

        var errorDescription: String? { description }
    }
}
