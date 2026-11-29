// SecureKeyboardEntryMonitor.swift
// Holds watch state and talks to the Secure Event Input probe / process namer
// through protocols so tests can drive it with fakes. Polling, app-activation,
// and flagsChanged stay in ContextCaptureEngine so this type stays UI-free.

import Foundation

@MainActor
final class SecureKeyboardEntryMonitor {
    typealias AsyncOwnerNameResolver = @Sendable (Int32) async -> String?

    private struct CheckParameters {
        let dictationUsesModifierKey: Bool
        let dictationShortcutsEnabled: Bool
        let dictationKeyDisplay: String
        let meetingKeyDisplay: String?
        let now: TimeInterval
    }

    private struct PendingNameLookup {
        let identity: SecureEventInputProcessIdentity
        let generation: UInt64
    }

    private static let resolvedNameCacheLimit = 32

    private let source: SecureEventInputReading
    private let namer: SecureEventInputProcessNaming
    /// Off-main name resolver used in production so `NSRunningApplication.localizedName`
    /// never blocks the main actor on LaunchServices XPC (Sentry APPLE-MACOS-7F).
    /// Nil in synchronous unit tests that inject a fake `namer`.
    private let asyncNameResolver: AsyncOwnerNameResolver?
    private let selfProcessID: Int32
    private var state = SecureEventInputWatchState.idle
    /// Owner pid + display name for the current hold. `flagsChanged` must not
    /// redo IOKit / namer while this is still valid; the 2.5 s poll re-reads
    /// the owner pid and reuses the cached display name while the owner process
    /// identity (pid + start time) is unchanged.
    private var cachedHold: SecureEventInputSnapshot?
    private var cachedHoldIdentity: SecureEventInputProcessIdentity?
    /// Display names cached by verified (pid + process start time) across holds
    /// so repeated Secure Keyboard Entry toggles by the same process avoid
    /// redundant LaunchServices lookups while rejecting recycled PIDs.
    private var resolvedNamesByIdentity: [SecureEventInputProcessIdentity: String] = [:]
    private var pendingNameLookup: PendingNameLookup?
    private var nameLookupTask: Task<Void, Never>?
    private var lookupGeneration: UInt64 = 0
    private var latestCheckParameters: CheckParameters?

    var onNoticeChange: ((String?) -> Void)?
    var onLog: ((SecureKeyboardEntryLogEvent) -> Void)?

    init(
        source: SecureEventInputReading,
        namer: SecureEventInputProcessNaming,
        asyncNameResolver: AsyncOwnerNameResolver? = nil,
        selfProcessID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) {
        self.source = source
        self.namer = namer
        self.asyncNameResolver = asyncNameResolver
        self.selfProcessID = selfProcessID
    }

    isolated deinit {
        nameLookupTask?.cancel()
    }

    var visibleNotice: String? { state.visibleNotice }

    func check(
        dictationUsesModifierKey: Bool,
        dictationShortcutsEnabled: Bool,
        dictationKeyDisplay: String,
        meetingKeyDisplay: String? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        refreshOwner: Bool = false
    ) {
        let parameters = CheckParameters(
            dictationUsesModifierKey: dictationUsesModifierKey,
            dictationShortcutsEnabled: dictationShortcutsEnabled,
            dictationKeyDisplay: dictationKeyDisplay,
            meetingKeyDisplay: meetingKeyDisplay,
            now: now
        )
        latestCheckParameters = parameters

        guard SecureKeyboardEntryWarningPolicy.shouldPoll(
            dictationUsesModifierKey: dictationUsesModifierKey,
            dictationShortcutsEnabled: dictationShortcutsEnabled,
            meetingShortcutBlocked: meetingKeyDisplay != nil
        ) else {
            cancelPendingNameLookup()
            cachedHold = nil
            cachedHoldIdentity = nil
            evaluateAndApply(snapshot: .inactive, parameters: parameters)
            return
        }

        guard let snapshot = resolveSnapshot(refreshOwner: refreshOwner) else {
            return
        }
        evaluateAndApply(snapshot: snapshot, parameters: parameters)
    }

    func reset() {
        cancelPendingNameLookup()
        cachedHold = nil
        cachedHoldIdentity = nil
        resolvedNamesByIdentity.removeAll()
        latestCheckParameters = nil
        if state.visibleNotice != nil {
            onNoticeChange?(nil)
        }
        state = .idle
    }

    /// Awaits any in-flight off-main name lookup so tests can synchronize
    /// deterministically without sleeping a fixed duration.
    func waitForPendingNameLookup() async {
        await nameLookupTask?.value
    }

