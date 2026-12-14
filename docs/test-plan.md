# Test plan

Status: **Tier 0 and core Tier 1 Core ML checks passed natively on 2026-12-01** on Apple Silicon (macOS 27.0.1, Swift 6.4) with provisioned weights (`Scripts/provision-models.sh --i-am-approved`) and synthetic speech/multi-speaker WAVs (see table below). LibriSpeech/AMI corpus WER/DER and interactive GUI/TCC Tier 2/3 checks remain to be run by the user.

Sources: [Neon §8](plan-inputs/neon.md#8-test-design), [acceptance](acceptance.md),
[implementation plan §5 and §7](implementation-plan.md).

Every recorded run states: commit SHA, Mac model, macOS version and build, `swift --version`,
`Support/ModelManifest.json` SHA-256 and the `lvtool assets verify` output (model hashes). Use
`Scripts/build-record.sh` for the candidate bundle.

## Tiers

| Tier | Needs | Runs on |
| --- | --- | --- |
| 0 | `swift test` only: no microphone, no TCC, no models, no GUI | any approved arm64 macOS 26 runner or VM |
| 1 | Real Core ML with provisioned weights (`LV_MODELS_DIR`), networking disabled | approved runner or VM (no ANE timing claims from a VM) |
| 2 | A logged-in GUI session with TCC grants (Microphone, Accessibility, System Audio) | approved VM or Mac |
| 3 | Bare metal: ANE/GPU timing, real audio devices, Apple Intelligence "available" path | approved Apple Silicon Mac |

Neon's input numbers its headless tier "Tier 1"; this plan uses the implementation plan's
numbering (headless = tier 0).

## Tier 0: headless suites (`swift test --parallel`)

One Swift Testing target per module (names as in `Package.swift`). Suites that need real models
are named `Integration…` and self-skip unless `LV_MODELS_DIR` is set.

| Test target | Owner | What it must cover |
| --- | --- | --- |
| `LVCoreTests` | Lead | `HostTime` tick/nanosecond round trip on the host timebase (the 1/1 and 125/3 near-`UInt64.max` cases are **not yet covered**: needs a timebase-injectable helper); `seconds(since:)` sign; `ModelError.exitCode` mapping (3/4/5/6); `JSONValue` round trip |
| `LVModelAssetsTests` | A | Manifest validation (schema version, arm64, unsafe/absolute/`..` paths, case-folded duplicates, 64-hex SHA-256, file-vs-directory); verification: happy path, not provisioned, missing file, wrong size, wrong hash with same size, unexpected file, `.DS_Store`, unexpected directory, symlinked file, symlinked component directory, first-root authority, candidate/approved/unknown approval policy, streaming hash over >4 MiB; import: success, bad source keeps previous copy, unexpected file rejected before copy, replace, approval enforced; committed manifest decodes and totals 464,413,247 B for ASR. `Integration` suite verifies real assets |
| `LVStorageTests` | A | Atomic write (`0600`, `0700`, no temp left, failure before rename keeps old file); versioned envelopes and `unsupportedSchema`; settings defaults and round trip; bounded, ordered history and newer-schema refusal; track placement math (contiguous, jitter, forward gap, overlap, pre-origin); CAF header, encode/decode, open-ended (`kill -9`) file, partial trailing sample, resume after crash; meeting create/update, publish switches `current`, cancelled publish keeps previous `current`, publish never touches `tracks/` or `edits.json`, invalid `current` pointer ignored, list/delete/purge, retention cutoffs |
| `LVDSPTests` | B1/B2 | Silence gate RMS thresholds; pause finder; Sortformer log-mel structure (frame count, silence floor, 1 kHz peak bin, filterbank normalisation); echo/bleed classifier on synthetic delayed, reverberant bleed with double-talk replay (lag recovery, reverb tail, headphones, steady-tone abstention). Golden-vector parity (`Fixtures/golden/`, produced on the approved machine) is **pending**, see implementation-plan §8.1 |
| `LVInferenceTests` | B1 | Scheduler with fake engines: dictation priority over meeting units, dictation preempting a long diarization between chunks, cancellation between units, failed load rebuilds the engine, engine confinement to one thread, `queueFull`, shutdown, status stream |
| `LVParakeetTests` | B1 | TDT greedy decode on synthetic joint outputs: blank advances `max(1,d)`, `d = 0` multi-symbol bound (10/frame), 2,048/window budget error, monotonic token times, all-blank yields empty text, `▁` detokenisation, vocabulary IDs ≥ 1024 ignored; window planner boundaries are multiples of 1,280 samples; seam merger drops only time-matched duplicates (640 ms) |
| `LVDiarizationTests` | B2 | Streaming state (FIFO/cache sizes, compression scoring and tie order) against traces; turn builder hysteresis 0.60/0.40, gap bridging ≤ 160 ms, island removal < 160 ms; aligner `speaker`/`overlap`/`unknown` thresholds; saturation flag |
| `LVCaptureTests` | C | SPSC ring wrap and overflow counting; resampler frame counts and 1 kHz peak for 48/44.1/24 kHz inputs; mute excision: muted samples absent (not zeroed) from the ASR span, `MuteRange` recorded, no muted audio carried into the next job's pre-roll (dictation audio retention is not implemented yet); pre-roll and release tail bounds; gap events on simulated device change; system-audio scope planning (process/device/everything), digital-silence refresh backoff, meeting mic mute zero-fill through the source pipeline; multi-format import (WAV/AIFF/CAF/FLAC/M4A/MP4/MOV-with-video fixtures generated in a temp dir, `CAFTrackWriter` sink, cancellation). Call detection: 2 s known-app/site and 20 s generic-browser stability, 2 s dropout grace (observed absence only), 3 s call end, 60 s snooze reset, >10 s or backwards observation gap resets accumulation without ending a call; bundle-ID catalog with helper folding; call-link parsing (Meet code shape, Zoom/Teams/Webex/…); monitor with a fake probe. Calendar (fake provider, no TCC): all-day/cancelled/declined filtering, provider from URL then location then notes, 16 KB notes bound, call-to-event matching, per-event prompt suppression |
| `LVInputTests` | C | Hotkey state machine: hold ≥ 250 ms push-to-talk, tap toggles hands-free, Esc cancels from every state, Space swallowed only in hands-free with no modifiers and secure input off, own synthetic events ignored, tap-disabled re-enable |
| `LVDeliveryTests` | C | Fake pasteboard/focus/event poster: guard order, `changeCount` ownership restore, focus drift → `.held(.focusChanged)`, secure input → `.held(.secureInput)` with clipboard untouched, never a Return keycode, 25 MB snapshot cap, Paste Last re-checks gates |
| `LVTextTests` | D | Deterministic rules and dictionary (word boundaries, case), cleanup validator rejection rules (empty, length ratio, preamble, overlap, new digits/URLs/emails, fences) |
| `LVCleanupTests` | D | Fake model: disabled, unavailable, timeout (3.0 s), generation error, invalid output all return the deterministic text; input cap 1,200 chars. Meeting notes: provisional title, final title + ≤ 2-sentence summary, calendar-title fallback when disabled/unavailable, strict format validation, deadline holds when the model ignores cancellation, bounded excerpt; chapter judge `CONTINUE` / `NEW: <title>` parsing |
| `LVDictationTests` | D | Coordinator with fakes: stale `JobID` never delivered (superseded result kept for Paste Last), cancel tombstone, rapid repeat, missing-model state, history append, `onPipelineEnded` (hotkey `finalizingEnded()`) reported once per terminal outcome; a late pipeline never clobbers a rapid-repeat session |
| `LVMeetingsTests` | D | Finalize with fakes: per-track diarization namespacing, bounded ASR units cut at pauses, cancel keeps tracks and previous output, edits overlay by stable IDs, export Markdown/SRT/JSON; default-on bleed suppression drops mic copies of the far end but keeps local speech; mid-meeting mic mute forwarding and level-warning suppression. Re-anchoring edits after a reprocess is **not implemented** (orphaned edits are kept and counted). Live chapters: 3-minute windows, new/continue/nil judgements, silent windows skip the judge, chapter cap, final partial window, serialized tracker; header intelligence fields decode from pre-existing files and persist through `MeetingSession` |

Tier 0 commands (docs/implementation-plan.md §7):

```sh
sw_vers; uname -m; swift --version; git rev-parse HEAD
Scripts/check-deps.sh
swift build -c debug -Xswiftc -warnings-as-errors
swift test --parallel
# Command Line Tools only (no Xcode): add
#   -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
Scripts/check-no-network.sh
```

| Check | Pass criterion | Evidence recorded |
| --- | --- | --- |
| T0-1 `Scripts/check-deps.sh` | prints `OK: zero package dependencies` | 2026-11-21 (`73e357d`, macOS 27.0.1 arm64, Swift 6.4): `OK: zero package dependencies` |
| T0-2 debug build with warnings as errors | exit 0 | 2026-11-21 (`73e357d`): exit 0 (debug and release) |
| T0-3 `swift test --parallel` | all suites pass; `Integration…` suites reported as skipped | 2026-11-21 (`73e357d`, with CLT plugin path): 352 tests in 14 binaries pass (4/4 runs, no flakes) |
| T0-4 `Scripts/check-no-network.sh` (source gates) | `OK` | 2026-11-21 (`73e357d`): `OK` (source and bundle gates) |

### Audio route recovery regression

Run the following from the package root, once per sanitizer, without overlapping other heavy workloads. On a Command Line Tools host add the testing plugin flags shown above.

```sh
qa=$(mktemp -d)
for kind in address thread; do
  swift test --no-parallel --scratch-path "$qa/$kind" --sanitize="$kind" \
    --filter 'LVCaptureTests|LVMeetingsTests' || exit 1
done
swift test --filter 'NativeCaptureStressTests|MicrophoneTapLifecycleTests|EngineRebuildBudgetTests|failedMicrophoneRetapKeepsWritingSystemAudio'
```

These tests inject Swift errors, invalid formats, partial audio buffers, concurrent stops and scripted track loss. They do not throw Objective-C exceptions, access a microphone or simulate the HAL's internal device rebinding. With Swift 6.4 and the macOS 27 SDK on macOS 27, check that the release executable imports `installAudioTap` (`nm -u <binary> | swift demangle | grep installAudioTap`). On older configurations fresh starts still use the legacy API; changed formats must fall back to a bounded fresh engine instead of reinstalling on the existing graph. Swift error handling is not a general Objective-C exception boundary.

On an approved device with consent and synthetic speech, exercise macOS 26 and 27 separately. Use the default input, a selected non-default USB mic and a Bluetooth headset. Repeat while idle, dictating, recording both tracks, and stopping. Switch default output rapidly, switch the same device's rate or headset profile, and unplug/reconnect the selected input. Include a session longer than 46 minutes. Check for no abort, stuck microphone indicator or restart loop, correct device selection, no stale sound or mute state in a second meeting, and time-aligned audio around each gap. Verify that an unrecoverable mic error is visible while healthy system audio continues through Stop and finalization. Do not change TCC or Accessibility settings for this test.

## Tier 1: real models, networking disabled

Preconditions: weights provisioned with `Scripts/provision-models.sh` on an approved machine and
copied to the runner; fixtures provisioned per `Fixtures/FIXTURES.md`; network interfaces down.

```sh
export LV_MODELS_DIR="$HOME/Library/Application Support/LocalVoice/Models"
swift run -c release lvtool assets verify
swift run -c release lvtool transcribe Fixtures/audio/librispeech-1089-134686-0000.wav --expect-file Fixtures/audio/librispeech-1089-134686-0000.txt --max-wer 0.08
swift run -c release lvtool transcribe Fixtures/audio/silence-5s.wav --expect-empty
swift run -c release lvtool transcribe Fixtures/audio/long-70s.wav --assert-monotonic
swift run -c release lvtool diarize Fixtures/audio/ami-excerpt.wav --min-speakers 3
swift run -c release lvtool bench --runs 5
LV_MODELS_DIR=/nonexistent swift run -c release lvtool transcribe Fixtures/audio/silence-5s.wav  # exit 3
LV_MODELS_DIR="$LV_MODELS_DIR" LV_FIXTURES_DIR="$PWD/Fixtures/audio" swift test --filter Integration
```

| Check | Pass criterion | Evidence recorded |
| --- | --- | --- |
| T1-1 `lvtool assets verify` | both components `OK`, exit 0; output attached | 2026-12-01 (`0d2e2ec`, macOS 27.0.1 arm64): `asr` (21 files, 464,413,247 B, 0.2 s) and `diarizer` (11 files, 255,250,294 B, 0.1 s) both `OK` |
| T1-2 LibriSpeech transcript | WER ≤ 0.08, exit 0 | Partial (2026-12-01): 8.08 s macOS `say` speech clip transcribed word-perfect; LibriSpeech corpus fixture pending |
| T1-3 silence | empty text / rejected as silence, exit 0 | 2026-12-01 (`0d2e2ec`): 5.00 s silence rejected as empty, exit 0 (0.251 s) |
| T1-4 70 s long-form | monotonic word times, no seam drops/duplicates against `long-70s.txt`, exit 0 | Partial (2026-12-01): 33.94 s 3-window clip word-perfect & monotonic in 0.457 s (RTF 0.013); 70 s LibriSpeech fixture pending |
| T1-5 AMI diarization | ≥ 3 distinct speakers; DER recorded with stated collar/overlap rules | Partial (2026-12-01): 33.94 s 3-speaker clip detected all 3 speakers + re-identified returning speakers (93.0–99.7% conf) in 2.34 s; AMI DER pending |
| T1-6 bench | cold and warm times per compute unit recorded (VM numbers are not latency evidence) | 2026-12-01 (`0d2e2ec`, bare-metal Apple Silicon): 10 s audio cold load 0.260 s, warm mean 0.036 s (RTF 0.0036) |
| T1-7 missing models | exit 3 with "model missing" | |
| T1-8 wrong hash | flip one byte in a copy of `parakeet_vocab.json` under a scratch `LV_MODELS_DIR`: `assets verify` exits 4 | |
| T1-9 unexpected file | add a file to a scratch copy: exit 5 | |
| T1-10 `swift test --filter Integration` | passes | |

## Tier 2/3: manual checklist (1:1 with docs/acceptance.md)

Each subsection is one row of `docs/acceptance.md`. A row passes only when every check in it has
evidence recorded.

### A1. Package and model supply chain

```sh
swift build -c release --product LocalVoice -Xswiftc -warnings-as-errors
Scripts/make-app.sh release "Local Voice Verification"
codesign --verify --strict --verbose=2 build/BellaVox.app
codesign -d --entitlements - build/BellaVox.app
Scripts/check-linkage.sh build/BellaVox.app
Scripts/check-no-network.sh build/BellaVox.app
Scripts/build-record.sh > build/BUILD-RECORD.json
```

| ID | Check | Tier | Pass criterion | Evidence recorded |
| --- | --- | --- | --- | --- |
| A1-1 | Signed app built with a stable self-signed identity | 2 | `codesign --verify --strict` passes; hardened runtime flag present | |
| A1-2 | Entitlements | 2 | exactly `com.apple.security.device.audio-input`; no network, sandbox, JIT or library-validation exceptions | |
| A1-3 | Linked libraries | 2 | `check-linkage.sh` OK: one arm64 Mach-O, only `/System/Library` and `/usr/lib` | |
| A1-4 | Embedded components | 2 | `find build/BellaVox.app -type f` lists the two executables, `Info.plist`, manifest, notices, icon, artwork and `_CodeSignature/CodeResources` | |
| A1-5 | Dependency notices | 2 | `ThirdPartyNotices.md` in Resources matches repo copy (SHA-256 in build record); diarizer license release gate still open or resolved and recorded | |
| A1-6 | Model revisions and hashes recorded | 1 | build record + `assets verify` output attached | |
| A1-7 | Missing, wrong, unavailable models fail clearly in the app | 2 | app shows a "model missing"/"model invalid" state naming the component; dictation does not start; no crash | |
| A1-8 | No installer, downloader or endpoint tooling | 2 | bundle inventory (A1-4) and source gate show none | |

### A2. Local speech

| ID | Check | Tier | Pass criterion | Evidence recorded |
| --- | --- | --- | --- | --- |
| A2-1 | Known fixture transcribed with the real model | 1 | T1-2 | |
| A2-2 | Silence rejected | 1 | T1-3 | |
| A2-3 | Monotonic timings | 1 | T1-4 | |
| A2-4 | Cold and warm behaviour with networking disabled | 3 | first load after reboot and second load timed on bare metal, interfaces down | |
| A2-5 | No sockets during inference | 2 | `lsof -nP -i -a -p <pid>` empty during a dictation and a finalize | |
| A2-6 | Permission-safe fixtures; no private audio retained or logged | 2 | only `Fixtures/audio/` used; `log show --predicate 'subsystem == "app.localvoice"'` has no transcript text | |

### A3. Dictation and output

Use a non-sensitive target app (TextEdit or Notes).

| ID | Check | Tier | Pass criterion | Evidence recorded |
| --- | --- | --- | --- | --- |
| A3-1 | Configured global shortcut (hold Right Option) dictates into the target | 2 | text lands in the focused field; no Return pressed | |
| A3-2 | Cancel (Esc) during recording and during transcription | 2 | nothing pasted; HUD shows cancelled | |
| A3-3 | Focus change mid-transcription | 2 | outcome `.held(focusChanged)`; text available via Paste Last; nothing typed into the new app | |
| A3-4 | Rapid repeat (second press while the first is still transcribing) | 2 | only the latest dictation is pasted; the superseded one is never pasted and is offered by Paste Last only if newer results do not exist; no stale paste | |
| A3-5 | Clipboard changed mid-delivery | 2 | user's new clipboard is not overwritten by the restore | |
| A3-6 | Secure input field (password field or Terminal Secure Keyboard Entry) | 2 | `.held(secureInput)`; clipboard untouched | |
| A3-7 | Recovery: Paste Last and Copy Last | 2 | both work after a held outcome and re-check the gates | |
| A3-8 | Hands-free mute boundary absent from inference input | 2 | speak a marker word while holding Space: absent from transcript | |
| A3-9 | Hands-free mute boundary absent from retained audio | 2 | **Blocked in this build:** dictation audio retention is not implemented (setting is inert). Until then verify via the `LVCaptureTests` excision tests and that no dictation audio file is written | |
| A3-10 | Permission denied/revoked (Microphone, Accessibility) | 2 | clear onboarding state; no crash; re-grant recovers | |
| A3-11 | Escape right after a dictation pasted | 2 | Esc reaches the frontmost app immediately (not swallowed by BellaVox) | |

### A4. Apple Intelligence

| ID | Check | Tier | Pass criterion | Evidence recorded |
| --- | --- | --- | --- | --- |
| A4-1 | Available path | 3 | cleanup applied within 3.0 s on bare metal with Apple Intelligence enabled | |
| A4-2 | Unavailable (disabled in System Settings or ineligible device/VM) | 2 | Settings shows the reason; dictation delivers deterministic text | |
| A4-3 | Explicitly disabled in the app | 2 | model never called; deterministic text delivered | |
| A4-4 | Timeout or generation failure (fault-injection build flag or long input) | 2/3 | deterministic text delivered; no hang | |
| A4-5 | Invalid output rejected by the validator | 0 + 3 | `LVTextTests` validator suite + one observed fallback on device | |
| A4-6 | Disabling it does not break dictation | 2 | A3-1 passes with cleanup off | |

### A5. Meetings

| ID | Check | Tier | Pass criterion | Evidence recorded |
| --- | --- | --- | --- | --- |
| A5-1 | Independent tracks | 2/3 | `Meetings/<id>/tracks/microphone.caf` and `systemAudio.caf` exist, 16 kHz mono, same timeline origin | |
| A5-2 | Timestamps after a capture interruption | 3 | device switch or sleep mid-meeting: gap recorded in `meeting.json`; post-gap times correct | |
| A5-3 | Intentional fixture gap | 1 | synthetic 2.0 s gap fixture (`Fixtures/FIXTURES.md`): post-gap times shifted by exactly 2.0 s | |
| A5-4 | Individual speaker attribution on a licensed multi-speaker fixture | 1/3 | AMI excerpt played through system audio: ≥ 3 distinct `Speaker N` labels on the system track; overlap/unknown shown, not guessed | |
| A5-5 | Tracks survive `kill -9` mid-recording | 2 | both CAF files readable afterwards; duration ≈ recorded time | |
| A5-6 | Text edit | 2 | edit persists across relaunch | |
| A5-7 | Rename and merge speakers | 2 | persist across relaunch and reprocess | |
| A5-8 | Segment playback | 2 | plays the segment's time range from the right track | |
| A5-9 | Export Markdown, SRT, JSON | 2 | files open and match the edited transcript | |
| A5-10 | Cancelled reprocess keeps raw tracks and previous output | 2 | tracks byte-identical; previous transcript still shown; edits intact | |
| A5-11 | Dictation during finalize | 3 | dictation latency stays within its bound while a meeting finalizes | |

### A6. Deployment boundary

| ID | Check | Tier | Pass criterion | Evidence recorded |
| --- | --- | --- | --- | --- |
| A6-1 | Clean managed-style Mac or approved VM, networking disabled | 2 | install by copying the zipped app (`ditto -c -k --keepParent`); no quarantine stripping; app launches | |
| A6-2 | Permission matrix | 2 | grant / deny / revoke for Microphone, Accessibility, System Audio Recording: each documented with the observed behaviour | |
| A6-3 | No telemetry, cloud processing or local HTTP service | 2 | `lsof -nP -i` shows no sockets for the app; `check-no-network.sh <app>` OK | |
| A6-4 | Logs carry no content | 2 | `log show --predicate 'subsystem == "app.localvoice"' --last 1h` contains no transcript, clipboard or window title text | |
| A6-5 | Final deep review on the exact candidate SHA, fixes re-reviewed | n/a | review record linked | |

## What fakes do not prove

Tier 0 suites run against `LVTestSupport` fakes and synthetic signals. They prove orchestration,
state machines, math and file-format behaviour only. A tier 0 pass is **not** evidence for any of
the following, each of which needs the tier listed:

| Not proven by fakes | Needs |
| --- | --- |
| Real ASR accuracy (WER), punctuation, hallucination on silence or noise | 1 |
| That the Core ML exports load, run, and match the assumed input/output contracts | 1 |
| Real diarization quality (DER), overlap recall, the four-speaker ceiling in practice | 1 |
| Mel frontend and Sortformer cache parity with the reference implementation | 1 (golden vectors) |
| ANE/GPU residency, cold-start specialization time, warm latency, peak memory | 3 |
| Real TCC prompts, denials and revocations, including System Audio Recording | 2 |
| `CGEventTap` behaviour under WindowServer, Space swallowing, `IsSecureEventInputEnabled` | 2 |
| Real target-app paste behaviour (Electron, Terminal, Safari, non-QWERTY layouts) | 2 |
| Real audio devices: Bluetooth route changes, sample-rate switches, sleep/wake gaps | 3 |
| Core Audio process tap behaviour and its fallback to mic-only | 3 |
| Foundation Models availability, latency, refusals, memory contention with ASR | 3 |
| Offline behaviour of the whole app on a clean managed-style machine | 2 |
| That the CAF files written by `CAFTrackWriter` play in other Core Audio clients | 2 (open a track in QuickTime/`afinfo`) |

Corollary: the code in this repository is a review candidate until the tier 1 to 3 rows above
have evidence. Do not describe it as tested, and do not cite another project's benchmarks as
ours.
