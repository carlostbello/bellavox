# Plan input (Fable): implementation and release shape

Scope of this input: package layout, bundle/signing, protocol boundaries, file ownership, milestones, runner commands. Nothing here was built or run; model facts come from public Hugging Face metadata read on 2026-11-20 (no weights downloaded).

## 1. Position in one paragraph

One SwiftPM package, **zero package dependencies**, Swift 6 language mode, `platforms: [.macOS(.v26)]`, arm64 only. Inference is a first-party, model-specific Swift adapter over **Core ML** using precompiled `.mlmodelc` exports of Parakeet TDT 0.6B v2 (ASR) and Streaming Sortformer 4spk v2 (diarization). Swift owns the TDT greedy decode loop, chunk stitching, the Sortformer mel frontend (Accelerate) and streaming-state logic, and turn/word alignment. No Xcode project: `swift build` produces one statically linked Mach-O and a ~60-line script assembles and signs the `.app`. `transcribe.cpp`+`ggml` stays a documented fallback behind the same two protocols and is not started unless a gate in §8 fails.

## 2. Model assets the adapters are written against

Pin by HF revision **and** per-file SHA-256. The manifest lists every file inside each `.mlmodelc` (not only weights); the largest are shown here.

| Role | Repo @ revision | Artifact | Bytes | SHA-256 |
| --- | --- | --- | --- | --- |
| ASR mel | `FluidInference/parakeet-tdt-0.6b-v2-coreml` @ `ee09c569` | `Preprocessor.mlmodelc/weights/weight.bin` | 298,880 | `a5f7df6c7f47147ae9486fe18cc7792f9a44d093ec3c6a11e91ef2dc363c48dc` |
| ASR encoder | same | `Encoder.mlmodelc/weights/weight.bin` | 445,187,200 | `4adc7ad44f9d05e1bffeb2b06d3bb02861a5c7602dff63a6b494aed3bf8a6c3e` |
| ASR prediction net | same | `Decoder.mlmodelc/weights/weight.bin` | 14,429,952 | `27d26890221d82322c1092fd99d7b40578e435d5cf4b83c887c42603caf97aba` |
| ASR joint | same | `JointDecision.mlmodelc/weights/weight.bin` | 3,453,388 | `ca22a65903a05e64137677da608077578a8606090a598abf4875fa6199aaa19d` |
| ASR vocab | same | `parakeet_vocab.json` (18,762 B, not LFS) | — | hash on the build host at import |
| Diarizer | `FluidInference/diar-streaming-sortformer-coreml` @ `ae9a27ab` | `SortformerNvidiaHigh_v2.mlmodelc/model1/weights/1-weight.bin` | 243,205,696 | `cfeca8b4be542869c8b66ed0122f66dd3a2069d9f0b8626577bfcfdf678762c0` |
| Diarizer | same | `SortformerNvidiaHigh_v2.mlmodelc/model0/weights/0-weight.bin` | 8,948,544 | `ad40d62ccd7a0943d2cd9cc8eeee7f27116e58cf6532ab43196b34142fc86583` |

Shapes read from each `metadata.json` (these drive the adapter code):

- **Preprocessor:** `audio_signal [1, 1…240000]` Float32 (flexible, max 15 s @ 16 kHz), `audio_length [1]` → `mel [1,128,T]`, `mel_length`.
- **Encoder:** `mel [1,128,1501]` **fixed** → `encoder [1,1024,188]` (80 ms frames), `encoder_length`. Every call is a padded 15 s window; longer audio is stitched in Swift.
- **Decoder:** `targets [1,1]`, `h_in/c_in [2,1,640]` → `decoder [1,640,1]`, `h_out/c_out`. LSTM state is carried by Swift.
- **JointDecision:** `encoder_step [1,1024,1]`, `decoder_step [1,640,1]` → `token_id`, `token_prob`, `duration` (argmax is inside the model; Swift does no logits math).
- **SortformerNvidiaHigh_v2:** `chunk [1,3048,128]` mel (30.48 s), `spkcache [1,188,512]`, `fifo [1,40,512]` + lengths → `speaker_preds_out [1,609,4]`, `chunk_pre_encoder_embs_out [1,381,512]`. Mel features and speaker-cache/FIFO updates are **not** in the model; Swift owns them.
- All are ML Program spec 7–8 (macOS 13/14+), mixed Float16/Float32. No generated Swift classes: load with `MLModel(contentsOf:configuration:)` and `MLMultiArray`, so no `coremlc` build step.

