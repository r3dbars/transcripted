// Timing only, on a throwaway branch: opens the real meeting page with a
// made-up transcript and reports the longest time the main thread was stuck.
import AppKit
import SwiftUI
import TranscriptedCore

/// Pings the main thread from the side and keeps the longest wait.
final class MainStallMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var longest: Double = 0

    func start() {
        let thread = Thread { [self] in
            while true {
                let begin = DispatchTime.now().uptimeNanoseconds
                let answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                answered.wait()
                let waited = Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000
                lock.lock()
                longest = max(longest, waited)
                lock.unlock()
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        thread.start()
    }

    func reset() {
        lock.lock()
        longest = 0
        lock.unlock()
    }

    func longestMilliseconds() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return longest
    }
}

@MainActor
private final class BenchModel: ObservableObject {
    @Published var preview: HomeMeetingPreview?
    @Published var isCopied = false
}

private struct BenchShell: View {
    @ObservedObject var model: BenchModel
    let item: RecentMeetingItem

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                MeetingPage(
                    item: item,
                    preview: model.preview,
                    isCopied: model.isCopied,
                    menuItems: [],
                    knownPeople: [],
                    savedSpeakerIDs: [],
                    knownPeopleByLowercasedName: [:],
                    knownPeopleVersion: 1,
                    onBack: {},
                    onEscape: {},
                    onCopy: {},
                    onWhoSpoke: {},
                    onAssignSpeakers: { _, _ in }
                )
            }
            .padding(.horizontal, 28)
            .frame(maxWidth: 860, alignment: .leading)
        }
        .scrollDisabled(true)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

@MainActor
enum LongMeetingPageBench {
    private static var window: NSWindow?

    static func startIfRequested() -> Bool {
        let environment = ProcessInfo.processInfo.environment
        if let seconds = Double(environment["TRANSCRIPTED_MEMORY_BENCH_SECONDS"] ?? "") {
            let old = environment["TRANSCRIPTED_MEMORY_BENCH_OLD"] == "1"
            Task { @MainActor in
                await runMemory(seconds: seconds, old: old)
                exit(0)
            }
            return true
        }
        guard let rawLines = environment["TRANSCRIPTED_PAGE_BENCH_LINES"], let lines = Int(rawLines) else { return false }
        if let rawLimit = environment["TRANSCRIPTED_PAGE_BENCH_LIMIT"], let limit = Int(rawLimit) {
            MeetingPagePresentation.eagerLineLimit = limit
        }
        let withAccessibility = environment["TRANSCRIPTED_PAGE_BENCH_AX"] == "1"
        Task { @MainActor in
            await run(lines: lines, withAccessibility: withAccessibility)
            exit(0)
        }
        return true
    }

    /// The real low-memory handler, driven by the system's own pressure
    /// events, with the old behavior or the fixed one.
    private static func runMemory(seconds: Double, old: Bool) async {
        let label = "memory handler=\(old ? "old" : "fixed")"
        var durations: [Double] = []
        DictationSmartCleanupService.benchKeepsOldHandler = old
        DictationSmartCleanupService.benchHandlerDone = { durations.append($0) }
        DictationSmartCleanupService.shared.launch()
        let meter = MainStallMeter()
        meter.start()
        say("\(label) ready")
        try? await Task.sleep(for: .seconds(seconds))
        let slowest = durations.max() ?? 0
        say("\(label) events=\(durations.count) slowest_handler_ms=\(String(format: "%.2f", slowest)) total_handler_ms=\(String(format: "%.2f", durations.reduce(0, +))) longest_main_stall_ms=\(Int(meter.longestMilliseconds()))")
    }

    private static func say(_ text: String) {
        FileHandle.standardOutput.write(Data("BENCH \(text)\n".utf8))
    }

    private static func markdown(lines: Int) -> String {
        let words = ("the plan for next week is to finish the draft and send it around so everyone can read it "
            + "before the call then pick the two parts that matter most and leave the rest for later").split(separator: " ")
        let speakers = ["Mic/You", "System/Speaker 1", "System/Speaker 2"]
        var out = ["---", "title: Made up meeting", "---", "", "## Full Transcript", ""]
        for index in 0..<lines {
            let seconds = index * 6
            let count = 8 + (index * 7) % 26
            let text = (0..<count).map { String(words[($0 + index) % words.count]) }.joined(separator: " ")
            out.append(String(format: "[%d:%02d] [%@] %@.", seconds / 60, seconds % 60, speakers[index % 3], text))
            out.append("")
        }
        return out.joined(separator: "\n")
    }

