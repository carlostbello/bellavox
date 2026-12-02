# Local Voice

Local-first dictation and meeting transcription for Apple Silicon Macs, written in Swift with zero third-party package dependencies.

Local Voice runs speech recognition (NVIDIA Parakeet TDT 0.6B v2) and speaker diarization (NVIDIA Streaming Sortformer 4spk v2) locally through first-party Swift adapters over Apple Core ML. The deployment target is a single signed macOS app bundle with no separately installed runtime and no network calls; model weights are provisioned and cryptographically verified outside Git and outside the app bundle.

> **Status:** Candidate implementation. Tier 0 verification passes natively on macOS 27.0.1 / Swift 6.4 (debug & release builds with `-warnings-as-errors`, 352 headless tests across 14 targets, and ad-hoc signed bundle verification passing `codesign`, linkage, and no-network gates). Tiers 1–3 (real model weights, TCC permissions, live audio devices, and Apple Intelligence) have not been run yet. See [Implementation Plan §8](docs/implementation-plan.md#8-verification-status) and the [Test Plan](docs/test-plan.md).

## Features

- **Push-to-talk & hands-free dictation** — Global `CGEventTap` hotkey (default: Right Option; hold ≥ 250 ms for push-to-talk, tap to toggle hands-free, `Esc` to cancel).
- **Capture-layer mute excision** — Hold `Space` during hands-free capture to drop muted samples before they reach ASR or retained audio.
- **Guarded delivery** — Focus, secure-input, and pasteboard ownership handshake (`changeCount`) with layout-resolved `Cmd+V` (never `Return`) plus **Paste Last** / **Copy Last** recovery.
- **Deterministic rules + optional Apple Intelligence cleanup** — Editable dictionary and deterministic Swift text rules always run first; optional on-device Foundation Models cleanup is strictly bounded (1,200-char cap, 3.0 s deadline, output validator) and falls back cleanly when disabled or unavailable.
- **Local meeting transcription & speaker diarization** — Independent microphone (`AVAudioEngine`) and system audio (Core Audio process tap) CAF tracks on a shared monotonic host-time clock, post-call windowed ASR + per-track Sortformer speaker attribution, editable transcript/speaker labels, per-segment audio playback, and Markdown / SRT / JSON export.
- **Paste Last picker (`⌥⇧V`)** — Non-activating floating panel listing recent dictations (search, target app, raw → final word diff); `↑`/`↓`, `Return` pastes through guarded delivery, `⌘C` copies, `Esc` closes.
- **Meeting capsule & live timer** — Floating pill with recording dot, live `MM:SS` and level bars that expands to Mute Mic / Stop / Open. Local Voice offers to record after about 2 s of mic use by a known call app or 20 s by a browser such as Chrome. It identifies the browser without reading its tabs or asking for Accessibility or Automation. A single ongoing calendar event with a recognized call link can be shown as a hint if Calendar access is already granted. Use **Start Meeting** from the menu bar if no offer appears. After stopping, the "Call ended" / "Meeting saved" card offers Copy Transcript / Copy Agent Prompt when ready. The elapsed time also shows beside the menu bar icon. Overlays are excluded from screen sharing by default (`sharingType = .none`).
- **Dictation history & styles** — History window with stemmed, typo-tolerant BM25 search and a stats strip (dictations, words, average WPM, streak, top app), raw-vs-final inspector and multi-select delete; Polished / Casual / Notes / Verbatim styles, filler-word removal, spoken "new line" / "new paragraph", "Spell as" / "Misheard as" vocabulary, and a second-`Esc` confirmation before discarding long dictations. Meeting segments can be deleted (restorable edits overlay) and exported as an AI agent prompt. Audio/video files can be imported as meetings (Meetings › Import Audio/Video…), and finalized meetings get an on-device title and summary when Apple Intelligence is enabled.
- **Zero-dependency, offline-first design** — No SwiftPM dependencies, no embedded downloader, no telemetry, and no local HTTP server. Model assets are verified file-by-file (byte size + SHA-256) against [`Support/ModelManifest.json`](Support/ModelManifest.json) before loading.

## Requirements

- **Hardware:** Apple Silicon Mac (`arm64`)
- **OS:** macOS 26 or later (verified on macOS 27.0.1)
- **Toolchain:** Swift 6.2+ (Xcode or Apple Command Line Tools; verified with Swift 6.4 / CLT 27.0 SDK)

## Quick Start

### 1. Build and run headless tests (Tier 0)

```sh
# Verify zero third-party package dependencies
Scripts/check-deps.sh

# Build (debug or release) with warnings treated as errors
swift build -c debug -Xswiftc -warnings-as-errors
swift build -c release -Xswiftc -warnings-as-errors

# Run all 385 headless tests (no models, microphone, or TCC grants required)
swift test --parallel
```

> **Command Line Tools only (without Xcode):** SwiftPM does not automatically locate the Swift Testing macro plugin when only CLT is installed. Pass the plugin path explicitly:
> ```sh
> swift test --parallel -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
> ```

### 2. Provision model weights (optional, ~720 MB)

Model weights are not committed to Git and the app never downloads them. To fetch and SHA-256-verify the pinned Core ML exports into `~/Library/Application Support/LocalVoice/Models`:

```sh
Scripts/provision-models.sh --i-am-approved
```

Verify the provisioned weights with `lvtool`:

```sh
LV_ALLOW_CANDIDATE_ASSETS=1 swift run -c release lvtool assets verify
```

### 3. Assemble, sign, and launch the app

```sh
# Assemble build/LocalVoice.app (pass a keychain signing identity to preserve macOS TCC grants across rebuilds,
# or --adhoc for a one-off local build)
Scripts/make-app.sh release --adhoc

# Verify linkage (only /System/Library and /usr/lib) and no-network gates
Scripts/check-linkage.sh build/LocalVoice.app
Scripts/check-no-network.sh build/LocalVoice.app
```

Because the pinned model manifest entries currently carry `approvalStatus: "candidate"`, launch a release build with `LV_ALLOW_CANDIDATE_ASSETS=1` to load them:

```sh
LV_ALLOW_CANDIDATE_ASSETS=1 open build/LocalVoice.app
```

> **Note on signing:** Ad-hoc signatures change on every rebuild, causing macOS to re-prompt for Microphone, Accessibility, and System Audio Recording permissions. Create a self-signed code-signing certificate (e.g. `"Local Voice Verification"`) in Keychain Access and pass it to `Scripts/make-app.sh release "Local Voice Verification"`.

### 4. Search meetings and history, or expose them to an MCP client

`lvtool search` runs a stemmed, typo-tolerant, BM25-ranked search over meeting titles, notes, chapters, transcript segments and dictation history. `lvtool mcp` serves the same data read-only to an MCP client over **stdin/stdout only** (no sockets, no HTTP):

```sh
swift run lvtool search "kubernetes migration" --since 7d --limit 10
swift run lvtool search budget --meeting <meeting-uuid> --json
# lvtool also ships inside the app bundle:
/Applications/LocalVoice.app/Contents/MacOS/lvtool search budget
# MCP client config: { "command": "/Applications/LocalVoice.app/Contents/MacOS/lvtool", "args": ["mcp"] }
```

Tools: `list_meetings`, `search_transcripts`, `get_transcript`, `get_meeting_notes`, `get_chapters`; resources: `localvoice-meeting://<meeting_id>` (Markdown). Notes and chapters come from the meeting header (`meeting.json`), the same fields the app shows. Both commands read `~/Library/Application Support/LocalVoice` (override with `--root <dir>` or `LV_DATA_DIR`) and never write to it.

## Architecture & Package Layout

Local Voice is structured as a single SwiftPM package ([`Package.swift`](Package.swift)) with strict module boundaries:

| Module | Responsibility |
| --- | --- |
| `LVCore` | Value types, cross-module protocols, typed errors |
| `LVModelAssets` | Manifest validation, streaming SHA-256 verification, atomic local import |
| `LVStorage` | `0700`/`0600` Application Support layout, atomic JSON (`F_FULLFSYNC`), CAF tracks, retention, BM25 search index, history stats, transport-free MCP handler |
| `LVDSP` | Accelerate log-mel frontend (Sortformer), RMS silence gate, pause finder |
| `LVInference` | Single-owner scheduler actor with dedicated engine thread, priority preemption, cancellation |
| `LVParakeet` | First-party TDT greedy decoder, vocabulary, window stitcher, Core ML ASR adapter |
| `LVDiarization` | Sortformer streaming cache/FIFO state machine, hysteresis turns, word-speaker alignment |
| `LVCapture` | `AVAudioEngine` mic recorder, Core Audio process tap, SPSC ring, resampler, mute excision |
| `LVInput` | `CGEventTap` listener and pure hotkey state machine |
| `LVDelivery` | Frontmost target probe, clipboard ownership handshake, guarded `Cmd+V` paster |
| `LVText` / `LVCleanup` | Deterministic text rules, editable dictionary, cleanup validator, Foundation Models adapter |
| `LVDictation` / `LVMeetings` | Dictation coordinator, meeting session, finalize pipeline, edits overlay, exporters |
| `LocalVoice` | SwiftUI/AppKit menu bar app, HUD, onboarding, settings, meeting editor |
| `lvtool` | Headless verification CLI (never bundled in `LocalVoice.app`) |

## Dependencies & Privacy

- **Third-party packages:** None. Links exclusively to Apple system frameworks (`/System/Library` and `/usr/lib`).
- **Network:** Zero network usage in the app or test suites (enforced by [`Scripts/check-no-network.sh`](Scripts/check-no-network.sh)).
- **Storage:** Plain versioned JSON and CAF files under `~/Library/Application Support/LocalVoice/` with `0700`/`0600` permissions. Dictation audio is not retained by default, and transcript/audio/clipboard content is never written to diagnostic logs.
- **Model provenance:** See [`Support/ThirdPartyNotices.md`](Support/ThirdPartyNotices.md) for upstream attributions and the open license review gate on the Sortformer Core ML export.

## Documentation

- [Product scope and architecture](docs/architecture.md)
- [Implementation plan & verification status](docs/implementation-plan.md)
- [Test plan](docs/test-plan.md) and [test fixtures](Fixtures/FIXTURES.md)
- [Acceptance and release checks](docs/acceptance.md)
- [Hex and FluidVoice comparison](docs/reference-apps.md)
- [Third-party and model notices](Support/ThirdPartyNotices.md)
- [Planning inputs](docs/plan-inputs/) (Fable, Astra, and Neon)