Licenses seen: `nvidia/parakeet-tdt-0.6b-v2` CC-BY-4.0; its Core ML export CC-BY-4.0; `nvidia/diar_streaming_sortformer_4spk-v2` CC-BY-4.0; `…-v2.1` is **NVIDIA Open Model License**. The Sortformer Core ML repo is tagged CC-BY-4.0 but names v2.1 as base model, so use only the `*_v2` artifacts (distinct weight hash from the v2.1 files) until v2.1 is reviewed. FluidAudio and the `mobius` conversion scripts are Apache-2.0: study, cite, implement independently.

Why v2 rather than v3 for the first build: scope is English, the I/O contract is identical (same shapes, v3 only changes vocab 1,024 → 8,192 and the Preprocessor to a fixed 240,000 samples), so v3 is a manifest swap later.

## 3. Package layout

```
Package.swift                 # tools 6.2, no dependencies, swiftLanguageModes [.v6]
Sources/
  LVCore/          LVText/        LVModelAssets/   LVStorage/
  LVDSP/           LVInference/   LVParakeet/      LVDiarization/
  LVCapture/       LVInput/       LVDelivery/      LVCleanup/
  LVDictation/     LVMeetings/    LVTestSupport/
  LocalVoice/      # executable: SwiftUI/AppKit app, composition root
  lvtool/          # executable: headless verification CLI, never shipped in the .app
Tests/<Target>Tests/           # Swift Testing (`import Testing`), ships with the toolchain
Support/  Info.plist.in  LocalVoice.entitlements  AppIcon.icns  ModelManifest.json  ThirdPartyNotices.txt
Scripts/  make-app.sh  sign-app.sh  check-linkage.sh  check-no-network.sh  build-record.sh
Fixtures/ FIXTURES.md (provenance, licenses, SHA-256); small audio only, large fixtures provisioned like models
```

| Target | Imports beyond Foundation | Responsibility | Test tier |
| --- | --- | --- | --- |
| `LVCore` | Synchronization | Value types (`JobID`, `HostTime`, `PCMChunk`, `AudioSpan`, `TimedWord`, `SpeakerTurn`), all protocols in §5, typed errors | 0 |
| `LVText` | — | Deterministic rules, dictionary, cleanup-output validator, word/segment grouping | 0 |
| `LVModelAssets` | CryptoKit | Signed-in manifest, locate + verify every file, typed failures (missing / wrong hash / unexpected file) | 0 |
| `LVStorage` | — | Application Support layout, versioned JSON, atomic publish, retention, history | 0 (temp dir) |
| `LVDSP` | Accelerate | Log-mel frontend for Sortformer, RMS/silence gate, pause finder | 0 (golden vectors) |
| `LVInference` | — | Scheduler actor on a dedicated serial executor, priority, bounded queue, cancellation | 0 (fake engines) |
| `LVParakeet` | CoreML | `TDTDecoder` (pure, against a stepping protocol), window stitcher, tokenizer, `ParakeetCoreMLEngine` | 0 for decode/stitch; 1 for Core ML |
| `LVDiarization` | CoreML | Sortformer state machine (pure), probability → turns, `SortformerCoreMLDiarizer`, word↔turn aligner | 0 for state/align; 1 for Core ML |
| `LVCapture` | AVFAudio, CoreAudio | Mic (`AVAudioEngine`), system audio (Core Audio process tap), SPSC ring, mute excision, track writer | 0 for ring/mute/timeline; 3 for devices |
| `LVInput` | CoreGraphics, ApplicationServices | Event tap; hotkey state machine is pure and takes synthetic events | 0 for state machine; 2 for tap |
| `LVDelivery` | AppKit, ApplicationServices | Target identity, clipboard handshake, guarded Cmd-V, recovery | 0 with fake pasteboard; 2 for real |
| `LVCleanup` | FoundationModels | Availability gate, bounded session call, fallback | 0 with fake model; 3 for real |
| `LVDictation` | — | Dictation coordinator state machine over protocols | 0 |
| `LVMeetings` | — | Meeting session, finalize pipeline, edit overlay, export (Markdown/SRT/JSON) | 0 |
| `LocalVoice` | SwiftUI, AppKit | Menu bar item, HUD panel, settings, onboarding, meeting editor, wiring | 2 |

