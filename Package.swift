// swift-tools-version: 5.9
import PackageDescription
import Foundation

// TranscriptedCore plus the Writing targets and their kept tests. Test targets
// link the prebuilt deps-libs/deps-modules/deps-frameworks from the repo root.
let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path

let coreTestUnsafeSwiftFlags: [String] = [
    "-F", "\(repoRoot)/deps-frameworks",
    "-I", "\(repoRoot)/deps-modules",
    "-I", "\(repoRoot)/deps-modules/FastClusterWrapper",
    "-I", "\(repoRoot)/deps-modules/MachTaskSelfWrapper",
    "-I", "\(repoRoot)/deps-modules/yyjson",
]

let coreTestLinkerSettings: [LinkerSetting] = [
    .unsafeFlags([
        "-F\(repoRoot)/deps-frameworks",
        "-L\(repoRoot)/deps-libs",
        "-lExternalDeps",
        "-lc++",
        "-Xlinker", "-rpath",
        "-Xlinker", "\(repoRoot)/deps-frameworks",
    ]),
    .linkedFramework("Metal"),
    .linkedFramework("MetalKit"),
    .linkedFramework("Accelerate"),
    .linkedFramework("CoreML"),
    .linkedFramework("CoreAudio"),
    .linkedFramework("IOKit"),
    .linkedFramework("AVFoundation"),
    .linkedFramework("Network"),
    .linkedFramework("ScreenCaptureKit"),
]

func coreTestTarget(_ name: String, _ path: String) -> Target {
    .testTarget(
        name: name,
        dependencies: ["TranscriptedCore"],
        path: path,
        swiftSettings: [.unsafeFlags(coreTestUnsafeSwiftFlags)],
        linkerSettings: coreTestLinkerSettings
    )
}

let coreTestTargets: [Target] = [
    coreTestTarget("AudioTests", "Tests/TranscriptedCoreTests/AudioTests"),
    coreTestTarget("SpeakerTests", "Tests/TranscriptedCoreTests/SpeakerTests"),
    coreTestTarget("PipelineTests", "Tests/TranscriptedCoreTests/PipelineTests"),
    coreTestTarget("StorageTests", "Tests/TranscriptedCoreTests/StorageTests"),
]

let package = Package(
    name: "TranscriptedCore",
    platforms: [.macOS("26.0")],
    products: [
        .library(
            name: "TranscriptedCore",
            targets: ["TranscriptedCore"]
        ),
    ],
    dependencies: [],
    targets: [
        // Objective-C exception catcher for the few AVFoundation calls that
        // raise instead of returning an error (see AudioTapInstallGuard). It
        // lives inside Sources/TranscriptedCore so the deps staleness digest
        // and the CI deps cache key, which both hash that tree, cover it.
        .target(
            name: "TranscriptedObjCSupport",
            path: "Sources/TranscriptedCore/ObjCSupport"
        ),
        .target(
            name: "TranscriptedCore",
            dependencies: ["TranscriptedObjCSupport"],
            path: "Sources/TranscriptedCore",
            exclude: ["AGENTS.md", "ObjCSupport"],
            swiftSettings: [
                .unsafeFlags([
                    "-F", "\(repoRoot)/deps-frameworks",
                    "-I", "\(repoRoot)/deps-modules",
                    "-I", "\(repoRoot)/deps-modules/FastClusterWrapper",
                    "-I", "\(repoRoot)/deps-modules/MachTaskSelfWrapper",
                    "-I", "\(repoRoot)/deps-modules/yyjson",
                ]),
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-F\(repoRoot)/deps-frameworks",
                    "-L\(repoRoot)/deps-libs",
                    "-lExternalDeps",
                    "-lc++",
                    "-Xlinker", "-rpath",
                    "-Xlinker", "\(repoRoot)/deps-frameworks",
                ]),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreML"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Network"),
                .linkedFramework("ScreenCaptureKit"),
            ]
        ),
        // Writing's pure policy layer, ported from Tilde's TildeCore
        // (docs/writing-plan.md). Foundation-only and dependency-free, so it
        // takes none of the deps flags above. The app build compiles these
        // same files as its own static TranscriptedWritingCore module
        // (scripts/entrypoints/lib/swiftc-app-args.sh); this target exists so
        // the ported Tilde tests can run under `swift test`.
        .target(
            name: "TranscriptedWritingCore",
            path: "Sources/TranscriptedWriting/Core"
        ),
        // Writing's app runtime, ported from Tilde's TildeApp minus its UI and
        // lifecycle (docs/writing-plan.md, "Where the code goes"): the socket
        // server and peer auth, the llama-server host, the model manager,
        // Screen Memory, personal history, the outcome-ledger readers and the
        // keyboard installer. build.sh compiles these files straight into the
        // app module too and links Core as a module; the fast tests compile a
        // few Core files in directly, so the Core import is guarded with
        // `#if canImport(TranscriptedWritingCore)`. The app starts it through
        // WritingController in Sources/Writing/.
        .target(
            name: "TranscriptedWritingRuntime",
            dependencies: ["TranscriptedWritingCore"],
            path: "Sources/TranscriptedWriting/Runtime",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Security"),
                .linkedFramework("Vision"),
            ]
        ),
        // Tilde's TildeCoreTests (Core/) and TildeAppTests (Runtime/), ported
        // per docs/writing-port-ledger.md. Swift Testing (`import Testing`),
        // not XCTest; dependency-free like its targets, so no deps flags.
        .testTarget(
            name: "TranscriptedWritingTests",
            dependencies: [
                "TranscriptedWritingCore",
                "TranscriptedWritingRuntime",
                "TranscriptedKeyboard",
            ],
            path: "Tests/TranscriptedWritingTests"
        ),
        // Writing's IMKit keyboard, ported from Tilde's InlineGhostIME. The
        // shipped bundle is built by scripts/entrypoints/lib/bundle-input-method.sh,
        // which compiles these files together with Core into one module; this
        // target exists so the keyboard's tests can run under `swift test`.
        // Info.plist is the bundle's, stamped by that script, not a resource.
        .executableTarget(
            name: "TranscriptedKeyboard",
            dependencies: ["TranscriptedWritingCore"],
            path: "Sources/TranscriptedKeyboard",
            exclude: ["Info.plist", "AGENTS.md"],
            linkerSettings: [.linkedFramework("InputMethodKit")]
        ),
    ] + coreTestTargets
)
