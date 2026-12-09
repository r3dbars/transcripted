import Foundation

/// How long the on-device summary is. Short is the tested default.
enum MeetingTitlesSummaryLength: String, CaseIterable, Sendable {
    /// Two or three sentences (the tested prompt, unchanged).
    case short
    /// A longer paragraph, up to `MeetingTitlesGuards.maxDetailedSummarySentences`.
    case detailed

    var title: String {
        switch self {
        case .short: return "Short"
        case .detailed: return "Detailed"
        }
    }
}

/// The person's summary choices (Settings › Meetings › Summary length and
/// Summary instruction). Both start empty/short, which sends the tested
/// prompt byte for byte. The instruction stays on this Mac: it goes only
/// into the request to the local helper, never to logs or analytics.
struct MeetingTitlesSummaryOptions: Equatable, Sendable {
    var length: MeetingTitlesSummaryLength
    /// Already cleaned (`cleanedInstruction`); empty means none.
    var instruction: String

    static let standard = MeetingTitlesSummaryOptions(length: .short, instruction: "")

    static let lengthKey = "meetingTitlesSummaryLength"
    static let instructionKey = "meetingTitlesSummaryInstruction"
    /// Long enough for a sentence or two; a small model follows a short
    /// instruction better than a page of them.
    static let maxInstructionCharacters = 300

    init(length: MeetingTitlesSummaryLength, instruction: String) {
        self.length = length
        self.instruction = Self.cleanedInstruction(instruction)
    }

    var isStandard: Bool { self == .standard }

    static func load(from defaults: UserDefaults) -> MeetingTitlesSummaryOptions {
        MeetingTitlesSummaryOptions(
            length: defaults.string(forKey: lengthKey).flatMap(MeetingTitlesSummaryLength.init(rawValue:)) ?? .short,
            instruction: defaults.string(forKey: instructionKey) ?? ""
        )
    }

    /// One line of plain text, at most `maxInstructionCharacters`: line
    /// breaks, control characters and runs of spaces become one space.
    static func cleanedInstruction(_ raw: String) -> String {
        let visible = String(String.UnicodeScalarView(raw.unicodeScalars.map { scalar in
            scalar.properties.generalCategory == .control || scalar.value == 0x2028 || scalar.value == 0x2029 ? " " : scalar
        }))
        let single = visible.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard single.count > maxInstructionCharacters else { return single }
        return String(single.prefix(maxInstructionCharacters)).trimmingCharacters(in: .whitespaces)
    }
}
