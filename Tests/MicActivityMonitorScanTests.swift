import Foundation

private final class ScanIdentityReads {
    var answers: [Int: [String?]]
    var calls: [Int] = []

    init(_ answers: [Int: [String?]]) { self.answers = answers }

    func read(_ object: Int) -> String? {
        calls.append(object)
        guard var values = answers[object], !values.isEmpty else { return nil }
        let value = values[0]
        if values.count > 1 { values.removeFirst(); answers[object] = values }
        return value
    }
}

@available(macOS 14.0, *)
private func syntheticAudioScan(
    _ objects: [Int]?,
    cache: inout [Int: String],
    identities: ScanIdentityReads,
    input: [Int: Bool?] = [:],
    output: [Int: Bool?] = [:],
    snapshotReady: (MeetingCallActivitySnapshot) -> Void = { _ in }
) -> (snapshot: MeetingCallActivitySnapshot, processes: [(bundleID: String?, isRunningInput: Bool, isRunningOutput: Bool)]) {
    MicActivityMonitor.processAudioScan(
        objects: objects, ownBundleID: "app.transcripted", cachedLabels: &cache,
        rawBundleID: identities.read,
        input: { input[$0] ?? false }, output: { output[$0] ?? false },
        snapshotReady: snapshotReady
    )
}

