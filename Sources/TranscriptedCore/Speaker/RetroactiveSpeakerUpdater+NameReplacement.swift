import Foundation

// MARK: - Retroactive Speaker Updates: Name Replacement and Frontmatter Metadata
//
// Moved out of RetroactiveSpeakerUpdater.swift unchanged: transcript URL
// resolution, scoped name replacement, and frontmatter speaker metadata helpers.

extension TranscriptSaver {

    /// Resolve a transcript URL that may have been renamed by MeetingTranscriptStyler.
    /// Uses the canonical stable-identity resolver shared with recovery flows.
    static func resolveTranscriptURL(
        _ url: URL,
        transcriptId: UUID,
        currentDirectoryProvider: (@Sendable () -> URL?)? = nil
    ) -> URL? {
        if case .resolved(let resolvedURL) = resolveTranscript(
            url, transcriptId: transcriptId, currentDirectoryProvider: currentDirectoryProvider
        ) {
            return resolvedURL
        }
        return nil
    }

    /// Which step of the lookup missed. Coarse on purpose: each case maps to an
    /// off-device failure code, so none may carry a path, filename or error text.
    enum TranscriptLookupMiss: Equatable, Sendable {
        /// The host named no current capture library (for example a custom
        /// library that is offline).
        case libraryUnavailable
        /// A searched meetings folder could not be listed.
        case folderUnreadable
        /// A Markdown entry in a searched folder could not be inspected, so the
        /// lookup cannot prove the stable id is unique.
        case entryUnreadable
        /// More than one transcript in a searched folder has this stable id.
        case identityDuplicated
        /// The matching transcript, or its folder, is not writable.
        case notWritable
        /// No transcript with this stable id is where the lookup may look.
        case notFound

        var failureReason: SpeakerFinalizationFailureReason {
            switch self {
            case .libraryUnavailable: return .transcriptLibraryUnavailable
            case .folderUnreadable: return .transcriptFolderUnreadable
            case .entryUnreadable: return .transcriptEntryUnreadable
            case .identityDuplicated: return .transcriptIdentityDuplicated
            case .notWritable: return .transcriptNotWritable
            case .notFound: return .transcriptUnresolved
            }
        }
    }

    enum TranscriptResolution: Equatable, Sendable {
        case resolved(URL)
        case unresolved(TranscriptLookupMiss)
    }

    /// The same lookup as `resolveTranscriptURL`; a miss says which step failed.
    static func resolveTranscript(
        _ url: URL,
        transcriptId: UUID,
        currentDirectoryProvider: (@Sendable () -> URL?)? = nil
    ) -> TranscriptResolution {
        if let currentDirectoryProvider {
            // The app can move or copy its capture library while this review is
            // open. Re-read its authority at each serialized save/publication.
            guard let currentDirectory = currentDirectoryProvider() else { return .unresolved(.libraryUnavailable) }
            let isOriginalDirectory = currentDirectory.standardizedFileURL.resolvingSymlinksInPath()
                == url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            if isOriginalDirectory, isRegularTranscript(url),
               let values = try? TranscriptFrontmatter.readValues(from: url),
               TranscriptFrontmatter.captureID(in: values) == transcriptId {
                return isWritableTranscript(url) ? .resolved(url) : .unresolved(.notWritable)
            }
            switch uniqueReviewTranscript(in: currentDirectory, transcriptId: transcriptId) {
            case .found(let currentURL):
                return isWritableTranscript(currentURL) ? .resolved(currentURL) : .unresolved(.notWritable)
            case .rejected(let miss):
                // Never fall back to a stale original after an ambiguous or
                // unavailable current lookup (including a read-only match).
                return .unresolved(miss)
            case .missing:
                guard !isOriginalDirectory else { return .unresolved(.notFound) }
                // Switch-without-copy leaves a pending review's capture in its
                // original library. Only a complete, empty current lookup may
                // fall back to that exact stable identity.
                switch uniqueReviewTranscript(in: url.deletingLastPathComponent(), transcriptId: transcriptId) {
                case .found(let originalURL):
                    return isWritableTranscript(originalURL) ? .resolved(originalURL) : .unresolved(.notWritable)
                case .missing, .rejected(.folderUnreadable):
                    // An original library that is gone (moved away or offline)
                    // while the current one has no copy: nothing left to find.
                    return .unresolved(.notFound)
                case .rejected(let miss):
                    return .unresolved(miss)
                }
            }
        }
        if let frontmatter = try? TranscriptFrontmatter.readValues(from: url),
           TranscriptFrontmatter.captureID(in: frontmatter) == transcriptId {
            return .resolved(url)
        }

        let dir = url.deletingLastPathComponent()
        guard let resolvedURL = existingTranscriptURL(in: dir, transcriptId: transcriptId) else {
            AppLogger.pipeline.error("Failed to resolve transcript by stable id", [
                "expected": url.lastPathComponent,
                "transcriptId": transcriptId.uuidString
            ])
            return .unresolved(.notFound)
        }

        let logicalResolvedURL = dir.appendingPathComponent(resolvedURL.lastPathComponent)
        if logicalResolvedURL.standardizedFileURL != url.standardizedFileURL {
            AppLogger.pipeline.info("Resolved renamed transcript", [
                "from": url.lastPathComponent,
                "to": logicalResolvedURL.lastPathComponent
            ])
        }
        return .resolved(logicalResolvedURL)
    }

