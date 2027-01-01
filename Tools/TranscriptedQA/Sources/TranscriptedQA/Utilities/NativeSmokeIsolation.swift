import Darwin
import Foundation

/// HOME overrides do not isolate CFPreferences from the current cfprefsd user.
enum NativeSmokeIsolation {
    static let blockedMessage = "Native Transcripted smoke blocked: this macOS account may share the owner's UserDefaults and TCC state. Run in a separate OS account or a verified hosted CI runner. HOME overrides do not isolate preferences."
    static let ciVMMarker = "/Library/TranscriptedCI/throwaway-ci-vm"
    static let macRunnerPrefix = "transcripted-mac-"
    static let grokBuildRunnerPrefix = "grok-build-"
    static let grokBuildHardware = "VirtualMac2,1"

    static func allowed(
        uid: uid_t,
        euid: uid_t,
        consoleUID: uid_t?,
        ci: Bool,
        githubActions: Bool,
        githubHosted: Bool,
        hostedRunnerAccount: Bool,
        throwawayCIVM: Bool = false,
        grokBuildCIVM: Bool = false
    ) -> Bool {
        guard uid != 0, euid == uid, let consoleUID else { return false }
        if ci && githubActions && githubHosted && hostedRunnerAccount { return true }
        if ci && githubActions && throwawayCIVM { return true }
        if grokBuildCIVM { return true }
        return consoleUID != 0 && uid != consoleUID
    }

    static func isAllowed() -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: "/dev/console"),
              let consoleUID = attributes[.ownerAccountID] as? NSNumber else { return false }
        let environment = ProcessInfo.processInfo.environment
        let account = getpwuid(getuid())
        let hostedRunnerAccount = account.map {
            String(cString: $0.pointee.pw_name) == "runner"
                && String(cString: $0.pointee.pw_dir) == "/Users/runner"
        } ?? false
        return allowed(
            uid: getuid(),
            euid: geteuid(),
            consoleUID: consoleUID.uint32Value,
            ci: environment["CI"] == "true",
            githubActions: environment["GITHUB_ACTIONS"] == "true",
            githubHosted: environment["RUNNER_ENVIRONMENT"] == "github-hosted",
            hostedRunnerAccount: hostedRunnerAccount,
            throwawayCIVM: inThrowawayCIVM(environment: environment),
            grokBuildCIVM: inGrokBuildCIVM(environment: environment)
        )
    }

    static func inThrowawayCIVM(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["RUNNER_ENVIRONMENT"] == "self-hosted"
            && (environment["RUNNER_NAME"] ?? "").hasPrefix(macRunnerPrefix)
            && markerIsRootOnly()
    }

    static func inGrokBuildCIVM(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard markerIsRootOnly() else { return false }
        let runnerName = environment["RUNNER_NAME"] ?? ""
        if environment["GITHUB_ACTIONS"] == "true",
           environment["RUNNER_ENVIRONMENT"] == "self-hosted",
           runnerName.hasPrefix(grokBuildRunnerPrefix) {
            return true
        }
        if environment["CURSOR_AGENT"] != nil, hardwareModel() == grokBuildHardware {
            return true
        }
        return false
    }

    static func markerIsRootOnly(path: String = ciVMMarker) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
        return rootOnly(path)
    }

    static func rootOnly(_ path: String) -> Bool {
        var current = path
        while !current.isEmpty && current != "/" {
            var info = stat()
            guard lstat(current, &info) == 0 else { return false }
            if info.st_uid != 0 || (info.st_mode & 0o022) != 0 {
                return false
            }
            current = (current as NSString).deletingLastPathComponent
        }
        return true
    }

    static func hardwareModel() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &buffer, &size, nil, 0)
        return String(cString: buffer)
    }
}
