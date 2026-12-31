import CTinyASR
import Foundation
import zlib

/// Serialize access to opaque Rust handles. One instance per successful load,
/// retained by in-flight decodes even when the picker changes.
actor TinyASREngine {
    typealias Word = TinyASROutput.Word

    private let models: OpaquePointer
    private let lid: OpaquePointer
    private var stream: OpaquePointer?
    private var take: UUID?
    private var output = TinyASROutput()

    private init(asr: [UInt8], vad: [UInt8], language: [UInt8]) throws {
        guard let detector = tinylid_load(language, language.count) else { throw PinnedModelFailure.invalidModel }
        guard tinylid_set_vad(detector, vad, vad.count) == 0,
              let loaded = tinyasr_load(asr, asr.count, vad, vad.count, nil, 0) else {
            tinylid_free(detector)
            throw PinnedModelFailure.invalidModel
        }
        models = loaded
        lid = detector
        tinyasr_set_threads(loaded, 4)
    }

    deinit {
        tinyasr_session_free(stream)
        tinyasr_free(models)
        tinylid_free(lid)
    }

    static func load(allowDownload: Bool = true, progress: @escaping @Sendable (Double) -> Void) async throws -> TinyASREngine {
        let folder = FileManager.default.transcriptedAppSupportRootURL.appendingPathComponent("cache/tinyasr")
        func store(_ name: String, _ bytes: Int64, _ hash: String) -> PinnedModelStore {
            let asset = PinnedModelAsset(
                identifier: "tinyasr-" + name, repository: "TelegramMessenger/TinyASR",
                revision: "0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239",
                fileName: "models/" + name, expectedBytes: bytes, sha256: hash
            )
            return PinnedModelStore(asset: asset, rootDirectory: folder, modelDirectory: folder,
                                    modelFileName: name, magic: Data([0x1f, 0x8b, 0x08]))
        }
        let pack = store("en-es-it-pt.tzf.gz", 32_201_841, "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20")
        let vad = store("silero_vad.onnx.gz", 1_936_861, "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13")
        let lid = store("tinylid.bin.gz", 3_877_996, "40237963d6012b31ac8a62a3efe887f0a1a1a07ed6dd99bf0b3e48b739029876")
        let stores = [pack, vad, lid]
        let total = Double(stores.reduce(Int64(0)) { $0 + $1.asset.expectedBytes })
        var done: Int64 = 0
        for item in stores {
            try Task.checkCancellation()
            if allowDownload {
                try await item.download { [done] received, _ in progress(Double(done + received) / total) }
            } else if !item.isInstalled {
                throw PinnedModelFailure.invalidModel
            }
            done += item.asset.expectedBytes
            progress(Double(done) / total)
        }
        try Task.checkCancellation()
        return try TinyASREngine(asr: expand(pack), vad: expand(vad), language: expand(lid))
    }

    // Inflate only the verified descriptor. No uncompressed cache or shared temp files.
    private static func expand(_ store: PinnedModelStore) throws -> [UInt8] {
        let handle = try store.openVerifiedModel()
        defer { try? handle.close() }
        let fd = dup(handle.fileDescriptor)
        guard fd >= 0 else { throw PinnedModelFailure.installationFailed }
        guard let input = gzdopen(fd, "rb") else {
            close(fd)
            throw PinnedModelFailure.invalidModel
        }
        defer { gzclose(input) }
        var bytes = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            try Task.checkCancellation()
            let n = gzread(input, &buffer, 65536)
            if n == 0 && gzeof(input) != 0 { return bytes }
            guard n > 0, bytes.count + Int(n) <= 96 << 20 else { throw PinnedModelFailure.invalidModel }
            bytes.append(contentsOf: buffer.prefix(Int(n)))
        }
    }

    func detect(_ samples: [Float]) -> String? {
        var code = [CChar](repeating: 0, count: 32)
        guard !samples.isEmpty, tinylid_detect(lid, samples, min(samples.count, 960_000),
                                              "en,es,it,pt", &code, 32, nil) == 1 else { return nil }
        return String(cString: code)
    }

    func transcribe(_ samples: [Float], language: String?) throws -> String {
        TinyASROutput.text(try words(samples, language: language))
    }

    func words(_ samples: [Float], language: String?) throws -> [Word] {
        guard !samples.isEmpty else { return [] }
        guard samples.allSatisfy(\.isFinite),
              let file = tinyasr_file_new(models, language ?? detect(samples) ?? "en", 4, nil, 0)
        else { throw PinnedModelFailure.invalidModel }
        defer { tinyasr_file_free(file) }
        var result: [Word] = []
        func drain() throws {
            while let json = tinyasr_file_next(file) {
                try Task.checkCancellation()
                let words = try JSONDecoder().decode([Word].self, from: Data(bytes: json, count: strlen(json)))
                result.append(contentsOf: words)
            }
        }
        try samples.withUnsafeBufferPointer { pcm in
            for i in stride(from: 0, to: pcm.count, by: 16_000) {
                try Task.checkCancellation()
                tinyasr_file_push(file, pcm.baseAddress! + i, min(16_000, pcm.count - i))
                try drain()
            }
        }
        tinyasr_file_finish(file)
        try drain()
        return result
    }

    func preview(_ samples: [Float], id: UUID, language: String) throws -> String? {
        try Task.checkCancellation()
        if take != id {
            tinyasr_session_free(stream)
            stream = tinyasr_session_new(models, language, nil, 4, 0, nil, 0)
            take = id
            output = TinyASROutput()
        }
        guard let stream, samples.allSatisfy(\.isFinite),
              let json = tinyasr_session_push(stream, samples, samples.count) else { return nil }
        return try output.update(Data(bytes: json, count: strlen(json)))
    }

    func endPreview(_ id: UUID) {
        guard take == id else { return }
        tinyasr_session_free(stream)
        stream = nil
        take = nil
        output = TinyASROutput()
    }
}
