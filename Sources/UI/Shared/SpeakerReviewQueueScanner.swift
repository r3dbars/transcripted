import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// A transcript-local preview. It never becomes the saved sample of an
/// unconfirmed global speaker profile.
struct SpeakerRetainedAudioSample: Equatable, Sendable {
    let url: URL
    let startTime: TimeInterval
    let duration: TimeInterval
}

struct SpeakerPendingReviewItem: Identifiable, Sendable {
    let speakerId: UUID
    let diarizerSpeakerId: String
    let channel: SpeakerReviewChannel
    let transcriptURL: URL
    let transcriptId: UUID?
    let meetingTitle: String
    let recordedAt: Date?
    let fallbackDate: Date
    let sampleText: String?
    let clipURL: URL?
    let retainedAudioSample: SpeakerRetainedAudioSample?
    let callCount: Int
    let profile: SpeakerProfile
    let sourceName: String
    /// The meeting's length, for the per-call card in Speakers.
    var meetingDurationSeconds: Int? = nil
    /// Imported recordings have no calendar slot, so no invitees.
    var isImported = false
    /// The name the call app showed for this voice (`call_app_name`, or a
    /// legacy `name_source: call_app` row's name). A hint the review shows;
    /// it never fills the name box on its own. Still pending until saved.
    var callAppShownName: String? = nil
    /// Remote voices this meeting named on its own, for the glowing dots in
    /// the footer of its "Who spoke?" card.
    var recognizedNames: [String] = []
    /// Every speaker row of the meeting (ids and sources only), so the card's
    /// anonymous scorecard can see the whole meeting.
    var meetingSpeakers: [SpeakerMeetingSpeakerRow] = []

    var id: String {
        [
            speakerId.uuidString,
            transcriptURL.path,
            channel.rawValue,
            diarizerSpeakerId
        ].joined(separator: "|")
    }

    var speakerLabel: String {
        "\(channelPrefix)/\(sourceName)"
    }

    private var channelPrefix: String {
        switch channel {
        case .mic:
            return "Mic"
        case .system:
            return "System"
        }
    }
}

struct SpeakerPendingVoiceGroup: Identifiable, Sendable {
    let representative: SpeakerPendingReviewItem
    let meetingCount: Int
    let sampleText: String?

    var id: UUID { representative.speakerId }
}

/// One call with voices still waiting for a name, for the "Name these
/// people" cards in Speakers. A voice heard in several calls shows once,
/// under the most recent one; naming it there names it everywhere.
/// One speaker row of a saved meeting's frontmatter: which voice, which
/// saved profile, and how it got its name (`db`, `db_pending`, ...). No name.
struct SpeakerMeetingSpeakerRow: Equatable, Sendable {
    let diarizerSpeakerId: String
    let channel: SpeakerReviewChannel
    let profileID: UUID?
    let source: String
}

struct SpeakerPendingMeetingGroup: Identifiable, Sendable {
    let transcriptURL: URL
    let transcriptId: UUID?
    let meetingTitle: String
    let recordedAt: Date?
    let fallbackDate: Date
    let durationSeconds: Int?
    let isImported: Bool
    let voices: [SpeakerPendingVoiceGroup]
    /// Remote voices this meeting named on its own.
    var recognizedNames: [String] = []
    /// Every speaker row of the meeting, for the card's scorecard.
    var meetingSpeakers: [SpeakerMeetingSpeakerRow] = []

    var id: String { SpeakerReviewSkippedCalls.key(transcriptId: transcriptId, transcriptURL: transcriptURL) }
}

/// Calls someone chose to skip in "Name these people". Saved, unlike the
/// per-voice Skip, so a skipped call stays skipped after a restart; its
/// voices stay reachable under Everyone.
enum SpeakerReviewSkippedCalls {
    static let defaultsKey = "speakerReviewSkippedCalls"
    private static let limit = 500

    static func key(transcriptId: UUID?, transcriptURL: URL) -> String {
        transcriptId?.uuidString ?? transcriptURL.standardizedFileURL.path
    }

