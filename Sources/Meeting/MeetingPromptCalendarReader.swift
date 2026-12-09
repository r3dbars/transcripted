import EventKit
import Foundation

// Built on the reader's queue because EKEvent objects must not cross threads.
// The synthetic evaluator owns URL/provider filtering so tests and production
// share the same prompt policy.
@available(macOS 14.0, *)
private extension MeetingPromptCalendarEventSnapshot {
    init?(event: EKEvent) {
        guard let startDate = event.startDate,
              let endDate = event.endDate else { return nil }

        let snapshot = MeetingPromptCalendarEventSnapshot(
            id: event.calendarItemIdentifier,
            title: event.title,
            startDate: startDate,
            endDate: endDate,
            isAllDay: event.isAllDay,
            url: event.url,
            location: event.location,
            notes: event.notes
        )
        guard snapshot.provider != nil else { return nil }
        self = snapshot
    }
}

// Runs synchronous EKEventStore queries on one shared serial utility queue so
// large calendars never block the main actor and the process keeps a single
// EKEventStore (one XPC connection, one cache, one EKEventStoreChanged feed).
// @unchecked Sendable is safe because the store is only created and used on
// `queue`.
final class MeetingPromptCalendarReader: @unchecked Sendable {
    private final class SharedEventStore: @unchecked Sendable {
        static let shared = SharedEventStore()
        private let queue = DispatchQueue(label: "MeetingPromptDetector.calendar-reader", qos: .utility)
        /// `queue` only. Made on `queue`, not by whoever builds the reader:
        /// `EKEventStore()` makes synchronous preference/XPC calls, and building
        /// it on main at launch froze the app for 5 s+ (Sentry APPLE-MACOS-3J).
        /// Rebuilt when calendar access changes: a store made before the
        /// grant can keep returning no events, and the shared one is made at
        /// launch, often before onboarding grants access.
        private let eventStore = AccessScopedStore<EKEventStore, EKAuthorizationStatus>(
            make: { EKEventStore() },
            access: { EKEventStore.authorizationStatus(for: .event) }
        )

        func warmUp() {
            queue.async {
                autoreleasepool {
                    _ = self.storeOnQueue()
                }
            }
        }

        func withEventStore<T: Sendable>(
            _ work: @escaping @Sendable (EKEventStore) -> T
        ) async -> T {
            await withCheckedContinuation { continuation in
                queue.async {
                    let result = autoreleasepool {
                        work(self.storeOnQueue())
                    }
                    continuation.resume(returning: result)
                }
            }
        }

        private func storeOnQueue() -> EKEventStore {
            eventStore.store()
        }
    }

    static func withSharedEventStore<T: Sendable>(
        _ work: @escaping @Sendable (EKEventStore) -> T
    ) async -> T {
        await SharedEventStore.shared.withEventStore(work)
    }

    init() {
        // Still made right away, so EKEventStoreChanged posts from launch on,
        // as it did when the store was built inline.
        SharedEventStore.shared.warmUp()
    }

    func fetchMeetingEventSnapshots(start: Date, end: Date) async -> [MeetingPromptCalendarEventSnapshot] {
        await Self.withSharedEventStore { eventStore in
            let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: nil)
            return eventStore.events(matching: predicate)
                .compactMap { MeetingPromptCalendarEventSnapshot(event: $0) }
        }
    }
}

/// One value, rebuilt whenever the access it was made under changes. Not
/// thread-safe by itself: the owner calls it from one serial queue.
final class AccessScopedStore<Store, Access: Equatable> {
    private let make: () -> Store
    private let access: () -> Access
    private var current: (store: Store, access: Access)?

    init(make: @escaping () -> Store, access: @escaping () -> Access) {
        self.make = make
        self.access = access
    }

    func store() -> Store {
        let now = access()
        if let current, current.access == now { return current.store }
        let store = make()
        current = (store, now)
        return store
    }
}
