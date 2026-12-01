# Implementation plan

Status: agreed plan for the first testable build, with the candidate implementation built and Tier 0 headless verification passing (Tiers 1–3 with real model weights, TCC grants and devices are still pending). It folds together three independent planning contributions, kept verbatim in [`docs/plan-inputs/`](plan-inputs/), and resolves where they disagree. See [Verification status](#8-verification-status).

| Role | Model actually used (host registry ID) | Contribution |
| --- | --- | --- |
| Implementation and release shape | Fable: `claudeAgent/claude-fable-5-2` | [fable.md](plan-inputs/fable.md) |
| Minimal / first-party inference, asset and build policy | Astra: `codex/gpt-6-astra` | [astra.md](plan-inputs/astra.md) |
| macOS correctness, privacy, test design | Neon: `antigravity/gemini-4-neon` | [neon.md](plan-inputs/neon.md) |
| Lead and implementation agents | Opus: `claudeAgent/claude-opus-5-5` | This document, code |

## 1. Decisions

1. **Inference route: first-party Swift adapters over Core ML. No package dependencies.** All three inputs reached this independently. Swift owns the TDT greedy decoder, the long-audio window stitcher, the token-to-text detokenizer, the Sortformer mel frontend, the Sortformer speaker-cache/FIFO state machine, turn extraction and word-to-speaker alignment. Core ML runs only the pinned, precompiled model graphs. `transcribe.cpp` + `ggml` remain a documented fallback behind the same protocols (Gate A/B, §7). We do not write a tensor runtime.
2. **ASR: Parakeet TDT 0.6B v2 (English), CC-BY-4.0**, the Core ML export `FluidInference/parakeet-tdt-0.6b-v2-coreml@ee09c569f73759e6d44c9bd16766f477b2b36d39`. Mel preprocessing runs in the pinned `Preprocessor` model, not in Swift. v3 is a later manifest swap.
3. **Diarizer: Streaming Sortformer 4spk, high-context export, v2 by default**, from `FluidInference/diar-streaming-sortformer-coreml@ae9a27ab45dc0aa3abede7d2d6bad2b7a69aa6d1`, file `SortformerNvidiaHigh_v2.mlmodelc`. *Resolved disagreement:* Astra selected v2.1 (upstream NVIDIA Open Model License); Fable selected v2 (upstream `nvidia/diar_streaming_sortformer_4spk-v2`, CC-BY-4.0). Both have identical I/O contracts (verified from both `metadata.json` files), so the adapter is the same. We default to v2 because its upstream license is simpler. v2.1 is an optional manifest variant that is only allowed after review of the NVIDIA Open Model License. Either way, the conversion's own license labels conflict (the HF tag says CC-BY-4.0, the embedded metadata says MIT): see §6.
4. **Speaker attribution is real diarization of each track.** Each track (mic, system) is diarized independently and turns are namespaced per track: `Speaker N` with a source badge. Track is an attribute, never the label. Four speakers per continuous stream is a documented ceiling; `saturated` is surfaced, not hidden. Gate B moves to pyannote community-1 if that fails.
5. **One SwiftPM package, Swift 6 language mode, `platforms: [.macOS(.v26)]`, arm64 only, no `.package(...)` dependencies, no Xcode project.** A script assembles and signs the `.app`.
6. **Input:** an active `CGEventTap` (`.defaultTap`) on a dedicated run-loop thread, under Accessibility. The default trigger is Right Option (modifier only): hold ≥ 250 ms for push-to-talk, a quick tap toggles hands-free mode, Esc cancels, and holding Space mutes while in hands-free mode (Space is swallowed only then, with no modifiers held and secure input off).
7. **System audio: Core Audio process tap** (`CATapDescription` + private aggregate device, `NSAudioCaptureUsageDescription`), not ScreenCaptureKit. If the tap fails, fall back to recording the mic only, with clear status.
8. **Mute is excision in the capture layer:** muted samples are dropped before any consumer (ASR, retained audio, level meter) and a `MuteRange` is recorded. *Resolved:* Neon proposed zero-fill and Fable proposed excision. Dictation timing does not depend on absolute positions, and excision guarantees nothing muted can be reconstructed. Meetings are different: tracks are placed by host time (track time = meeting time), so mid-meeting microphone mute (`MeetingCaptureEngine.setMicMuted`, `MeetingSession.setMicMuted`) replaces muted microphone samples with digital silence in place, sample-accurately from the mute instant (`MeetingMuteGate`), while the system track keeps recording.
9. **Delivery:** guarded clipboard paste with an ownership handshake, layout-resolved Cmd+V from a private event source, never Return, and Paste Last / Copy Last recovery (Neon §5, Fable invariant 2).
10. **Cleanup:** deterministic Swift rules always run first. Foundation Models is optional, gated on `SystemLanguageModel.default.availability` and a user toggle, with a fresh session per request, input capped at 1,200 characters, a 3.0 s deadline and a strict validator. Any failure delivers the deterministic text.
11. **Storage:** plain versioned JSON + CAF under `~/Library/Application Support/LocalVoice/`, atomic writes (temp file, then `F_FULLFSYNC`, then rename), `0700`/`0600` permissions. Dictation audio is not retained by default.
12. **Weights live outside the bundle.** The signed app carries `ModelManifest.json`, which lists every file with its byte size and SHA-256. Nothing loads unless every listed file matches and no unlisted file exists. There is no downloader in the app.

## 2. Package layout and ownership

```
Package.swift                   # tools 6.2, no dependencies
Sources/
  LVCore/        value types, all cross-module protocols, typed errors       (Lead, frozen at M0)
  LVTestSupport/ fakes: scripted ASR/diarizer, fake pasteboard, synthetic capture, manual clock (Lead)
  LVModelAssets/ manifest schema + loader, streaming SHA-256 verification       (A)
  LVStorage/     App Support layout, atomic JSON, history, meetings, retention    (A)
  LVDSP/         Sortformer log-mel (Accelerate), RMS/silence gate, pause finder  (B)
  LVInference/   scheduler actor: serial executor, priority, cancellation        (B)
  LVParakeet/    TDT decoder, vocab, window stitcher, Core ML engine              (B)
  LVDiarization/ Sortformer state machine, turns, aligner, Core ML diarizer       (B)
  LVCapture/     mic (AVAudioEngine), system tap, SPSC ring, resampler, mute, CAF writer (C)
  LVInput/       event tap + pure hotkey state machine                            (C)
  LVDelivery/    target probe, clipboard handshake, guarded paste                 (C)
  LVText/        deterministic rules, dictionary, cleanup validator               (D)
  LVCleanup/     Foundation Models cleaner                                        (D)
  LVDictation/   dictation coordinator                                            (D)
  LVMeetings/    meeting session, finalize pipeline, edits overlay, export        (D)
  LocalVoice/    SwiftUI/AppKit app: menu bar, HUD, settings, onboarding, editor  (D)
  lvtool/        headless verification CLI, never shipped                         (A: main + assets; B: transcribe/diarize/bench)
Tests/<Target>Tests/            Swift Testing
Support/  Info.plist.in, LocalVoice.entitlements, ModelManifest.json, ThirdPartyNotices.md  (A)
Scripts/  make-app.sh, check-linkage.sh, check-no-network.sh, check-deps.sh, build-record.sh, provision-models.sh  (A)
Fixtures/ FIXTURES.md (provenance); audio is provisioned like models, not committed (A)
```

Layering rule: everything depends on `LVCore`. `LVDictation` depends only on `LVCore` and `LVText`; `LVMeetings` on `LVCore`, `LVText` and the pure speaker aligner in `LVDiarization`. Storage is injected through `LVCore` protocols. Only `LocalVoice` and `lvtool` import concrete adapters. No SwiftPM `resources:` (`Bundle.module` breaks the code seal of a script-assembled app).

Agents A, B1, B2, C and D (Opus) own disjoint paths; agent B in the table above is split into B1 (ASR: `LVInference`, `LVParakeet`, `LVDSP/Silence.swift`) and B2 (diarization: `LVDiarization`, `LVDSP/LogMel.swift`). `Package.swift` and `LVCore` have one owner (the lead); changes go through the lead. `lvtool/Commands/` holds one file per owner.

## 3. Interfaces

The frozen contract is the code in [`Sources/LVCore/`](../Sources/LVCore/). It follows Fable §5 with these invariants:

1. **Job identity.** Any result whose `JobID` is not current is dropped before rules, cleanup or delivery. Cancel records a tombstone before awaiting anything. Cancelled work never pastes.
2. **Engines are not `Sendable`.** They are created by a `Sendable` factory and confined to the scheduler's dedicated thread. Running two sessions on one model is impossible by construction.
3. **Scheduler fairness.** Meeting work is submitted in units of at most one model window and checks cancellation between windows and decode steps, so dictation waits at most one unit.
4. **Delivery guard order:** job fence, then re-probe the frontmost pid, then `IsSecureEventInputEnabled()` and a check that the focused AX element is not secure or disabled. Then snapshot the pasteboard (25 MB cap), write it with `.currentHostOnly` plus transient markers and record `changeCount`, post Cmd+V, settle, and restore only if `changeCount` is unchanged. Any failed check returns `.held(reason)`; the text stays available for Paste Last.
5. **Storage.** Publishing derived output never touches `tracks/` or `edits.json`. A cancelled finalize leaves the previous `current` derived run intact.

### 3.1 Concrete types (reconciled before parallel implementation)

Owners implement exactly these public names so the composition root (`LocalVoice`, `lvtool`) can wire them without negotiation. Extra public API is allowed; renames are not.

| Owner | Type | Conforms to / role |
| --- | --- | --- |
| A | `ModelAssetStore(manifest:searchRoots:)`, `ModelAssetStore.loadManifest(from:)`, `ModelAssetStore.bundledManifestURL()`, `ModelAssetStore.defaultSearchRoots()` | `ModelAssetProviding`. Roots: `$LV_MODELS_DIR`, then `~/Library/Application Support/LocalVoice/Models`. A component lives in `<root>/<component.directory>/` |
| A | `ModelImporter.importFolder(_:component:into:)` | Explicit local import: copy to staging, verify, atomically publish |
| A | `AppPaths(root:)`, `AppPaths.default` | Application Support layout, `0700` |
| A | `AtomicFile.write(_:to:)` / `AtomicFile.readJSON(_:from:)` | temp file + `F_FULLFSYNC` + rename + `0600` |
| A | `JSONSettingsStore(paths:)`, `JSONHistoryStore(paths:)`, `FileMeetingStore(paths:)`, `RetentionManager(paths:)` | `SettingsStoring`, `HistoryStoring`, `MeetingStoring` |
| B1 | `InferenceScheduler(factory:)` | `InferenceScheduling` (actor front end + one dedicated `Thread` that owns engines) |
| B1 | `ParakeetEngine(component: VerifiedComponent)` | `ASREngine` |
| B1 | `TDTGreedyDecoder`, `ParakeetVocabulary`, `WindowPlanner`, `SeamMerger` | pure, unit-tested |
| B1 | `SilenceGate`, `PauseFinder` in `LVDSP/Silence.swift` | pure DSP |
| B2 | `SortformerMelFrontend` in `LVDSP/LogMel.swift` | Accelerate log-mel |
| B2 | `SortformerDiarizer(component: VerifiedComponent)` | `Diarizer` |
| B2 | `SortformerStreamingState`, `TurnBuilder`, `SpeakerAligner.attribute(words:diarization:source:)` | pure, unit-tested. `LVMeetings` uses the aligner |
| C | `MicrophoneRecorder(config:clock:)` | `DictationRecording` |
| C | `MeetingCaptureEngine()` | `MeetingCapturing` (AVAudioEngine mic + Core Audio process tap) |
| C | `SPSCRing`, `MuteExcisor`, `CanonicalResampler`, `AudioFileLoader.loadCanonical(_:)` | pure or offline-testable |
| C | `HotkeyStateMachine` (pure), `EventTapHotkeyMonitor()` | `HotkeyMonitoring` |
| C | `FrontmostTargetProbe()`, `PasteboardDelivery(settings:)`, `SystemPermissions()` | `DeliveryTargetProbing`, `TextDelivering`, `PermissionChecking` |
| D | `DeterministicRules()`, `CleanupValidator` | `TextRuleApplying` |
| D | `FoundationModelsCleaner(isEnabled:)` | `TextCleaning` |
| D | `DictationCoordinator` | the state machine over all dictation protocols |
| D | `MeetingSession`, `MeetingFinalizer`, `TranscriptExporter`, `MeetingDocumentView model` | meetings |
| D | `LocalVoice` app: `CoreMLEngineFactory`, menu bar, HUD panel, onboarding, settings, history, meeting list/editor | composition root |

`lvtool`: A owns `Sources/lvtool/main.swift` and `Commands/AssetsCommand.swift`; B1 owns `Commands/TranscribeCommand.swift`, `Commands/BenchCommand.swift` and `Commands/CoreMLEngineFactory.swift`; B2 owns `Commands/DiarizeCommand.swift`. Each command is `enum XCommand { static func run(_ args: [String]) async -> Int32 }`, and `main.swift` dispatches on the first argument.

## 4. Inference algorithms (Astra §§ Parakeet/Long audio/Sortformer/Alignment)

**Parakeet TDT v2 greedy decode.** Pad PCM to 240,000 samples and pass the true `audio_length` to `Preprocessor`, which returns `mel [1,128,T]`. `Encoder` (fixed `[1,128,1501]`) returns `[1,1024,188]` at 80 ms per frame. The number of valid frames is `min(encoder_length, ceil(samples/1280))`. Decoding starts from blank (1024) with zero LSTM state `h,c [2,1,640]`. At each step, `JointDecision(encoder_step, decoder_step)` returns `token_id`, `token_prob` and a `duration` bin (bins map to 0–4 frames).
- Blank: advance `t` by `max(1, d)` and do not rerun the decoder.
- Non-blank: emit `(token, frame t, d, p)`, run `Decoder(token, h, c)` once and commit its output, then advance by `d`. Duration 0 allows another symbol on the same frame.
- Budgets: 10 symbols per frame and 2,048 per window. Exceeding either is a typed error. Cancellation is checked around every prediction.
- Text: vocabulary IDs 0–1023 only (the surplus JSON keys 1024–1030 are ignored). `▁` marks a word boundary. Token start = window origin + frame × 0.08 s.

**Long audio.** Ownership intervals are 11.2 s (140 frames) with up to 1.6 s of real context on each side, so a window is at most 14.4 s and every boundary is a multiple of 1,280 samples. The predictor resets for each window. A word belongs to the window that contains its midpoint, and a seam deduplicates only time-matched words (640 ms tolerance), never repeated words. Audio up to 14.4 s is decoded as a single window.

**Sortformer v2 high context.** The Swift log-mel uses 16 kHz audio, 0.97 pre-emphasis (carried across blocks), a symmetric 400-sample Hann window centred in a 512-point FFT, hop 160, power spectrum, 128 Slaney-normalised mel filters over 0–8 kHz, `ln(x + 2^-24)`, zero centre padding, and no normalisation. The chunking parameters are C=340, L=1, R=40 (in 80 ms frames), with a cache of 188, a FIFO of 40 and subsampling 8, so the input chunk is `[1,3048,128]` mel. Then:
- Speaker state: maintain the cache and FIFO, compress the cache with the specified log-ratio scoring and the 3-silence-slot/top-k rules, use an update period of 300 (the export metadata value; 340 would empty the FIFO every chunk), and track the mean silence embedding.
- Outputs: per-speaker probabilities (independent sigmoids). Hysteresis is 0.60 on / 0.40 off; gaps ≤ 160 ms are bridged and islands < 160 ms are dropped.
- Alignment: words get speaker-probability integrals and turn coverage. A speaker needs ≥ 50 % coverage, mean activity ≥ 0.5 and a margin ≥ 0.15; otherwise the word is `unknown`. Two speakers each with ≥ 30 % coverage makes it `overlap`.

Parity of the mel frontend and the cache compression with the reference implementation is the main risk. Golden-vector fixtures are required on the runner before any DER number is trusted.

## 5. Milestones

| ID | Scope | Exit evidence |
| --- | --- | --- |
| M0 | `Package.swift`, `LVCore`, `LVTestSupport`, manifest, scripts | Dependency check empty; tier-0 build and tests; app bundle with a menu bar item; signed and inspected |
| M1a | Parakeet adapter + TDT + stitcher + silence gate via `lvtool transcribe` | LibriSpeech fixture within the WER bound, silence rejected, monotonic timestamps on a 70 s fixture, cold/warm time recorded, offline |
| M1b | **Smallest vertical slice:** hold hotkey → mic PCM with pre-roll → scheduler → Parakeet → rules → guarded paste. HUD, onboarding, cancel, Paste Last, missing-model state | Dictation checklist in a non-sensitive app |
| M1c | Hands-free toggle, Hold Space to mute (excision), dictionary, history + retention | Unit test proving muted samples are absent from the ASR input and from retained audio |
| M2a | Meeting capture: mic + system tap → two CAF tracks on one host-time timeline, gaps, recoverable header | Gap fixture offsets correct; tracks survive `kill -9` |
| M2b | Sortformer frontend + state + turns via `lvtool diarize` | Golden-vector parity; DER on a licensed AMI excerpt within the bound |
| M2c | Finalize: windowed ASR per track, diarization per track, alignment, atomic publish | Dictation latency during finalize; cancel keeps tracks and the previous output |
| M2d | Editor: edit text, rename/merge speakers, per-segment playback, export Markdown/SRT/JSON | Edits persist across relaunch and reprocess |
| M3 | Foundation Models cleanup + validator | available, unavailable, disabled, timeout, invalid-output and guardrail paths all deliver deterministic text |
| M4 | Hardening: clean VM offline, permission matrix, notices, `BUILD-RECORD.json`, independent review | Neon review of the exact SHA; re-review after fixes |

All code for M0–M3 is written in this round as one candidate. The runner evidence for each exit is pending (see below).

## 6. Dependency inventory and rationale

| Item | Kind | Decision |
| --- | --- | --- |
| Apple SDK frameworks: Foundation, SwiftUI, AppKit, AVFAudio, CoreAudio, AudioToolbox, CoreML, Accelerate, CryptoKit, ApplicationServices/Carbon (HIToolbox), FoundationModels, Synchronization, os, Testing | System | Used. Ship with macOS and the Xcode toolchain |
| SwiftPM packages | Third-party code | **None** |
| FluidAudio (Apache-2.0), NeMo (Apache-2.0), Hex (MIT) | Reference only | Algorithms studied and cited, **not copied or linked** |
| FluidVoice (GPLv3) | Behaviour reference only | No code read into the implementation |
| `transcribe.cpp@60bed89` + vendored ggml | Fallback only | Not vendored. Opened only if Gate A or B fails |
| Parakeet TDT 0.6B v2 Core ML export | Model weights, CC-BY-4.0 | Pinned in `Support/ModelManifest.json`, provisioned outside Git |
| Sortformer 4spk high v2 Core ML export | Model weights, CC-BY-4.0 upstream; conversion labels conflict (CC-BY-4.0 tag vs MIT metadata) | Pinned; **release gate: license and provenance review** |
| LibriSpeech test-clean, AMI excerpt | Test fixtures, CC-BY-4.0 | Provisioned outside Git, listed in `Fixtures/FIXTURES.md` |

Total weights: ASR 464,413,247 B and diarizer v2 255,250,294 B (about 686 MiB on disk).

**Gate A (ASR):** if the export cannot meet the accuracy/timestamp bar, first reconvert the NVIDIA checkpoint on an approved machine, then use trimmed `transcribe.cpp` behind `ASREngine`.
**Gate B (diarizer):** if DER or the four-speaker ceiling fails, use pyannote community-1 Core ML (`FluidInference/speaker-diarization-coreml@7eab74f3`) with clustering in Swift behind `Diarizer`.

## 7. Build and test commands (approved Apple Silicon runner only)

```sh
sw_vers; uname -m; swift --version; git rev-parse HEAD
Scripts/check-deps.sh                              # swift package show-dependencies must list nothing
swift build -c debug -Xswiftc -warnings-as-errors  # tier 0
swift test --parallel                              # tier 0: no mic, TCC or models
# Command Line Tools only (no Xcode): SwiftPM does not find the Testing macro plugin; add
#   -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
# (SwiftUI's @State macro plugin ships only with Xcode, so the app uses LocalVoice/ViewState.swift.)

# tier 1: real models, networking disabled, assets preprovisioned
export LV_MODELS_DIR="$HOME/Library/Application Support/LocalVoice/Models"
swift run -c release lvtool assets verify
swift run -c release lvtool transcribe Fixtures/audio/librispeech-1089-134686-0000.wav --expect-file Fixtures/audio/librispeech-1089-134686-0000.txt --max-wer 0.08
swift run -c release lvtool transcribe Fixtures/audio/silence-5s.wav --expect-empty
swift run -c release lvtool transcribe Fixtures/audio/long-70s.wav --assert-monotonic
swift run -c release lvtool diarize Fixtures/audio/ami-excerpt.wav --min-speakers 3
swift run -c release lvtool bench --runs 5
LV_MODELS_DIR=/nonexistent swift run -c release lvtool transcribe Fixtures/audio/silence-5s.wav  # exit 3
LV_MODELS_DIR="$LV_MODELS_DIR" LV_FIXTURES_DIR="$PWD/Fixtures/audio" swift test --filter Integration

# candidate bundle
swift build -c release --product LocalVoice -Xswiftc -warnings-as-errors
Scripts/make-app.sh release "Local Voice Verification"
codesign --verify --strict --verbose=2 build/LocalVoice.app
codesign -d --entitlements - build/LocalVoice.app
Scripts/check-linkage.sh build/LocalVoice.app      # only /System/Library and /usr/lib
Scripts/check-no-network.sh                        # source and symbol gates
Scripts/build-record.sh > build/BUILD-RECORD.json
```

`lvtool` exit codes: 0 pass, 2 assertion failed, 3 model missing, 4 hash/size mismatch, 5 unexpected file, 6 model failed to load, 64 usage.

Tiers: **0** headless `swift test`; **1** real Core ML with provisioned weights; **2** a GUI session with TCC grants; **3** bare-metal timing, real devices and the Apple Intelligence "available" path (a VM cannot provide the Neural Engine or Apple Intelligence).

## 8. Verification status

Tier 0 ran natively on 2026-11-21 on the user's development Mac (explicit exception granted by the user: Swift may run on this machine), macOS 27.0.1 (26A434), arm64, Apple Swift 6.4 (swiftlang-6.4.0.34.1), Command Line Tools 27.0 SDK, no Xcode:

| Check | Result |
| --- | --- |
| `Scripts/check-deps.sh` | OK: zero package dependencies |
| `swift build` debug and `-c release`, `-Xswiftc -warnings-as-errors` | clean (only CLT `ld: warning: search path ... not found` environment noise) |
| `swift test --parallel` (plus the plugin path above) | 352 tests in 14 binaries pass; repeated 4 times, no flakes |
| `Scripts/make-app.sh release --adhoc` | bundle has exactly Info.plist, two Mach-Os (`LocalVoice`, `lvtool`), manifest, notices; ad-hoc signed |
| `codesign --verify --strict`; entitlements | valid; only `com.apple.security.device.audio-input` |
| `Scripts/check-linkage.sh build/LocalVoice.app` | OK: only /System/Library and /usr/lib |
| `Scripts/check-no-network.sh` | OK |
| `lvtool` with no models | `assets verify` and `transcribe` exit 3; unknown command exits 64 |

The first build needed five compiler-driven fixes (commit `73e357d`); see its message.

Not yet run: tier 1 (no weights are provisioned on this machine), tier 2 (GUI, TCC grants, paste into real apps), tier 3 (timing, real devices, Apple Intelligence available path). The app was built but not launched or installed. Fakes in the tier 0 suites are not evidence for Core ML, Metal, AppKit or Core Audio behaviour.

### 8.1 Open questions needing a runner (from the implementation agents)

These need reference traces captured on an approved machine before the diarizer's numbers can be trusted:

1. **Sortformer mel frame count:** `1 + floor(N/160)` (centred STFT, NeMo) is implemented. FluidAudio uses `1 + floor((N + 112)/160)`.
2. **Sortformer frontend scaling:** FFT scaling, zero vs reflect centre padding, and Slaney filter values versus the conversion.
3. **Speaker prediction packing:** `speaker_preds_out` is read as packed right after the *actual* cache + FIFO lengths, not at a fixed 188 + 40 offset.
4. **Cache compression ties:** top-k ties break by lower flat index; `torch.topk` tie order is undefined.
5. **Update period:** 300 (export metadata) is implemented. A reference adapter clamps it to 340, but then `updatePeriod == chunkLen` empties the 40-frame FIFO every chunk (Neon review). Confirm with NeMo traces.
6. **Cache predictions after compression:** refreshed from the model until the first compression, then retained (NeMo synchronous path).
7. **Right-context rounding:** `(rcMel + 7) / 8` on short tails; output truncated to `ceil(samples / 1280)` frames.
8. **Parakeet `mel` shape:** asserted `[1,128,1501]` after prediction. `audio_signal` is flexible `1…240000` and is always padded to 240,000.
9. **AVAudioConverter priming:** `resamplerOutputIsTimeAligned` asserts ±4 samples; if it fails, compensate with `primeInfo`.
10. **System Audio Recording denial:** a denied process tap may deliver silence instead of failing (no public preflight). The meeting UI must show a level for the system track.

### 8.2 Deliberate deviations recorded during implementation

- **Superseded dictation result:** after a rapid repeat, the earlier job's transcript still passes the deterministic rules (not cleanup) so Paste Last can offer it, but it is never pasted automatically. Cancelled jobs are never kept. This refines invariant 1.
- **Scheduler tombstones:** `cancel(job)` remembers the last 256 cancelled `JobID`s, so a late submission under a cancelled id is rejected.
- **Hotkey chord guard:** trigger plus another key before the hold threshold is treated as a chord (`cancel(discard: true)`, key passes through). The `finalizing` state expires after 30 s, so Esc can never stay swallowed.
- **Cleanup deadline:** implemented with a one-shot gate and unstructured tasks instead of a task group, so a model call that ignores cancellation cannot overrun the 3 s deadline.
- **Meeting finalize order:** diarization runs before ASR for each track. Any diarizer `ModelError` (not provisioned, corrupt / hash mismatch, unexpected files, load failure) degrades to an unattributed transcript (`Attribution.unknown(source)`, `diarizerModel: nil`); other diarizer errors fail fast before any ASR and publish nothing.
- **Review round 1 fixes (Neon, on `991dfd3`):** release builds no longer force `allowCandidate`; the coordinator reports session end so Esc is released; meeting ASR is split into ≤ 30 s units and dictation preempts diarization between chunks; the system tap uses the main output device, selects only the tap's buffers on duplex devices and restarts on output-device changes; meeting UI shows per-source levels and warns on digital silence; Sortformer update period 300; plus the listed minor fixes.
- **Review round 2 fixes (Neon, on `fd94a17`):** HAL listener token (one block object), Foundation import, `HotkeyMonitoring.finalizingEnded` so pipeline completion never clobbers a rapid-repeat session, generation-guarded and coalesced capture restarts, single-lock preemption, busy status after preemption, system-tap blocks stamped with the aggregate's nominal rate.
- **Review round 3 fixes (Neon, on `cc540e5`):** meeting capture `start()` re-checks its generation after every suspension and tears down stale producers; `MeetingSession` rejects overlapping starts and a stop during start; the app ignores overlapping Start Meeting clicks; the modelMissing path no longer overrides a newer session; the mic recorder never observes an engine stopped during start; listener-removal failures are logged.
- **Review round 4 fixes (Neon, on `041abcf`):** meeting capture claims its generation before draining and detaches all shared state before its first suspension; superseded starts finish their stream and emit nothing more; `MeetingSession.stop()` coalesces concurrent callers and blocks a new start until done; Quit waits for a meeting that is starting or stopping; the menu shows Starting/Stopping and disables the button; the mic recorder reserves the job before prewarming.
- **Known follow-ups (minor, not fixed):** system-tap blocks use the aggregate's nominal rate read at start: a mid-meeting sample-rate change on the same output device (e.g. Bluetooth A2DP → HFP) is not tracked yet (needs a `kAudioDevicePropertyNominalSampleRate` listener); ring-overflow attribution to the exact block in `CanonicalStreamAssembler`; speaker-rename commit on focus loss; flushing a pending debounced dictionary save on Quit; overflow-checked extent math in `MultiArrayIO.readFloats`; re-checking busy state after the model-import panel closes; meeting ASR units are ≤ 30 s (up to about three model windows of dictation wait, not one) with no overlap at pause cuts, and there is no multi-unit word-offset test yet; the level poll runs at 2 Hz even when idle.
- **Meeting audio parity (Hex port, `t3/meeting-audio-parity`):** `LVDSP.EchoBleedClassifier` classifies each microphone segment against the system track from 20 ms frame energies (lag −15…30 frames and coupling per 60 s block, ±5 s local noise floor and 35th-percentile bleed gain, 8-frame / 1.5 dB-per-frame reverberation tail, 9 dB local margin) and `MeetingFinalizer` drops pure speaker bleed by default (`EchoSuppression`; double-talk survives, raw tracks untouched). `SystemAudioScope` scopes the tap to everything (default), specific processes or one output device; sustained digital silence on the system track rebuilds the tap in place, make-before-break, with exponential backoff (`DigitalSilenceMonitor`). Mid-meeting mic mute zero-fills in place (see §1.8). `MeetingAudioImporter` decodes WAV/AIFF/CAF/FLAC/MP3/AAC/M4A/MP4/MOV (video soundtracks included) to canonical PCM or a `TrackWriting` sink, cancellable. Wired into the Meetings window (Import Audio/Video… creates a one-track meeting, then finalizes it); scoped taps and silence refresh need tier-2 device verification.
- **Contract reconciliation (`t3/reconcile-local-voice-contracts`):** `LVCore.MeetingNotes` / `LVCore.MeetingChapter` on `MeetingHeader` are the only notes/chapters types; the `LVStorage.MeetingChapter` duplicate and the `notes.md` / `chapters.json` sidecars are gone, and `MeetingRecord(header:segments:)` projects them for BM25 search, MCP and `lvtool`. The app's Core Audio poller was replaced by `MicrophoneActivityMonitor` + `LVCapture.CallDetector` (stability windows, dropout grace, call end, snooze) with `CalendarMeetingMonitor` naming meetings and `CalendarPromptSuppression` per event; `MeetingNotesGenerator` runs after each finalize and stores final notes on the header. History search uses `TranscriptSearchIndex` (with a substring fallback for partial words) and stats come from `HistoryStats`. `lvtool` ships as `LocalVoice.app/Contents/MacOS/lvtool`.
- **Reliability pass 2A (`t3/fix-meeting-reliability-pipeline`):** `MeetingEventSink` bounds only audio; `.failed`, `.deviceChanged`, source gaps and synthesized `.overflow` gaps bypass the bound and are always delivered (including by `finish()` with a full buffer), in per-source order. `MeetingSession` persists the header for `.overflow` gaps at most once per 5 s (other gaps immediately, stop always). System-audio device / sample-rate rebuilds retry 3× (250 ms, 500 ms, 1 s) before a terminal `.failed`. `SpeakerAligner` precomputes slot count and sorted turns (binary search per word). `MeetingChapterDetector.detectChapters(from:judge:)` builds chapters post-finalize from segments or visible rows. `lvtool` resolves the manifest as `--manifest` → `$LV_MANIFEST` → `Contents/Resources/ModelManifest.json` next to the executable → `./Support/ModelManifest.json`. `FileMeetingStore` reads legacy `notes.md` / `chapters.json` only to fill nil header fields.
- **Not yet implemented:** retention of dictation audio (the setting is stored but inert, as the UI says); re-anchoring edits to segments that disappear after reprocessing (they are kept and counted); pushing "max dictation length reached" from the recorder (polled instead).

The manual checklist that maps 1:1 to `docs/acceptance.md` is in [`docs/test-plan.md`](test-plan.md).