    private enum ReviewTranscriptLookup {
        case found(URL)
        case missing
        case rejected(TranscriptLookupMiss)
    }

    /// Exactly one non-recursive directory, chosen by the host. A copied
    /// library is authoritative only when its stable identity is unambiguous.
    private static func uniqueReviewTranscript(in directory: URL, transcriptId: UUID) -> ReviewTranscriptLookup {
        guard FileManager.default.isReadableFile(atPath: directory.path),
              let files = transcriptDirectoryContents(of: directory) else { return .rejected(.folderUnreadable) }
        var match: URL?
        for file in files where file.pathExtension.lowercased() == "md" {
            guard let properties = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
                return .rejected(.entryUnreadable)
            }
            guard properties.isRegularFile == true, properties.isSymbolicLink != true else { continue }
            let values: [String: String]?
            do { values = try TranscriptFrontmatter.readValues(from: file) }
            catch { return .rejected(.entryUnreadable) }
            guard let values, TranscriptFrontmatter.captureID(in: values) == transcriptId else { continue }
            guard match == nil else { return .rejected(.identityDuplicated) }
            // Directory enumeration can canonicalize /var to /private/var.
            // Keep the host's logical library URL, as the legacy resolver does.
            match = directory.appendingPathComponent(file.lastPathComponent)
        }
        return match.map(ReviewTranscriptLookup.found) ?? .missing
    }

    private static func isRegularTranscript(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    private static func isWritableTranscript(_ url: URL) -> Bool {
        FileManager.default.isWritableFile(atPath: url.path)
            && FileManager.default.isWritableFile(atPath: url.deletingLastPathComponent().path)
    }

    /// Replace all occurrences of a speaker name throughout a transcript's YAML and body.
    /// Handles YAML frontmatter, body labels, wiki links, and speaker breakdown.
    /// Pass `updateSpeakerTag: true` when the old name also has an Obsidian tag to rename.
    static func applyNameReplacement(in content: inout String, oldName: String, newName: String, updateSpeakerTag: Bool) {
        // Security: YAML-escape both names before matching and replacing double-quoted scalars.
        let oldNameLine = "name: \"\(escapeYAML(oldName))\""
        let newNameLine = "name: \"\(escapeYAML(newName))\""
        let oldTagLine = "- speaker/\(speakerTagSlug(oldName))"
        let newTagLine = "- speaker/\(speakerTagSlug(newName))"
        // Whole lines only: a `call_app_name:` row with the same value is the
        // call app's evidence, and `speaker/alex-kim` is not `speaker/alex`.
        var lines = content.components(separatedBy: "\n")
        for index in lines.indices {
            let line = lines[index]
            let indent = line.prefix(while: { $0 == " " })
            let trimmed = line.dropFirst(indent.count).trimmingCharacters(in: .whitespaces)
            if trimmed == oldNameLine {
                lines[index] = "\(indent)\(newNameLine)"
            } else if trimmed == "- \(oldNameLine)" {
                lines[index] = "\(indent)- \(newNameLine)"
            } else if updateSpeakerTag, trimmed == oldTagLine {
                lines[index] = "\(indent)\(newTagLine)"
            }
        }
        content = lines.joined(separator: "\n")
        content = content.replacingOccurrences(of: "[System/\(oldName)]", with: "[System/\(newName)]")
        content = content.replacingOccurrences(of: "[Mic/\(oldName)]", with: "[Mic/\(newName)]")
        // v2 rows, qualified by `TranscriptFrontmatterDialogue.withQualifiedLabels`.
        content = content.replacingOccurrences(of: "**System/\(oldName):**", with: "**System/\(newName):**")
        content = content.replacingOccurrences(of: "**Mic/\(oldName):**", with: "**Mic/\(newName):**")
        content = content.replacingOccurrences(of: "[[\(oldName)]]", with: "[[\(newName)]]")
        content = content.replacingOccurrences(of: "**\(oldName):**", with: "**\(newName):**")
    }

    /// The Obsidian tag slug the formatter writes for a named speaker.
    private static func speakerTagSlug(_ name: String) -> String {
        name.replacingOccurrences(of: " ", with: "-").lowercased()
    }

    static func applyScopedNameReplacement(
        in content: inout String,
        oldName: String,
        newName: String,
        channel: UtteranceChannel
    ) {
        let prefix = channel == .mic ? "Mic" : "System"
        replaceTranscriptSpeakerLabels(
            in: &content,
            prefix: prefix,
            oldName: oldName,
            newName: newName
        )
        replaceSpeakerBreakdownName(
            in: &content,
            oldName: oldName,
            newName: newName,
            channel: channel
        )
    }

    // replaceTranscriptSpeakerLabels / countTranscriptSpeakerLabels / isTranscriptLabelPrefix
    // moved to RetroactiveSpeakerUpdater+TranscriptRewrite.swift.
    // replaceSpeakerBreakdownName / countSpeakerBreakdownRows / speakerBreakdownContentRange
    // moved to RetroactiveSpeakerUpdater+BreakdownRewrite.swift. (audit 2026-07-08 wave 2)

    static func makeSpeakerNameChangesByChannelKey(
        updates: [SpeakerNameUpdate],
        content: String
    ) -> [String: (oldName: String, newName: String)] {
        var changes: [String: (oldName: String, newName: String)] = [:]
        for update in updates {
            let key = update.channel.speakerKey(diarizerSpeakerId: update.diarizerSpeakerId)
            changes[key] = (
                oldName: currentSpeakerName(
                    in: content,
                    diarizerSpeakerId: update.diarizerSpeakerId,
                    channel: update.channel
                )
                    ?? "Speaker \(update.diarizerSpeakerId)",
                newName: update.newName
            )
        }
        return changes
    }

    /// Shared engine behind `applyScopedTranscriptLabelReplacements` (transcript
    /// body labels) and `applyScopedBreakdownNameReplacements` (speaker breakdown
    /// rows): both are used as a fallback when a full-section rewrite can't prove
    /// itself unambiguous. Each builds a plan of pending speaker-name swaps gated on
    /// an exact occurrence-count match (so a rename is skipped rather than partially
    /// applied when the document's counts don't line up with what's expected), then
    /// stages the swaps behind placeholder tokens before resolving them to the real
    /// new names, so overlapping old/new names can't collide mid-pass.
    ///
    /// The two callers differ in:
    /// - whether a key with no resolvable channel/diarizer target is a hard failure
    ///   (transcript) or a soft skip (breakdown, which is already scoped to specific
    ///   `channels` and expects unrelated keys to be skipped);
    /// - whether the occurrence count is checked while building the plan (transcript,
    ///   against the expected utterance count) or deferred to a second pass over the
    ///   built plans (breakdown, always requiring exactly one row); and
    /// - how "occurrences" are counted/replaced (transcript labels vs. breakdown rows)
    ///   and what a valid replaced-count looks like (`> 0` vs. `== 1`).
    ///
    /// Deduped from two ~80-line near-identical copies (audit 2026-07-08 wave 2).
    static func applyScopedReplacements(
        in content: inout String,
        updatesByChannelKey: [String: (oldName: String, newName: String)],
        result: TranscriptionResult,
        channelFilter: Set<UtteranceChannel>?,
        missingTargetFails: Bool,
        tokenKind: String,
        gateCountAtPlanTime: Bool,
        countOccurrences: (String, String, String, UtteranceChannel) -> Int,
        performReplace: (inout String, String, String, String, UtteranceChannel) -> Int,
        replacedCountIsValid: (Int) -> Bool
    ) -> Bool {
        var replacementPlans: [(prefix: String, oldName: String, newName: String, channel: UtteranceChannel)] = []

        for key in updatesByChannelKey.keys.sorted() {
            guard let update = updatesByChannelKey[key] else { continue }
            guard update.oldName != update.newName else { continue }

            guard let target = channelAndDiarizerID(forSpeakerKey: key) else {
                if missingTargetFails { return false }
                continue
            }
            if let channelFilter, !channelFilter.contains(target.channel) {
                continue
            }

            let prefix = target.channel == .mic ? "Mic" : "System"
            let expectedCount = expectedVisibleUtteranceCount(
                in: result,
                channel: target.channel,
                diarizerSpeakerId: target.diarizerSpeakerId
            )

            if expectedCount == 0 {
                guard countOccurrences(content, prefix, update.oldName, target.channel) == 0 else { return false }
                continue
            }

            if gateCountAtPlanTime {
                guard countOccurrences(content, prefix, update.oldName, target.channel) == expectedCount else {
                    return false
                }
            }

            replacementPlans.append((prefix: prefix, oldName: update.oldName, newName: update.newName, channel: target.channel))
        }

        if !gateCountAtPlanTime {
            for plan in replacementPlans {
                guard countOccurrences(content, plan.prefix, plan.oldName, plan.channel) == 1 else {
                    return false
                }
            }
        }

        var deferredReplacements: [(token: String, newName: String)] = []
        for (index, plan) in replacementPlans.enumerated() {
            let token = scopedReplacementToken(kind: tokenKind, index: index)
            let replaced = performReplace(&content, plan.prefix, plan.oldName, token, plan.channel)
            guard replacedCountIsValid(replaced) else { return false }
            deferredReplacements.append((token: token, newName: plan.newName))
        }
        applyDeferredScopedReplacements(in: &content, replacements: deferredReplacements)
        return true
    }

    private static func scopedReplacementToken(kind: String, index: Int) -> String {
        "__TRANSCRIPTED_SCOPED_\(kind.uppercased())_\(index)_\(UUID().uuidString)__"
    }

    private static func applyDeferredScopedReplacements(
        in content: inout String,
        replacements: [(token: String, newName: String)]
    ) {
        for replacement in replacements {
            content = content.replacingOccurrences(of: replacement.token, with: replacement.newName)
        }
    }

    private static func channelAndDiarizerID(forSpeakerKey key: String) -> (channel: UtteranceChannel, diarizerSpeakerId: Int)? {
        if key.hasPrefix("mic_"), let id = Int(key.dropFirst("mic_".count)) {
            return (.mic, id)
        }
        if key.hasPrefix("system_"), let id = Int(key.dropFirst("system_".count)) {
            return (.system, id)
        }
        return nil
    }

    private static func expectedVisibleUtteranceCount(
        in result: TranscriptionResult,
        channel: UtteranceChannel,
        diarizerSpeakerId: Int
    ) -> Int {
        let utterances = channel == .mic ? result.micUtterances : result.systemUtterances
        return utterances.filter {
            $0.speakerId == diarizerSpeakerId
                && !$0.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.count
    }

    // extractYAMLQuotedString moved to RetroactiveSpeakerUpdater+Scanning.swift.

    static func updateFrontmatterSpeakerMetadata(
        in content: inout String,
        update: SpeakerNameUpdate
    ) {
        writeFrontmatterSpeakerMetadata(
            in: &content,
            diarizerSpeakerId: update.diarizerSpeakerId,
            channel: update.channel,
            persistentSpeakerId: update.resolvedPersistentSpeakerId ?? update.persistentSpeakerId,
            name: update.newName,
            source: NameSource.userManual
        )
    }

    /// Rewrites one `speakers:` row (matched by diarizer id and channel) with
    /// the given db_id, name and source. `nameSource` sets the row's
    /// `name_source:`; nil removes it, so naming or confirming a voice through
    /// review drops a `call_app` marker.
    static func writeFrontmatterSpeakerMetadata(
        in content: inout String,
        diarizerSpeakerId: String,
        channel: UtteranceChannel,
        persistentSpeakerId: UUID,
        name: String,
        source: String,
        nameSource: String? = nil
    ) {
        guard let frontmatterRange = frontmatterContentRange(in: content) else { return }

        var lines = String(content[frontmatterRange])
            .components(separatedBy: "\n")

        let targetIdLine = #"id: "\#(diarizerSpeakerId)""#
        let resolvedPersistentId = persistentSpeakerId.uuidString
        var lineIndex = 0

        while lineIndex < lines.count {
            let trimmed = lines[lineIndex].trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("- "),
                  trimmed.contains(targetIdLine) else {
                lineIndex += 1
                continue
            }

            let nextEntryIndex: Int
            if lineIndex + 1 < lines.count {
                nextEntryIndex = lines[(lineIndex + 1)..<lines.count].firstIndex(where: { candidate in
                    candidate.trimmingCharacters(in: .whitespaces).hasPrefix("- ")
                }) ?? lines.count
            } else {
                nextEntryIndex = lines.count
            }

            let block = lines[lineIndex..<nextEntryIndex]
            guard speakerBlockMatchesChannel(block, channel: channel) else {
                lineIndex = nextEntryIndex
                continue
            }

            // Drop the old `name_source:` first; it is re-added after `source:`
            // when this write still has one.
            var blockEnd = nextEntryIndex
            if lineIndex + 1 < blockEnd {
                for index in stride(from: blockEnd - 1, to: lineIndex, by: -1)
                where lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("name_source:") {
                    lines.remove(at: index)
                    blockEnd -= 1
                }
            }

            var dbIdIndex: Int?
            var nameIndex: Int?
            var sourceIndex: Int?

            if lineIndex + 1 < blockEnd {
                for index in (lineIndex + 1)..<blockEnd {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if candidate.hasPrefix("db_id:") {
                        dbIdIndex = index
                    } else if candidate.hasPrefix("name:") {
                        nameIndex = index
                    } else if candidate.hasPrefix("source:") {
                        sourceIndex = index
                    }
                }
            }

            let dbIdLine = #"    db_id: "\#(resolvedPersistentId)""#
            let nameLine = #"    name: "\#(escapeYAML(name))""#
            let sourceLine = "    source: \(source)"
            var nextInsertIndex = lineIndex + 1

            if let dbIdIndex {
                lines[dbIdIndex] = dbIdLine
                nextInsertIndex = dbIdIndex + 1
            } else {
                lines.insert(dbIdLine, at: nextInsertIndex)
                if let existingNameIndex = nameIndex, existingNameIndex >= nextInsertIndex {
                    nameIndex = existingNameIndex + 1
                }
                if let existingSourceIndex = sourceIndex, existingSourceIndex >= nextInsertIndex {
                    sourceIndex = existingSourceIndex + 1
                }
                nextInsertIndex += 1
            }

            if let nameIndex {
                lines[nameIndex] = nameLine
                nextInsertIndex = nameIndex + 1
            } else {
                lines.insert(nameLine, at: nextInsertIndex)
                if let existingSourceIndex = sourceIndex, existingSourceIndex >= nextInsertIndex {
                    sourceIndex = existingSourceIndex + 1
                }
                nextInsertIndex += 1
            }

            let writtenSourceIndex: Int
            if let sourceIndex {
                lines[sourceIndex] = sourceLine
                writtenSourceIndex = sourceIndex
            } else {
                lines.insert(sourceLine, at: nextInsertIndex)
                writtenSourceIndex = nextInsertIndex
            }

            if let nameSource {
                lines.insert("    name_source: \(nameSource)", at: writtenSourceIndex + 1)
            }

            content.replaceSubrange(frontmatterRange, with: lines.joined(separator: "\n"))
            return
        }
    }

    static func frontmatterContentRange(in content: String) -> Range<String.Index>? {
        guard content.hasPrefix("---\n"),
              let endRange = content.range(
                of: "\n---\n",
                range: content.index(content.startIndex, offsetBy: 4)..<content.endIndex
              ) else {
            return nil
        }

        return content.index(content.startIndex, offsetBy: 4)..<endRange.lowerBound
    }

    static func currentSpeakerName(
        in content: String,
        diarizerSpeakerId: String,
        channel: UtteranceChannel
    ) -> String? {
        guard let frontmatterRange = frontmatterContentRange(in: content) else { return nil }

        let lines = String(content[frontmatterRange]).components(separatedBy: "\n")
        let targetIdLine = #"id: "\#(diarizerSpeakerId)""#
        var lineIndex = 0

        while lineIndex < lines.count {
            let trimmed = lines[lineIndex].trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("- "), trimmed.contains(targetIdLine) else {
                lineIndex += 1
                continue
            }

            let nextEntryIndex = lines[(lineIndex + 1)..<lines.count].firstIndex(where: {
                $0.trimmingCharacters(in: .whitespaces).hasPrefix("- ")
            }) ?? lines.count

            let block = lines[lineIndex..<nextEntryIndex]
            guard speakerBlockMatchesChannel(block, channel: channel) else {
                lineIndex = nextEntryIndex
                continue
            }

            for index in (lineIndex + 1)..<nextEntryIndex {
                let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                guard candidate.hasPrefix("name:") else { continue }
                // Names are written through `escapeYAML`. Unescape them, or a name
                // with `"` or `\` comes back with stray backslashes: the scoped
                // fallback then searches for a label that isn't in the body, and
                // the breakdown rewrite prints the mangled name for speakers that
                // were not part of this update.
                if let quotedName = extractYAMLQuotedString(from: candidate, prefix: "name: ") {
                    return quotedName
                }
                return candidate
                    .dropFirst("name:".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }

            return nil
        }

        return nil
    }

    static func currentSpeakerName(
        in content: String,
        diarizerSpeakerId: String,
        channel: UtteranceChannel,
        matchingDbId dbId: UUID
    ) -> String? {
        guard let frontmatterRange = frontmatterContentRange(in: content) else { return nil }

        let lines = String(content[frontmatterRange]).components(separatedBy: "\n")
        let targetIdLine = #"id: "\#(diarizerSpeakerId)""#
        let targetDbId = dbId.uuidString
        var lineIndex = 0

        while lineIndex < lines.count {
            let trimmed = lines[lineIndex].trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("- "), trimmed.contains(targetIdLine) else {
                lineIndex += 1
                continue
            }

            let nextEntryIndex = lines[(lineIndex + 1)..<lines.count].firstIndex(where: {
                $0.trimmingCharacters(in: .whitespaces).hasPrefix("- ")
            }) ?? lines.count

            let block = lines[lineIndex..<nextEntryIndex]
            guard speakerBlockMatchesChannel(block, channel: channel),
                  block.contains(where: { line in
                      let trimmed = line.trimmingCharacters(in: .whitespaces)
                      return trimmed == #"db_id: "\#(targetDbId)""# || trimmed == "db_id: \(targetDbId)"
                  }) else {
                lineIndex = nextEntryIndex
                continue
            }

            for index in (lineIndex + 1)..<nextEntryIndex {
                let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                guard candidate.hasPrefix("name:") else { continue }
                return extractYAMLQuotedString(from: candidate, prefix: "name: ")
            }

            return nil
        }

        return nil
    }

    static func speakerBlockMatchesChannel(
        _ block: ArraySlice<String>,
        channel: UtteranceChannel
    ) -> Bool {
        let expectedLine = "channel: \(channel.rawValue)"
        let normalizedBlock = block.map { $0.trimmingCharacters(in: .whitespaces) }
        if normalizedBlock.contains(expectedLine) {
            return true
        }

        // Older transcripts predate explicit channel metadata. Treat a missing channel
        // line as the legacy system-audio case so historical rename flows still work.
        if channel == .system {
            return !normalizedBlock.contains(where: { $0.hasPrefix("channel:") })
        }

        return false
    }

    // rewriteFullTranscriptSection and its legacy/styled transcript-section helpers
    // moved to RetroactiveSpeakerUpdater+TranscriptRewrite.swift. rewriteRemoteSpeakerBreakdown,
    // rewriteLocalSpeakerBreakdownIfPresent, and rewriteSpeakerBreakdown moved to
    // RetroactiveSpeakerUpdater+BreakdownRewrite.swift. (audit 2026-07-08 wave 2)

    static func isObsidianFormatted(_ content: String) -> Bool {
        content.contains("\ncssclasses:\n  - transcripted")
            || content.contains("\naliases:\n  - \"Meeting ")
    }

}