func testMicActivityMonitorScan() {
    guard #available(macOS 14.0, *) else { return }

    runSuite("One mic scan reuses successful cold identities while every end snapshot stays fresh") {
        var cache: [Int: String] = [:]
        let reads = ScanIdentityReads([1: ["com.google.Chrome.helper"], 2: ["com.spotify.client"], 3: ["us.zoom.xos"]])
        var readsAtSnapshot: [Int] = []
        let first = syntheticAudioScan([1, 2, 3], cache: &cache, identities: reads, input: [1: true], output: [3: true],
                                       snapshotReady: { _ in readsAtSnapshot = reads.calls })
        assertEqual(readsAtSnapshot, [1, 2, 3], "snapshot is delivered before the filter performs its active-row reads")
        assertEqual(first.snapshot.inputUsers, ["com.google.Chrome.helper"])
        assertEqual(first.snapshot.outputUsers, ["us.zoom.xos"])
        assertTrue(first.snapshot.isReliable)
        assertEqual(reads.calls, [1, 2, 3, 1, 3], "snapshot reads every identity; only active rows revalidate it")
        assertEqual(cache.count, 3)
        let second = syntheticAudioScan([1, 2, 3], cache: &cache, identities: reads, input: [1: true], output: [3: true])
        assertEqual(second.snapshot, first.snapshot)
        assertEqual(reads.calls, [1, 2, 3, 1, 3, 1, 2, 3, 1, 3], "warm labels never replace fresh end evidence")
        assertEqual(MicActivityMonitor.callOutputBundleIDs(
            from: second.processes.map { ($0.bundleID, $0.isRunningOutput) }, ownBundleID: "app.transcripted"
        ), ["us.zoom.xos"])
    }

    runSuite("Cached labels and retry successes never disguise a failed fresh snapshot identity") {
        var cache = [1: "us.zoom.xos"]
        let failed = ScanIdentityReads([1: [nil]])
        let known = syntheticAudioScan([1], cache: &cache, identities: failed, input: [1: true])
        assertFalse(known.snapshot.isReliable)
        assertTrue(known.snapshot.activity(in: ["us.zoom.xos"], cameraInUse: false) == .unknown)
        assertEqual(cache[1], "us.zoom.xos", "a failed read retains the existing filter label")
        assertEqual(failed.calls, [1, 1], "known filter label plus retained active-row validation")
        cache = [:]
        let retry = ScanIdentityReads([1: [nil, "us.zoom.xos"]])
        let cold = syntheticAudioScan([1], cache: &cache, identities: retry, input: [1: true])
        assertFalse(cold.snapshot.isReliable, "filter retry cannot rewrite the earlier snapshot failure")
        assertEqual(cache[1], "us.zoom.xos")
        assertEqual(retry.calls, [1, 1, 1], "failed cold identity still retries before active validation")
        cache = [:]
        let empty = ScanIdentityReads([1: [""]])
        let daemon = syntheticAudioScan([1], cache: &cache, identities: empty)
        assertTrue(daemon.snapshot.isReliable)
        assertTrue(daemon.processes.isEmpty)
        assertTrue(cache.isEmpty, "empty identities are not cached")
        assertEqual(empty.calls, [1, 1], "empty cold identity keeps its existing retry")
    }

    runSuite("Fresh optional activity failures stay unknown even after identity warmup") {
        var cache: [Int: String] = [:]
        let reads = ScanIdentityReads([1: ["us.zoom.xos"]])
        let active = syntheticAudioScan([1], cache: &cache, identities: reads, input: [1: true])
        assertEqual(active.snapshot.inputUsers, ["us.zoom.xos"])
        assertTrue(active.snapshot.isReliable)
        let failed = syntheticAudioScan([1], cache: &cache, identities: reads, input: [1: nil])
        assertFalse(failed.snapshot.isReliable)
        assertTrue(failed.snapshot.activity(in: ["us.zoom.xos"], cameraInUse: false) == .unknown)
        assertEqual(failed.processes.count, 1, "the selected process still has a start row")
        assertEqual(failed.processes.first?.isRunningInput, false, "start rows retain their existing nil-to-false behavior")
        assertEqual(reads.calls, [1, 1, 1])
        let outputFailure = syntheticAudioScan([1], cache: &cache, identities: reads, output: [1: nil])
        assertFalse(outputFailure.snapshot.isReliable)
    }

    runSuite("Missing inventory stays unknown and observed absence invalidates numeric object identities") {
        var cache = [42: "us.zoom.xos"]
        let reads = ScanIdentityReads([42: ["com.google.Chrome.helper"]])
        let missing = syntheticAudioScan(nil, cache: &cache, identities: reads)
        assertEqual(missing.snapshot, .unknown)
        assertTrue(missing.processes.isEmpty)
        assertTrue(cache.isEmpty)
        let empty = syntheticAudioScan([], cache: &cache, identities: reads)
        assertTrue(empty.snapshot.isReliable)
        assertTrue(empty.snapshot.inputUsers.isEmpty && empty.snapshot.outputUsers.isEmpty)
        _ = syntheticAudioScan([42], cache: &cache, identities: reads)
        assertEqual(cache[42], "com.google.Chrome.helper")
        _ = syntheticAudioScan([], cache: &cache, identities: reads)
        reads.answers[42] = ["com.microsoft.teams2"]
        _ = syntheticAudioScan([42], cache: &cache, identities: reads)
        assertEqual(cache[42], "com.microsoft.teams2", "reappearing numeric ID gets its replacement identity")
        assertEqual(reads.calls, [42, 42])
    }

    runSuite("Active rows still revalidate identity after the fresh snapshot warms their filter label") {
        var cache: [Int: String] = [:]
        let reads = ScanIdentityReads([1: ["us.zoom.xos", "com.spotify.client"]])
        let result = syntheticAudioScan([1], cache: &cache, identities: reads, output: [1: true])
        assertEqual(result.snapshot.outputUsers, ["us.zoom.xos"], "snapshot keeps its earlier fresh observation")
        assertEqual(result.processes.count, 1, "the selected output process still has a row")
        assertEqual(result.processes.first?.bundleID, "com.spotify.client")
        assertEqual(MicActivityMonitor.callOutputBundleIDs(
            from: result.processes.map { ($0.bundleID, $0.isRunningOutput) }, ownBundleID: "app.transcripted"
        ), [])
        assertEqual(reads.calls, [1, 1])
        assertEqual(cache[1], "us.zoom.xos", "existing labels are not rewritten by row validation")
    }

    runSuite("One mic scan reads each provider-mappable process's input and output flags once, never twice") {
        var cache: [Int: String] = [:]
        let reads = ScanIdentityReads([1: ["com.google.Chrome.helper"], 2: ["com.spotify.client"], 3: ["us.zoom.xos"]])
        var inputCalls: [Int] = []
        var outputCalls: [Int] = []
        let first = MicActivityMonitor.processAudioScan(
            objects: [1, 2, 3], ownBundleID: "app.transcripted", cachedLabels: &cache,
            rawBundleID: reads.read,
            input: { id in inputCalls.append(id); return id == 1 },
            output: { id in outputCalls.append(id); return id == 3 },
            snapshotReady: { _ in }
        )
        assertEqual(first.snapshot.inputUsers, ["com.google.Chrome.helper"])
        assertEqual(first.snapshot.outputUsers, ["us.zoom.xos"])
        assertEqual(inputCalls, [1, 3], "pass 2 reuses pass 1's input flag reads within the same scan")
        assertEqual(outputCalls, [1, 3], "pass 2 reuses pass 1's output flag reads within the same scan")
        let second = MicActivityMonitor.processAudioScan(
            objects: [1, 2, 3], ownBundleID: "app.transcripted", cachedLabels: &cache,
            rawBundleID: reads.read,
            input: { id in inputCalls.append(id); return false },
            output: { id in outputCalls.append(id); return false },
            snapshotReady: { _ in }
        )
        assertTrue(second.snapshot.inputUsers.isEmpty && second.snapshot.outputUsers.isEmpty, "memoization never leaks across scans")
        assertEqual(inputCalls, [1, 3, 1, 3], "each new scan still performs fresh flag reads once per provider process")
        assertEqual(outputCalls, [1, 3, 1, 3])
    }

    runSuite("A failed flag read in the snapshot pass gets its own fresh retry in the same scan") {
        var cache: [Int: String] = [:]
        let reads = ScanIdentityReads([1: ["us.zoom.xos"], 2: ["com.microsoft.teams2"]])
        // Object 1's input read fails once; object 2's output read fails once.
        var inputAnswers: [Int: [Bool?]] = [1: [nil, true], 2: [false]]
        var outputAnswers: [Int: [Bool?]] = [1: [false], 2: [nil, true]]
        var inputCalls: [Int] = []
        var outputCalls: [Int] = []
        func next(_ answers: inout [Int: [Bool?]], _ id: Int) -> Bool? {
            guard var queue = answers[id], !queue.isEmpty else { return nil }
            let value = queue[0]
            if queue.count > 1 { queue.removeFirst(); answers[id] = queue }
            return value
        }
        let result = MicActivityMonitor.processAudioScan(
            objects: [1, 2], ownBundleID: "app.transcripted", cachedLabels: &cache,
            rawBundleID: reads.read,
            input: { id in inputCalls.append(id); return next(&inputAnswers, id) },
            output: { id in outputCalls.append(id); return next(&outputAnswers, id) },
            snapshotReady: { _ in }
        )
        assertTrue(!result.snapshot.isReliable, "the failed first read still marks the snapshot unreliable")
        assertEqual(inputCalls.filter { $0 == 1 }.count, 2, "a nil input read is retried, not remembered as false")
        assertEqual(outputCalls.filter { $0 == 2 }.count, 2, "a nil output read is retried, not remembered as false")
        let byID = Dictionary(result.processes.compactMap { row in row.bundleID.map { ($0, row) } }) { first, _ in first }
        assertEqual(byID["us.zoom.xos"]?.isRunningInput, true, "the input retry's answer reaches the detector")
        assertEqual(byID["com.microsoft.teams2"]?.isRunningOutput, true, "the output retry's answer reaches the detector")
    }

    runSuite("Filtered one-shot mic reads skip non-matching processes while agreeing with unfiltered reads") {
        let rows: [(id: Int, bundleID: String?, input: Bool)] = [
            (1, "com.google.Chrome.helper", true),
            (2, "com.tinyspeck.slackmacgap.helper", true),
            (3, "com.spotify.client", false),
            (4, "app.transcripted", true),
            (5, nil, true),
        ]
        var probedIDs: [Int] = []
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let filtered = MicActivityMonitor.filteredMicUsingBundleIDs(
            objects: rows.map(\.id),
            ownBundleID: "app.transcripted",
            bundleID: { byID[$0]?.bundleID },
            matching: CallSpeakerReadPlan.isSlackBundleID,
            isRunningInput: { id in probedIDs.append(id); return byID[id]?.input ?? false }
        )
        let unfiltered = MicActivityMonitor.micUsingBundleIDs(
            from: rows.map { ($0.bundleID, $0.input) },
            ownBundleID: "app.transcripted"
        )
        assertEqual(probedIDs, [2], "only Slack-family processes should have their mic flag queried")
        assertEqual(
            !filtered.isEmpty,
            CallSpeakerReadPlan.isSlackHoldingMicrophone(micInputBundleIDs: unfiltered),
            "filtered Slack mic detection matches unfiltered detection"
        )
    }
}
