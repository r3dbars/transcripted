import Combine
import Foundation

@MainActor
final class TinyASRModel {
    @Published private(set) var state: ParakeetModelState = .notLoaded
    private(set) var engine: TinyASREngine?
    private var load: Task<Void, Never>?
    private var retiring: Task<Void, Never>?
    private var removal: Task<ModelCacheCleanupResult, Error>?
    private var generation = UUID()

    func initialize() async {
        if engine != nil { return }
        if let load { return await load.value }
        let id = UUID()
        generation = id
        state = .downloading(progress: 0)
        let task = Task { [self, retiring, removal] in
            await retiring?.value
            _ = try? await removal?.value
            guard generation == id else { return }
            defer { if generation == id { load = nil } }
            do {
                let loaded = try await TinyASREngine.load { [weak self] fraction in
                    Task { @MainActor in
                        guard let self, self.generation == id, case .downloading = self.state else { return }
                        self.state = fraction >= 1 ? .loading : .downloading(progress: fraction)
                    }
                }
                guard generation == id else { return }
                engine = loaded
                state = .ready
            } catch {
                guard generation == id else { return }
                state = .failed("TinyASR could not download or verify its models. Check your connection and try again.")
            }
        }
        load = task
        await task.value
    }

    func release() {
        generation = UUID()
        load?.cancel()
        if let load { retiring = load }
        load = nil
        if engine != nil { state = .cached }
        else if state != .cached { state = .notLoaded }
        engine = nil
    }

    func removeDownload() async throws -> ModelCacheCleanupResult {
        guard load == nil, engine == nil, removal == nil else { return .empty }
        let task = Task.detached(priority: .utility) { [retiring] in
            await retiring?.value
            return try ModelCacheInventory.removeTinyASR()
        }
        removal = task
        defer { removal = nil }
        let result = try await task.value
        if load == nil && engine == nil { state = .notLoaded }
        return result
    }

    var dictationHint: String? {
        let code = CohereNanoLanguagePolicy.userLanguageHint(DictationUserLanguages.current())
        return code.flatMap { TranscriptionModelChoice.tinyASR.supportsLanguage($0) ? $0 : nil }
    }

    func transcribe(_ samples: [Float], language: String?) async throws -> String {
        guard let engine else { throw PinnedModelFailure.invalidModel }
        let text = try await engine.transcribe(samples, language: language)
        return text.isEmpty ? "" : CustomDictionaryTextProcessor.apply(to: text)
    }
}