    private func resolveSnapshot(refreshOwner: Bool) -> SecureEventInputSnapshot? {
        guard source.isEnabled() else {
            cancelPendingNameLookup()
            cachedHold = nil
            cachedHoldIdentity = nil
            return .inactive
        }

        if !refreshOwner {
            if let cached = cachedHold, cached.isEnabled {
                return cached
            }
            if pendingNameLookup != nil {
                return nil
            }
        }

        let pid = source.ownerProcessID()
        guard let pid else {
            cancelPendingNameLookup()
            let snapshot = SecureEventInputSnapshot(
                isEnabled: true,
                ownerProcessID: nil,
                ownerDisplayName: nil
            )
            cachedHold = snapshot
            cachedHoldIdentity = nil
            return snapshot
        }

        if pid == selfProcessID {
            cancelPendingNameLookup()
            let snapshot = SecureEventInputSnapshot(
                isEnabled: true,
                ownerProcessID: pid,
                ownerDisplayName: nil
            )
            cachedHold = snapshot
            cachedHoldIdentity = nil
            return snapshot
        }

        let identity = SecureEventInputProcessIdentity(
            processID: pid,
            startTime: namer.processStartTime(forProcessID: pid)
        )

        if let cached = cachedHold,
           cached.isEnabled,
           cachedHoldIdentity == identity,
           cached.ownerDisplayName != nil {
            cancelPendingNameLookup()
            return cached
        }

        if identity.startTime != nil,
           let cachedName = resolvedNamesByIdentity[identity] {
            cancelPendingNameLookup()
            let snapshot = SecureEventInputSnapshot(
                isEnabled: true,
                ownerProcessID: pid,
                ownerDisplayName: cachedName
            )
            cachedHold = snapshot
            cachedHoldIdentity = identity
            return snapshot
        }

        if let asyncNameResolver {
            if pendingNameLookup?.identity == identity {
                return nil
            }
            startAsyncNameLookup(for: identity, resolver: asyncNameResolver)
            return nil
        }

        cancelPendingNameLookup()
        let name = SecureKeyboardEntryWarningPolicy.resolveOwnerDisplayName(
            processID: pid,
            runningApplicationName: namer.runningApplicationDisplayName(forProcessID: pid),
            processName: namer.processName(forProcessID: pid)
        )
        return recordResolvedSnapshot(identity: identity, name: name)
    }

    private func startAsyncNameLookup(
        for identity: SecureEventInputProcessIdentity,
        resolver: @escaping AsyncOwnerNameResolver
    ) {
        cancelPendingNameLookup()
        let generation = lookupGeneration
        pendingNameLookup = PendingNameLookup(identity: identity, generation: generation)
        nameLookupTask = Task { @MainActor [weak self] in
            let resolvedName = await resolver(identity.processID)
            guard !Task.isCancelled, let self else { return }
            self.finishAsyncNameLookup(
                identity: identity,
                generation: generation,
                resolvedName: resolvedName
            )
        }
    }

    private func finishAsyncNameLookup(
        identity: SecureEventInputProcessIdentity,
        generation: UInt64,
        resolvedName: String?
    ) {
        guard generation == lookupGeneration,
              pendingNameLookup?.identity == identity,
              let parameters = latestCheckParameters else {
            return
        }
        pendingNameLookup = nil
        nameLookupTask = nil

        guard source.isEnabled() else {
            cachedHold = nil
            cachedHoldIdentity = nil
            evaluateAndApply(snapshot: .inactive, parameters: parameters)
            return
        }
        // The owner can change while the lookup runs; drop a name for a
        // process that no longer holds Secure Keyboard Entry. The next poll
        // resolves the new owner.
        guard source.ownerProcessID() == identity.processID else { return }

        let normalizedName = SecureKeyboardEntryWarningPolicy.resolveOwnerDisplayName(
            processID: identity.processID,
            runningApplicationName: resolvedName,
            processName: nil
        )
        let snapshot = recordResolvedSnapshot(identity: identity, name: normalizedName)
        evaluateAndApply(snapshot: snapshot, parameters: parameters)
    }

    private func recordResolvedSnapshot(
        identity: SecureEventInputProcessIdentity,
        name: String?
    ) -> SecureEventInputSnapshot {
        if let name, identity.startTime != nil {
            if resolvedNamesByIdentity.count >= Self.resolvedNameCacheLimit {
                resolvedNamesByIdentity.removeAll(keepingCapacity: true)
            }
            resolvedNamesByIdentity[identity] = name
        }
        let snapshot = SecureEventInputSnapshot(
            isEnabled: true,
            ownerProcessID: identity.processID,
            ownerDisplayName: name
        )
        cachedHold = snapshot
        cachedHoldIdentity = identity
        return snapshot
    }

    private func cancelPendingNameLookup() {
        lookupGeneration &+= 1
        pendingNameLookup = nil
        nameLookupTask?.cancel()
        nameLookupTask = nil
    }

    private func evaluateAndApply(
        snapshot: SecureEventInputSnapshot,
        parameters: CheckParameters
    ) {
        let (next, decision) = SecureKeyboardEntryWarningPolicy.evaluate(
            previous: state,
            snapshot: snapshot,
            dictationUsesModifierKey: parameters.dictationUsesModifierKey,
            dictationShortcutsEnabled: parameters.dictationShortcutsEnabled,
            dictationKeyDisplay: parameters.dictationKeyDisplay,
            meetingKeyDisplay: parameters.meetingKeyDisplay,
            selfProcessID: selfProcessID,
            now: parameters.now
        )
        state = next
        apply(decision)
    }

    private func apply(_ decision: SecureKeyboardEntryDecision) {
        switch decision.notice {
        case .unchanged:
            break
        case .show(let text):
            onNoticeChange?(text)
        case .clear:
            onNoticeChange?(nil)
        }
        if let log = decision.log {
            onLog?(log)
        }
    }
}
