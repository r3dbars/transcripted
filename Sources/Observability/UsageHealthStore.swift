import Foundation

/// Bounded metadata ledger, populated from event enums only. Never scans a capture or a log.
/// `@unchecked Sendable`: `state` is only read or written under `lock`; `defaults` is thread-safe.
final class UsageHealthStore: @unchecked Sendable {
    static let shared = UsageHealthStore()
    static let didChange = Notification.Name("TranscriptedUsageHealthDidChange")
    static let storageKey = "observability-usage-health-v1"
    static let digestReceiptKey = "observability-usage-digest-days-v1"
    static let durationBuckets = ["lt_10s", "10_29s", "30_119s", "2_9m", "10_29m", "30m_plus"]
    private static let durationBucketSet = Set(durationBuckets)
    private static let relevantEvents: Set<String> = [
        "meeting_recording_started", "meeting_transcript_saved", "meeting_recording_stopped",
        "dictation_completed", "meeting_capture_health_snapshot", "reliability_failure_observed",
        "meeting_capture_stopped_under_controller",
    ]
    private static let failedOutcomes: Set<String> = ["no_audio", "timed_out", "stop_timed_out", "failed"]
    private static let degradedQualities: Set<String> = ["degraded", "fair"]
    private static let goodQualities: Set<String> = ["excellent", "good"]
    private static let daysPrefix = Data("{\"days\":[".utf8)
    private static let failuresSeparator = Data("],\"failures\":".utf8)
    private static let closingBrace = Data("}".utf8)
    private static let commaByte = UInt8(ascii: ",")

    private struct State: Codable {
        var days: [UsageDay] = []
        var failures: [UsageFailure] = []
    }
    private let lock = NSLock()
    private let defaults: UserDefaults
    private let encoder = JSONEncoder()
    private var state: State
    private var seenOutcomeSets: [String: Set<String>] = [:]
    private var cachedDayJSON: [String: Data] = [:]
    private var cachedFailuresJSON: Data?

    init(userDefaults: UserDefaults = .standard) {
        defaults = userDefaults
        state = userDefaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
    }

    func clear() {
        lock.lock()
        let hadData = !state.days.isEmpty || !state.failures.isEmpty || defaults.data(forKey: Self.storageKey) != nil
        state = State()
        seenOutcomeSets.removeAll()
        cachedDayJSON.removeAll()
        cachedFailuresJSON = nil
        lock.unlock()
        guard hadData else { return }
        // UserDefaults notifications can re-enter observers synchronously. Never
        // mutate defaults under this lock when clearing; repeated clears are no-ops.
        defaults.removeObject(forKey: Self.storageKey)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    func record(event: String, properties: [String: String], durationSeconds: Double? = nil,
                now: Date = Date(), calendar: Calendar = .current) {
        guard Self.relevantEvents.contains(event) || event.hasSuffix("_failed") else { return }
        var didMutate = false
        lock.lock()
        defer {
            lock.unlock()
            if didMutate {
                NotificationCenter.default.post(name: Self.didChange, object: nil)
            }
        }
        guard AnalyticsPreferences.isEnabled(userDefaults: defaults) else { return }
        prune(now: now, calendar: calendar)
        let key = Self.dayKey(now, calendar: calendar)
        let index: Int
        if let existingIndex = state.days.firstIndex(where: { $0.day == key }) {
            index = existingIndex
        } else {
            state.days.append(UsageDay(day: key, startedAt: calendar.startOfDay(for: now)))
            index = state.days.count - 1
            seenOutcomeSets[key] = []
        }
        let isFailure = event.hasSuffix("_failed") || event == "reliability_failure_observed"
            || event == "meeting_capture_stopped_under_controller"
        let kind = TelemetryContext.category(properties["failure_kind"]) ?? "unknown"
        let correlation = TelemetryContext.uuid(properties["correlation_id"]) ?? UUID().uuidString
        let outcomeKey = correlation + ":" + (isFailure ? "failure:" + kind : event)

        if seenOutcomeSets[key] == nil {
            seenOutcomeSets[key] = Set(state.days[index].seenOutcomes)
        }
        guard seenOutcomeSets[key]!.insert(outcomeKey).inserted else { return }

        state.days[index].seenOutcomes.append(outcomeKey)
        let overflow = state.days[index].seenOutcomes.count - 2_000
        if overflow > 0 {
            for evicted in state.days[index].seenOutcomes.prefix(overflow) {
                seenOutcomeSets[key]?.remove(evicted)
            }
            state.days[index].seenOutcomes.removeFirst(overflow)
        }
        switch event {
        case "meeting_recording_started": state.days[index].meetingsStarted += 1
        case "meeting_transcript_saved": state.days[index].meetingsCompleted += 1
        case "meeting_recording_stopped":
            if let seconds = durationSeconds, seconds.isFinite, seconds > 0 {
                state.days[index].meetingMinutes += Int(min(seconds / 60, 24 * 60).rounded())
            }
        case "dictation_completed":
            state.days[index].dictationsCompleted += 1
            if let bucket = properties["duration_bucket"], Self.durationBucketSet.contains(bucket) {
                state.days[index].dictationDurationCounts[bucket, default: 0] += 1
            }
        case "meeting_capture_health_snapshot":
            let outcome = properties["capture_outcome"] ?? "unknown"
            if outcome != "cancelled" {
                let quality: String
                if Self.failedOutcomes.contains(outcome) { quality = "failed" }
                else if Self.degradedQualities.contains(properties["capture_quality"] ?? "") { quality = "degraded" }
                else if outcome == "system_audio_unverified" { quality = "unknown" }
                else if Self.goodQualities.contains(properties["capture_quality"] ?? "") { quality = "good" }
                else { quality = "unknown" }
                state.days[index].captureQualityCounts[quality, default: 0] += 1
            }
        default: break
        }
        if isFailure {
            state.days[index].failuresByKind[kind, default: 0] += 1
            state.failures.append(UsageFailure(id: outcomeKey, kind: kind,
                stage: TelemetryContext.category(properties["failure_stage"]) ?? "unknown", time: now,
                version: TelemetryContext.category(properties["app_version"]) ?? "unknown"))
            if state.failures.count > 3 {
                state.failures.removeFirst(state.failures.count - 3)
            }
            cachedFailuresJSON = nil
        }
        cachedDayJSON[key] = nil
        didMutate = true
        persist()
    }

    func snapshot(now: Date = Date(), calendar: Calendar = .current) -> UsageHealthSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let week = calendar.dateInterval(of: .weekOfYear, for: now)
        let days = state.days.filter { week?.contains($0.startedAt) == true }
        var snapshot = UsageHealthSnapshot()
        snapshot.meetings = days.reduce(0) { $0 + $1.meetingsCompleted }
        snapshot.dictations = days.reduce(0) { $0 + $1.dictationsCompleted }
        snapshot.meetingMinutesBucket = Self.minutesBucket(days.reduce(0) { $0 + $1.meetingMinutes })
        for day in days {
            for (key, count) in day.captureQualityCounts { snapshot.qualityCounts[key, default: 0] += count }
        }
        snapshot.failures = Array(state.failures.reversed())
        return snapshot
    }