Tiers: **0** = `swift test` with no mic, no TCC, no models (any arm64 macOS runner or VM). **1** = real Core ML with provisioned weights. **2** = GUI session with TCC grants. **3** = bare-metal hardware (ANE/GPU timing, real devices, Apple Intelligence).

Layering rule (enforced by target dependencies): everything depends on `LVCore`; `LVDictation`/`LVMeetings` depend only on `LVCore`, `LVText`; only `LocalVoice` and `lvtool` import concrete adapters. No `Bundle.module` and no SwiftPM `resources:` anywhere (see §6).

## 4. Design decisions that shape the code

- **Blocking Core ML calls have one owner.** Engines are deliberately *not* `Sendable`; the scheduler constructs them through a `Sendable` factory and confines them to its own serial executor (a dedicated thread, not the cooperative pool). "Two sessions on one model" becomes a compile error, not a convention.
- **Dictation is batch-on-release for M1.** Typical clips fit one 15 s window; no streaming decoder is needed to hit latency. Live partials are a later re-transcribe-the-tail feature, not a second model.
- **Long audio:** cut at the quietest point in the last 3 s of each 15 s window (`LVDSP` pause finder); if none, overlap 2 s and merge tokens at the overlap midpoint by timestamp. Timestamps = encoder frame × 80 ms + window offset, asserted monotonic.
- **Compute units are per sub-model and measured, not assumed:** Encoder `.cpuAndNeuralEngine` vs `.cpuAndGPU` decided on bare metal; Decoder/Joint `.cpuOnly` (per-token calls, dispatch overhead dominates). The accepted configuration is recorded in the manifest.
- **Cold start is a product state.** First load on a device triggers Core ML specialization; show "Preparing model" in the HUD, prewarm after launch, never paste late results from a job the user abandoned.
- **Mute is excision in the capture layer.** `setMuted` takes the event timestamp, the capture layer drops those samples and records a `MuteRange`; consumers (ASR, retained clip, HUD level meter) only ever see post-excision audio.
- **System audio via Core Audio process tap** (`CATapDescription` + private aggregate device, `NSAudioCaptureUsageDescription`), not ScreenCaptureKit: audio-only consent, no Screen Recording grant. ScreenCaptureKit is the fallback only if the tap fails acceptance.
- **One TCC ask for input and output:** an active `CGEventTap` (needed to swallow Space during hands-free mute and for modifier-only push-to-talk) and posting Cmd-V both ride on Accessibility. Do not also ask for Input Monitoring.
- **Not sandboxed, hardened runtime on.** Event taps and cross-app paste are incompatible with App Sandbox. "Nothing leaves the machine" is enforced by code review plus `check-no-network.sh` and an offline run, not by entitlement.
- **Diarize each track independently**; speakers are namespaced per track and shown as `Speaker N` with a mic/system source badge. Track is an attribute, never the label. `DiarizationResult.saturated` surfaces the 4-speaker ceiling instead of hiding it.
- **Storage is plain versioned JSON + CAF files**, no SwiftData/SQLite. Derived model output and user edits are separate files joined by stable segment IDs.
- **Weights live outside the bundle**: `/Library/Application Support/LocalVoice/Models/<id>/` (managed) then `~/Library/Application Support/LocalVoice/Models/<id>/` (explicit "Import model folder…"). The signed app carries `ModelManifest.json`; nothing loads until every listed file matches and no unlisted file exists.

## 5. Protocol boundaries (all in `LVCore`, frozen at M0)

