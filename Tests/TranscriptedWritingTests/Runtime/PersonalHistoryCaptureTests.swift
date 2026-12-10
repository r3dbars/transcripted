import TranscriptedWritingCore
import Foundation
import Testing
@testable import TranscriptedKeyboard

@Suite("Personal History keyboard capture")
struct PersonalHistoryCaptureTests {
    @Test("Generation and exclusion changes purge queued text before delivery")
    func rechecksPolicyBeforeSend() async {
        let fixture = Fixture()
        fixture.enable()
        let oldPermit = fixture.capture.permit(
            appBundleIdentifier: "com.example.Editor",
            secureInput: false
        )!
        fixture.capture.record(
            text: "PRIVATE_SENTINEL",
            source: .typed,
            sessionIdentifier: "segment",
            permit: oldPermit
        )
        fixture.defaults.set(
            "history-b",
            forKey: PersonalHistorySettingsContract.historyIdentifierKey
        )
        await fixture.capture.flushAndWait()
        #expect(await fixture.sink.events.isEmpty)

        let currentPermit = fixture.capture.permit(
            appBundleIdentifier: "com.example.Editor",
            secureInput: false
        )!
        fixture.capture.record(
            text: "PRIVATE_SENTINEL",
            source: .typed,
            sessionIdentifier: "segment",
            permit: currentPermit
        )
        fixture.defaults.set(
            ["com.example.Editor"],
            forKey: PersonalHistorySettingsContract.excludedAppsKey
        )
        await fixture.capture.flushAndWait()
        #expect(await fixture.sink.events.isEmpty)

        fixture.defaults.set(
            [],
            forKey: PersonalHistorySettingsContract.excludedAppsKey
        )
        fixture.defaults.set(
            "consent-b",
            forKey: PersonalHistorySettingsContract.consentIdentifierKey
        )
        fixture.capture.record(
            text: "PRIVATE_SENTINEL",
            source: .typed,
            sessionIdentifier: "segment",
            permit: currentPermit
        )
        await fixture.capture.flushAndWait()
        #expect(await fixture.sink.events.isEmpty)
    }

    /// What the keyboard does per key: ask for a permit, record only with one.
    private func type(_ text: String, into fixture: Fixture) {
        guard let permit = fixture.capture.permit(
            appBundleIdentifier: "com.example.Editor",
            secureInput: false
        ) else { return }
        fixture.capture.record(text: text, source: .typed, sessionIdentifier: "segment", permit: permit)
    }

    @Test("Text typed during a pause is never kept, even if the pause ends before delivery")
    func pausedTypingIsNeverDelivered() async {
        let fixture = Fixture()
        fixture.enable()
        fixture.defaults.set(false, forKey: "GhostSuggestionsEnabled")
        // Paused for the next hour of the fixture's clock.
        fixture.defaults.set(
            1_786_485_600.0 + 3_600,
            forKey: PersonalHistorySettingsContract.pausedUntilKey
        )

        type("PRIVATE_SENTINEL", into: fixture)
        // Resume before the debounced batch goes out.
        fixture.defaults.set(0.0, forKey: PersonalHistorySettingsContract.pausedUntilKey)
        await fixture.capture.flushAndWait()
        #expect(await fixture.sink.events.isEmpty)

        // Control: with nothing changed, the same typing is delivered.
        type("kept", into: fixture)
        await fixture.capture.flushAndWait()
        #expect(await fixture.sink.events.map(\.text) == ["kept"])
    }

    private actor Sink {
        private(set) var events: [PersonalHistoryEvent] = []

        func record(_ batch: [PersonalHistoryEvent]) -> GhostBrainResponse {
            events.append(contentsOf: batch)
            return .recorded
        }
    }

    private struct Fixture {
        let defaults: UserDefaults = WritingTestDefaults()
        let sink = Sink()
        let capture: PersonalHistoryCapture

        init() {
            let sink = self.sink
            capture = PersonalHistoryCapture(
                defaults: defaults,
                now: { Date(timeIntervalSince1970: 1_786_485_600) },
                maximumBufferedEvents: 192,
                sender: { await sink.record($0) }
            )
        }

        func enable() {
            defaults.set(true, forKey: PersonalHistorySettingsContract.enabledKey)
            defaults.set("history-a", forKey: PersonalHistorySettingsContract.historyIdentifierKey)
            defaults.set("consent-a", forKey: PersonalHistorySettingsContract.consentIdentifierKey)
        }
    }
}