    static func load(defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: defaultsKey) ?? [])
    }

    static func add(_ key: String, defaults: UserDefaults = .standard) {
        var keys = defaults.stringArray(forKey: defaultsKey) ?? []
        guard !keys.contains(key) else { return }
        keys.append(key)
        defaults.set(Array(keys.suffix(limit)), forKey: defaultsKey)
    }
}

enum SpeakerReviewQueueScanner {
    private static let excludedMarkdownFilenames: Set<String> = ["AGENT.md", "CLAUDE.md"]
    private static let reviewPreviewByteLimit = 256 * 1024
    private static let noPendingSpeakersCache = NoPendingSpeakersCache()
    private static let pendingSummaryCache = PendingSummaryCache()

    /// Remembers transcripts that had no pending speakers the last time they
    /// were read, keyed by path plus modification date and size. The Speakers
    /// page rescans after every rename, merge, and meeting save; without this
    /// each rescan re-read up to 256 KB of every saved meeting.
    final class NoPendingSpeakersCache: @unchecked Sendable {
        struct Fingerprint: Equatable {
            let modifiedAt: Date?
            let size: Int?
        }

        private static let maxEntries = 20_000
        private let lock = NSLock()
        private var entries: [String: Fingerprint] = [:]

        func contains(_ url: URL, fingerprint: Fingerprint) -> Bool {
            guard fingerprint.modifiedAt != nil else { return false }
            lock.lock()
            defer { lock.unlock() }
            return entries[url.standardizedFileURL.path] == fingerprint
        }

        func insert(_ url: URL, fingerprint: Fingerprint) {
            guard fingerprint.modifiedAt != nil else { return }
            lock.lock()
            defer { lock.unlock() }
            if entries.count >= Self.maxEntries {
                entries.removeAll(keepingCapacity: true)
            }
            entries[url.standardizedFileURL.path] = fingerprint
        }
    }

    /// The other half: for transcripts that do list `db_pending` speakers,
    /// remembers what `pendingItems` read from the file (title, dates, the
    /// pending speakers and their sample lines), keyed the same way. Users who
    /// rarely name voices keep most meetings pending, so without this every
    /// rescan re-read and re-parsed nearly every transcript. Profiles, clips
    /// and audio files are still checked fresh on each scan.
    fileprivate final class PendingSummaryCache: @unchecked Sendable {
        private static let maxEntries = 20_000
        private let lock = NSLock()
        private var entries: [String: (fingerprint: NoPendingSpeakersCache.Fingerprint, summary: PendingSummary)] = [:]

        func summary(for url: URL, fingerprint: NoPendingSpeakersCache.Fingerprint) -> PendingSummary? {
            guard fingerprint.modifiedAt != nil else { return nil }
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[url.standardizedFileURL.path], entry.fingerprint == fingerprint else { return nil }
            return entry.summary
        }

        func insert(_ summary: PendingSummary, for url: URL, fingerprint: NoPendingSpeakersCache.Fingerprint) {
            guard fingerprint.modifiedAt != nil else { return }
            lock.lock()
            defer { lock.unlock() }
            if entries.count >= Self.maxEntries {
                entries.removeAll(keepingCapacity: true)
            }
            entries[url.standardizedFileURL.path] = (fingerprint, summary)
        }
    }

