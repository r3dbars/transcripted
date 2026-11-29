import Darwin
import Foundation
import Security

/// What a program must be signed with before the supervisor runs it.
enum EmbeddingSignatureRule: Equatable {
    /// The helper has no Team ID (a dev or ad-hoc build): any valid
    /// signature, ad-hoc included. An unsigned or broken one still fails.
    case anyValidSignature
    /// A valid signature that chains to Apple and names this Team ID.
    case team(String)
    /// The helper's own Team ID looked malformed; run nothing.
    case rejectAll

    static func forHelper(team: String?) -> EmbeddingSignatureRule {
        guard let team else { return .anyValidSignature }
        guard team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else {
            return .rejectAll
        }
        return .team(team)
    }

    /// Code requirement text, nil for "any valid signature". Anchored to
    /// Apple's CA: a self-signed certificate can claim any Team ID field.
    var requirementText: String? {
        switch self {
        case .anyValidSignature, .rejectAll:
            return nil
        case .team(let team):
            return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        }
    }
}

enum EmbeddingCodeSignature {
    /// The rule for this helper process, from its own running signature.
    static func ruleForThisHelper() -> EmbeddingSignatureRule {
        .forHelper(team: ownTeam())
    }

    /// The Team ID of the running helper (`SecCodeCopySelf`, no file
    /// hashing). Nil for ad-hoc and unsigned builds.
    static func ownTeam() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess
        else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
                == errSecSuccess,
              let values = information as? [CFString: Any],
              let team = values[kSecCodeInfoTeamIdentifier] as? String,
              !team.isEmpty else { return nil }
        return team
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