    func pendingDigests(includeCurrentDay: Bool, now: Date = Date(), calendar: Calendar = .current) -> [UsageDigest] {
        lock.lock()
        defer { lock.unlock() }
        guard AnalyticsPreferences.isEnabled(userDefaults: defaults) else { return [] }
        prune(now: now, calendar: calendar)
        let today = Self.dayKey(now, calendar: calendar)
        let receipts = Set(defaults.stringArray(forKey: Self.digestReceiptKey) ?? [])
        return state.days.filter { !$0.digestEnqueued && !receipts.contains($0.day) && ($0.day < today || (includeCurrentDay && $0.day == today)) }.map { day in
            UsageDigest(id: day.digestID, day: day.day, properties: [
                "digest_day": day.day,
                "digest_is_partial": String(day.day == today),
                "meetings_started": AnalyticsReporter.countBucket(day.meetingsStarted),
                "meetings_completed": AnalyticsReporter.countBucket(day.meetingsCompleted),
                "meeting_minutes_bucket": Self.minutesBucket(day.meetingMinutes),
                "dictations_completed": AnalyticsReporter.countBucket(day.dictationsCompleted),
                "dictation_median_duration_bucket": Self.medianDurationBucket(day.dictationDurationCounts),
            ], aggregates: [
                "failures_by_kind": day.failuresByKind.mapValues(AnalyticsReporter.countBucket),
                "capture_quality_counts": Dictionary(uniqueKeysWithValues: ["good", "degraded", "failed", "unknown"].map {
                    ($0, AnalyticsReporter.countBucket(day.captureQualityCounts[$0, default: 0]))
                }),
            ])
        }
    }

    /// Called only after the matching capture is durably enqueued. Its stable insert ID
    /// covers the small crash window between buffer persistence and this marker.
    func markDigestEnqueued(id: String) {
        lock.lock()
        defer { lock.unlock() }
        guard AnalyticsPreferences.isEnabled(userDefaults: defaults),
              let index = state.days.firstIndex(where: { $0.digestID == id }) else { return }
        state.days[index].digestEnqueued = true
        cachedDayJSON[state.days[index].day] = nil
        // Retain only day receipts across opt-out. No counts, identity or activity
        // remain; these prevent a second partial digest after re-enabling that day.
        var receipts = Set(defaults.stringArray(forKey: Self.digestReceiptKey) ?? [])
        receipts.insert(state.days[index].day)
        defaults.set(Array(receipts.sorted().suffix(14)), forKey: Self.digestReceiptKey)
        persist()
    }

    static func medianDurationBucket(_ counts: [String: Int]) -> String {
        let total = durationBuckets.reduce(0) { $0 + counts[$1, default: 0] }
        guard total > 0 else { return "none" }
        let rank = (total + 1) / 2
        var cumulative = 0
        for bucket in durationBuckets {
            cumulative += counts[bucket, default: 0]
            if cumulative >= rank { return bucket }
        }
        return "none"
    }

