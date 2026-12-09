import Foundation

/// A saved person a name field can suggest or link a voice to. Plain values
/// so Settings and overlay UI can build one without naming a Core type.
struct SpeakerNameChoice: Identifiable, Hashable {
    let id: UUID
    let displayName: String
    let callCount: Int
    /// Confirmed meetings and lifeline health, for the voice print's progress.
    var confirmedMeetings: Int = 0
    var isTrusted: Bool = true
    var earnsConfirmation: Bool = true
    /// The current review's per-person bar, when its producer has meeting context.
    var requiredMeetings: Int? = nil

    func confirmationRequirement(fallback: Int) -> Int {
        requiredMeetings ?? fallback
    }
}

enum SpeakerNameSelectionPolicy {
    static let ownerLabel = "You"

    static func makeIdentityLabels<Option>(
        for options: [Option],
        id: (Option) -> UUID,
        displayName: (Option) -> String,
        callCount: (Option) -> Int
    ) -> (labels: [String], lookup: [String: Option]) {
        let duplicateCounts = Dictionary(grouping: options, by: { normalizedSearchText(displayName($0)) })
            .mapValues(\.count)
        var lookup: [String: Option] = [:]

        let labels = options.map { option in
            let name = displayName(option)
            let label: String
            if duplicateCounts[normalizedSearchText(name), default: 0] > 1 {
                let calls = callCount(option) == 1 ? "1 call" : "\(callCount(option)) calls"
                label = "\(name) • \(calls) • \(id(option).uuidString.prefix(8))"
            } else {
                label = name
            }
            lookup[label] = option
            return label
        }

        return (labels, lookup)
    }

    /// Whether `text` is a speaker-name hit for `query` — the same exact,
    /// prefix, hyphen-aware word-start, and contains ranks `sortedLabels`
    /// uses. Empty or whitespace-only queries match nothing.
    static func matches(_ text: String, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return matchRank(
            for: text,
            query: trimmed,
            optionsByLabel: [text: text],
            displayName: { $0 }
        ) < Int.max
    }

    /// Directory / people-list filter. Same name matcher as `sortedLabels`
    /// (and therefore the island and the main-app typing list). An empty
    /// query keeps everyone. A UUID fragment (4+ hex digits) still finds
    /// unnamed voices; a named person is found by name only, so typing "D"
    /// doesn't match every hidden id with a d in it.
    static func matchingProfiles<Profile>(
        _ profiles: [Profile],
        query: String,
        id: (Profile) -> UUID,
        displayName: (Profile) -> String?
    ) -> [Profile] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return profiles }
        let needle = normalizedSearchText(trimmed)
        let looksLikeIDFragment = needle.allSatisfy { $0.isHexDigit || $0 == "-" }
            && needle.filter(\.isHexDigit).count >= 4
        return profiles.filter { profile in
            let name = displayName(profile)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !name.isEmpty { return matches(name, query: trimmed) }
            return looksLikeIDFragment && normalizedSearchText(id(profile).uuidString).contains(needle)
        }
    }

    static func sortedLabels<Option>(
        matching query: String,
        labels: [String],
        optionsByLabel: [String: Option],
        displayName: (Option) -> String,
        callCount: (Option) -> Int
    ) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return labels }
        return labels
            .compactMap { label -> (label: String, rank: Int)? in
                let rank = matchRank(for: label, query: trimmed, optionsByLabel: optionsByLabel, displayName: displayName)
                guard rank < Int.max else { return nil }
                return (label, rank)
            }
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                let lhsCalls = optionsByLabel[lhs.label].map(callCount) ?? 0
                let rhsCalls = optionsByLabel[rhs.label].map(callCount) ?? 0
                if lhsCalls != rhsCalls { return lhsCalls > rhsCalls }
                return lhs.label.localizedStandardCompare(rhs.label) == .orderedAscending
            }
            .map { $0.label }
    }

    static func completedLabel<Option>(
        for partial: String,
        labels: [String],
        optionsByLabel: [String: Option],
        displayName: (Option) -> String,
        callCount: (Option) -> Int
    ) -> String? {
        let normalizedPartial = normalizedSearchText(partial)
        guard !normalizedPartial.isEmpty else { return nil }

        let matches = sortedLabels(
            matching: partial,
            labels: labels,
            optionsByLabel: optionsByLabel,
            displayName: displayName,
            callCount: callCount
        )

        let prefixMatches = matches.filter { label in
            let name = optionsByLabel[label].map(displayName) ?? label
            return normalizedSearchText(name).hasPrefix(normalizedPartial)
                || normalizedSearchText(label).hasPrefix(normalizedPartial)
        }

        guard prefixMatches.count == 1 else { return nil }
        return prefixMatches[0]
    }

    static func option<Option>(
        matching input: String,
        optionsByLabel: [String: Option],
        displayName: (Option) -> String
    ) -> Option? {
        if let exact = optionsByLabel[input] {
            return exact
        }

        let normalizedInput = normalizedSearchText(input)
        let displayMatches = optionsByLabel.values.filter {
            normalizedSearchText(displayName($0)) == normalizedInput
        }
        guard displayMatches.count == 1 else { return nil }
        return displayMatches[0]
    }

    /// The one saved person already called `name`, so naming a voice after
    /// them adds the voice to that person instead of making a second one.
    /// Nil when nobody or more than one person has that name (then the
    /// caller can't tell which one was meant and names the voice as typed).
    static func uniqueSavedPerson<Person>(
        named name: String,
        among people: [Person],
        excluding excludedID: UUID,
        id: (Person) -> UUID,
        displayName: (Person) -> String?
    ) -> Person? {
        let key = normalizedSearchText(name)
        guard !key.isEmpty else { return nil }
        let matches = people.filter { person in
            id(person) != excludedID
                && displayName(person).map(normalizedSearchText) == key
        }
        return matches.count == 1 ? matches[0] : nil
    }

    static func isOwnerLabel(_ value: String) -> Bool {
        normalizedSearchText(value) == normalizedSearchText(ownerLabel)
    }

    static func normalizedSearchText(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func matchRank<Option>(
        for label: String,
        query: String,
        optionsByLabel: [String: Option],
        displayName: (Option) -> String
    ) -> Int {
        let normalizedQuery = normalizedSearchText(query)
        guard !normalizedQuery.isEmpty else { return 0 }

        let normalizedLabel = normalizedSearchText(label)
        let name = optionsByLabel[label].map(displayName) ?? label
        let normalizedDisplayName = normalizedSearchText(name)
        let wordSeparators = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "-"))
        let displayWords = normalizedDisplayName
            .components(separatedBy: wordSeparators)
            .filter { !$0.isEmpty }

        if normalizedDisplayName == normalizedQuery { return 0 }
        if normalizedDisplayName.hasPrefix(normalizedQuery) { return 1 }
        if displayWords.contains(where: { $0.hasPrefix(normalizedQuery) }) { return 2 }
        if normalizedLabel.hasPrefix(normalizedQuery) { return 3 }
        if normalizedDisplayName.contains(normalizedQuery) { return 4 }
        if normalizedLabel.contains(normalizedQuery) { return 5 }
        return Int.max
    }
}