```swift
public struct JobID: Hashable, Sendable { public let raw: UUID }
public struct HostTime: Comparable, Sendable { public let nanos: UInt64 }      // mach_absolute_time domain
public enum CaptureSourceID: String, Sendable, Codable { case microphone, systemAudio }
public struct PCMChunk: Sendable { public let samples: [Float]; public let start: HostTime }  // 16 kHz mono
public struct AudioSpan: Sendable { public let samples: [Float]; public let start: HostTime; public let gaps: [TimelineGap] }
public struct TimelineGap: Sendable, Codable { public let start, end: HostTime; public let reason: GapReason }

// Capture
public enum CaptureEvent: Sendable {
    case audio(PCMChunk), gap(TimelineGap), deviceChanged(String), failed(CaptureError)
}
public protocol AudioCaptureSource: Sendable {
    var id: CaptureSourceID { get }
    func start(_ config: CaptureConfig) async throws -> AsyncStream<CaptureEvent>
    func stop() async
}
public protocol DictationRecording: Sendable {
    func prewarm() async throws                                    // keeps pre-roll ring alive
    func begin(_ job: JobID, pressedAt: HostTime) async throws
    func setMuted(_ muted: Bool, at: HostTime, job: JobID) async
    func finish(_ job: JobID, releasedAt: HostTime) async throws -> AudioSpan   // post-excision
    func cancel(_ job: JobID) async                                // discards audio
    var levels: AsyncStream<Float> { get }                         // post-excision RMS for the HUD
}

// Engines: NOT Sendable; created and used only on the scheduler's executor.
public protocol ASREngine: AnyObject {
    var descriptor: ModelDescriptor { get }
    func load() throws
    func unload()
    func transcribe(_ audio: AudioSpan, options: ASROptions,
                    isCancelled: () -> Bool) throws -> ASRResult
}
public protocol Diarizer: AnyObject {
    var descriptor: ModelDescriptor { get }
    var maxSpeakers: Int? { get }
    func load() throws
    func unload()
    func diarize(_ audio: AudioSpan, options: DiarizationOptions,
                 progress: (Double) -> Void, isCancelled: () -> Bool) throws -> DiarizationResult
}
public protocol EngineFactory: Sendable {
    func makeASR() throws -> any ASREngine
    func makeDiarizer() throws -> any Diarizer
}
public struct ASRResult: Sendable {
    public let text: String; public let words: [TimedWord]; public let meanConfidence: Float
}
public struct DiarizationResult: Sendable {
    public let turns: [SpeakerTurn]; public let speakerCount: Int; public let saturated: Bool
}

// Scheduler
public enum InferencePriority: Int, Sendable, Comparable { case meeting = 0, dictation = 1 }
public protocol InferenceScheduling: Sendable {
    func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority,
                    options: ASROptions) async throws -> ASRResult         // CancellationError on cancel
    func diarize(_ audio: AudioSpan, job: JobID, options: DiarizationOptions,
                 progress: @Sendable (Double) -> Void) async throws -> DiarizationResult
    func cancel(_ job: JobID) async
    func prewarm(_ kinds: Set<ModelKind>) async
    var status: AsyncStream<SchedulerStatus> { get }               // .cold, .loading, .ready, .failed(ModelError)
}

// Text
public protocol TextRuleApplying: Sendable {
    func apply(_ raw: String, context: RuleContext) -> String      // pure, synchronous, total
}
public enum CleanupAvailability: Sendable { case available, disabledByUser, unavailable(reason: String) }
public enum CleanupOutcome: Sendable { case cleaned(String), unchanged(CleanupSkipReason) }
public protocol TextCleaning: Sendable {
    func availability() async -> CleanupAvailability
    func clean(_ text: String, deadline: ContinuousClock.Instant) async -> CleanupOutcome  // never throws
}

// Delivery
public struct DeliveryTarget: Sendable, Equatable {
    public let pid: pid_t; public let bundleID: String?; public let processStart: Date
    public let windowID: UInt32?; public let focusedElementToken: UInt64?
}
public enum DeliveryOutcome: Sendable {
    case pasted
    case held(DeliveryHoldReason)   // .focusChanged, .targetGone, .secureInput, .noAccessibility, .clipboardContended
    case cancelled
}
@MainActor public protocol DeliveryTargetProbing { func currentTarget() -> DeliveryTarget? }
public protocol TextDelivering: Sendable {
    func deliver(_ text: String, job: JobID, to target: DeliveryTarget) async -> DeliveryOutcome
    func copyForRecovery(_ text: String) async                     // explicit user action only
}

// Storage
public protocol HistoryStoring: Sendable {
    func append(_ entry: DictationEntry) async throws
    func last() async throws -> DictationEntry?
    func recent(limit: Int) async throws -> [DictationEntry]
    func delete(_ id: UUID) async throws
    func purge(olderThan: Date) async throws
}
public protocol MeetingStoring: Sendable {
    func create(_ header: MeetingHeader) async throws -> MeetingID
    func trackWriter(_ id: MeetingID, source: CaptureSourceID) async throws -> any TrackWriting
    func publishDerived(_ transcript: DerivedTranscript, for id: MeetingID) async throws   // temp + rename
    func loadDocument(_ id: MeetingID) async throws -> MeetingDocument     // derived ⊕ edits
    func saveEdits(_ edits: MeetingEdits, for id: MeetingID) async throws
    func delete(_ id: MeetingID) async throws
}
public protocol TrackWriting: Sendable {
    func append(_ chunk: PCMChunk) async throws
    func mark(_ gap: TimelineGap) async throws
    func close() async throws -> TrackSummary
}
```

