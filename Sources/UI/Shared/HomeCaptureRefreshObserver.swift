// Forwards each debounced `.meetingCaptureArtifactsDidChange` to a plain callback.

import Foundation

final class HomeCaptureRefreshObserver {
    private let onChange: @Sendable () -> Void
    private var token: NSObjectProtocol?

    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        // `queue: nil` delivers synchronously on the poster's thread. The
        // broadcaster posts from the main actor, so the callback runs on main;
        // the callback itself is responsible for any actor hop it needs.
        token = NotificationCenter.default.addObserver(
            forName: .meetingCaptureArtifactsDidChange,
            object: nil,
            queue: nil
        ) { [onChange] _ in
            onChange()
        }
    }

    deinit {
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }
}
