import Darwin
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

enum RecentMeetingsScanner {
    private static let excludedMarkdownFilenames: Set<String> = ["AGENT.md", "CLAUDE.md"]

    static func loadRecent(
        limit: Int = 3,
        directory: URL? = nil,
        cache: RecentMeetingMetadataCache? = .shared
    ) -> [RecentMeetingItem] {
        loadRecentWithDiagnosis(limit: limit, directory: directory, cache: cache).items
    }

    /// The warning, ordinary window and optional reveal come from one listing.
    static func loadRecentWithDiagnosis(
        limit: Int = 3,
        directory: URL? = nil,
        cache: RecentMeetingMetadataCache? = .shared,
        throughTranscriptURL: URL? = nil,
        fileManager fm: FileManager = .default,
        audioResolver: (URL) -> MeetingAudioAttachment? = {
            MeetingAudioArchiveResolver.attachment(forTranscript: $0)
        }
    ) -> RecentMeetingsScanResult {
        func result(_ items: [RecentMeetingItem] = [],
                    _ diagnosis: RecentMeetingsScanDiagnosis = .ok,
                    minimum: Int? = nil) -> RecentMeetingsScanResult {
            RecentMeetingsScanResult(items: items, diagnosis: diagnosis, revealMinimumCount: minimum)
        }
        guard limit > 0, !Task.isCancelled else { return result() }
        let dir = directory ?? MeetingStoragePaths.transcriptsFolder
        var diagnosis = RecentMeetingsScanDiagnosis.ok
        guard let scanned = scanCandidates(in: dir, fileManager: fm, diagnosis: &diagnosis) else {
            return result([], diagnosis)
        }
        if let cache {
            cache.pruneMissingPathsIfNeeded(
                fileManager: fm,
                inDirectory: dir,
                existingPaths: Set(scanned.map(\.path))
            )
        }
        guard !Task.isCancelled else { return result() }
        let candidates = scanned.sorted { $0.date > $1.date }
        func key(_ url: URL) -> String {
            url.resolvingSymlinksInPath().standardizedFileURL.path
        }
        var pendingCacheRows: [(path: String, stamp: RecentMeetingCacheStamp, metadata: CachedRecentMeetingMetadata)] = []
        func row(_ entry: ScanCandidate) -> RecentMeetingItem? {
            guard !Task.isCancelled else { return nil }
            let stamp = RecentMeetingCacheStamp(transcriptModified: entry.modified, transcriptSize: entry.size)
            if let cached = cache?.lookup(path: entry.path, stamp: stamp) {
                return cached.makeItem(transcriptURL: entry.url, audio: nil)
            }
            guard let item = parseItem(at: entry.url, fallbackDate: entry.date, resolveAudio: false) else {
                return nil
            }
            pendingCacheRows.append((entry.path, stamp, CachedRecentMeetingMetadata(item: item)))
            return item
        }

        // Only a listed, valid meeting can enlarge the window. Parse it once,
        // without audio, so an absent or nonmeeting target stays bounded.
        let targetIndex = throughTranscriptURL.flatMap { target in
            lazy var targetKey = key(target)
            return candidates.firstIndex { key($0.url) == targetKey }
        }
        let targetRow = targetIndex.flatMap { row(candidates[$0]) }
        var items: [RecentMeetingItem] = []
        var minimum: Int?
        for (index, entry) in candidates.enumerated() {
            guard !Task.isCancelled else {
                if !pendingCacheRows.isEmpty { cache?.store(pendingCacheRows) }
                return result()
            }
            let item = index == targetIndex ? targetRow : row(entry)
            if let item {
                items.append(item)
                if index == targetIndex { minimum = items.count }
            }
            let desiredCount = max(limit, minimum.map { $0 + 1 } ?? limit)
            if items.count >= desiredCount, targetRow == nil || minimum != nil { break }
        }
        if !pendingCacheRows.isEmpty {
            cache?.store(pendingCacheRows)
        }
        guard !Task.isCancelled else { return result() }
        // Resolve attachments only for returned rows, never target prevalidation.
        return result(items.map { $0.withAudio(audioResolver($0.transcriptURL)) }, diagnosis, minimum: minimum)
    }