Invariants each implementation is tested against:

1. **Job identity.** `DictationCoordinator` holds `currentJob`; any result whose `JobID` differs is dropped before rules, cleanup, or delivery. Cancel sets a tombstone before awaiting anything.
2. **Delivery guard order.** Re-probe target → `IsSecureEventInputEnabled()` false → write pasteboard with a private marker type and `org.nspasteboard.TransientType`, remember `changeCount` → post Cmd-V → wait → restore previous items **only if** `changeCount` is still ours. Any failed check returns `.held`; text stays available to Paste Last. Never post Return.
3. **Scheduler fairness.** Meeting work is submitted as ≤ 30.48 s units and checks `isCancelled` between windows and decode steps, so a dictation job waits at most one unit.
4. **Storage.** `publishDerived` never touches `tracks/` or `edits.json`; a cancelled finalize leaves the previous `derived/` intact.

Meeting directory: `Meetings/<id>/meeting.json` (schema version, timeline origin, gaps), `tracks/{mic,system}.caf` (16 kHz mono Int16 LPCM), `derived/<runID>/transcript.json`, `current` (name of the published run, replaced atomically), `edits.json` (text overrides, speaker names, merges, reassignments keyed by segment/speaker ID). Reprocessing re-anchors edits by time overlap and flags orphans instead of discarding them.

## 6. Bundle, Info.plist, entitlements, signing

**No `.xcodeproj`.** `swift build -c release --arch arm64` emits `.build/arm64-apple-macosx/release/LocalVoice`, with all library targets statically linked in. `Scripts/make-app.sh` creates `build/LocalVoice.app/Contents/{MacOS,Resources}`, copies the binary, stamps `Info.plist.in` (`@VERSION@`, `@BUILD@`, `@GIT_SHA@`), and copies `AppIcon.icns`, `ModelManifest.json`, `ThirdPartyNotices.txt`.

Constraints this imposes, accepted on purpose:

- No SwiftPM `resources:`: the generated `Bundle.module` accessor looks for `<Pkg>_<Target>.bundle` beside `Bundle.main.bundleURL`, i.e. the `.app` root, which breaks the code seal. Resources are read with `Bundle.main.url(forResource:)` behind a small `AppResources` type; tests inject URLs.
- No asset catalogs or Icon Composer files (need `actool`): SF Symbols, code-defined colors, one committed `.icns` built once with `iconutil`.
- No XCUITest. GUI checks are a scripted checklist plus a verification-only audio injection flag (§8).

The only reasons to add a minimal Xcode project later: Mac App Store, asset catalogs/layered icon, or XCUITest. None is in the first build.

`Info.plist` keys:

