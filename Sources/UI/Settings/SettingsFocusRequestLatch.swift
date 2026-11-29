import Foundation

/// A ⌘F "focus the search field" request that a field takes once.
///
/// Fields watch a request token with `.task(id:)`, which also runs whenever
/// the view appears again: after a page switch, and every time the closed main
/// window reopens (its SwiftUI root goes back into the window). Reading the
/// token through this latch focuses the field for a new request only, so an
/// old ⌘F doesn't pull focus into Search on every reopen.
struct SettingsFocusRequestLatch: Equatable {
    private(set) var takenToken = 0

    /// True once for each token newer than the last one taken.
    mutating func take(_ token: Int) -> Bool {
        guard token > takenToken else { return false }
        takenToken = token
        return true
    }
}