    /// Clip quotes are validated once by the caller alongside its clip URL snapshot.
    static func loadPendingItems(
        transcriptsDirectory: URL = MeetingStoragePaths.transcriptsFolder,
        profiles: [SpeakerProfile],
        clipURLsByProfileID: [UUID: URL],
        clipQuotesByProfileID: [UUID: String] = [:]
    ) -> [SpeakerPendingReviewItem] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: transcriptsDirectory.path),
              let urls = try? fileManager.contentsOfDirectory(
                at: transcriptsDirectory,
                includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey, .isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        let profilesById = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })

        let items = urls.flatMap { url -> [SpeakerPendingReviewItem] in
            guard isMarkdownCandidate(url, fileManager: fileManager) else {
                return []
            }

            let values = try? url.resourceValues(
                forKeys: [.contentModificationDateKey, .creationDateKey, .fileSizeKey]
            )
            let fingerprint = values.map {
                NoPendingSpeakersCache.Fingerprint(
                    modifiedAt: $0.contentModificationDate,
                    size: $0.fileSize
                )
            }
            // Most saved meetings have no unnamed voices. Skip re-reading
            // those until the file changes (naming a speaker rewrites it).
            if let fingerprint, noPendingSpeakersCache.contains(url, fingerprint: fingerprint) {
                return []
            }
            let fileDate = values?.creationDate ?? values?.contentModificationDate ?? .distantPast
            // An unchanged pending transcript is rebuilt from what was read
            // last time, unless a voice lost its clip since and the summary
            // was made without the transcript lines that fallback needs.
            if let fingerprint,
               let summary = pendingSummaryCache.summary(for: url, fingerprint: fingerprint),
               summary.hasLineWindows || !summary.needsAudioFallback(clipURLsByProfileID: clipURLsByProfileID) {
                return pendingItems(
                    from: summary,
                    transcriptURL: url,
                    fileDate: fileDate,
                    profilesById: profilesById,
                    clipURLsByProfileID: clipURLsByProfileID,
                    clipQuotesByProfileID: clipQuotesByProfileID
                )
            }
            guard let markdown = readMarkdownPreview(from: url) else {
                return []
            }
            if let fingerprint, !hasPendingSpeakers(in: markdown) {
                noPendingSpeakersCache.insert(url, fingerprint: fingerprint)
                return []
            }

            guard let summary = pendingSummary(
                in: markdown,
                transcriptURL: url
            ) else {
                return []
            }
            if let fingerprint {
                pendingSummaryCache.insert(summary, for: url, fingerprint: fingerprint)
            }
            return pendingItems(
                from: summary,
                transcriptURL: url,
                fileDate: fileDate,
                profilesById: profilesById,
                clipURLsByProfileID: clipURLsByProfileID,
                clipQuotesByProfileID: clipQuotesByProfileID
            )
        }

        return items.sorted { lhs, rhs in
            let lhsDate = lhs.recordedAt ?? lhs.fallbackDate
            let rhsDate = rhs.recordedAt ?? rhs.fallbackDate
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            if lhs.meetingTitle != rhs.meetingTitle {
                return lhs.meetingTitle.localizedCaseInsensitiveCompare(rhs.meetingTitle) == .orderedAscending
            }
            return lhs.speakerLabel.localizedCaseInsensitiveCompare(rhs.speakerLabel) == .orderedAscending
        }
    }

    /// True when the transcript lists any `db_pending` speaker. Without one,
    /// `pendingItems` is empty whatever the current profiles are.
    static func hasPendingSpeakers(in markdown: String) -> Bool {
        guard let document = TranscriptFrontmatter.document(in: markdown) else { return false }
        return frontmatterSpeakers(from: document.lines).contains { $0.source == "db_pending" }
    }

    static func pendingItems(
        in markdown: String,
        transcriptURL: URL,
        fileDate: Date = .distantPast,
        profilesById: [UUID: SpeakerProfile],
        clipURLsByProfileID: [UUID: URL],
        clipQuotesByProfileID: [UUID: String] = [:]
    ) -> [SpeakerPendingReviewItem] {
        guard let summary = pendingSummary(
            in: markdown,
            transcriptURL: transcriptURL
        ) else { return [] }
        return pendingItems(
            from: summary,
            transcriptURL: transcriptURL,
            fileDate: fileDate,
            profilesById: profilesById,
            clipURLsByProfileID: clipURLsByProfileID,
            clipQuotesByProfileID: clipQuotesByProfileID
        )
    }

    /// What `pendingItems` needs from one transcript, independent of the
    /// current profiles, clips and audio files.
    fileprivate struct PendingSummary: Sendable {
        struct Speaker: Sendable {
            let speaker: FrontmatterSpeaker
            let sampleText: String?
            /// The retained-audio preview window when the voice plays from
            /// the mixed recording, and when it plays from its own channel.
            /// Both windows and `sampleText` come from the same transcript
            /// turn (`SpeakerReviewSamplePolicy`).
            let mixedWindow: SampleWindow?
            let channelWindow: SampleWindow?
        }

        let meetingTitle: String
        let recordedAt: Date?
        let transcriptId: UUID?
        let meetingDuration: Int?
        let isImported: Bool
        /// Only the `db_pending` speakers, in frontmatter order.
        let speakers: [Speaker]
        /// Remote voices named on their own (`db`), in frontmatter order.
        let recognizedNames: [String]
        /// Every speaker row, in frontmatter order.
        let meetingSpeakers: [SpeakerMeetingSpeakerRow]
        let hasLineWindows: Bool

        func needsAudioFallback(clipURLsByProfileID: [UUID: URL]) -> Bool {
            speakers.contains { $0.speaker.dbId.map { clipURLsByProfileID[$0] == nil } == true }
        }
    }

    fileprivate struct SampleWindow: Sendable {
        let startTime: TimeInterval
        let duration: TimeInterval
        let text: String?
    }

    private static func pendingSummary(
        in markdown: String,
        transcriptURL: URL
    ) -> PendingSummary? {
        guard let document = TranscriptFrontmatter.document(in: markdown) else { return nil }

        let meetingDuration = TranscriptFrontmatter.durationSeconds(from: document.values["duration"])
        let pendingSpeakers = frontmatterSpeakers(from: document.lines).filter { $0.source == "db_pending" }
        let transcriptLines = HomeMeetingPreviewContent.make(from: markdown).transcriptLines
        // v2 rows as `[MM:SS] [Mic/Name] text`, so the label search below finds them.
        let bracketedBody = TranscriptFrontmatter.body(in: TranscriptFrontmatterDialogue.bracketedLines(in: markdown))
            ?? document.body
        let meetingDurationSeconds = meetingDuration.map(TimeInterval.init)

        return PendingSummary(
            meetingTitle: normalizedTitle(document.values["title"], fallbackURL: transcriptURL),
            recordedAt: TranscriptFrontmatter.recordedAt(values: document.values),
            transcriptId: TranscriptFrontmatter.captureID(in: document.values),
            meetingDuration: meetingDuration,
            isImported: document.values["imported_at"] != nil,
            speakers: pendingSpeakers.map { speaker in
                let identity = (
                    persistentSpeakerID: speaker.dbId,
                    diarizerSpeakerID: speaker.id,
                    channel: speaker.channel == .mic ? HomeMeetingSpeakerChannel.mic : .system
                )
                let mixedSample = SpeakerReviewSamplePolicy.sample(
                    persistentSpeakerID: identity.persistentSpeakerID,
                    diarizerSpeakerID: identity.diarizerSpeakerID,
                    channel: identity.channel,
                    in: transcriptLines,
                    meetingDuration: meetingDurationSeconds,
                    requiredWindow: .mixed
                )
                let channelSample = SpeakerReviewSamplePolicy.sample(
                    persistentSpeakerID: identity.persistentSpeakerID,
                    diarizerSpeakerID: identity.diarizerSpeakerID,
                    channel: identity.channel,
                    in: transcriptLines,
                    meetingDuration: meetingDurationSeconds,
                    requiredWindow: .channel
                )
                let quoteSample = mixedSample ?? channelSample
                return PendingSummary.Speaker(
                    speaker: speaker,
                    sampleText: quoteSample.flatMap { cleanedSample($0.line.text) }
                        ?? sampleText(in: bracketedBody, speakerName: speaker.name, channel: speaker.channel),
                    mixedWindow: sampleWindow(from: mixedSample?.mixedWindow),
                    channelWindow: sampleWindow(from: channelSample?.channelWindow)
                )
            },
            recognizedNames: recognizedNames(in: document.lines),
            meetingSpeakers: frontmatterSpeakers(from: document.lines).map {
                SpeakerMeetingSpeakerRow(diarizerSpeakerId: $0.id, channel: $0.channel, profileID: $0.dbId, source: $0.source)
            },
            hasLineWindows: !transcriptLines.isEmpty
        )
    }

    private static func pendingItems(
        from summary: PendingSummary,
        transcriptURL: URL,
        fileDate: Date,
        profilesById: [UUID: SpeakerProfile],
        clipURLsByProfileID: [UUID: URL],
        clipQuotesByProfileID: [UUID: String]
    ) -> [SpeakerPendingReviewItem] {
        let audio = summary.needsAudioFallback(clipURLsByProfileID: clipURLsByProfileID)
            ? MeetingAudioArchiveResolver.attachment(forTranscript: transcriptURL)
            : nil

        let items: [SpeakerPendingReviewItem] = summary.speakers.compactMap { entry in
            let speaker = entry.speaker
            guard let dbId = speaker.dbId,
                  let profile = profilesById[dbId],
                  profile.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false else {
                return nil
            }

            let clipURL = clipURLsByProfileID[dbId]
            let fallback = clipURL == nil ? retainedSample(for: entry, audio: audio) : nil
            let sampleText: String?
            if clipURL != nil {
                sampleText = clipQuotesByProfileID[dbId].flatMap(cleanedSample)
            } else {
                sampleText = fallback?.text ?? entry.sampleText
            }
            return SpeakerPendingReviewItem(
                speakerId: dbId,
                diarizerSpeakerId: speaker.id,
                channel: speaker.channel,
                transcriptURL: transcriptURL,
                transcriptId: summary.transcriptId,
                meetingTitle: summary.meetingTitle,
                recordedAt: summary.recordedAt,
                fallbackDate: fileDate,
                sampleText: sampleText,
                clipURL: clipURL,
                retainedAudioSample: fallback?.sample,
                callCount: profile.callCount,
                profile: profile,
                sourceName: speaker.name,
                meetingDurationSeconds: summary.meetingDuration,
                isImported: summary.isImported,
                callAppShownName: speaker.callAppShownName,
                recognizedNames: summary.recognizedNames,
                meetingSpeakers: summary.meetingSpeakers
            )
        }

        return deduplicatedPendingItems(items)
    }

    /// Collapses the per-meeting review queue into one entry per distinct voice.
    /// Items are expected newest-first (the order `loadPendingItems` returns), so
    /// each group's representative is that voice's most recent appearance.
    static func groupedByVoice(_ items: [SpeakerPendingReviewItem]) -> [SpeakerPendingVoiceGroup] {
        var order: [UUID] = []
        var itemsBySpeakerID: [UUID: [SpeakerPendingReviewItem]] = [:]

        for item in items {
            if itemsBySpeakerID[item.speakerId] == nil {
                order.append(item.speakerId)
            }
            itemsBySpeakerID[item.speakerId, default: []].append(item)
        }

        return order.compactMap { speakerId in
            guard let groupItems = itemsBySpeakerID[speakerId],
                  let representative = groupItems.first else {
                return nil
            }

            let transcriptPaths = Set(groupItems.map { $0.transcriptURL.standardizedFileURL.path })
            return SpeakerPendingVoiceGroup(
                representative: representative,
                meetingCount: transcriptPaths.count,
                sampleText: representative.sampleText
            )
        }
    }

    /// Groups voices under the call they were last heard in, newest call
    /// first (voices arrive newest-first from `groupedByVoice`).
    static func groupedByMeeting(_ voices: [SpeakerPendingVoiceGroup]) -> [SpeakerPendingMeetingGroup] {
        var order: [String] = []
        var voicesByKey: [String: [SpeakerPendingVoiceGroup]] = [:]
        for voice in voices {
            let item = voice.representative
            let key = SpeakerReviewSkippedCalls.key(transcriptId: item.transcriptId, transcriptURL: item.transcriptURL)
            if voicesByKey[key] == nil { order.append(key) }
            voicesByKey[key, default: []].append(voice)
        }
        return order.compactMap { key in
            guard let groupVoices = voicesByKey[key], let item = groupVoices.first?.representative else { return nil }
            return SpeakerPendingMeetingGroup(
                transcriptURL: item.transcriptURL,
                transcriptId: item.transcriptId,
                meetingTitle: item.meetingTitle,
                recordedAt: item.recordedAt,
                fallbackDate: item.fallbackDate,
                durationSeconds: item.meetingDurationSeconds,
                isImported: item.isImported,
                voices: groupVoices,
                recognizedNames: item.recognizedNames,
                meetingSpeakers: item.meetingSpeakers
            )
        }
    }

    private static func deduplicatedPendingItems(_ items: [SpeakerPendingReviewItem]) -> [SpeakerPendingReviewItem] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }

    /// Remote voices the meeting named on its own: `db` speakers with a name,
    /// each name once.
    static func recognizedNames(in frontmatterLines: [String]) -> [String] {
        var seen = Set<String>()
        return frontmatterSpeakers(from: frontmatterLines).compactMap { speaker in
            let name = speaker.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard speaker.source == "db", speaker.channel == .system, !name.isEmpty,
                  seen.insert(name.lowercased()).inserted else { return nil }
            return name
        }
    }

    fileprivate struct FrontmatterSpeaker: Sendable {
        let id: String
        let channel: SpeakerReviewChannel
        let dbId: UUID?
        let name: String
        let source: String
        /// Legacy `name_source`: transcripts saved before call-app names
        /// became evidence-only showed the call app's name as `name` with
        /// `name_source: call_app`.
        var nameSource: String? = nil
        /// `call_app_name`: what the call app showed while this voice talked.
        var callAppName: String? = nil

        /// The call app's name for this voice, as a review hint:
        /// `call_app_name`, else a legacy `name_source: call_app` row's
        /// `name`. Without either, `name` is the plain transcript label.
        var callAppShownName: String? {
            if let callAppName {
                let trimmed = callAppName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            guard nameSource == "call_app" else { return nil }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    private static func retainedSample(
        for entry: PendingSummary.Speaker,
        audio: MeetingAudioAttachment?
    ) -> (sample: SpeakerRetainedAudioSample, text: String?)? {
        guard let audio else { return nil }
        let speaker = entry.speaker
        let urls = audio.retranscriptionURLs + audio.urls
        let channelStem = speaker.channel == .mic
            ? MeetingAudioArchiveResolver.microphoneStem : MeetingAudioArchiveResolver.systemStem
        let channelURL = urls.first { $0.deletingPathExtension().lastPathComponent == channelStem }
        let importedURL = speaker.channel == .system
            ? urls.first { $0.deletingPathExtension().lastPathComponent == MeetingAudioArchiveResolver.importedStem }
            : nil
        let mixedURL = urls.first { $0.deletingPathExtension().lastPathComponent == MeetingAudioArchiveResolver.playbackStem }
        guard let url = channelURL ?? importedURL ?? mixedURL else { return nil }
        let usesMixedTimeline = url == importedURL || url == mixedURL
        guard let window = usesMixedTimeline ? entry.mixedWindow : entry.channelWindow else { return nil }
        return (
            SpeakerRetainedAudioSample(url: url, startTime: window.startTime, duration: window.duration),
            window.text
        )
    }

    private static func sampleWindow(from window: SpeakerReviewSamplePolicy.Window?) -> SampleWindow? {
        guard let window else { return nil }
        return SampleWindow(
            startTime: window.startTime,
            duration: window.duration,
            text: cleanedSample(window.text)
        )
    }

    private static func frontmatterSpeakers(from lines: [String]) -> [FrontmatterSpeaker] {
        var speakers: [FrontmatterSpeaker] = []
        var inSpeakersBlock = false
        var current: [String: String]?

        func finishCurrent() {
            guard let current,
                  let id = current["id"],
                  let name = current["name"],
                  let source = current["source"] else {
                return
            }

            let channel = current["channel"]
                .flatMap { SpeakerReviewChannel(rawValue: $0) } ?? .system
            speakers.append(FrontmatterSpeaker(
                id: id,
                channel: channel,
                dbId: current["db_id"].flatMap(UUID.init(uuidString:)),
                name: name,
                source: source,
                nameSource: current["name_source"],
                callAppName: current["call_app_name"]
            ))
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "speakers:" {
                inSpeakersBlock = true
                continue
            }

            guard inSpeakersBlock else { continue }

            if !line.hasPrefix("  "), !trimmed.isEmpty {
                finishCurrent()
                current = nil
                break
            }

            if trimmed.hasPrefix("- ") {
                finishCurrent()
                current = [:]
                let keyValue = String(trimmed.dropFirst(2))
                writeKeyValue(keyValue, into: &current)
            } else if current != nil {
                writeKeyValue(trimmed, into: &current)
            }
        }

        finishCurrent()
        return speakers
    }

    private static func writeKeyValue(_ line: String, into current: inout [String: String]?) {
        let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        // Labels and hints share the writer's YAML escaping, including legacy
        // call-app labels. Decode each complete scalar once; other keys stay as before.
        let value = key == "name" || key == "call_app_name"
            ? TranscriptFrontmatter.unquoteYAMLScalar(parts[1])
            : normalizeFrontmatterValue(parts[1])
        current?[key] = value
    }

    private static func normalizeFrontmatterValue(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    private static func normalizedTitle(_ title: String?, fallbackURL: URL) -> String {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty { return trimmed }
        return fallbackURL.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
    }

    private static func sampleText(
        in body: String,
        speakerName: String,
        channel: SpeakerReviewChannel
    ) -> String? {
        let label = "[\(channelPrefix(for: channel))/\(speakerName)]"
        let lines = body.components(separatedBy: .newlines)

        for index in lines.indices {
            let line = lines[index]
            guard let labelRange = line.range(of: label) else { continue }

            let sameLine = String(line[labelRange.upperBound...])
            if let cleaned = cleanedSample(sameLine) {
                return cleaned
            }

            for nextIndex in lines.indices where nextIndex > index && nextIndex <= index + 4 {
                if let cleaned = cleanedSample(lines[nextIndex]) {
                    return cleaned
                }
            }
        }

        return nil
    }

    private static func channelPrefix(for channel: SpeakerReviewChannel) -> String {
        switch channel {
        case .mic:
            return "Mic"
        case .system:
            return "System"
        }
    }

    private static func cleanedSample(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("#"),
              !trimmed.hasPrefix("---"),
              !looksLikeSpeakerLine(trimmed) else {
            return nil
        }

        if trimmed.count <= 160 { return trimmed }
        let end = trimmed.index(trimmed.startIndex, offsetBy: 157)
        return String(trimmed[..<end]) + "..."
    }

    private static func looksLikeSpeakerLine(_ line: String) -> Bool {
        line.hasPrefix("**") || line.hasPrefix("[")
    }

    private static func isMarkdownCandidate(_ url: URL, fileManager: FileManager) -> Bool {
        guard url.pathExtension == "md", !excludedMarkdownFilenames.contains(url.lastPathComponent) else {
            return false
        }

        if let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
           values.isRegularFile == false {
            return false
        }

        return true
    }

    private static func readMarkdownPreview(from url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        // Pool the read so a scan over many files doesn't keep every buffer alive.
        return autoreleasepool(invoking: { () -> String? in
            guard let data = try? handle.read(upToCount: reviewPreviewByteLimit) else { return nil }
            return String(decoding: data, as: UTF8.self)
        })
    }
}
