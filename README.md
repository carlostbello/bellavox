<p align="center">
  <img src="Sources/LVBrandAssets/Artwork/AppIcon.png" width="128" height="128" alt="BellaVox app icon: a mint waveform tracing a V on a deep navy tile">
</p>

<h1 align="center">BellaVox</h1>

<p align="center"><strong>Private dictation and meeting notes for Mac.</strong></p>

BellaVox is a menu bar app for Apple Silicon Macs. It turns speech into text and records meetings with speaker-labelled transcripts. Speech processing and storage stay on your Mac. BellaVox has no account or telemetry and goes online only to fetch model files during first-run setup or when you choose Download.

Speech recognition (NVIDIA Parakeet TDT 0.6B v2) and speaker diarization (NVIDIA Streaming Sortformer 4spk v2) run locally through first-party Swift adapters over Apple Core ML. The app is a single signed macOS bundle written in Swift with zero third-party package dependencies. Model weights stay outside Git and outside the app, and each file is checked against a pinned size and SHA-256 before use.

> **Status:** Candidate implementation, built from source. There is no prebuilt download or GitHub release yet. Headless (Tier 0) verification passes on macOS 27.0.1 / Swift 6.4. Tiers 1–3 (real model weights, macOS permissions, live audio devices and Apple Intelligence) have not been run yet. See [Implementation Plan §8](docs/implementation-plan.md#8-verification-status) and the [Test Plan](docs/test-plan.md).

## Install BellaVox

These steps are for a new Mac with no copy of BellaVox and no speech models. They build the app from source, install it in `~/Applications` and run first-time setup.

### Prerequisites

- An Apple Silicon Mac (`arm64`) running macOS 26 or later
- Swift 6.2 or later from Xcode or the Apple Command Line Tools. To install the Command Line Tools, run `xcode-select --install`. Check the result with `swift --version`.
- `git`, included with the Command Line Tools
- About 1 GB of free disk space for the speech models
- The BellaVox model folder (about 720 MB). The app never downloads models. See [step 4](#4-add-the-speech-models).

### 1. Get the source

```sh
git clone https://github.com/carlostbello/bellavox.git
cd bellavox
```

### 2. Build and sign the app

First, once per Mac, create a local signing identity:

```sh
Scripts/create-dev-identity.sh
```

This adds a self-signed **BellaVox Dev** code-signing certificate to your login keychain. It needs no administrator rights, no Apple developer account, and no change to system trust settings. Each Mac needs its own, so run it again on every Mac you build on. The script does nothing if the identity already exists.

Then build:

```sh
Scripts/make-app.sh release
```

`make-app.sh` signs with **BellaVox Dev** automatically when it is in your keychain. macOS ties the Accessibility grant to the app's signature. With a stable identity, you grant Accessibility once and the grant survives every rebuild. You don't need to re-grant, or ask IT for admin approval, after each build.

Other signing options:

```sh
# A different keychain identity (for example, a Developer ID)
LV_SIGNING_IDENTITY="Your Signing Identity" Scripts/make-app.sh release

# Ad-hoc: the signature changes on every build, so remove the stale BellaVox entry in
# System Settings › Privacy & Security › Accessibility and grant it again after each rebuild
Scripts/make-app.sh release --adhoc
```

If you previously granted Accessibility to an ad-hoc build, remove that BellaVox entry once (select it and click **−**), then grant access again after your first signed build.

### 3. Install in ~/Applications

```sh
mkdir -p ~/Applications
ditto build/BellaVox.app ~/Applications/BellaVox.app
```

Keep one installed copy. To install a newer build later, quit BellaVox from its menu first.

### 4. Add the speech models

The first-run Setup step downloads Parakeet and Sortformer as needed (about 720 MB total). You can cancel and resume a download or manage each model in **Settings › Speech Models**. On an offline Mac, choose **Import Models Folder…** and select your local copy.

For headless provisioning, use the same downloader through the script or `lvtool`:

```sh
Scripts/provision-models.sh --i-am-approved
# Or run from the checkout
swift run -c release lvtool assets download --kind all
```

The downloader starts with pinned HTTPS resolve URLs from the [model manifest](Support/ModelManifest.json) on `huggingface.co` or an optional HTTPS `HF_ENDPOINT` mirror. It follows up to five HTTPS redirects on the original host, and the Hugging Face origin may also redirect to `hf.co` and its subdomains. BellaVox checks every file’s byte count and SHA-256 before installing the whole component in `~/Library/Application Support/LocalVoice/Models`.

### 5. Launch

The pinned models are still marked *candidate* in [`Support/ModelManifest.json`](Support/ModelManifest.json). A release build uses them only when it is launched with `LV_ALLOW_CANDIDATE_ASSETS=1`:

```sh
open --env LV_ALLOW_CANDIDATE_ASSETS=1 ~/Applications/BellaVox.app
```

Use this command every time you start BellaVox until the models are approved. A launch from Finder, the Dock or Spotlight does not set the variable, so the models stay unavailable. If BellaVox is already running, quit it first. `open` only brings a running app forward and does not pass the variable.

BellaVox lives in the menu bar and does not show a Dock icon. Look for the waveform icon near the clock.

### 6. Complete first-run setup

The setup assistant opens on first launch. You can reopen it from **Settings › General › Setup Assistant**.

1. In **Setup**, allow the microphone while BellaVox prepares Parakeet and Sortformer. Click **Allow Accessibility…** for automatic paste and push-to-talk, or choose **Continue in Copy Mode**.
2. In **Try It**, dictate the sample line. Select **Open BellaVox** to finish.
3. In the **Meetings** pane, open Meeting Settings to grant optional Calendar access or test System Audio Recording.

### 7. Dictate

1. Click into any text field.
2. Press **`⌃⌥D`** (Control-Option-D) and speak.
3. Press **`⌃⌥D`** again. BellaVox transcribes your speech and copies the text.
4. Press **`⌘V`** to paste.

You can also use **Start Dictation** and **Stop Dictation** in the menu bar. Use **Copy Recent Dictation** or **Copy from History…** to get earlier results back.

## Dictation shortcut (copy mode)

Copy mode is the default. It needs no Accessibility, Input Monitoring or administrator approval.

- **Default shortcut:** `⌃⌥D`. Press it once to start and again to stop and copy. BellaVox registers it with the standard macOS hotkey API, `RegisterEventHotKey`.
- **Change it:** open **Settings › Shortcut (copy mode)**, click the shortcut and press a new combination. The combination must include Control (`⌃`) or Command (`⌘`). **Reset to ⌃⌥D** restores the default. You can turn off **Use global shortcut** to rely on the menu bar only.
- **Conflicts:** if macOS or another app already uses the combination, Settings shows the conflict and keeps your previous shortcut. Choose another one, or close the other app and click **Retry**. The menu bar commands always work.

## Enhanced Mode (optional)

Enhanced Mode adds a push-to-talk hotkey and automatic paste. In Setup or **Settings › General**, click **Allow Accessibility…** and enable BellaVox in **System Settings › Privacy & Security › Accessibility**. BellaVox enables Enhanced Mode automatically when macOS grants access. Copy mode remains available whenever Accessibility is unavailable.

- **Hotkey:** Right Option by default. Hold it for 250 ms or more to talk. A quick tap starts hands-free dictation. `Esc` cancels.
- **Automatic paste:** BellaVox checks focus, secure input and clipboard ownership, then sends `⌘V`. It never sends `Return`. Tap `⌥⇧V` to paste the latest result. Hold it to browse recent dictations, then press it again to move the selection.
- **Mute while hands-free:** hold `Space` to drop audio before it reaches speech recognition or saved audio.
- While Enhanced Mode is active, the copy-mode shortcut pauses. It resumes if you revoke Accessibility.

## Features

- **No-admin copy-mode dictation** — Press `⌃⌥D` or use the menu bar, then paste with `⌘V`. See [Dictation shortcut](#dictation-shortcut-copy-mode).
- **Optional Enhanced Mode** — Push-to-talk hotkey and guarded automatic paste with Accessibility. See [Enhanced Mode](#enhanced-mode-optional).
- **Capture-layer mute excision** — With enhanced mode on, hold `Space` during hands-free capture to drop muted samples before they reach ASR or retained audio.
- **Guarded delivery** — Focus, secure-input, and pasteboard ownership handshake (`changeCount`) with layout-resolved `Cmd+V` (never `Return`) plus **Paste Last** / **Copy Last** recovery.
- **Deterministic rules + optional Apple Intelligence cleanup** — Editable dictionary and deterministic Swift text rules always run first; optional on-device Foundation Models cleanup is strictly bounded (1,200-char cap, 3.0 s deadline, output validator) and falls back cleanly when disabled or unavailable.
- **Local meeting transcription & speaker diarization** — Independent microphone (`AVAudioEngine`) and system audio (Core Audio process tap) CAF tracks on a shared monotonic host-time clock, post-call windowed ASR + per-track Sortformer speaker attribution, editable transcript/speaker labels, per-segment audio playback, and Markdown / SRT / JSON export.
- **Live meeting transcript & AI agent access** — With **Live rolling transcription** on (Settings, default on), BellaVox transcribes on this Mac while you record. The Meetings window, **Copy Transcript** and AI agents can read a provisional draft before you press Stop, and the final speaker-labelled transcript replaces it after Stop. **Copy Agent Prompt** gives an assistant a short, Hex-style pointer to the meeting. It names the `lvtool meetings` commands that read the transcript, catch up on new speech, and search a topic, plus the matching read-only MCP tools. Over MCP, an assistant can also catch up with a cursor and gets a full replay whenever the transcript changes underneath it (draft revised, finalized, or edited by you). See [Search meetings and history](#search-meetings-and-history-or-expose-them-to-an-mcp-client).
- **Meeting notes files** — Choose an **Export folder** in meeting settings, then use **Notes File → Create and Open Notes File** from a meeting’s context menu or More actions menu. The same menu opens existing notes or reveals them in Finder. The `.notes.md` file stays where you created it and keeps your edits through transcript exports, meeting renames, and deletion. Keep the meeting ID comment in the file so BellaVox can find it again.
- **Reliable finalize, recovery and retention** — If the speech model gets stuck on one chunk, finalize retries it in smaller pieces instead of failing the whole meeting. If it still fails, the message names the step, track and time. Launch recovery makes up to two attempts for interrupted recordings and newly stopped meetings awaiting their first transcript. Pending audio is protected from automatic expiry, even if retries run out. Optional automatic Markdown export writes one file per meeting to a folder you choose. A separate audio retention period can drop old recordings while keeping their transcripts and edits.
- **Paste Last picker** — Open recent dictations from the menu bar and copy with `⌘C`. Enhanced mode adds the global `⌥⇧V` shortcut and guarded paste.
- **Meeting capsule & live timer** — Floating pill with recording dot, live `MM:SS` and level bars that expands to Mute Mic / Stop / Open. BellaVox offers to record after about 2 s of mic use by a known call app or 20 s by a browser such as Chrome. It identifies the browser without reading its tabs or asking for Accessibility or Automation. A single ongoing calendar event with a recognized call link can be shown as a hint if Calendar access is already granted. Use **Record Meeting** from the menu bar if no offer appears. After stopping, the "Call ended" / "Meeting saved" card offers Copy Transcript / Copy Agent Prompt when ready. The menu shows the current recording and its elapsed time.
- **Screen sharing & Demo Mode** — BellaVox asks macOS to exclude floating overlays by default, but some sharing apps ignore that request. Enable **Demo Mode** from the BellaVox menu bar or Settings to allow overlays in a display share. It resets when you quit. You can share the regular Meetings or Settings window either way.
- **Dictation history & styles** — History window with stemmed, typo-tolerant BM25 search and a stats strip (dictations, words, average WPM, streak, top app), raw-vs-final inspector and multi-select delete; Polished / Casual / Notes / Verbatim styles, filler-word removal, spoken "new line" / "new paragraph", "Spell as" / "Misheard as" vocabulary, and a second-`Esc` confirmation before discarding long dictations. Meeting segments can be deleted (restorable edits overlay) and exported as an AI agent prompt. Audio/video files can be imported as meetings (Meetings › Import Audio/Video…), and finalized meetings get an on-device title and summary when Apple Intelligence is enabled.
- **Zero-dependency, offline-first design** — No SwiftPM dependencies, telemetry, or local HTTP server. The pinned downloader verifies model assets file by file (byte size + SHA-256) against [`Support/ModelManifest.json`](Support/ModelManifest.json) before loading. Verification receipts let later launches skip hashing unchanged files.

### Settings and experimental features

[User testing and deferred features](docs/after-user-testing.md) covers the base workflows to verify and the future Enhanced Mode permission boundaries.

- **General** adds optional dictation and meeting toggle shortcuts with conflict checks. With correction learning enabled, the same plausible spelling change on two separate pastes appears for review in **Output**. Only approved terms are saved. Paste results containing clipboard substitutions skip learning.
- **Output** lets you try formatting on typed examples and add app-specific vocabulary. It adds per-app overrides for fillers, spoken formatting, numbers and stop phrases. Optional on-device cleanup skips structured text and keeps the original when proposed edits exceed its limits.
- **Meeting Settings** lets you turn recording offers off for individual desktop call providers or all browsers, exclude calendars, filter free or unanswered events and choose reminder lead time including at start. Snooze for five minutes or until the meeting starts, whichever comes first. Choose all apps, one app or microphone only for new recordings. If the selected app is unavailable, recording can continue with mic only. A browser can include multiple tabs, and helper processes with different bundle IDs may be omitted.
- **Meetings** supports up to 20 searchable tags per meeting, included in Markdown and JSON. Chapters look for a nearby speech boundary. After a successful reprocess on this branch, **Restore Previous Transcript** switches versions while retaining saved edits and refreshing transcript cursors.

The following **Labs** are off by default. Turn them off to return to normal behavior for new sessions.

- **Live dictation preview** displays recent provisional words in the HUD. Only final text goes to delivery and history. **Spoken stop** listens for “over and out” or a configured multiword phrase followed by a pause during hands-free dictation. **Longer dictations** raises the five-minute limit to 30 minutes. A full recording needs about 110 MiB for raw samples alone.
- **Reduce speakerphone duplicates** compares microphone text with call audio during live and final transcription. Repeated speech can be hidden and finishing takes longer. The filter leaves recorded tracks intact. See the [synthetic replay and limitations](docs/investigations/meetings-echo-harness/build-164.md#speakerphone-lab).
- **Recover overlapping speech** includes duplicate filtering and tries removing a delayed copy of playback from the audio used for transcription. This can distort words. It leaves stored audio intact. Disable both speakerphone Labs and reprocess from retained tracks to return to normal processing. [Replay evidence](docs/investigations/meetings-echo-harness/build-164.md#recover-overlapping-speech).
- **Exclude dictation from meeting mic** records silence on the meeting microphone during dictation while system audio continues. Other people on the call can still hear you.
- **[Annotate screenshots](docs/annotation.md)** opens a local image from the menu bar. Alternatively, press Control-Shift-Command-4, select a region and choose **Paste Image**. Use arrows, boxes, opaque redaction, ink colors, zoom, undo and redo. Copy or export a flattened PNG. Copy instructions separately and choose where to paste them.
- **[Local app control](docs/local-control.md)** allows same-user tools to poll dictation and meeting phases and open General, Output, Labs, History or Meetings using `lvtool` or the Swift client. MCP stays read-only.

**[History](docs/history.md)** shows daily activity, streaks, top apps and estimated time saved. Use `lvtool history list` or `lvtool history stats --daily` to inspect an offline snapshot.

**Offline preferences and formatting** are available without enabling app control. Use `lvtool settings list` or `lvtool settings get labs.speakerphone` for selected persisted preferences. Use `lvtool vocabulary list --csv` to export terms or `lvtool vocabulary check terms.csv` to validate an import. Pipe up to 256 KiB of UTF-8 into `lvtool process --app com.apple.Mail` to apply local rules. The optional `--domain` is supplied explicitly. No clipboard access, model inference, history writes or app navigation occur.

## Developer Guide

### Build and run headless tests (Tier 0)

```sh
# Verify zero third-party package dependencies
Scripts/check-deps.sh

# Build (debug or release) with warnings treated as errors
Scripts/swift.sh build -Xswiftc -warnings-as-errors
swift build -c release -Xswiftc -warnings-as-errors

# Run the test suite (model-dependent cases skip without provisioned models)
Scripts/swift.sh test
Scripts/swift.sh test --filter EchoSuppressionTests   # only the matching tests
```

> **Use `Scripts/swift.sh` for debug builds and tests.** With only Command Line Tools installed, about half of all plain `swift build` / `swift test` runs recompile everything on unchanged code; the script avoids that and passes the Swift Testing plugin path. With Xcode selected it calls `swift` directly. Use the same `-Xswiftc` options from one run to the next: changing them causes a real rebuild.

### Run from a checkout

`swift run BellaVox` builds and launches the app without packaging it. Debug builds accept candidate models without `LV_ALLOW_CANDIDATE_ASSETS`.

### Verify models and the app bundle

```sh
# Check provisioned model files against the manifest (size + SHA-256)
LV_ALLOW_CANDIDATE_ASSETS=1 swift run -c release lvtool assets verify

# Check linkage (only /System/Library and /usr/lib) and no-network gates
Scripts/check-linkage.sh build/BellaVox.app
Scripts/check-no-network.sh build/BellaVox.app
```

### Search meetings and history, or expose them to an MCP client

`lvtool search` runs a stemmed, typo-tolerant, BM25-ranked search over meeting titles, notes, chapters, transcript segments and dictation history. `lvtool mcp` serves the same data read-only to an MCP client over **stdin/stdout only** (no sockets, no HTTP):

```sh
swift run lvtool search "kubernetes migration" --since 7d --limit 10
swift run lvtool search budget --meeting <meeting-uuid> --json
# lvtool also ships inside the app bundle:
~/Applications/BellaVox.app/Contents/MacOS/lvtool search budget
```

For an MCP client, set `command` to the absolute path of `lvtool` inside your installed app and `args` to `["mcp"]`. For example, `/Users/<you>/Applications/BellaVox.app/Contents/MacOS/lvtool`. MCP clients usually do not expand `~`.

`lvtool meetings list|tags|show|chapters|notes|search` is the same read-only access from a terminal (`show latest --md`, `--from 01:30`, `--json`, `--srt`/`--vtt`, `--cursor`).

Use [tag filters](docs/meeting-tag-queries.md) to restrict results. Double quotes inside the query require adjacent words in order, allowing inflections. For example, `lvtool meetings search '"project launch"' --no-fuzzy` requires the phrase. The CLI flag `--no-fuzzy` and MCP `fuzzy: false` disable spelling variations for unquoted terms.

**Live meetings and cursors:**
- A meeting that is still recording is listed with `in_progress: true` and serves its provisional live draft.
- Every `get_transcript` response (and `lvtool meetings show`) returns a `next_cursor`. Pass it back as `cursor` with the same range and speaker filter to get only newer segments.
- When the response says `cursor_reset: true`, the transcript changed in a way earlier reads can't be patched: the live draft was revised, the meeting was finalized or reprocessed, or you edited the final transcript. That response replays the requested range from its start, so discard what you got before and rebuild from it, paging with `next_cursor` while `has_more` is true.

Tools: `list_meetings`, `list_meeting_tags`, `search_transcripts`, `get_transcript`, `get_meeting_notes`, `get_chapters`; resources: `localvoice-meeting://<meeting_id>` (Markdown). Notes and chapters come from the meeting header (`meeting.json`), the same fields the app shows. Both commands read `~/Library/Application Support/LocalVoice` (override with `--root <dir>` or `LV_DATA_DIR`) and never write to it.

## Architecture & Package Layout

BellaVox is structured as a single SwiftPM package ([`Package.swift`](Package.swift)) with strict module boundaries:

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
| `BellaVox` | SwiftUI/AppKit menu bar app, HUD, onboarding, settings, meeting editor |
| `lvtool` | Headless verification CLI and bundled stdio MCP server |

## Dependencies & Privacy

- **Third-party packages:** None. Links exclusively to Apple system frameworks (`/System/Library` and `/usr/lib`).
- **Network:** BellaVox and `lvtool` share one Foundation downloader limited to the pinned model files. Unit tests use fake responses with no real network. [`Scripts/check-no-network.sh`](Scripts/check-no-network.sh) checks the source and shipped binaries.
- **Storage:** Plain versioned JSON and CAF files under `~/Library/Application Support/LocalVoice/` with `0700`/`0600` permissions. Dictation audio is not retained by default, and transcript/audio/clipboard content is never written to diagnostic logs.
- **Model provenance:** See [`Support/ThirdPartyNotices.md`](Support/ThirdPartyNotices.md) for upstream attributions and the open license review gate on the Sortformer Core ML export.

## Documentation

- [Brand artwork, asset generation and compatibility notes](docs/brand.md)
- [Product scope and architecture](docs/architecture.md)
- [Implementation plan & verification status](docs/implementation-plan.md)
- [Test plan](docs/test-plan.md) and [test fixtures](Fixtures/FIXTURES.md)
- [Acceptance and release checks](docs/acceptance.md)
- [Hex and FluidVoice comparison](docs/reference-apps.md)
- [Third-party and model notices](Support/ThirdPartyNotices.md)
- [Planning inputs](docs/plan-inputs/) (Fable, Astra, and Neon)
