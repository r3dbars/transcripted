import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// The "Merge Into" order for every saved person, built once per Speakers refresh.
///
/// Order for one person: their possible duplicates first, then everyone else;
/// within each group by name A to Z ignoring case (unnamed voices sort as
/// "Unknown voice"), the same name by most meetings first, never the person
/// themselves.
///
/// Instead of a sorted N-1 list per person (N^2 memory, N localized sorts), it
/// keeps one shared sorted array and hands each row a small view over it.
/// When two different saved names compare equal ignoring case ("Alice" and
/// "alice", or "unknown voice" next to unnamed voices), the old comparator
/// isn't a consistent order, so the index falls back to sorting per person
/// exactly as before. That fallback doesn't keep N lists of N-1 people: it
/// keeps only each person's first target (what a row's "likely duplicate"
/// line reads on every body pass) and sorts the whole list when a menu asks.
struct SpeakerMergeTargetIndex: Sendable {
    private enum Storage: Sendable {
        case shared(
            order: [SpeakerProfile],
            positionByID: [UUID: Int],
            duplicatePositionsByID: [UUID: [Int]]
        )
        case perProfile(
            profiles: [SpeakerProfile],
            positionByID: [UUID: Int],
            /// Only ids listed more than once (normally none), so a person's
            /// list leaves out every copy of themselves, as the sort does.
            repeatedIDCounts: [UUID: Int],
            duplicatePeerIDsByProfileID: [UUID: Set<UUID>],
            firstTargetByID: [UUID: SpeakerProfile]
        )
    }

    static let placeholderName = "Unknown voice"
    static let empty = SpeakerMergeTargetIndex(storage: .perProfile(
        profiles: [],
        positionByID: [:],
        repeatedIDCounts: [:],
        duplicatePeerIDsByProfileID: [:],
        firstTargetByID: [:]
    ))

    private let storage: Storage

    private init(storage: Storage) {
        self.storage = storage
    }

    init(profiles: [SpeakerProfile], duplicatePeerIDsByProfileID: [UUID: Set<UUID>]) {
        let names = profiles.map { $0.displayName ?? Self.placeholderName }
        guard !Self.hasCaseVariantNames(names) else {
            var positionByID: [UUID: Int] = [:]
            positionByID.reserveCapacity(profiles.count)
            var repeatedIDCounts: [UUID: Int] = [:]
            for (position, profile) in profiles.enumerated() {
                if positionByID[profile.id] == nil {
                    positionByID[profile.id] = position
                } else {
                    repeatedIDCounts[profile.id, default: 1] += 1
                }
            }
            // Rows only read the first target while the person has possible
            // duplicates, so only those people are sorted up front.
            var firstTargetByID: [UUID: SpeakerProfile] = [:]
            for (profileID, peerIDs) in duplicatePeerIDsByProfileID where !peerIDs.isEmpty {
                guard let position = positionByID[profileID] else { continue }
                firstTargetByID[profileID] = Self.perProfileSortedTargets(
                    for: profiles[position],
                    in: profiles,
                    duplicatePeerIds: peerIDs
                ).first
            }
            storage = .perProfile(
                profiles: profiles,
                positionByID: positionByID,
                repeatedIDCounts: repeatedIDCounts,
                duplicatePeerIDsByProfileID: duplicatePeerIDsByProfileID,
                firstTargetByID: firstTargetByID
            )
            return
        }

        // One stable sort: name (case-insensitive), same name by most meetings,
        // then the incoming order (what a stable per-person sort keeps).
        let sortedIndices = profiles.indices.sorted { lhs, rhs in
            let lhsName = names[lhs]
            let rhsName = names[rhs]
            if lhsName == rhsName {
                let lhsCalls = profiles[lhs].callCount
                let rhsCalls = profiles[rhs].callCount
                if lhsCalls != rhsCalls { return lhsCalls > rhsCalls }
                return lhs < rhs
            }
            return lhsName.localizedCaseInsensitiveCompare(rhsName) == .orderedAscending
        }

        let order = sortedIndices.map { profiles[$0] }
        var positionByID: [UUID: Int] = [:]
        positionByID.reserveCapacity(order.count)
        for (position, profile) in order.enumerated() {
            positionByID[profile.id] = position
        }

        var duplicatePositionsByID: [UUID: [Int]] = [:]
        for (profileID, peerIDs) in duplicatePeerIDsByProfileID {
            guard positionByID[profileID] != nil else { continue }
            let positions = peerIDs
                .filter { $0 != profileID }
                .compactMap { positionByID[$0] }
                .sorted()
            if !positions.isEmpty {
                duplicatePositionsByID[profileID] = positions
            }
        }

        storage = .shared(
            order: order,
            positionByID: positionByID,
            duplicatePositionsByID: duplicatePositionsByID
        )
    }