| Key | Value |
| --- | --- |
| `CFBundleIdentifier` / `CFBundleExecutable` / `CFBundlePackageType` | `<org>.localvoice` / `LocalVoice` / `APPL` |
| `CFBundleShortVersionString`, `CFBundleVersion`, `LVGitCommit` | stamped by script |
| `LSMinimumSystemVersion` | `26.0` |
| `LSArchitecturePriority` | `[arm64]` |
| `LSUIElement` | `true` (menu bar app; switch to `.regular` while the meeting editor is open) |
| `NSPrincipalClass`, `NSHighResolutionCapable`, `CFBundleIconFile` | `NSApplication`, `true`, `AppIcon` |
| `NSSupportsSuddenTermination`, `NSSupportsAutomaticTermination` | `false`, `false` (a recording must not be killed silently) |
| `NSMicrophoneUsageDescription` | "Local Voice records your microphone to transcribe dictation and meetings on this Mac. Audio is not sent anywhere." |
| `NSAudioCaptureUsageDescription` | "Local Voice records system audio during a meeting you start, to transcribe other participants on this Mac." |

Deliberately absent: `NSSpeechRecognitionUsageDescription`, `NSAppleEventsUsageDescription`, `NSScreenCaptureUsageDescription`, any ATS exception, URL schemes, login items. Accessibility has no usage string; onboarding explains it and calls `AXIsProcessTrustedWithOptions`.

`LocalVoice.entitlements` has exactly one key: `com.apple.security.device.audio-input = true`. No sandbox, no JIT, no `disable-library-validation`, no `allow-dyld-environment-variables`, no `get-task-allow` in the candidate.

**Signing for isolated verification: a stable self-signed identity, not ad-hoc.** Ad-hoc signatures change the designated requirement on every rebuild, which silently drops Accessibility and Microphone grants and makes paste/hotkey checks flaky. Create one code-signing certificate ("Local Voice Verification") in a dedicated keychain on the runner and reuse it. Developer ID + notarization is a separate, explicitly approved step for pilot distribution: notarization uploads the app to Apple (code only; weights are not in the bundle).

## 7. Commands for an approved Apple Silicon runner

Not run anywhere yet. Requires Xcode 26.x toolchain selected; no project files are opened.

```sh
# 0. Record environment
sw_vers; uname -m; swift --version; git rev-parse HEAD

# 1. Dependency gate: must print an empty dependency list
swift package show-dependencies --format json

# 2. Tier 0: hardware-free
swift build -c debug --arch arm64 -Xswiftc -warnings-as-errors
swift test --parallel

# 3. Tier 1: real models, networking disabled on the runner
export LV_MODELS_DIR="/Library/Application Support/LocalVoice/Models"
swift run -c release lvtool assets verify --manifest Support/ModelManifest.json
swift run -c release lvtool transcribe Fixtures/asr/en-clean-01.wav --json --expect Fixtures/asr/en-clean-01.txt
swift run -c release lvtool transcribe Fixtures/asr/silence-5s.wav --expect-rejected
swift run -c release lvtool transcribe Fixtures/asr/en-long-70s.wav --json --assert-monotonic
swift run -c release lvtool diarize Fixtures/meeting/ami-excerpt.wav --rttm-out /tmp/out.rttm \
    --score Fixtures/meeting/ami-excerpt.rttm
swift run -c release lvtool bench --cold --warm --compute-units cpuOnly,cpuAndGPU,cpuAndNeuralEngine
LV_MODELS_DIR=/nonexistent swift run -c release lvtool transcribe Fixtures/asr/en-clean-01.wav   # exit 3, "model missing"
swift test --filter Integration          # suites enabled only when LV_MODELS_DIR is set

# 4. Candidate bundle
swift build -c release --arch arm64 --product LocalVoice -Xswiftc -warnings-as-errors
Scripts/make-app.sh release
codesign --force --options runtime --timestamp=none \
    --entitlements Support/LocalVoice.entitlements \
    --sign "Local Voice Verification" build/LocalVoice.app

# 5. Inspect what was built
codesign --verify --strict --deep --verbose=2 build/LocalVoice.app
codesign -d --entitlements - --verbose=4 build/LocalVoice.app
lipo -archs build/LocalVoice.app/Contents/MacOS/LocalVoice            # arm64 only
Scripts/check-linkage.sh build/LocalVoice.app     # otool -L: only /System/Library and /usr/lib, no @rpath
Scripts/check-no-network.sh build/LocalVoice.app  # nm -u: no NSURLSession, nw_*, CFSocket*, getaddrinfo
find build/LocalVoice.app -type f | sort           # exactly: binary, Info.plist, icns, manifest, notices, CodeResources
Scripts/build-record.sh > build/BUILD-RECORD.json  # SHA, toolchain, OS, hardware, binary + model hashes
```