    /// Every saved meeting, newest first, for the Home meetings search. Rows
    /// come back without audio attachments (a directory probe per row is the
    /// expensive part at thousands of meetings); the caller resolves audio for
    /// the few matches it shows.
    ///
    /// Row lookup order keeps repeat searches cheap:
    /// 1. `previous` (the last index, in memory) when the file stamp is unchanged
    /// 2. the SQLite metadata cache, read in one query
    /// 3. a full transcript parse, which then fills the cache
    ///
    /// Returns `nil` when cancelled, so a stale partial list is never published.
    static func loadSearchIndex(
        directory: URL? = nil,
        cache: RecentMeetingMetadataCache? = .shared,
        previous: [String: RecentMeetingIndexEntry] = [:]
    ) -> [RecentMeetingIndexEntry]? {
        // Search results read like the Meetings list: an import sits at the
        // day it was imported (`listDate`), not weeks back.
        loadIndex(directory: directory, cache: cache, previous: previous, includeSpeakerDetails: true,
                  sortDate: { $0.listDate })
    }

    /// Today needs title and recording time, never the transcript's speaker
    /// labels. Keep its bounded preview rows separate from the full search cache.
    static func loadTodayIndex(
        directory: URL? = nil,
        cache: RecentMeetingMetadataCache? = .shared,
        previous: [String: RecentMeetingIndexEntry] = [:]
    ) -> [RecentMeetingIndexEntry]? {
        loadIndex(directory: directory, cache: cache, previous: previous, includeSpeakerDetails: false,
                  sortDate: { $0.date })
    }