    /// O(1) to build: it only captures the shared buffers. Safe to call from a
    /// row's body on every pass.
    func targets(for profileID: UUID) -> SpeakerMergeTargetList {
        switch storage {
        case .shared(let order, let positionByID, let duplicatePositionsByID):
            guard let selfPosition = positionByID[profileID] else { return SpeakerMergeTargetList() }
            return SpeakerMergeTargetList(
                order: order,
                selfPosition: selfPosition,
                duplicatePositions: duplicatePositionsByID[profileID] ?? []
            )
        case .perProfile(let profiles, let positionByID, let repeatedIDCounts, let peersByID, let firstTargetByID):
            guard let position = positionByID[profileID] else { return SpeakerMergeTargetList() }
            let profile = profiles[position]
            let peerIDs = peersByID[profileID] ?? []
            return SpeakerMergeTargetList(
                count: profiles.count - (repeatedIDCounts[profileID] ?? 1),
                knownFirst: firstTargetByID[profileID],
                sort: {
                    Self.perProfileSortedTargets(for: profile, in: profiles, duplicatePeerIds: peerIDs)
                }
            )
        }
    }

    /// True when two different names would compare equal ignoring case, which
    /// makes the per-person comparator order depend on the input.
    static func hasCaseVariantNames(_ names: [String]) -> Bool {
        let distinct = Array(Set(names))
        guard distinct.count > 1 else { return false }
        let sorted = distinct.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        for index in sorted.indices.dropFirst()
        where sorted[index - 1].localizedCaseInsensitiveCompare(sorted[index]) == .orderedSame {
            return true
        }
        return false
    }

    /// The original per-person sort, kept as the exact fallback.
    static func perProfileSortedTargets(
        for profile: SpeakerProfile,
        in profiles: [SpeakerProfile],
        duplicatePeerIds: Set<UUID>
    ) -> [SpeakerProfile] {
        profiles.filter { $0.id != profile.id }.sorted { lhs, rhs in
            let lhsIsDuplicate = duplicatePeerIds.contains(lhs.id)
            let rhsIsDuplicate = duplicatePeerIds.contains(rhs.id)
            if lhsIsDuplicate != rhsIsDuplicate {
                return lhsIsDuplicate && !rhsIsDuplicate
            }

            let lhsName = lhs.displayName ?? placeholderName
            let rhsName = rhs.displayName ?? placeholderName
            if lhsName == rhsName {
                return lhs.callCount > rhs.callCount
            }
            return lhsName.localizedCaseInsensitiveCompare(rhsName) == .orderedAscending
        }
    }
}

/// One person's "Merge Into" list: a view over the shared sorted order that
/// lists their duplicate peers first, then every other position except
/// themselves. Subscripting costs O(k), where k is their duplicate count.
///
/// In the case-variant fallback it is a lazily sorted per-person list instead:
/// the first target may be known up front, and the full sort runs once, the
/// first time anything past it is read (a menu being built).
struct SpeakerMergeTargetList: RandomAccessCollection, Sendable {
    private let order: [SpeakerProfile]
    private let duplicatePositions: [Int]
    /// Sorted positions skipped in the "everyone else" part: self plus duplicates.
    private let excludedPositions: [Int]
    private let knownFirst: SpeakerProfile?
    private let lazySort: SpeakerMergeTargetLazySort?
    let endIndex: Int

    var startIndex: Int { 0 }

    init() {
        order = []
        duplicatePositions = []
        excludedPositions = []
        knownFirst = nil
        lazySort = nil
        endIndex = 0
    }

    init(explicit targets: [SpeakerProfile]) {
        order = targets
        duplicatePositions = []
        excludedPositions = []
        knownFirst = nil
        lazySort = nil
        endIndex = targets.count
    }

    init(count: Int, knownFirst: SpeakerProfile?, sort: @escaping @Sendable () -> [SpeakerProfile]) {
        order = []
        duplicatePositions = []
        excludedPositions = []
        self.knownFirst = knownFirst
        lazySort = SpeakerMergeTargetLazySort(sort: sort)
        endIndex = Swift.max(0, count)
    }

    init(order: [SpeakerProfile], selfPosition: Int, duplicatePositions: [Int]) {
        self.order = order
        self.duplicatePositions = duplicatePositions
        var excluded = duplicatePositions
        let insertAt = excluded.firstIndex { $0 > selfPosition } ?? excluded.count
        excluded.insert(selfPosition, at: insertAt)
        excludedPositions = excluded
        knownFirst = nil
        lazySort = nil
        endIndex = order.count - 1
    }

    subscript(position: Int) -> SpeakerProfile {
        precondition(position >= 0 && position < endIndex, "merge target index out of range")
        if let lazySort {
            if position == 0, let knownFirst { return knownFirst }
            return lazySort.sorted[position]
        }
        if position < duplicatePositions.count {
            return order[duplicatePositions[position]]
        }
        var orderPosition = position - duplicatePositions.count
        for excluded in excludedPositions {
            guard excluded <= orderPosition else { break }
            orderPosition += 1
        }
        return order[orderPosition]
    }
}

/// Runs one person's fallback merge sort the first time it's needed and keeps
/// the result only as long as the list that asked for it.
private final class SpeakerMergeTargetLazySort: @unchecked Sendable {
    private let lock = NSLock()
    private let sort: @Sendable () -> [SpeakerProfile]
    private var cached: [SpeakerProfile]?

    init(sort: @escaping @Sendable () -> [SpeakerProfile]) {
        self.sort = sort
    }

    var sorted: [SpeakerProfile] {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let result = sort()
        cached = result
        return result
    }
}
