// swift-tools-version: 6.2
// BellaVox: zero package dependencies by policy. See docs/implementation-plan.md §6.
// Scripts/check-deps.sh fails the build record if `dependencies:` is ever non-empty.

import PackageDescription

// Swift 6 language mode (complete strict concurrency) is the default for tools 6.x.
let strict: [SwiftSetting] = []

let package = Package(
    name: "BellaVox",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "BellaVox", targets: ["LocalVoice"]),
        .executable(name: "LocalVoice", targets: ["LocalVoice"]),
        .executable(name: "lvtool", targets: ["lvtool"]),
    ],
    dependencies: [],
    targets: [
        // Contract (lead-owned, frozen at M0)
        .target(name: "LVCore", swiftSettings: strict),
        .target(name: "LVTestSupport", dependencies: ["LVCore"], swiftSettings: strict),

        // Agent A: foundation and release
        .target(name: "LVModelAssets", dependencies: ["LVCore"], swiftSettings: strict),
        .target(name: "LVStorage", dependencies: ["LVCore", "LVMeetings"], swiftSettings: strict),

        // Agent B: inference
        .target(name: "LVDSP", dependencies: ["LVCore"], swiftSettings: strict),
        .target(name: "LVInference", dependencies: ["LVCore"], swiftSettings: strict),
        .target(name: "LVParakeet", dependencies: ["LVCore", "LVDSP", "LVText"], swiftSettings: strict),
        .target(name: "LVDiarization", dependencies: ["LVCore", "LVDSP"], swiftSettings: strict),

        // Agent C: system I/O
        .target(name: "LVCapture", dependencies: ["LVCore", "LVDSP"], swiftSettings: strict),
        .target(name: "LVInput", dependencies: ["LVCore"], swiftSettings: strict),
        .target(name: "LVDelivery", dependencies: ["LVCore"], swiftSettings: strict),

        // Agent D: product
        .target(name: "LVText", dependencies: ["LVCore"], swiftSettings: strict),
        .target(name: "LVCleanup", dependencies: ["LVCore", "LVText"], swiftSettings: strict),
        .target(name: "LVDictation", dependencies: ["LVCore", "LVText", "LVDSP"], swiftSettings: strict),
        .target(name: "LVMeetings", dependencies: ["LVCore", "LVText", "LVDSP", "LVDiarization"], swiftSettings: strict),
        .target(name: "LVBrandAssets", resources: [.copy("Artwork")], swiftSettings: strict),
        // Pure overlay geometry/hover policy (meeting capsule), testable without AppKit.
        .target(name: "LVOverlay", swiftSettings: strict),
        .target(name: "LVAppUI", dependencies: ["LVCore"], swiftSettings: strict),
        .executableTarget(
            name: "LocalVoice",
            dependencies: [
                "LVCore", "LVModelAssets", "LVStorage", "LVDSP", "LVInference", "LVParakeet",
                "LVDiarization", "LVCapture", "LVInput", "LVDelivery", "LVText", "LVCleanup",
                "LVDictation", "LVMeetings", "LVBrandAssets", "LVOverlay", "LVAppUI",
            ],
            swiftSettings: strict
        ),

        // Verification CLI (also shipped in the .app)
        .executableTarget(
            name: "lvtool",
            dependencies: [
                "LVCore", "LVModelAssets", "LVDSP", "LVInference", "LVParakeet", "LVDiarization",
                "LVText", "LVCapture", "LVStorage", "LVMeetings",
            ],
            swiftSettings: strict
        ),

        // Tests (Swift Testing). Integration suites self-skip unless LV_MODELS_DIR is set.
        .testTarget(name: "LVCoreTests", dependencies: ["LVCore"]),
        .testTarget(name: "LVModelAssetsTests", dependencies: ["LVModelAssets", "LVTestSupport", "LVCore"]),
        .testTarget(name: "LVStorageTests", dependencies: ["LVStorage", "LVTestSupport", "LVCore"]),
        .testTarget(name: "LVDSPTests", dependencies: ["LVDSP", "LVCore"]),
        .testTarget(name: "LVInferenceTests", dependencies: ["LVInference", "LVTestSupport", "LVCore"]),
        .testTarget(name: "LVParakeetTests", dependencies: ["LVParakeet", "LVModelAssets", "LVTestSupport", "LVCore", "LVMeetings", "LVStorage"]),
        .testTarget(name: "LVDiarizationTests", dependencies: ["LVDiarization", "LVModelAssets", "LVTestSupport", "LVCore", "LVDSP"]),
        .testTarget(name: "LVCaptureTests", dependencies: ["LVCapture", "LVStorage", "LVTestSupport", "LVCore"]),
        .testTarget(name: "LVInputTests", dependencies: ["LVInput", "LVTestSupport", "LVCore"]),
        .testTarget(name: "LVDeliveryTests", dependencies: ["LVDelivery", "LVTestSupport", "LVCore"]),
        .testTarget(name: "LVTextTests", dependencies: ["LVText", "LVCore"]),
        .testTarget(name: "LVCleanupTests", dependencies: ["LVCleanup", "LVTestSupport", "LVCore"]),
        .testTarget(name: "LVDictationTests", dependencies: ["LVDictation", "LVTestSupport", "LVCore"]),
        .testTarget(name: "LVOverlayTests", dependencies: ["LVOverlay"]),
        .testTarget(name: "LVAppUITests", dependencies: ["LVAppUI", "LVCore"]),
        // Opt-in end-to-end reproduction harness (LV_REPRO=1 + LV_MODELS_DIR); skips otherwise.
        .testTarget(
            name: "LVPipelineReproTests",
            dependencies: ["LVMeetings", "LVStorage", "LVInference", "LVParakeet", "LVDiarization", "LVModelAssets", "LVTestSupport", "LVCore"]
        ),
        .testTarget(name: "LVMeetingsTests", dependencies: ["LVMeetings", "LVDSP", "LVTestSupport", "LVCore"]),
    ]
)
