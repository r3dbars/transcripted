import Foundation

/// Name variant expansion for speaker matching.
///
/// This is the sole copy of the nickname table: TranscriptedCore's mirror was
/// deleted when its only consumer (the name-merge API) turned out to be dead
/// code, so edits here no longer need to be mirrored anywhere.
enum NameVariants {
    private static let variants: [String: Set<String>] = [
        "mike": ["michael", "mike", "mikey"],
        "michael": ["michael", "mike", "mikey"],
        "mikey": ["michael", "mike", "mikey"],
        "nate": ["nate", "nathan", "nathaniel"],
        "nathan": ["nate", "nathan", "nathaniel"],
        "nathaniel": ["nate", "nathan", "nathaniel"],
        "dave": ["dave", "david"],
        "david": ["dave", "david"],
        "alex": ["alex", "alexander", "alexandra"],
        "alexander": ["alex", "alexander"],
        "alexandra": ["alex", "alexandra"],
        "dan": ["dan", "daniel", "danny"],
        "daniel": ["dan", "daniel", "danny"],
        "danny": ["dan", "daniel", "danny"],
        "matt": ["matt", "matthew"],
        "matthew": ["matt", "matthew"],
        "chris": ["chris", "christopher", "christine", "christina"],
        "christopher": ["chris", "christopher"],
        "christine": ["chris", "christine"],
        "christina": ["chris", "christina"],
        "nick": ["nick", "nicholas", "nic"],
        "nicholas": ["nick", "nicholas", "nic"],
        "nic": ["nick", "nicholas", "nic"],
        "rob": ["rob", "robert", "robbie", "bob", "bobby"],
        "robert": ["rob", "robert", "robbie", "bob", "bobby"],
        "bob": ["rob", "robert", "bob", "bobby"],
        "bobby": ["rob", "robert", "bob", "bobby"],
        "ed": ["ed", "edward", "eddie"],
        "edward": ["ed", "edward", "eddie"],
        "eddie": ["ed", "edward", "eddie"],
        "joe": ["joe", "joseph", "joey"],
        "joseph": ["joe", "joseph", "joey"],
        "joey": ["joe", "joseph", "joey"],
        "tom": ["tom", "thomas", "tommy"],
        "thomas": ["tom", "thomas", "tommy"],
        "tommy": ["tom", "thomas", "tommy"],
        "sam": ["sam", "samuel", "samantha"],
        "samuel": ["sam", "samuel"],
        "samantha": ["sam", "samantha"],
        "jen": ["jen", "jennifer", "jenny"],
        "jennifer": ["jen", "jennifer", "jenny"],
        "jenny": ["jen", "jennifer", "jenny"],
        "will": ["will", "william", "bill", "billy"],
        "william": ["will", "william", "bill", "billy"],
        "bill": ["will", "william", "bill", "billy"],
        "billy": ["will", "william", "bill", "billy"],
        "jim": ["jim", "james", "jimmy"],
        "james": ["jim", "james", "jimmy"],
        "jimmy": ["jim", "james", "jimmy"],
        "tony": ["tony", "anthony"],
        "anthony": ["tony", "anthony"],
        "steve": ["steve", "steven", "stephen"],
        "steven": ["steve", "steven", "stephen"],
        "stephen": ["steve", "steven", "stephen"],
        "ben": ["ben", "benjamin", "benny"],
        "benjamin": ["ben", "benjamin", "benny"],
        "benny": ["ben", "benjamin", "benny"],
        "andy": ["andy", "andrew", "drew"],
        "andrew": ["andy", "andrew", "drew"],
        "drew": ["andy", "andrew", "drew"],
        "marques": ["marques", "marquez"],
        "marquez": ["marques", "marquez"],
    ]

