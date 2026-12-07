import Darwin
import Foundation

/// Nano uses the existing 16 kHz dictation recorder. The actor owns
/// one native session and serializes loads, inference, and teardown.
actor CohereNanoEngine {
    static let shared = CohereNanoEngine()
    static let preferenceKey = "dictation-cohere-nano-enabled"
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: preferenceKey)
    }

    private static let asset = PinnedModelAsset(
        identifier: "cohere-nano",
        repository: "handy-computer/cohere-transcribe-2.0-nano-gguf",
        revision: "e964315c3683c5c767418452ccce0819f455ac11",
        fileName: "cohere-transcribe-2.0-nano-Q8_0.gguf",
        expectedBytes: 527_797_280,
        sha256: "2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89"
    )
    private let store: PinnedModelStore
    private var session: Session?
    private var isInstalling = false

    init() {
        let folder = FileManager.default.transcriptedAppSupportRootURL
            .appendingPathComponent("cache/cohere-nano", isDirectory: true)
        store = PinnedModelStore(
            asset: Self.asset, rootDirectory: folder, modelDirectory: folder, modelFileName: Self.asset.fileName
        )
    }

    func hasDownload() -> Bool {
        store.bytesOnDisk > 0
    }

    /// Only called from an explicit user action. A cancelled download keeps
    /// its verified pin's partial data so the next attempt can resume.
    func installAndPrepare() async throws {
        guard !isInstalling else { throw Failure.installInProgress }
        isInstalling = true
        defer { isInstalling = false }

        try checkManagedFolder()
        if store.isInstalled {
            do {
                _ = try residentSession()
                return
            } catch let error as PinnedModelFailure where error == .invalidModel || error == .checksumMismatch {
                // The store removes a failed integrity check. Download fresh bytes.
            }
        }
        session = nil
        try await store.download { _, _ in }
        try Task.checkCancellation()
        _ = try residentSession()
    }

    func removeDownload() throws {
        guard !isInstalling else { throw Failure.installInProgress }
        try checkManagedFolder()
        session = nil
        try store.remove()
    }

    func prewarm() {
        guard Self.isEnabled, !Task.isCancelled else { return }
        _ = try? residentSession()
    }

    func unloadWhenDisabled() {
        if !Self.isEnabled { session = nil }
    }

    func transcribe(_ samples: [Float], cleanText: Bool) throws -> String {
        defer { unloadWhenDisabled() }
        try Task.checkCancellation()
        guard samples.allSatisfy(\.isFinite) else { throw Failure.invalidAudio }
        guard samples.contains(where: { $0 != 0 }) else { return "" }
        let session = try residentSession()
        let text = try session.transcribe(samples, cleanText: cleanText)
        try Task.checkCancellation()
        return text
    }

    private func residentSession() throws -> Session {
        if let session { return session }
        try checkManagedFolder()
        // The native API opens a GGUF several times, so it cannot use macOS's
        // shared-offset /dev/fd path. Give it a stable hard link to the exact
        // verified inode while it loads. The loaded model owns its mapping.
        let weights = try store.openVerifiedModel()
        defer { try? weights.close() }
        let staged = store.modelDirectory.appendingPathComponent(".load-" + UUID().uuidString)
        try FileManager.default.linkItem(at: store.modelURL, to: staged)
        defer { try? FileManager.default.removeItem(at: staged) }
        var verifiedFile = stat()
        var stagedFile = stat()
        guard fstat(weights.fileDescriptor, &verifiedFile) == 0,
              lstat(staged.path, &stagedFile) == 0,
              stagedFile.st_dev == verifiedFile.st_dev, stagedFile.st_ino == verifiedFile.st_ino
        else { throw Failure.unavailable }
        let next = try Session(weights: staged)
        session = next
        return next
    }

    private enum Failure: LocalizedError {
        case unavailable, invalidAudio, decode, installInProgress

        var errorDescription: String? {
            switch self {
            case .unavailable: "Cohere Nano could not load."
            case .installInProgress: "A Cohere Nano download is already in progress."
            case .invalidAudio: "Dictation audio contains invalid samples."
            case .decode: "Cohere Nano could not transcribe this take."
            }
        }
    }

    private func checkManagedFolder() throws {
        let root = FileManager.default.transcriptedAppSupportRootURL.resolvingSymlinksInPath()
        let expected = root.appendingPathComponent("cache/cohere-nano").standardizedFileURL
        guard store.modelDirectory.resolvingSymlinksInPath().standardizedFileURL.path == expected.path else {
            throw Failure.unavailable
        }
    }

    private final class Session {
        typealias Open = @convention(c) (UnsafePointer<CChar>) -> OpaquePointer?
        typealias Decode = @convention(c) (OpaquePointer, UnsafePointer<Float>, Int32, Int32) -> UnsafeMutablePointer<CChar>?
        typealias Close = @convention(c) (OpaquePointer) -> Void

        private let library: UnsafeMutableRawPointer
        private let engine: OpaquePointer
        private let decode: Decode
        private let close: Close

        init(weights: URL) throws {
            let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
            guard let library = dlopen(helpers.appendingPathComponent("libTranscriptedCohereNano.dylib").path,
                                       RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE)
            else { throw Failure.unavailable }

            guard let openSymbol = dlsym(library, "transcripted_cohere_nano_open"),
                  let decodeSymbol = dlsym(library, "transcripted_cohere_nano_decode"),
                  let closeSymbol = dlsym(library, "transcripted_cohere_nano_close"),
                  let engine = weights.path.withCString({ unsafeBitCast(openSymbol, to: Open.self)($0) })
            else {
                dlclose(library)
                throw Failure.unavailable
            }

            self.library = library
            self.engine = engine
            decode = unsafeBitCast(decodeSymbol, to: Decode.self)
            close = unsafeBitCast(closeSymbol, to: Close.self)
        }

        deinit {
            close(engine)
            dlclose(library)
        }

        func transcribe(_ samples: [Float], cleanText: Bool) throws -> String {
            try samples.withUnsafeBufferPointer { buffer in
                guard let address = buffer.baseAddress, let count = Int32(exactly: buffer.count),
                      let result = decode(engine, address, count, cleanText ? 1 : 0)
                else { throw Failure.decode }
                defer { free(result) }
                return String(cString: result)
            }
        }
    }
}
