import Foundation

enum SentryPayloadSanitizer {
    private static let maxValueLength = 240
    // `build_revision` and `build_channel` let a crash be searched by the
    // exact build (release name and dist only carry the version number).
    // `open_screen` says which window a hang was drawing; only
    // `OpenScreenDiagnostics.allowedValues` become a tag.
    private static let crashRuntimeTagKeys: Set<String> = [
        "build_channel",
        "build_revision",
        "last_event",
        OpenScreenDiagnostics.key,
    ]
    private static let explicitlySafeKeys: Set<String> = [
        "mic_file_available",
        "system_file_available",
    ]
    // Sentry layers two extra fragments ("context", "identifier") on top of the
    // shared base in `PayloadSanitizationCore.baseSensitiveKeyFragments`.
    private static let sensitiveKeyFragments = PayloadSanitizationCore.baseSensitiveKeyFragments + [
        "context",
        "identifier",
    ]

    // The SDK fills `app`, `device` and `culture` contexts on its own. Together
    // the hardware-derived app hash (stable across reinstalls), boot time,
    // memory and disk sizes, timezone and locale fingerprint a Mac, so only the
    // coarse device class and versions leave it (docs/threat-model.md).
    private static let droppedSDKContexts: Set<String> = ["culture"]
    private static let droppedSDKContextKeys: [String: Set<String>] = [
        "app": ["device_app_hash"],
        "device": [
            "boot_time",
            "free_memory",
            "free_storage",
            "locale",
            "memory_size",
            "storage_size",
            "timezone",
            "usable_memory",
        ],
    ]

    /// Native image records require a code file for symbolication. Keep names
    /// from the app and macOS without sending install paths or third-party names.
    static func nativeImageCodeFile(_ path: String?) -> String {
        let redacted = "redacted-image"
        guard let path, !path.isEmpty else { return redacted }
        let components = path.split(separator: "/")
        guard let basename = components.last, basename != ".", basename != ".." else {
            return redacted
        }
        switch basename {
        case "Transcripted", "Sentry", "Sparkle":
            return String(basename)
        default:
            break
        }

        guard path.hasPrefix("/System/Library/") || path.hasPrefix("/usr/lib/"),
              !components.contains("."), !components.contains(".."),
              basename.utf8.allSatisfy({ byte in
                  (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                      || byte == 45 || byte == 46 || byte == 95
              }) else {
            return redacted
        }
        return String(basename)
    }

    static func sanitizeTags(_ tags: [String: String]) -> [String: String] {
        var sanitized: [String: String] = [:]

        for (key, value) in tags {
            guard !shouldDrop(key: key) else { continue }
            guard WorkCircuitDiagnostics.allows(key: key, value: value) else { continue }
            guard StoppedAudioPersistCause.allows(key: key, value: value) else { continue }
            if ["session_id", "correlation_id", "install_uuid"].contains(key), PayloadSanitizationCore.uuid(value) == nil { continue }
            let cleaned = sanitizeText(value)
            guard !cleaned.isEmpty else { continue }
            sanitized[key] = cleaned
        }

        return sanitized
    }

    static func sanitizeContext(_ context: [String: String]) -> [String: String] {
        var sanitized: [String: String] = [:]

        for (key, value) in context {
            guard !shouldDrop(key: key) else { continue }
            guard WorkCircuitDiagnostics.allows(key: key, value: value) else { continue }
            guard StoppedAudioPersistCause.allows(key: key, value: value) else { continue }
            if ["session_id", "correlation_id", "install_uuid"].contains(key), PayloadSanitizationCore.uuid(value) == nil { continue }
            let cleaned = sanitizeText(value)
            guard !cleaned.isEmpty else { continue }
            sanitized[key] = cleaned
        }

        return sanitized
    }

    static func sanitizeCrashRuntimeTags(_ context: [String: String]) -> [String: String] {
        let tagCandidates = context.filter { entry in
            guard crashRuntimeTagKeys.contains(entry.key) else { return false }
            guard entry.key == OpenScreenDiagnostics.key else { return true }
            return OpenScreenDiagnostics.allowedValues.contains(entry.value)
        }
        return sanitizeTags(tagCandidates)
    }

    static func sanitizeAnyDictionary(_ dictionary: [String: Any]) -> [String: Any] {
        var sanitized: [String: Any] = [:]

        for (key, value) in dictionary {
            guard !shouldDrop(key: key) else { continue }
            guard WorkCircuitDiagnostics.allows(key: key, value: value) else { continue }
            guard StoppedAudioPersistCause.allows(key: key, value: value) else { continue }
            guard let cleaned = sanitizeAnyValue(value) else { continue }
            sanitized[key] = cleaned
        }

        return sanitized
    }

    static func sanitizeEventContexts(_ contexts: [String: [String: Any]]) -> [String: [String: Any]] {
        var sanitized: [String: [String: Any]] = [:]

        for (key, value) in contexts {
            guard !shouldDrop(key: key) else { continue }
            guard !droppedSDKContexts.contains(key) else { continue }
            guard WorkCircuitDiagnostics.allows(key: key, value: value) else { continue }
            guard StoppedAudioPersistCause.allows(key: key, value: value) else { continue }
            var value = value
            for fingerprintKey in droppedSDKContextKeys[key] ?? [] {
                value[fingerprintKey] = nil
            }
            let cleaned = sanitizeAnyDictionary(value)
            guard !cleaned.isEmpty else { continue }
            sanitized[key] = cleaned
        }

        return sanitized
    }

    static func sanitizeText(_ text: String) -> String {
        PayloadSanitizationCore.redactAndCap(text, maxValueLength: maxValueLength)
    }

    private static func sanitizeAnyValue(_ value: Any) -> Any? {
        switch value {
        case let string as String:
            let cleaned = sanitizeText(string)
            return cleaned.isEmpty ? nil : cleaned
        case let number as NSNumber:
            return number
        case let array as [Any]:
            let cleaned = array.compactMap(sanitizeAnyValue)
            return cleaned.isEmpty ? nil : cleaned
        case let dictionary as [String: Any]:
            let cleaned = sanitizeAnyDictionary(dictionary)
            return cleaned.isEmpty ? nil : cleaned
        default:
            let cleaned = sanitizeText(String(describing: value))
            return cleaned.isEmpty ? nil : cleaned
        }
    }

    private static func shouldDrop(key: String) -> Bool {
        if explicitlySafeKeys.contains(key) {
            return false
        }

        return PayloadSanitizationCore.shouldDrop(key: key, sensitiveFragments: sensitiveKeyFragments)
    }
}
