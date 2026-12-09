import Foundation

/// Plain-words copy for Agent-page setup failures.
///
/// Foundation-pure so the strings can be pinned by fast tests and can never
/// regress to a raw `error.localizedDescription` dump the way these sites did
/// before. Each message says what happened and the one thing to try; the raw
/// error is offered separately behind "Copy Details", never shown inline. Plain
/// words, no jargon, no exclamation marks — the repo voice convention.
///
/// This mirrors `HomeActionFailureCopy` (the meeting/Home path's template):
/// classify the failure into a context, return `{plain message}`, and keep the
/// raw string for a reveal affordance while the triggering control provides retry.
enum AgentSetupFailureCopy {
    /// Title for the reveal affordance that copies the raw error to the clipboard.
    static let detailsTitle = "Copy Details"

    static func connect(agentName: String) -> String {
        "Transcripted couldn't connect \(agentName). Check that \(agentName) is installed, then try Connect again."
    }

    /// When an agent's settings file couldn't be read: it was saved aside and
    /// replaced, which dropped any other tools the user had added there.
    static func replacedSettingsFile(agentName: String, backupFilename: String) -> String {
        "\(agentName)'s settings file couldn't be read, so Transcripted saved a copy (\(backupFilename)) and started fresh. Other tools you'd added there may need adding again."
    }

    /// What a failed setup shows: the plain message on the page, and the raw
    /// error kept for Copy Details only.
    struct Failure: Equatable {
        let message: String
        let details: String
    }

    /// Picks the copy for a failed Connect. Failures with a known fix name that
    /// fix, since Try again alone would fail the same way; anything else keeps
    /// the generic "check that it's installed" line.
    static func connectFailure(agentName: String, error: Error) -> Failure {
        Failure(message: connectMessage(agentName: agentName, error: error), details: error.localizedDescription)
    }

    private static func connectMessage(agentName: String, error: Error) -> String {
        switch error {
        case AgentMCPConnectorError.codexConfigUsesInlineServers:
            return "Transcripted couldn't safely edit your Codex settings file because it lists its tools on one line. Add Transcripted to ~/.codex/config.toml by hand, then try Connect again."
        case AgentMCPConnectorError.codexConfigDefinesServerInUnsupportedForm:
            return "Your Codex settings file already has a Transcripted entry that Transcripted can't safely edit. Remove that entry from ~/.codex/config.toml, then try Connect again."
        case AgentMCPConnectorError.codexConfigUnreadable:
            return "Transcripted couldn't read your Codex settings file, so it left it unchanged. Fix or remove ~/.codex/config.toml, then try Connect again."
        case AgentMCPConnectorError.agentCLITimedOut:
            return "\(agentName) didn't respond in time. Wait a moment, then try Connect again."
        case ClaudeDesktopIntegrationError.bundledBinaryMissing:
            return "This copy of Transcripted is missing its agent tools. Reinstall Transcripted, then try Connect again."
        default:
            return connect(agentName: agentName)
        }
    }
}
