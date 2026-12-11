import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

// Memory admission for the titles helper (`MeetingTitlesMemoryAdmission`):
// whether a start may go ahead, pressure events, and the memory hold shown in
// Settings and noted in the local log.
extension MeetingTitlesController {
    func hasMemoryRoom(adding freedBytes: UInt64) -> Bool {
        let sample = memorySample()
        let room = MeetingTitlesMemoryAdmission.hasRoomToStart(
            underMemoryPressure: pressureLevel().map { $0 != .normal }
                ?? (underWarningMemoryPressure || underCriticalMemoryPressure),
            sample: sample.map { .init(reclaimableBytes: $0.reclaimableBytes + freedBytes) }
        )
        if !room { noteMemoryHold(sample) }
        return room
    }

    /// Local log only, at most every 10 minutes, whole GB and the pressure level.
    func noteMemoryHold(_ sample: MeetingTitlesMemoryAdmission.Sample?) {
        let now = ProcessInfo.processInfo.systemUptime
        guard lastHoldLoggedAt.map({ now - $0 >= 600 }) ?? true else { return }
        lastHoldLoggedAt = now
        #if canImport(TranscriptedCore)
        AppLogger.services.info("Titles helper start held for memory", [
            "room_gb": sample.map { String($0.reclaimableBytes / 1_073_741_824) } ?? "unknown",
            "pressure": pressureLevel().map { "\($0)" } ?? "unknown",
        ])
        #endif
    }

    func installMemoryPressureHandler() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self, weak source] in
            guard let source else { return }
            let event = source.data
            Task { @MainActor [weak self] in
                await self?.noteMemoryPressure(event)
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    /// Runs right before the titles helper would start. Checks there's room,
    /// counting what another local LLM helper would free (`memoryFreedByYield`);
    /// only then asks it to yield (`beforeServerStart`) and checks again. False
    /// keeps the queue waiting; it asks again after another quiet period.
    func prepareHelperStart() async -> Bool {
        guard !busyProvider(), !Task.isCancelled else { return false }
        // Counting what the other helper would free, so it's only stopped
        // when that makes room.
        guard hasMemoryRoom(adding: memoryFreedByYield()) else {
            heldForMemory = true
            return false
        }
        if let hook = beforeServerStart, !(await hook()) { return false }
        guard !busyProvider(), !Task.isCancelled else { return false }
        heldForMemory = !hasMemoryRoomToStartHelper
        return !heldForMemory
    }

    /// A system memory-pressure event. Critical stops a running helper;
    /// warning or critical keeps a new one from starting; normal clears both.
    /// Events can arrive merged (a warning and the normal after it), so the
    /// live level decides when the system reports one.
    func noteMemoryPressure(_ event: DispatchSource.MemoryPressureEvent) async {
        let event: DispatchSource.MemoryPressureEvent = switch pressureLevel() {
        case .normal?: .normal
        case .warning?: .warning
        case .critical?: .critical
        case nil: event
        }
        if event.contains(.critical) {
            underWarningMemoryPressure = true
            underCriticalMemoryPressure = true
            await queue.yieldEngineToExternalCaller()
        } else if event.contains(.warning) {
            underWarningMemoryPressure = true
        } else if event.contains(.normal) {
            underWarningMemoryPressure = false
            underCriticalMemoryPressure = false
            queue.wake()
        }
    }
}
