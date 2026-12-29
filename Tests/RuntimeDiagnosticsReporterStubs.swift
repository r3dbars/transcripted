// Fast tests exercise the real diagnostics lifecycle without linking Sentry.
enum CrashReporter {
    static func setRuntimeDiagnosticsContext(_ context: [String: String]) {}
}

struct EventReporter {
    static let shared = EventReporter()
    enum Level { case warning, error }
    func capture(level: Level, engine: String, event: String, message: String, context: [String: String]) {}
}
