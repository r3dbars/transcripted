import Foundation

// The meeting titles model's pin and folder layout live in
// `Sources/Support/GemmaInstructModelAsset.swift` so both Meeting Titles and
// Hybrid Smart Dictation Cleanup share the exact same Gemma 4 E2B asset on
// disk. The download, resume and verification engine is `PinnedModelStore` in
// `Sources/Support/`; these names keep the titles code reading as before.
typealias MeetingTitlesModelAsset = PinnedModelAsset
typealias MeetingTitlesModelFailure = PinnedModelFailure
typealias MeetingTitlesModelNetworkPolicy = PinnedModelNetworkPolicy
typealias MeetingTitlesModelFetching = PinnedModelFetching
typealias URLSessionMeetingTitlesModelFetcher = URLSessionPinnedModelFetcher
typealias MeetingTitlesModelStore = PinnedModelStore
