# BellaVox architecture

## Scope

Build a native, local-first, Apple Silicon dictation and meeting app. Swift owns the app, business logic, audio I/O, scheduling, persistence, text handling, and permissions. Use Apple frameworks first. Prefer a first-party, model-specific inference component where it can meet the bar without reimplementing a general-purpose tensor runtime. If that is not practical, one reviewed, pinned, narrowly built `transcribe.cpp` + vendored `ggml` component is acceptable. Model weights are allowed but still need provenance and license review.

| In the first testable build | Later, unless necessary to meet acceptance |
| --- | --- |
| Global push-to-talk and hands-free toggle, macOS permissions, cancel, a non-activating recording/status indicator, and safe paste or explicit recovery | Full shortcut parity, extensive animations, and every target-app delivery workaround |
| Local Parakeet-class ASR, Paste Last, a small editable dictionary, Hold Space to mute for hands-free capture, optional on-device Apple Intelligence cleanup | Broad language/model catalog, arbitrary imports, acoustic pronunciation enrollment, multi-turn Edit Mode |
| Explicit meeting recording with independent microphone/system tracks, post-call timestamped transcript and individual speaker labels; editable text and labels, per-segment playback and export | Live speaker attribution, advanced echo cancellation, full-text search across all app features. Meeting intelligence building blocks (call auto-detection, calendar context, live chapters, on-device notes) are implemented in the libraries but not yet wired into the app UI |
| Explicit local asset provisioning and simple local retention controls | Cloud providers, telemetry, automatic downloads, update servers, arbitrary scripts, agent automation, and loopback APIs |

Apple Silicon and English are the initial scope; choose and document the minimum macOS version against the APIs actually used. macOS 26+ is a reasonable starting assumption for an Apple Intelligence-first pilot. Dictation and meeting transcription must still work on supported configurations when Apple Intelligence is disabled or unavailable. Check native API availability rather than assuming a version check is sufficient. Do not require MDM, Apple Intelligence, or a network connection to run the core pipeline.

## Runtime boundaries

```mermaid
flowchart LR
    UI["SwiftUI and AppKit"] --> D["Swift dictation coordinator"]
    Input["Event tap and AVAudioEngine"] --> D
    D --> S["Swift inference scheduler"]
    M["Swift meeting capture and editor"] --> S
    S --> B["Private inference interface"]
    B --> N["Native model execution"]
    W["Approved local model assets"] --> N
    S --> T["Swift text rules and optional Apple Intelligence"]
    T --> P["Guarded paste and local history"]
    S --> M
```

- **Capture:** Timestamp audio against a monotonic clock. Keep capture and device lifecycle separate from UI and inference. An audio callback must not block on a model, disk, or the main thread. Keep the original audible clip for finalizing or retrying. Resolve pre-roll and release boundaries deliberately. Apply mute ranges before any live, final, or retained consumer.
- **Scheduling:** One owner for blocking native calls, with bounded queues and explicit cancellation. Give dictation priority over bounded meeting chunks. Do not run simultaneous sessions against a shared native model unless the chosen engine explicitly guarantees it. Preserve job identity at every asynchronous handoff; cancelled work must never paste.
- **Delivery:** Keep the target identity, recheck focus/validity, and never type into an unrelated app. If using a clipboard handshake, only restore the previous clipboard if still owned by this operation. Offer explicit copy/Paste Last recovery. Never send the result automatically.
- **Cleanup:** Apply deterministic Swift rules first. Treat Foundation Models as an optional on-device text transformation, not an ASR dependency. Gate on actual availability, bound latency and input, reject clearly invalid results, and retain the corrected transcript on failure. No silent remote fallback or screen context. See [Apple’s Foundation Models documentation](https://developer.apple.com/documentation/foundationmodels).
- **Meetings:** Use native audio capture APIs, a shared timeline, and separate source files. Start with a simple explicit recording flow. `You` / `Them` is source attribution; model-based diarization is needed for multiple people on one track. Align diarizer turns to timed ASR results, allow unknown/overlap rather than guessing, and avoid identifying real names by voice. Use stable segment/speaker IDs and preserve user edits independently of derived model results.
- **Data:** Store locally in the user’s Application Support, with bounded retention and deletions. Keep recordings optional for dictation. Keep transcript, audio, clipboard, and prompt content out of diagnostic logs. Use versioned storage and atomic publication for recoverable meeting artifacts.

## Inference and dependencies

| Route | Decision rule |
| --- | --- |
| Apple SpeechAnalyzer | Useful zero-package baseline on supported macOS locales. Do not count it as the Parakeet or diarization implementation. It may need Apple-managed language assets. |
| First-party model adapter using Apple Core ML | Prefer if approved model exports can reach the required accuracy, timestamps, latency and resource usage without a third-party runtime. Core ML loads a model; Swift or the narrow native component still owns the model-specific preprocessing and decode paths. |
| Trimmed `transcribe.cpp` with Metal/CPU | Use if it is the smallest credible route to working Parakeet ASR and speaker turns. Prefer static linking, macOS arm64 only, embedded Metal shaders, no dynamic backend plugins, no build tooling shipped to endpoints, and no unneeded architectures in the CMake sources/registry. Preserve required license notices. |
| First-party C++ kernels and model runner | Do not rewrite general tensor/GPU infrastructure merely to drive the dependency count down. Choose this only if the team can demonstrate parity for the selected models and maintain it; scope it to those models. |

Start with one ASR model and one selected diarizer. Candidate ASR: [Parakeet Unified English](https://github.com/anomalyco/hex/blob/7894cac/src/transcription/artifacts.rs#L27-L45) for the English streaming path, or Parakeet TDT v3 for a batch-first multilingual extension. Candidate diarizer: [standalone Sortformer](https://github.com/anomalyco/transcribe.cpp/blob/60bed89/docs/models/diar_streaming_sortformer_4spk-v2.1.md) in the C++ route, subject to its speaker limit and an audio-quality check. This does not assert quality parity with FluidVoice’s Nemotron workflow.

If using native C++, expose only opaque model/session handles, local model loading, PCM batch and optional stream calls, typed errors/cancellation, and timestamped text or speaker activity. Copy returned buffers before freeing the native result. Keep UI, scheduling, and app-specific post-processing out of C++. Do not expose a subprocess or HTTP service for inference.

Pin the engine, any vendored backend, and the weights independently. Record the exact revisions, patches, expected asset sizes and SHA-256, model licenses, notices, and the accepted CPU/Metal or Core ML configuration. A smaller engine does not shrink the weights. Build dependencies belong on an approved build environment. The app carries a signed model manifest and can install the pinned Core ML weights from that manifest during first-run Setup or on an explicit download action. Local folder import and headless provisioning use the same asset format.

`Sources/LVModelAssets/ModelDownloader.swift` is the sole source allowed to use Foundation’s network session APIs. Initial requests go to the manifest’s pinned HTTPS resolve URLs on `huggingface.co` or the configured HTTPS `HF_ENDPOINT` mirror. The session follows at most five HTTPS redirects on the original host. Requests started on `huggingface.co` may also redirect to `hf.co` or its subdomains. The downloader streams a SHA-256 check, verifies the manifest byte count, and publishes a complete component with an atomic rename or exchange. Verification receipts record each file’s checked hash, size and filesystem metadata so unchanged files can be loaded without hashing the weights again. Dictation and meeting transcription use the installed models offline.