    private static func loadIndex(
        directory: URL?,
        cache: RecentMeetingMetadataCache?,
        previous: [String: RecentMeetingIndexEntry],
        includeSpeakerDetails: Bool,
        sortDate: (RecentMeetingItem) -> Date
    ) -> [RecentMeetingIndexEntry]? {
        let dir = directory ?? MeetingStoragePaths.transcriptsFolder
        let fm = FileManager.default

        guard fm.fileExists(atPath: dir.path) else {
            cache?.pruneMissingPathsIfNeeded(fileManager: fm)
            return []
        }
        var diagnosis = RecentMeetingsScanDiagnosis.ok
        guard let candidates = scanCandidates(in: dir, fileManager: fm, diagnosis: &diagnosis) else { return nil }

        if let cache {
            cache.pruneMissingPathsIfNeeded(
                fileManager: fm,
                inDirectory: dir,
                existingPaths: Set(candidates.map(\.path))
            )
        }
        if Task.isCancelled { return nil }

        // Single pass over candidates to reuse previous index entries and
        // collect only true misses (avoiding double dictionary lookups).
        var entries: [RecentMeetingIndexEntry] = []
        entries.reserveCapacity(candidates.count)
        var misses: [ScanCandidate] = []
        if previous.isEmpty {
            misses = candidates
        } else {
            for candidate in candidates {
                let stamp = RecentMeetingCacheStamp(
                    transcriptModified: candidate.modified,
                    transcriptSize: candidate.size
                )
                if let entry = previous[candidate.path],
                   entry.stamp == stamp,
                   !includeSpeakerDetails || entry.includesSpeakerDetails {
                    entries.append(entry)
                } else {
                    misses.append(candidate)
                }
            }
        }

        if !misses.isEmpty {
            // A warm rebuild usually misses only a file or two (a new save); look
            // those up one by one instead of decoding the whole cache table.
            let cachedRows: [String: [RecentMeetingMetadataCache.Row]]? = misses.count > singleLookupMissLimit
                ? (includeSpeakerDetails ? cache?.allRows().mapValues { [$0] } : cache?.allRowsForToday()) : nil

            var toParse: [(candidate: ScanCandidate, stamp: RecentMeetingCacheStamp)] = []
            for candidate in misses {
                if Task.isCancelled { return nil }
                let path = candidate.path
                let stamp = RecentMeetingCacheStamp(
                    transcriptModified: candidate.modified,
                    transcriptSize: candidate.size
                )
                let cachedRow: RecentMeetingMetadataCache.Row?
                if let cachedRows {
                    cachedRow = cachedRows[path]?.first { $0.stamp == stamp }
                } else if includeSpeakerDetails {
                    cachedRow = cache?.lookup(path: path, stamp: stamp).map {
                        RecentMeetingMetadataCache.Row(stamp: stamp, metadata: $0)
                    }
                } else {
                    cachedRow = cache?.lookupForToday(path: path, stamp: stamp)
                }
                if let cachedRow {
                    entries.append(
                        RecentMeetingIndexEntry(
                            path: path,
                            stamp: stamp,
                            item: cachedRow.metadata.makeItem(transcriptURL: candidate.url, audio: nil),
                            includesSpeakerDetails: cachedRow.includesSpeakerDetails
                        )
                    )
                } else {
                    toParse.append((candidate, stamp))
                }
            }

            if !toParse.isEmpty {
                var pendingCacheRows: [(path: String, stamp: RecentMeetingCacheStamp, metadata: CachedRecentMeetingMetadata)] = []
                pendingCacheRows.reserveCapacity(min(toParse.count, cacheWriteBatchSize))
                func flushPendingRows() {
                    guard !pendingCacheRows.isEmpty else { return }
                    if includeSpeakerDetails { cache?.store(pendingCacheRows) }
                    else { cache?.storeToday(pendingCacheRows) }
                    pendingCacheRows.removeAll(keepingCapacity: true)
                }
                defer { flushPendingRows() }

                if toParse.count >= parallelParseThreshold {
                    let parsedItems = UnsafeMutableBufferPointer<RecentMeetingItem?>.allocate(capacity: toParse.count)
                    parsedItems.initialize(repeating: nil)
                    defer {
                        parsedItems.deinitialize()
                        parsedItems.deallocate()
                    }
                    struct DisjointBuffer: @unchecked Sendable {
                        let buffer: UnsafeMutableBufferPointer<RecentMeetingItem?>
                    }
                    struct CancelCheck: @unchecked Sendable {
                        let task: UnsafeCurrentTask?
                        var isCancelled: Bool { task?.isCancelled == true }
                    }
                    let pendingParse = toParse
                    let output = DisjointBuffer(buffer: parsedItems)
                    withUnsafeCurrentTask { parentTask in
                        let cancelCheck = CancelCheck(task: parentTask)
                        guard !cancelCheck.isCancelled else { return }
                        DispatchQueue.concurrentPerform(iterations: pendingParse.count) { idx in
                            if cancelCheck.isCancelled { return }
                            let (candidate, _) = pendingParse[idx]
                            output.buffer[idx] = parseItem(
                                at: candidate.url,
                                fallbackDate: candidate.date,
                                resolveAudio: false,
                                includeSpeakerDetails: includeSpeakerDetails
                            )
                        }
                    }
                    // Always flush rows already parsed before any cancel so the
                    // work is kept in the SQLite metadata cache.
                    for idx in 0..<toParse.count {
                        guard let item = parsedItems[idx] else { continue }
                        let (candidate, stamp) = toParse[idx]
                        pendingCacheRows.append((candidate.path, stamp, CachedRecentMeetingMetadata(item: item)))
                        if pendingCacheRows.count >= cacheWriteBatchSize { flushPendingRows() }
                        entries.append(RecentMeetingIndexEntry(
                            path: candidate.path,
                            stamp: stamp,
                            item: item,
                            includesSpeakerDetails: includeSpeakerDetails
                        ))
                    }
                    if Task.isCancelled { return nil }
                } else {
                    for (candidate, stamp) in toParse {
                        if Task.isCancelled { return nil }
                        guard let item = parseItem(
                            at: candidate.url,
                            fallbackDate: candidate.date,
                            resolveAudio: false,
                            includeSpeakerDetails: includeSpeakerDetails
                        ) else {
                            continue
                        }
                        pendingCacheRows.append((candidate.path, stamp, CachedRecentMeetingMetadata(item: item)))
                        if pendingCacheRows.count >= cacheWriteBatchSize { flushPendingRows() }
                        entries.append(RecentMeetingIndexEntry(
                            path: candidate.path,
                            stamp: stamp,
                            item: item,
                            includesSpeakerDetails: includeSpeakerDetails
                        ))
                    }
                }
            }
        }

        // Rows are listed by file date; sort on the date the caller shows
        // (recorded start for Today, list day for search) so they read newest first.
        entries.sort { sortDate($0.item) > sortDate($1.item) }
        return entries
    }

