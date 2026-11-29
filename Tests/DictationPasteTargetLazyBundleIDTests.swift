// DictationPasteTargetLazyBundleIDTests.swift
// Promises for DictationPasteTarget matching: when both target and frontmost
// PIDs are known, matching decides from PID alone without calling the
// bundleIdentifier reader (which can block on LaunchServices XPC in hot
// target-activation loops).

import Foundation

func testDictationPasteTargetLazyBundleID() {
    runSuite("A PID-bearing paste target compares PID without reading bundleIdentifier") {
        let target = DictationPasteTarget(processIdentifier: 4242, bundleIdentifier: "com.example.Notes")
        var bundleReads = 0

        let matched = target.matches(processIdentifier: 4242) {
            bundleReads += 1
            return "com.example.Notes"
        }
        assertTrue(matched, "same PID must match")
        assertEqual(bundleReads, 0, "matching PID must not invoke the bundleIdentifier reader")

        let mismatched = target.matches(processIdentifier: 9999) {
            bundleReads += 1
            return "com.example.Notes"
        }
        assertFalse(mismatched, "different PID must not match")
        assertEqual(bundleReads, 0, "mismatching PID must not invoke the bundleIdentifier reader")
    }

    runSuite("A bundle-ID-only paste target falls back to reading bundleIdentifier") {
        let target = DictationPasteTarget(processIdentifier: nil, bundleIdentifier: "com.example.Notes")
        var bundleReads = 0

        let matched = target.matches(processIdentifier: 4242) {
            bundleReads += 1
            return "com.example.Notes"
        }
        assertTrue(matched, "missing target PID must fall back to bundleIdentifier comparison")
        assertEqual(bundleReads, 1, "bundle-ID-only target reads bundleIdentifier once")

        let mismatched = target.matches(processIdentifier: 4242) {
            bundleReads += 1
            return "com.example.Other"
        }
        assertFalse(mismatched, "different bundleIdentifier must not match")
        assertEqual(bundleReads, 2)
    }
}