`lvtool` exit codes are part of the contract (0 pass, 2 assertion failed, 3 model missing, 4 hash mismatch, 5 unexpected file, 6 model unavailable on this hardware) so "missing, wrong and unavailable models fail clearly" is a scripted check. Transfer the app to the clean VM with `ditto -c -k --keepParent`; do not strip quarantine as a workaround.

## 8. Milestones

Each ends with evidence, not a demo. Gate failures trigger the stated fallback instead of schedule slip.

**M0 — Contract and skeleton.** `Package.swift`, `LVCore` protocols, `LVTestSupport` fakes (scripted ASR, fake pasteboard, synthetic capture source, manual clock), bundle/sign/inspect scripts, manifest schema, `lvtool assets verify`. Exit: steps 1, 2, 4, 5 pass with an app that only shows a menu bar item. `LVCore` is frozen after this.

**M1a — Real ASR headless.** `ParakeetCoreMLEngine` + `TDTDecoder` + stitcher + silence gate, driven by `lvtool`. Exit: fixture transcript within the agreed WER bound, silence rejected, monotonic timestamps on the 70 s fixture, cold/warm numbers recorded per compute unit, offline.
*Gate A:* if the export cannot hit the accuracy/timestamp bar after one week of adapter work, first try in-house conversion of the NVIDIA checkpoint; only then open the trimmed `transcribe.cpp` fallback behind `ASREngine`.

**M1b — Smallest vertical slice.** Hold hotkey → pre-rolled mic PCM → scheduler → Parakeet → deterministic rules → guarded paste. Includes onboarding for Microphone + Accessibility, non-activating HUD, cancel (Esc), Paste Last, model-missing state. Exit: checklist in a non-sensitive app covering cancel, focus change mid-inference, rapid repeat, clipboard changed mid-delivery, secure-input field, permission denied/revoked.

**M1c — Dictation complete.** Hands-free toggle, Hold Space mute with excision, editable dictionary, bounded history with retention and delete. Exit: unit test proving muted samples are absent from the `AudioSpan` handed to ASR and from the retained clip; verification build flag `--inject-audio <wav>` drives the same path on a VM with no microphone.

**M2a — Meeting capture.** Start/stop, mic + system tap into two CAF tracks on one host-time timeline, gap marking on device change/sleep, crash-recoverable manifest. Exit: synthetic gap fixture reproduces correct offsets; tracks survive `kill -9` mid-recording.

**M2b — Real diarizer headless.** Accelerate mel frontend, Sortformer speaker-cache/FIFO state machine, probability → turns, `lvtool diarize` scored against the fixture RTTM. Exit: mel and state updates match golden vectors produced from the reference implementation in the approved build environment; DER on the licensed excerpt within the agreed bound.
*Gate B:* if DER or the 4-speaker ceiling fails the fixture, switch to pyannote community-1 (`Segmentation`/`FBank`/`Embedding`/`PldaRho` in `FluidInference/speaker-diarization-coreml` @ `7eab74f3`, CC-BY-4.0 scope with published `provenance.json`) with clustering in Swift behind the same `Diarizer` protocol. Speaker attribution is never reduced to track labels.

**M2c — Finalize pipeline.** Pause-aware ASR per track at meeting priority, diarization per track, word↔turn alignment with `unknown`/`overlap`, merged timeline, atomic publish. Exit: dictation during finalize stays within its latency bound; cancel leaves raw tracks and previous output intact.

**M2d — Editor and export.** Edit text, rename/merge speakers, reassign a segment, per-segment playback, export Markdown/SRT/JSON, reprocess with edit re-anchoring. Exit: edits persist across relaunch and reprocess.

**M3 — Apple Intelligence cleanup.** `FoundationModelsCleaner`: gate on `SystemLanguageModel.default.availability`, fresh session per request, hard deadline raced against the call, input cap, validator in `LVText` (non-empty, length ratio bounds, digits and dictionary terms preserved, no preamble). Exit: available, unavailable, user-disabled, timeout, guardrail error, and invalid-output paths all deliver the deterministic text.