    /// Asks for every element the way an assistive app does, so SwiftUI builds
    /// its accessibility nodes.
    private static func walk(_ element: Any, count: inout Int, depth: Int = 0) {
        count += 1
        guard depth < 80, let node = element as? NSAccessibilityProtocol else { return }
        for child in node.accessibilityChildren() ?? [] {
            walk(child, count: &count, depth: depth + 1)
        }
    }

    private static func textViews(in view: NSView) -> [HomeMeetingTranscriptTextView] {
        var found: [HomeMeetingTranscriptTextView] = []
        if let text = view as? HomeMeetingTranscriptTextView { found.append(text) }
        for child in view.subviews { found += textViews(in: child) }
        return found
    }

    private static func innerScrollView(in view: NSView) -> NSScrollView? {
        var best: NSScrollView?
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView {
                let height = scroll.documentView?.frame.height ?? 0
                if height > (best?.documentView?.frame.height ?? 0) { best = scroll }
            }
            view.subviews.forEach(visit)
        }
        visit(view)
        return best
    }

    private static func startSample() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n", "/usr/bin/sample", "\(getpid())", "10", "5", "-mayDie", "-file", "/tmp/page-bench-sample.txt"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    /// 70 minutes of silence, so the player has something real to play.
    private static func writeSilence(to url: URL) throws {
        let rate: UInt32 = 8_000
        let count = rate * 9_600
        var wav = Data()
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(Data("RIFF".utf8)); add(UInt32(36 + count)); wav.append(Data("WAVEfmt ".utf8))
        add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(rate); add(rate); add(UInt16(1)); add(UInt16(8))
        wav.append(Data("data".utf8)); add(count); wav.append(Data(repeating: 128, count: Int(count)))
        try wav.write(to: url)
    }

    /// Clicks times near and far, and checks the spoken line is on screen.
    private static func checkFollowing(
        preview: HomeMeetingPreview, model: BenchModel, host: NSView, audio: MeetingAudioAttachment, label: String
    ) async {
        do { try writeSilence(to: audio.urls[0]) } catch { say("\(label) follow could not write audio") }
        model.preview = preview
        try? await Task.sleep(for: .seconds(6))
        let lines = preview.content.transcriptLines
        let meter = MainStallMeter()
        meter.start()
        func place(_ index: Int) -> String {
            guard let row = textViews(in: host).first(where: { $0.string == lines[index].text && $0.visibleRect.height > 4 }),
                  let window = host.window else { return "none" }
            let top = window.contentLayoutRect.height - row.convert(row.bounds, to: nil).maxY
            return "\(Int(top)) of \(Int(window.contentLayoutRect.height))"
        }
        func onScreen(_ index: Int) -> Bool {
            textViews(in: host).contains { $0.string == lines[index].text && $0.visibleRect.height > 4 }
        }
        for index in [3, 20, 350, 351, 356, 690, 60, 500, 1400, 5] where index < lines.count {
            meter.reset()
            MeetingAudioPlayback.shared.play(audio, from: Double(index * 6) + 0.5, rowSourceStem: nil)
            try? await Task.sleep(for: .seconds(2))
            say("\(label) follow line=\(index) on_screen=\(onScreen(index)) top=\(place(index)) longest_stall_ms=\(Int(meter.longestMilliseconds())) playing=\(MeetingAudioPlayback.shared.isPlaying) at=\(Int(MeetingAudioPlayback.shared.currentPlaybackTime(for: audio)))")
        }
        for _ in 0..<11 {
            try? await Task.sleep(for: .seconds(6))
            let index = Int(MeetingAudioPlayback.shared.currentPlaybackTime(for: audio)) / 6
            guard index < lines.count else { break }
            say("\(label) follow_playing line=\(index) on_screen=\(onScreen(index)) top=\(place(index))")
        }
        // Open "Fix spelling…" on the playing line, then let the audio run on.
        // The pop-up has to stay open instead of being scrolled away.
        let now = Int(MeetingAudioPlayback.shared.currentPlaybackTime(for: audio)) / 6
        let row = textViews(in: host).first { $0.string == lines[now].text && $0.visibleRect.height > 4 }
        func popovers() -> Int { NSApp.windows.filter { $0.isVisible && $0.className.contains("Popover") }.count }
        if let row, let word = MisheardWordFix.heardSelection(
            inLine: row.string, selectedRange: (row.string as NSString).range(of: "the")
        ) ?? MisheardWordFix.heardSelection(
            inLine: row.string, selectedRange: (row.string as NSString).range(of: " ")
        ) ?? firstWord(of: row.string) {
            row.onFixSpelling?(word)
            try? await Task.sleep(for: .seconds(2))
            let opened = popovers()
            try? await Task.sleep(for: .seconds(100))
            say("\(label) popup opened=\(opened) still_open_after_100s=\(popovers()) line=\(now) line_on_screen=\(onScreen(now))")
        } else {
            say("\(label) popup could not be opened row=\(row != nil)")
        }
        MeetingAudioPlayback.shared.stop()
    }

    private static func firstWord(of line: String) -> MisheardWordFix.Selection? {
        let first = line.split(separator: " ").first.map(String.init) ?? ""
        return MisheardWordFix.heardSelection(inLine: line, selectedRange: (line as NSString).range(of: first))
    }

    private static func run(lines: Int, withAccessibility: Bool) async {
        let folder = FileManager.default.temporaryDirectory
        let item = RecentMeetingItem(
            title: "Made up meeting",
            date: Date(),
            startDate: nil,
            endDate: nil,
            transcriptURL: folder.appendingPathComponent("made-up-meeting.md"),
            audio: MeetingAudioAttachment(directoryURL: folder, urls: [folder.appendingPathComponent("made-up.wav")]),
            speakerStatus: .ready
        )
        let preview = HomeMeetingPreview(item: item, markdown: markdown(lines: lines))
        let model = BenchModel()
        let host = NSHostingView(rootView: BenchShell(model: model, item: item))
        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 960, height: 760),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        Self.window = window
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try? await Task.sleep(for: .seconds(2))

        let meter = MainStallMeter()
        meter.start()
        let label = "lines=\(preview.content.transcriptLines.count) limit=\(MeetingPagePresentation.eagerLineLimit) ax=\(withAccessibility)"
        func step(_ name: String, seconds: Double, _ action: () -> Void) async {
            meter.reset()
            action()
            try? await Task.sleep(for: .seconds(seconds))
            say("\(label) step=\(name) longest_stall_ms=\(Int(meter.longestMilliseconds()))")
        }

        if ProcessInfo.processInfo.environment["TRANSCRIPTED_PAGE_BENCH_FOLLOW"] == "1", let audio = item.audio {
            await checkFollowing(preview: preview, model: model, host: host, audio: audio, label: label)
            return
        }

        if withAccessibility {
            var before = 0
            walk(host, count: &before)
        }
        await step("open", seconds: 4) { model.preview = preview }
        let rows = textViews(in: host)
        say("\(label) rows_drawn=\(rows.count)")
        if withAccessibility {
            var elements = 0
            let begin = DispatchTime.now().uptimeNanoseconds
            walk(host, count: &elements)
            say("\(label) ax_elements=\(elements) ax_walk_ms=\((DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000)")
            try? await Task.sleep(for: .seconds(2))
        }
        if ProcessInfo.processInfo.environment["TRANSCRIPTED_PAGE_BENCH_SAMPLE"] == "1" {
            startSample()
            try? await Task.sleep(for: .seconds(1))
        }
        for (index, place) in [0, 1, 2].enumerated() where place < rows.count {
            await step("click_line_\(index + 1)", seconds: 2) { _ = window.makeFirstResponder(rows[place]) }
        }
        await step("redraw", seconds: 2) { model.isCopied.toggle() }
        if let scroll = innerScrollView(in: host), let document = scroll.documentView {
            for part in [0.25, 0.5, 0.75, 1.0] {
                await step("scroll_\(Int(part * 100))", seconds: 2) {
                    let y = max(0, document.frame.height - scroll.contentView.bounds.height) * part
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
            }
        } else {
            say("\(label) no scroll view found")
        }
        await step("close", seconds: 2) { model.preview = nil }
        say("\(label) done")
    }
}