    /// Below this many rows missing from the previous index, the search
    /// index build uses per-row cache lookups instead of `allRows()`.
    private static let singleLookupMissLimit = 32
    /// Parsed rows per cache transaction during a search index build.
    private static let cacheWriteBatchSize = 1_000
    /// Minimum uncached transcript count before parsing concurrently across cores.
    private static let parallelParseThreshold = 16

    private struct ScanCandidate {
        let path: String
        let date: Date
        let modified: Double
        let size: Int64

        var url: URL { URL(fileURLWithPath: path, isDirectory: false) }
    }

    private static func scanCandidates(
        in dir: URL, fileManager fm: FileManager, diagnosis: inout RecentMeetingsScanDiagnosis
    ) -> [ScanCandidate]? {
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDirectory) else {
            diagnosis = .missingFolder
            return []
        }
        guard isDirectory.boolValue else {
            diagnosis = .damagedPath(reason: .notADirectory)
            return []
        }

        if fm === FileManager.default,
           let fast = scanCandidatesBulk(in: dir) {
            return fast.cancelled ? nil : fast.candidates
        }

        let keys: [URLResourceKey] = [
            .creationDateKey, .contentModificationDateKey, .isRegularFileKey, .fileSizeKey
        ]
        let requestedKeys = Set(keys)
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            diagnosis = .damagedPath(reason: .unreadable)
            return []
        }
        // The listing itself can't be interrupted; a cancel that landed while
        // it ran stops here instead of walking thousands of entries.
        if Task.isCancelled { return nil }

        var candidates: [ScanCandidate] = []
        candidates.reserveCapacity(urls.count)
        for url in urls {
            if Task.isCancelled { return nil }
            guard isMarkdownCandidateName(url.lastPathComponent) else { continue }
            let values = try? url.resourceValues(forKeys: requestedKeys)
            if values?.isRegularFile == false {
                continue
            }
            candidates.append(
                ScanCandidate(
                    path: url.path,
                    date: values?.creationDate ?? values?.contentModificationDate ?? .distantPast,
                    modified: values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0,
                    size: Int64(values?.fileSize ?? 0)
                )
            )
        }
        return candidates
    }

    /// Reads directory entries and their stat metadata in bulk via Darwin's
    /// `getattrlistbulk(2)`, avoiding per-entry ObjC `NSURL`/`URLResourceValues`
    /// allocations. Returns `nil` to fall back to `FileManager.contentsOfDirectory`
    /// when `open` or `getattrlistbulk` is unsupported on the volume.
    private static func scanCandidatesBulk(in dir: URL) -> (candidates: [ScanCandidate], cancelled: Bool)? {
        let dirPath = dir.path
        let fd = open(dirPath, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
            | UInt32(ATTR_CMN_NAME)
            | UInt32(ATTR_CMN_OBJTYPE)
            | UInt32(ATTR_CMN_CRTIME)
            | UInt32(ATTR_CMN_MODTIME)
            | UInt32(ATTR_CMN_FLAGS)
        attrList.fileattr = UInt32(ATTR_FILE_DATALENGTH)

        let bufferSize = 64 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }
        let minHeader = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size

        var candidates: [ScanCandidate] = []
        let epochDelta = Date.timeIntervalBetween1970AndReferenceDate

        while true {
            if Task.isCancelled { return ([], true) }
            let count = getattrlistbulk(fd, &attrList, buffer, bufferSize, 0)
            if count == 0 { break }
            if count < 0 {
                return nil
            }

            var consumed = 0
            for _ in 0..<count {
                guard consumed + minHeader <= bufferSize else { return nil }
                let entryPtr = buffer.advanced(by: consumed)
                let entryLength = Int(entryPtr.loadUnaligned(as: UInt32.self))
                guard entryLength >= minHeader, consumed + entryLength <= bufferSize else { return nil }
                defer { consumed += entryLength }

                var offset = MemoryLayout<UInt32>.size
                let returned = entryPtr.loadUnaligned(fromByteOffset: offset, as: attribute_set_t.self)
                offset += MemoryLayout<attribute_set_t>.size

                var name = ""
                if (returned.commonattr & UInt32(ATTR_CMN_NAME)) != 0 {
                    guard offset + MemoryLayout<attrreference_t>.size <= entryLength else { return nil }
                    let nameRef = entryPtr.loadUnaligned(fromByteOffset: offset, as: attrreference_t.self)
                    let nameStart = offset + Int(nameRef.attr_dataoffset)
                    let nameLen = Int(nameRef.attr_length)
                    guard nameRef.attr_dataoffset >= 0, nameLen > 0, nameStart >= offset, nameStart + nameLen <= entryLength else {
                        return nil
                    }
                    let slice = UnsafeBufferPointer(
                        start: entryPtr.advanced(by: nameStart).assumingMemoryBound(to: UInt8.self),
                        count: nameLen
                    )
                    let nulCount = slice.firstIndex(of: 0) ?? nameLen
                    name = String(decoding: slice[..<nulCount], as: UTF8.self)
                    offset += MemoryLayout<attrreference_t>.size
                }

                var objType: UInt32 = 0
                if (returned.commonattr & UInt32(ATTR_CMN_OBJTYPE)) != 0 {
                    guard offset + MemoryLayout<UInt32>.size <= entryLength else { return nil }
                    objType = entryPtr.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                    offset += MemoryLayout<UInt32>.size
                }

                var crTime: timespec?
                if (returned.commonattr & UInt32(ATTR_CMN_CRTIME)) != 0 {
                    guard offset + MemoryLayout<timespec>.size <= entryLength else { return nil }
                    crTime = entryPtr.loadUnaligned(fromByteOffset: offset, as: timespec.self)
                    offset += MemoryLayout<timespec>.size
                }

                var modTime: timespec?
                if (returned.commonattr & UInt32(ATTR_CMN_MODTIME)) != 0 {
                    guard offset + MemoryLayout<timespec>.size <= entryLength else { return nil }
                    modTime = entryPtr.loadUnaligned(fromByteOffset: offset, as: timespec.self)
                    offset += MemoryLayout<timespec>.size
                }

                var flags: UInt32 = 0
                if (returned.commonattr & UInt32(ATTR_CMN_FLAGS)) != 0 {
                    guard offset + MemoryLayout<UInt32>.size <= entryLength else { return nil }
                    flags = entryPtr.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                    offset += MemoryLayout<UInt32>.size
                }

                var dataLength: Int64 = 0
                if (returned.fileattr & UInt32(ATTR_FILE_DATALENGTH)) != 0 {
                    guard offset + MemoryLayout<Int64>.size <= entryLength else { return nil }
                    dataLength = entryPtr.loadUnaligned(fromByteOffset: offset, as: Int64.self)
                }

                guard (flags & UInt32(UF_HIDDEN)) == 0,
                      !name.isEmpty,
                      name.utf8.first != UInt8(ascii: "."),
                      isMarkdownCandidateName(name) else {
                    continue
                }

                let fullPath = prefix + name
                if objType == UInt32(VREG.rawValue) {
                    let modRef: Double? = modTime.map {
                        (Double($0.tv_sec) - epochDelta) + Double($0.tv_nsec) * 1e-9
                    }
                    let crRef: Double? = crTime.map {
                        (Double($0.tv_sec) - epochDelta) + Double($0.tv_nsec) * 1e-9
                    }
                    let date: Date
                    if let crRef {
                        date = Date(timeIntervalSinceReferenceDate: crRef)
                    } else if let modRef {
                        date = Date(timeIntervalSinceReferenceDate: modRef)
                    } else {
                        date = .distantPast
                    }
                    candidates.append(
                        ScanCandidate(
                            path: fullPath,
                            date: date,
                            modified: modRef ?? 0,
                            size: dataLength
                        )
                    )
                } else if objType == UInt32(VLNK.rawValue) {
                    // Preserve `isRegularFileKey` behavior for symlinks pointing to regular files.
                    var targetStat = stat()
                    guard stat(fullPath, &targetStat) == 0,
                          (targetStat.st_mode & S_IFMT) == S_IFREG else {
                        continue
                    }
                    let modRef = (Double(targetStat.st_mtimespec.tv_sec) - epochDelta)
                        + Double(targetStat.st_mtimespec.tv_nsec) * 1e-9
                    let hasBirth = targetStat.st_birthtimespec.tv_sec > 0 || targetStat.st_birthtimespec.tv_nsec > 0
                    let dateRef = hasBirth
                        ? (Double(targetStat.st_birthtimespec.tv_sec) - epochDelta) + Double(targetStat.st_birthtimespec.tv_nsec) * 1e-9
                        : modRef
                    candidates.append(
                        ScanCandidate(
                            path: fullPath,
                            date: Date(timeIntervalSinceReferenceDate: dateRef),
                            modified: modRef,
                            size: Int64(targetStat.st_size)
                        )
                    )
                }
            }
        }

        return (candidates, false)
    }

    /// Full parse of one transcript into a Home row (the cache-miss path).
    private static func parseItem(
        at url: URL, fallbackDate: Date, resolveAudio: Bool, includeSpeakerDetails: Bool = true
    ) -> RecentMeetingItem? {
        let styled: StyledMeetingTranscript
        let frontmatter: TranscriptFrontmatterDocument?
        let markdown: String
        if includeSpeakerDetails {
            guard let full = MeetingTranscriptStyler.readFullDisplayPreview(at: url) else { return nil }
            styled = full.styled
            frontmatter = full.frontmatter
            markdown = full.markdown
        } else {
            guard let preview = MeetingTranscriptStyler.readDisplayPreview(at: url) else { return nil }
            styled = preview.styled
            frontmatter = preview.frontmatter
            markdown = ""
        }
        let timing = meetingTiming(
            frontmatter: frontmatter,
            fallbackDate: fallbackDate
        )
        let displayDate = timing.start ?? fallbackDate
        let speakerLabels = includeSpeakerDetails
            ? RecentMeetingSpeakerStatus.transcriptSpeakerLabels(in: markdown, frontmatter: frontmatter)
            : []
        return RecentMeetingItem(
            title: styled.title,
            date: displayDate,
            startDate: timing.start,
            endDate: timing.end,
            transcriptURL: styled.url,
            audio: resolveAudio ? MeetingAudioArchiveResolver.attachment(forTranscript: styled.url) : nil,
            speakerStatus: RecentMeetingSpeakerStatus.detect(speakerLabels: speakerLabels),
            audioHealth: RecentMeetingAudioHealth.detect(frontmatter: frontmatter),
            systemAudioSignalVerified: frontmatter?.values["system_audio_signal_verified"].flatMap(Bool.init),
            speakerNames: RecentMeetingSpeakerStatus.speakerNames(fromLabels: speakerLabels),
            micVoices: RecentMeetingSpeakerStatus.micVoices(fromLabels: speakerLabels),
            transcriptionEngine: frontmatter?.values["transcription_engine"].flatMap { $0.isEmpty ? nil : $0 },
            importedAt: frontmatter.flatMap { TranscriptFrontmatter.importedAt(values: $0.values) },
            isStarred: frontmatter.map { MeetingStarFrontmatter.isStarred(values: $0.values) } ?? false,
            captureID: frontmatter.flatMap { TranscriptFrontmatter.captureID(in: $0.values) },
            titles: frontmatter.map { MeetingTitlesFields(frontmatterValues: $0.values) } ?? .empty,
            recordedAt: frontmatter?.values["recorded_at"].flatMap(CaptureRecordedAt.init(frontmatterValue:)),
            sourceApp: frontmatter.flatMap { TranscriptFrontmatter.sourceApp(values: $0.values) }
        )
    }

    private static func isMarkdownCandidateName(_ name: String) -> Bool {
        name.hasSuffix(".md")
            && !name.hasSuffix(".summary.md")
            && !excludedMarkdownFilenames.contains(name)
    }

    private static func meetingTiming(
        frontmatter: TranscriptFrontmatterDocument?,
        fallbackDate: Date
    ) -> (start: Date?, end: Date?) {
        guard let frontmatter else { return (fallbackDate, nil) }
        let start = TranscriptFrontmatter.recordedAt(values: frontmatter.values) ?? fallbackDate
        let durationSeconds = TranscriptFrontmatter.durationSeconds(from: frontmatter.values["duration"]) ?? 0
        let end = durationSeconds > 0 ? start.addingTimeInterval(TimeInterval(durationSeconds)) : nil
        return (start, end)
    }

}