    static func minutesBucket(_ minutes: Int) -> String {
        switch minutes {
        case ..<1: return "0"
        case ..<15: return "1_14m"
        case ..<60: return "15_59m"
        case ..<180: return "1_2h"
        case ..<600: return "3_9h"
        default: return "10h_plus"
        }
    }

    static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year!
        let month = components.month!
        let day = components.day!
        if year >= 0, year <= 9999, month >= 0, month <= 99, day >= 0, day <= 99 {
            let zero = UInt8(ascii: "0")
            let dash = UInt8(ascii: "-")
            let bytes: [UInt8] = [
                zero &+ UInt8(year / 1000),
                zero &+ UInt8((year / 100) % 10),
                zero &+ UInt8((year / 10) % 10),
                zero &+ UInt8(year % 10),
                dash,
                zero &+ UInt8(month / 10),
                zero &+ UInt8(month % 10),
                dash,
                zero &+ UInt8(day / 10),
                zero &+ UInt8(day % 10),
            ]
            return String(decoding: bytes, as: UTF8.self)
        }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    private func prune(now: Date, calendar: Calendar) {
        guard !state.days.isEmpty else {
            seenOutcomeSets.removeAll()
            cachedDayJSON.removeAll()
            return
        }
        let today = Self.dayKey(now, calendar: calendar)
        let oldest = calendar.date(byAdding: .day, value: -14, to: now) ?? now
        var hasOld = false
        var isSorted = true
        var hasExpiredSeenOutcomes = false
        for i in state.days.indices {
            if state.days[i].startedAt < oldest {
                hasOld = true
            }
            if i > 0 && state.days[i].startedAt < state.days[i - 1].startedAt {
                isSorted = false
            }
            let dayKey = state.days[i].day
            if dayKey < today && (!state.days[i].seenOutcomes.isEmpty || seenOutcomeSets[dayKey] != nil) {
                hasExpiredSeenOutcomes = true
            }
        }
        guard hasOld || !isSorted || state.days.count > 14 || hasExpiredSeenOutcomes else { return }
        if hasOld {
            state.days.removeAll { day in
                let stale = day.startedAt < oldest
                if stale {
                    seenOutcomeSets.removeValue(forKey: day.day)
                    cachedDayJSON.removeValue(forKey: day.day)
                }
                return stale
            }
        }
        if !isSorted {
            state.days.sort { $0.startedAt < $1.startedAt }
        }
        if state.days.count > 14 {
            let overflow = state.days.count - 14
            for evicted in state.days.prefix(overflow) {
                seenOutcomeSets.removeValue(forKey: evicted.day)
                cachedDayJSON.removeValue(forKey: evicted.day)
            }
            state.days.removeFirst(overflow)
        }
        // `record()` always writes into `today`, so past days' `seenOutcomes`
        // can never deduplicate new events; pruning them drops up to 93% of
        // in-memory and persisted UserDefaults ledger bloat across 14 days.
        if hasExpiredSeenOutcomes {
            for i in state.days.indices where state.days[i].day < today {
                let dayKey = state.days[i].day
                if !state.days[i].seenOutcomes.isEmpty {
                    state.days[i].seenOutcomes.removeAll(keepingCapacity: false)
                    cachedDayJSON.removeValue(forKey: dayKey)
                }
                seenOutcomeSets.removeValue(forKey: dayKey)
            }
        }
        let activeDayKeys = Set(state.days.map(\.day))
        for key in seenOutcomeSets.keys where !activeDayKeys.contains(key) {
            seenOutcomeSets.removeValue(forKey: key)
        }
        for key in cachedDayJSON.keys where !activeDayKeys.contains(key) {
            cachedDayJSON.removeValue(forKey: key)
        }
    }

    private func persist() {
        var encodedDays: [Data] = []
        encodedDays.reserveCapacity(state.days.count)
        var totalSize = Self.daysPrefix.count + Self.failuresSeparator.count + Self.closingBrace.count
        for day in state.days {
            let chunk: Data
            if let cached = cachedDayJSON[day.day] {
                chunk = cached
            } else {
                guard let fresh = try? encoder.encode(day) else { return }
                cachedDayJSON[day.day] = fresh
                chunk = fresh
            }
            encodedDays.append(chunk)
            totalSize += chunk.count + 1
        }
        let failuresChunk: Data
        if let cached = cachedFailuresJSON {
            failuresChunk = cached
        } else {
            guard let fresh = try? encoder.encode(state.failures) else { return }
            cachedFailuresJSON = fresh
            failuresChunk = fresh
        }
        totalSize += failuresChunk.count

        var payload = Data()
        payload.reserveCapacity(totalSize)
        payload.append(Self.daysPrefix)
        for (index, chunk) in encodedDays.enumerated() {
            if index > 0 { payload.append(Self.commaByte) }
            payload.append(chunk)
        }
        payload.append(Self.failuresSeparator)
        payload.append(failuresChunk)
        payload.append(Self.closingBrace)
        defaults.set(payload, forKey: Self.storageKey)
    }
}