**M4 — Candidate hardening.** Clean managed-style machine run with networking off, permission matrix, notices audit, `BUILD-RECORD.json`, independent deep review of the exact SHA, fixes, re-review.

## 9. File ownership for four parallel agents

`LVCore` and `Package.swift` have a single owner; everyone else proposes changes to them rather than editing.

| Agent | Owns (write) | Delivers |
| --- | --- | --- |
| **A — Foundation and release** | `Package.swift`, `Sources/{LVCore,LVModelAssets,LVStorage,LVTestSupport,lvtool}`, matching `Tests/`, `Support/`, `Scripts/`, `Fixtures/FIXTURES.md` | M0, manifest verification, storage, bundle/sign/inspect scripts, `lvtool` commands, build record |
| **B — Inference** | `Sources/{LVDSP,LVInference,LVParakeet,LVDiarization}`, matching `Tests/`, `Fixtures/golden/` | Scheduler, TDT decode and stitching, mel frontend, Sortformer state, aligner (M1a, M2b) |
| **C — System I/O** | `Sources/{LVCapture,LVInput,LVDelivery}`, matching `Tests/` | Mic and system capture, ring buffer, mute excision, track writer, event tap, guarded paste (M1b, M1c, M2a) |
| **D — Product** | `Sources/{LVText,LVCleanup,LVDictation,LVMeetings,LocalVoice}`, matching `Tests/` | Coordinators, rules and dictionary, cleanup, HUD, settings, onboarding, meeting editor, export (M1b–M3) |

D builds against `LVTestSupport` fakes from day one, so the app flow is testable before B and C land real implementations. B exposes work through `lvtool` (owned by A) by adding one subcommand file each under `Sources/lvtool/Commands/` named for its target; that directory is the only shared write surface and is append-only per file.

## 10. Disagreements / risks

- **Third-party conversion provenance.** The Core ML exports are community conversions, not NVIDIA releases. The v3 card says CC-BY-4.0 in metadata and "Apache 2.0" in its body; the Sortformer repo is tagged CC-BY-4.0 but cites a v2.1 base under NVIDIA Open Model License. Treat the pinned export as an M1 accelerator; for the candidate either get it approved as-is or reproduce the conversion from the NVIDIA checkpoints on the approved build environment and compare outputs.
- **Sortformer is the largest first-party port.** The mel frontend parameters and the speaker-cache compression must match the reference exactly, and I have not verified the frontend configuration from the checkpoint. Budget for golden-vector work before any DER number is trusted. It is also capped at four speakers per track.
- **I disagree with treating a VM as sufficient for acceptance.** Apple Silicon macOS guests are not expected to expose the Neural Engine or Apple Intelligence, so a VM can prove correctness, offline behaviour and permissions, but not latency, cold-start specialization time, or the "available" cleanup path. A bare-metal approved runner is needed for Tier 3, or those rows must be reported as verification gaps.
- **I disagree with ScreenCaptureKit as the default** for system audio (the brief lists it first). The Core Audio tap asks for less and avoids the Screen Recording grant; it is newer and less battle-tested, so M2a carries a fallback decision.
- **Fixed 15 s encoder window.** Stitching is first-party logic where word drops or duplicates at seams will hide. It needs a dedicated seam fixture, and it makes the architecture doc's "streaming path" candidate a non-goal for the first build.
- **No Xcode project has real costs:** no asset catalogs, no XCUITest, hand-maintained `Info.plist`. GUI acceptance therefore stays partly manual.
- **Echo without headphones.** System audio leaking into the mic will produce duplicated text across tracks. Advanced echo cancellation is out of scope, so M2c needs at least a text-level cross-track duplicate suppressor, and the limitation must be stated.
- **Clipboard-based paste is inherently racy.** The handshake narrows the window but cannot close it; when in doubt the outcome is `.held`, which will sometimes annoy users in exchange for never pasting into the wrong place.
- **Unsandboxed app with Accessibility** is a large trust grant on a managed Mac. It is unavoidable for this product shape and should be called out in the deployment review, not discovered there.
