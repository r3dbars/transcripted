import Foundation

// MARK: - Deleted captures before indexing starts

extension MeaningSearch {
    /// Before indexing has started: drops the passages (and their text) of
    /// files the word index no longer has. Never creates the tables, cuts
    /// text or touches the embedder. When another pass holds the lock it
    /// does this itself, so a busy lock is skipped.
    func dropDeletedCaptures() {
        guard store.generation() != nil else { return }
        guard let descriptor = Self.tryLock(at: lockPath) else { return }
        defer { Self.unlock(descriptor) }
        do {
            guard try store.prepareSchema() else { return }
            let lexical = try store.lexicalFiles()
            let present = try store.passageFiles().union(store.builtFiles().keys)
            try store.removePassages(filenames: present.filter { lexical[$0] == nil }.sorted())
        } catch {
            log("Meaning index could not drop removed captures; it retries on the next change")
        }
    }
}
