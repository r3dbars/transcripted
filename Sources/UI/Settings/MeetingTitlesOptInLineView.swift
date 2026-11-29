import SwiftUI

/// One quiet line under the Meetings header for on-device titles. Off:
/// "Get titles and summaries · 3.1 GB download" (no size when the model is
/// already on disk), Turn on, Dismiss. Turn on flips the feature's own switch
/// (the Settings › Meetings row). On: the model's download with Turn off, an
/// automatic download that is holding off with Download now and Turn off, or
/// a failure with Try again. The line reads only the controller's published
/// state, so it agrees with Settings however the feature came on, and it
/// goes once the model is ready. Dismiss hides it for good. Never shown
/// during automated launches. Rules: `MeetingTitlesOptInLine`.
struct MeetingTitlesOptInLineView: View {
    let hasMeetings: Bool

    @ObservedObject private var controller = MeetingTitlesController.shared
    @AppStorage(MeetingTitlesOptInLine.dismissedKey) private var dismissed = false

    private var state: MeetingTitlesOptInLine.State {
        MeetingTitlesOptInLine.state(
            isEnabled: controller.isEnabled,
            status: controller.modelStatus,
            dismissed: dismissed,
            // Lab and container launches too: a Dismiss there would be saved
            // in the real defaults and turn the feature off for the person.
            isAutomatedLaunch: MeetingTitlesDefault.isAutomatedLaunch(),
            hasMeetings: hasMeetings
        )
    }

    /// Turns the feature off (stopping a download); the offer comes back.
    private var turnOffButton: some View {
        Button(MeetingTitlesOptInLine.turnOffTitle) { controller.setEnabled(false) }
            .buttonStyle(.transcriptedQuiet)
            .controlSize(.small)
            .help("Turn Titles and summaries off. You can turn it back on in Settings › Meetings.")
            .accessibilityIdentifier("transcripted.home.meeting-titles.turn-off")
    }

    var body: some View {
        switch state {
        case .hidden:
            EmptyView()
        case .offer(let offer):
            HStack(spacing: 10) {
                Text(offer)
                    .foregroundStyle(LibraryTokens.ink2)
                Button(MeetingTitlesOptInLine.turnOnTitle) {
                    controller.setEnabled(true)
                }
                .buttonStyle(.transcriptedQuiet)
                .controlSize(.small)
                .help("Download the titles model and name your meetings on this Mac")
                .accessibilityIdentifier("transcripted.home.meeting-titles.turn-on")
                Button(MeetingTitlesOptInLine.dismissTitle) {
                    dismissed = true
                }
                .buttonStyle(.transcriptedQuiet)
                .controlSize(.small)
                .help("Hide this. You can still turn it on in Settings › Meetings.")
                .accessibilityIdentifier("transcripted.home.meeting-titles.dismiss")
                Spacer(minLength: 0)
            }
            .font(LibraryTokens.meta)
            .lineLimit(1)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("transcripted.home.meeting-titles.offer")
        case .downloading(let fraction, let text):
            HStack(spacing: 10) {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .frame(width: 80)
                Text(text)
                    .monospacedDigit()
                    .foregroundStyle(LibraryTokens.ink2)
                turnOffButton
                Spacer(minLength: 0)
            }
            .font(LibraryTokens.meta)
            .lineLimit(1)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("transcripted.home.meeting-titles.progress")
        case .waiting(let text):
            HStack(spacing: 10) {
                Text(text)
                    .foregroundStyle(LibraryTokens.ink2)
                Button(MeetingTitlesSettingsCopy.downloadNowTitle) { controller.retry() }
                    .buttonStyle(.transcriptedQuiet)
                    .controlSize(.small)
                    .help("Start the 3.1 GB download now")
                    .accessibilityIdentifier("transcripted.home.meeting-titles.download-now")
                turnOffButton
                Spacer(minLength: 0)
            }
            .font(LibraryTokens.meta)
            .lineLimit(1)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("transcripted.home.meeting-titles.waiting")
        case .failed(let reason):
            HStack(spacing: 10) {
                Text(reason)
                    .foregroundStyle(LibraryTokens.attention)
                Button("Try again") { controller.retry() }
                    .buttonStyle(.transcriptedQuiet)
                    .controlSize(.small)
                    .accessibilityIdentifier("transcripted.home.meeting-titles.retry")
                turnOffButton
                Spacer(minLength: 0)
            }
            .font(LibraryTokens.meta)
            .lineLimit(1)
        }
    }
}
