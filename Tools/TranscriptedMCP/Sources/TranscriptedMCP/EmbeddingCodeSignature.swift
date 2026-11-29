import Darwin
import Foundation
import Security

/// How the running helper itself is signed.
enum EmbeddingHelperSigning: Equatable {
    /// A valid signature carrying this Team ID (a shipped build).
    case team(String)
    /// A valid ad-hoc signature (the signature's own flags say ad-hoc and
    /// it names no team): a local dev or test build.
    case adHoc
    /// The helper's signature could not be read or did not validate, or it
    /// is signed with a certificate but names no team.
    case unreadable
}

/// What a program must be signed with before the supervisor runs it.
enum EmbeddingSignatureRule: Equatable {
    /// Dev and test builds: any valid signature, ad-hoc included. An
    /// unsigned or broken one still fails.
    case anyValidSignature
    /// A valid signature that chains to Apple, names this Team ID and has
    /// the identifier `programIdentifier`.
    case team(String)
    /// Run nothing: the helper's Team ID looked malformed, or a release
    /// build could not read its own signature.
    case rejectAll

    /// The signing identifier of `Contents/Helpers/llama-server` in a
    /// shipped app. build.sh and build-beta.sh sign that file without
    /// `--identifier`, and codesign with a real identity names a standalone
    /// binary after its file name, so it is "llama-server" in every release
    /// (the shipped app shows `Identifier=llama-server`). Ad-hoc signing
    /// instead names it "llama-server-" plus a hash of the build's UUID,
    /// which changes every build, so the identifier is only required under
    /// the team rule.
    static let programIdentifier = "llama-server"

    /// `isDebugBuild` is true in DEBUG builds. A release helper that cannot
    /// read its own signature refuses rather than falling back to "any
    /// valid signature"; one that is genuinely ad-hoc (its signature reads
    /// fine and its flags say ad-hoc) keeps the permissive rule.
    static func forHelper(_ signing: EmbeddingHelperSigning, isDebugBuild: Bool) -> EmbeddingSignatureRule {
        switch signing {
        case .team(let team):
            guard team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else {
                return .rejectAll
            }
            return .team(team)
        case .adHoc:
            return .anyValidSignature
        case .unreadable:
            return isDebugBuild ? .anyValidSignature : .rejectAll
        }
    }

    /// Code requirement text, nil for "any valid signature". Anchored to
    /// Apple's CA: a self-signed certificate can claim any Team ID field.
    var requirementText: String? {
        switch self {
        case .anyValidSignature, .rejectAll:
            return nil
        case .team(let team):
            return "anchor apple generic and identifier \"\(Self.programIdentifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        }
    }
}

enum EmbeddingCodeSignature {
    static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// The rule for this helper process, from its own running signature.
    static func ruleForThisHelper() -> EmbeddingSignatureRule {
        .forHelper(ownSigning(), isDebugBuild: isDebugBuild)
    }

    /// How the running helper is signed (`SecCodeCopySelf`, no file
    /// hashing). Ad-hoc is told apart from "could not read" by the
    /// signature's own flags: `.adHoc` needs the signing information to be
    /// read, the code to validate, the ad-hoc flag set and no Team ID. Any
    /// failed call, or a certificate signature without a team, is
    /// `.unreadable`.
    static func ownSigning() -> EmbeddingHelperSigning {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess
        else { return .unreadable }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return .unreadable }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
                == errSecSuccess,
              let values = information as? [CFString: Any] else { return .unreadable }
        if let team = values[kSecCodeInfoTeamIdentifier] as? String, !team.isEmpty { return .team(team) }
        let flags = (values[kSecCodeInfoFlags] as? NSNumber)?.uint32Value ?? 0
        return flags & SecCodeSignatureFlags.adhoc.rawValue != 0 ? .adHoc : .unreadable
    }

    /// Static check of the program file before it is launched: the whole
    /// signature (every architecture, strict) and the rule.
    static func fileSatisfies(_ url: URL, rule: EmbeddingSignatureRule) -> Bool {
        guard rule != .rejectAll else { return false }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return false }
        let requirement = makeRequirement(rule)
        if rule.requirementText != nil, requirement == nil { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    /// Dynamic check of the launched (still suspended) server: the code the
    /// kernel actually mapped for that pid, so swapping the file between the
    /// static check and exec is caught before the server runs at all.
    static func runningProcessSatisfies(pid: Int32, rule: EmbeddingSignatureRule) -> Bool {
        guard rule != .rejectAll else { return false }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return false }
        let requirement = makeRequirement(rule)
        if rule.requirementText != nil, requirement == nil { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static func makeRequirement(_ rule: EmbeddingSignatureRule) -> SecRequirement? {
        guard let text = rule.requirementText else { return nil }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    /// The program file must be a regular file owned by this user that no
    /// one else can write. The signature check catches tampering anyway;
    /// this keeps another account from swapping it at all.
    static func programFileIsPrivate(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
            && info.st_mode & S_IFMT == S_IFREG
            && info.st_uid == getuid()
            && info.st_mode & 0o022 == 0
            && access(url.path, X_OK) == 0
    }
}
