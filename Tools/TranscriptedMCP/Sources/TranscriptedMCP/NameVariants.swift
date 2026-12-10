import Foundation

/// Name variant expansion for speaker matching.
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

    /// The nickname group for one lowercased first name; empty when the table
    /// has none.
    static func variantGroup(_ firstName: String) -> Set<String> {
        variants[firstName] ?? []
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