    /// Expand a name into all its variants.
    /// "Mike" -> {"mike", "michael", "mikey"}
    /// "Mike Smith" -> {"mike smith", "michael smith", "mike", "michael", "mikey"}
    static func expandName(_ input: String) -> Set<String> {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let lowered = trimmed.lowercased()
        var result: Set<String> = [lowered]

        if let group = variants[lowered] {
            result.formUnion(group)
        }

        let parts = lowered.components(separatedBy: " ")
        if parts.count > 1, let firstName = parts.first, let group = variants[firstName] {
            let lastName = parts.dropFirst().joined(separator: " ")
            for variant in group {
                result.insert("\(variant) \(lastName)")
                result.insert(variant)
            }
        }

        return result
    }

    /// The nickname group for one lowercased first name; empty when the table
    /// has none.
    static func variantGroup(_ firstName: String) -> Set<String> {
        variants[firstName] ?? []
    }

    /// Check if two names are variants of each other.
    static func areNameVariants(_ name1: String, _ name2: String) -> Bool {
        let a = name1.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let b = name2.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        if let v = variants[a], v.contains(b) { return true }
        if let v = variants[b], v.contains(a) { return true }
        if a.contains(b) || b.contains(a) { return true }
        return false
    }
}

/// Token-aware speaker-name matching, the one rule behind `who_is`, the word
/// search's `speaker` filter and meaning ranking.
///
/// A name matches a speaker label when the label is that name or holds it as
/// whole space-separated words, ignoring case: "Dan" finds "Dan" and
/// "Dan Reyes" but never "Jordan", and "Reyes" finds "Dan Reyes". The bare
/// first names a full-name query expands to ("Mike" from "Mike Smith") match
/// only a label that is exactly that name, so "Mike Smith" never pulls in
/// "Mike Jones".
struct SpeakerNameMatcher: Equatable {
    /// Matched exactly or as whole words inside the label.
    let wholeWordNames: [String]
    /// Matched only by a label that is exactly this name.
    let exactNames: [String]

    init(_ query: String) {
        let parts = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = parts.first else {
            wholeWordNames = []
            exactNames = []
            return
        }
        let normalized = parts.joined(separator: " ")
        var whole: Set<String> = [normalized]
        var exact: Set<String> = []
        let group = NameVariants.variantGroup(first)
        if parts.count == 1 {
            whole.formUnion(group)
        } else if !group.isEmpty {
            let rest = parts.dropFirst().joined(separator: " ")
            for variant in group {
                whole.insert("\(variant) \(rest)")
                exact.insert(variant)
            }
        }
        exact.subtract(whole)
        wholeWordNames = whole.sorted()
        exactNames = exact.sorted()
    }

    var isEmpty: Bool { wholeWordNames.isEmpty && exactNames.isEmpty }

    func matches(_ label: String) -> Bool {
        let lower = label.lowercased()
        if exactNames.contains(lower) { return true }
        return wholeWordNames.contains { name in
            lower == name
                || lower.hasPrefix(name + " ")
                || lower.hasSuffix(" " + name)
                || lower.contains(" " + name + " ")
        }
    }

    /// The same rule as `matches` as one SQL condition over `column`, with its
    /// bindings in order. LIKE wildcards in names are escaped.
    func sqlCondition(column: String) -> (sql: String, bindings: [String]) {
        var conditions: [String] = []
        var bindings: [String] = []
        for name in exactNames {
            conditions.append("\(column) COLLATE NOCASE = ?")
            bindings.append(name)
        }
        for name in wholeWordNames {
            let escaped = Self.escapeLike(name)
            conditions.append("\(column) COLLATE NOCASE = ?")
            bindings.append(name)
            for pattern in ["\(escaped) %", "% \(escaped)", "% \(escaped) %"] {
                conditions.append("\(column) LIKE ? ESCAPE '\\'")
                bindings.append(pattern)
            }
        }
        guard !conditions.isEmpty else { return ("0", []) }
        return ("(" + conditions.joined(separator: " OR ") + ")", bindings)
    }

    private static func escapeLike(_ text: String) -> String {
        var escaped = ""
        for character in text {
            if character == "\\" || character == "%" || character == "_" {
                escaped.append("\\")
            }
            escaped.append(character)
        }
        return escaped
    }
}
