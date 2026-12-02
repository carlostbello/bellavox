# Meetings: Local Voice vs Hex vs FluidVoice (+ FluidAudio)

Research-only investigation (December 2, 2026). No Local Voice code was changed. Upstream repos were read as data: nothing from them was built or run. Every synthetic result below says whether it came from Local Voice's **production path**, a **replica**, or a **re-implementation** of an upstream rule.

The complaint was: *"Local meeting stuff seems kinda broken, redundant stuff, weird behavior when there's mic feedback."* We don't know what the user actually heard. This report links symptoms to code only where a synthetic run reproduces the behaviour. Everything else is labelled a hypothesis.

**Summary**

- **No real-time echo cancellation.** Local Voice records the mic raw. Echo is handled only after transcription, by deleting whole mic segments using energy envelopes. Hex does the same and has no AEC either. FluidVoice runs WebRTC AEC3 on by default, labelled pre-production, with system audio as the reference.
- **Cases our classifier gets wrong.** Production-path runs with fake ASR reproduce every failure the earlier replica found:
  - quiet double-talk is dropped;
  - a short backchannel is dropped;
  - duplicates survive when the mic is 400 ms ahead of the system track or 1 s behind it;
  - duplicates survive after long mutes;
  - your own voice echoed back by the far end stays duplicated;
  - a howl tone is kept as speech;
  - a sentence mixing your words with bleed keeps all the bleed text.
- **Two cheap, first-party fixes stand out:**
  - Leave digitally silent mic frames (mute, gaps) out of the coupling estimate. This fixed all long-mute duplicates on the synthetic set.
  - Decide over shorter spans than a whole segment, roughly word-sized windows. This removed most duplicated text in the mixed and misaligned cases.
- **Some losses need AEC.** No energy or text rule recovers local speech that is quieter than the bleed. That takes real echo cancellation: Apple voice processing (first-party) or AEC3/LocalVQE (third-party). Choosing between them needs real recordings.
- **Redundant UI.** The menu, capsule, finished card and Meetings window repeat the same warnings, and some of those messages stay up after the meeting they describe.

---

## 1. Pins and provenance

| Repo | URL | Branch/tag | Full SHA | Commit date | License | What was verified on the active path |
|---|---|---|---|---|---|---|
| Local Voice (ours) | local worktree | `handoff/user-s-new-request-quick-fix-req-t9waqk` | `aa31d1f130b41afac219b51276421f70ef2a8997` | 2026-12-02T09:49:03-08:00 | (project) | `Composition.swift:109` builds `MeetingCaptureEngine()` (scope `.everything`). `Composition.swift:170` builds `MeetingFinalizer` with the default `EchoSuppression()` (enabled, default parameters). No settings toggle for echo. All citations are at this commit; the worktree had no uncommitted meeting changes. |
| Hex (current) | github.com/anomalyco/hex | `dev` (default) | `82d4223c789fb76cf98210ba5266bd3524518f98` | 2026-12-02T20:36:58Z | MIT | The Rust rewrite. GitHub describes it as "Local voice dictation for mac, windows and linux". Meetings are off in release builds until enabled, and always on in developer builds (`src/app_settings/meetings.rs:407,431`). Echo suppression is unflagged and always runs. Mic opens with `voice_processing: false` (`src/audio/open.rs:521`). System capture is a global mono tap excluding Hex only (`src/meeting/macos/tap.rs:176`, `src/meeting/capture.rs:342 let _ = application;`). |
| Hex (legacy) | github.com/kitlangton/Hex | `main` (archived) | `3e300721b8784ea19ede0359d8fbcca94cfb6a04` | 2026-10-14T14:42:37-07:00 | MIT | Archived; its description points to anomalyco/hex. Grep finds **no meeting or echo code**. So `EchoBleedClassifier`'s "ported from Hex" (`Sources/LVDSP/EchoBleedClassifier.swift:4`) can only refer to the Rust rewrite's `src/meeting/echo.rs`. Its constants match that file (§4). |
| FluidVoice | github.com/altic-dev/FluidVoice | `main` | `69dd1b1431976c1e0fe07d0d50dd608fc7c8d395` | 2026-11-30T20:39:12-08:00 | GPL-3.0 (ideas only, no code reuse) | "FluidMeet" is default-on (`Persistence/SettingsStore.swift:2197`), arm64, macOS 15+. The backend is always `parakeetNemotron` for new attempts (`Backend/MeetingTranscriptionBackend.swift:25-30`). AEC3 is on unless `FLUIDVOICE_DISABLE_AEC3=1`, with a "TODO: Remove this escape hatch once direct AEC3 has completed real-meeting testing" (`Services/Meeting/MeetingCaptureEngine.swift:2842-2843`). |
| FluidAudio (as FluidVoice pins it) | github.com/altic-dev/FluidAudio (fork of FluidInference/FluidAudio) | revision pin (no tag) | `386f7195670b77f2954c7ee143ec63fcb50b6c3b` | 2026-10-24T23:40:05-07:00 | Apache-2.0 | Pinned identically in `Package.swift:15`, `Package.resolved` and `Fluid.xcodeproj/project.pbxproj:1614-1617`. GitHub compare: **58 ahead / 521 behind** upstream `main`, merge-base `f3dba78a23cb706d01c889bd54f7efd26871e82e` (2026-03-28). |
| FluidAudio (upstream latest) | github.com/FluidInference/FluidAudio | `main` | `5be40c5efd544dfa8dcc6feea22c8068e5a10763` | 2026-12-01T01:17:21-05:00 | Apache-2.0 | Diffed against the pin for the parts on FluidVoice's meeting path (§3, §4). |
| WebRTC (vendored by FluidVoice) | Google WebRTC via `Vendor/WebRTCAudioProcessing` | — | `d9bd07ba5f614156021df666ba4052ac73cf7953` (per `Metadata/manifest.json`) | 2026-09-11 | BSD-3 + PATENTS | Not cloned. Bridge configuration read from `BridgeSources/fluid_aec3_bridge.cc:23-52`. |

The upstream clones are shallow, under `.../2aa62988-.../scratchpad/upstreams/` (full path in §7). The detailed upstream reading notes used for this report are `hex-notes.md` and `fluid-notes.md` in the session scratchpad (paths in §7). I spot-checked the key claims against source: Hex's `echo.rs` constants and `locality`/`assess`, `transcript.rs suppress_microphone_utterances`, `open.rs:521` and `tap.rs:176`, and FluidVoice's `MeetingEchoDetector` thresholds, `wordContextSeconds`, the AEC3 kill switch, the `fluidMeetEnabled` default, and `isEcho` retention in the exporter.

---

## 2. Pipelines

### Local Voice (aa31d1f)

```
detection  CallDetector (who holds the mic; known app 2 s, browser 20 s, dropout 2 s, ended 3 s, snooze 60 s)
           + CalendarMeetingMonitor (EventKit, optional) ──► offer capsule (never auto-starts)
start/stop menu "Start/Stop Meeting (MM:SS)" | capsule Stop | offer "Record" | quit handler stops (no finalize)
capture    mic: AVAudioEngine inputNode tap, raw (NO voice processing)        MicrophoneEngineHost.swift:17-31
           sys: Core Audio process tap, stereo GLOBAL minus Local Voice       SystemAudioTap.swift:79-93
                (.processes / .device scopes exist; app never selects them)    Composition.swift:109
timestamps both host-time stamped at the source (AVAudioTime.hostTime / IOProc inputTime)
           ─► canonical 16 kHz mono ─► TrackPlacement (±2 ms tolerance, zero-fill gaps, trim overlap)
buffering  SPSC rings ─► MeetingEventSink (bounded; overflow ⇒ TimelineGap(.overflow)); CAF Int16, fsync 5 s
mute       MeetingMuteGate zeroes mic samples (timeline continues); ranges NOT persisted to the header
AEC        none
VAD        none; ASR over the whole track in ≤30 s units cut at the quietest 100 ms   ASRUnitPlanner.swift:9
ASR        Parakeet (Core ML) per unit, after stop only (no live transcript)
diarize    Sortformer per track ─► SpeakerAligner (cov ≥0.5, mean ≥0.5, margin 0.15, overlap 0.3)
segments   SegmentBuilder: split on attribution change, pause >1.5 s, gap, sentence end, >30 s
echo       EchoBleedClassifier per MIC segment ─► drop whole segment if "bleed"   MeetingFinalizer.swift:152-159
           (system segments never touched; suppressed segments not stored; count only logged)
storage    raw tracks never modified; derived transcript published atomically; Reprocess re-runs finalize
UI         menu bar timer + menu (levels/warnings/Start-Stop), capsule (recording/offer/finished),
           Meetings window (editor, per-segment playback, export md/srt/json, notes, chapters)
```

### Hex (anomalyco/hex@82d4223, macOS)

```
detection  mic-holder polling + browser tab probe (2 s / 20 s), calendar reminder (EventKit), Ask/Always/Never per provider
capture    mic: cpal raw stream following the call app's input device (voice_processing:false)
           sys: Core Audio tap, MONO GLOBAL minus Hex (per-app/device only via Labs › Choose meeting audio),
                ScreenCaptureKit fallback after 3 tap failures; aggregate drift compensation on
timestamps mic: capture timestamps mapped by min observed delay; sys: arrival time (25 ms drain); pad gaps ≥1 s
mute       Labs: zero mic samples in place
AEC        none for meetings (Apple VP only for dictation's Labs › Voice isolation)
chunking   rolling during the call: pause-cut chunks 3/6/10 s, 2 s overlap only on hard cuts,
           −60 dB gate + Silero (p ≥0.4) skip; final pass REUSES rolling text, re-transcribes only incomplete tracks
echo       energy signal (echo.rs) Local/Bleed/None ─► utterance grouping (≤700 ms) ─► text fallback when None
           (≥60 % fuzzy token overlap within ±1.5 s); ≥3-word Local sentences rescued; <3-word entries in an
           echo utterance always dropped; live AND final; dropped lines deleted; count stored in manifest
speakers   mic = "You", system = "Them"; Labs: Slack-huddle names + CAM++ voiceprints (RAM only)
storage    WAVs + rolling ndjson + final ndjson/md + exported Markdown; crash recovery reruns final pass
UI         one controller state feeds menu bar + capsule; mute notice replaces the silence warning
```

### FluidVoice (altic-dev/FluidVoice@69dd1b1) + FluidAudio fork @386f719

```
detection  Core Audio running/IsRunningInput per process + AX window/URL; prompt only; no calendar
capture    ONE ScreenCaptureKit stream: .audio = meeting app (per-app/window by default; "systemAudio" = all but self)
                                        .microphone = SCK captureMicrophone (same clock, 48 kHz)
route      HAL listener, 0.75 s settle; headphone terminal ⇒ no AEC ("acousticallyClosed"); speaker (incl. BT) ⇒ AEC
AEC        WebRTC AEC3 (10 ms frames, render = app audio mono, paired by identical PTS ±1 sample,
           internal delay estimator, NS/AGC/HPF off, "speech-protection-v2" near-end tuning,
           2 s warm-up; failure ⇒ "unfiltered" + warning). Recorded mic track = AEC output.
storage    60 s float32 CAF chunks + fsynced ledger; gaps >0.5 s rotate chunks (no zero-fill)
live       2× Parakeet EOU 120M streaming (160 ms) captions, ≥8 GB RAM, live text-echo filter (captions only)
final      per track Sortformer (fork's Nemotron-3 8-slot config) ─► per epoch Parakeet TDT ("Fluid Speech Pro"/v3), no VAD
           words outside diarizer activity dropped; text-containment echo verdict PER MIC WORD (±2 s)
           ─► echo words flagged isEcho (kept in session, excluded from export by default); "Speaker N" (no "You")
UI         recording/result canvases, pill, captions panel, menu bar, home list; summaries (cloud or on-device); no chapters
```

---

## 3. Feature matrix

Legend: **S** = stable/default, **X** = experimental, Labs, flagged or debug. "FA pin" is FluidAudio @386f719 and "FA latest" is @5be40c5. Columns are Hex / FluidVoice app / FA pin / FA latest / Local Voice. FluidAudio supplies only ASR, diarization, VAD and enhancement primitives, so app-level rows are "n/a" for it.

| Topic | Hex | FluidVoice app | FA pin | FA latest | Local Voice |
|---|---|---|---|---|---|
| Meeting detection & calendar | S: mic-holder + browser probe (`detection.rs:23-41`: 2 s/20 s/60 s/3 s); calendar reminder (EventKit, `calendar.rs`); Ask/Always policy; auto-stop rules (`watcher/call_end.rs:39`) | S: `MeetingAutoDetector` (Core Audio + AX), prompt only; no calendar | n/a | n/a | S: `CallDetector.swift:167` (2 s / 20 s browser / 2 s dropout / 3 s ended / 60 s snooze); `CalendarMeetingMonitor` names the meeting; offer only (`AppModel.swift:1023-1053`) |
| Manual start/stop | S: menu, capsule, CLI; shortcut X | S: ≥5 surfaces each, `startReservation` dedupes | n/a | n/a | S: menu `LocalVoiceApp.swift:121`, capsule `MeetingCapsuleView.swift:254`, offer `:285`; start guarded by `startingMeeting` |
| Capture route & scope | S: global mono tap minus self (`tap.rs:176`); SCK fallback; per-app/device X | S: SCK per-app/window by default (`MeetingCaptureEngine.swift:788-857`); global only in systemAudio mode | n/a | n/a | S: global stereo tap minus self (`SystemAudioTap.swift:83`); `.processes`/`.device` implemented but unused (`Composition.swift:109`) |
| Timestamps & sync | mic capture-ts (min-delay), sys at arrival; pad ≥1 s gaps; tap drift comp | single SCK clock; per-producer offset; AEC pairing ±1 sample | n/a | n/a | both host-time at source (`MicrophoneEngineHost.swift:83`, `SystemAudioTap.swift:604-605`); `TrackPlacement` ±32 samples; tap drift comp (`SystemAudioTap.swift:292`) |
| Buffer/drop recovery | 128-packet channel, drops counted; stall 3 s → reopen; crash recovery reruns final | 128-slot writer; 60 s chunks + fsynced ledger; recovery + retry processing | n/a | n/a | bounded sink → `.overflow` gaps; CAF open-ended + fsync 5 s; resume after crash (`CAFTrackWriter.swift`) |
| Mic mute | X (Labs): zero-fill | **none** (mic keeps recording while muted in Zoom) | n/a | n/a | S: `MeetingMuteGate` zero-fill (`MeetingCaptureEngine.swift:118-136`); ranges not persisted |
| Headphones/speakers/BT, rate/device changes | no explicit headphone detection (coupling decides); route listeners with debounced tap swap; mic follows call app's input | route classifier: headphones ⇒ no AEC; BT speaker ⇒ AEC; non-48 kHz ⇒ AEC fails to "unfiltered" | n/a | n/a | no headphone detection (coupling decides); tap rebuilt on default-output or nominal-rate change (`MeetingCaptureEngine.swift:299-347`); mic restarts on `AVAudioEngineConfigurationChange` (`:219-242`) |
| **Real AEC with far-end reference** | **none** for meetings (`open.rs:521`) | **S (pre-production)**: WebRTC AEC3, reference = per-app SCK audio; Apple VPIO only with kill switch + built-in speakers | none | **X: `LocalVqeManager` (beta neural AEC+NS+dereverb, 16 kHz, far-end ref)** — FluidVoice doesn't use it | **none** (raw `AVAudioEngine`, no `setVoiceProcessingEnabled`) |
| Post-transcript echo/duplicate filtering | S: energy signal + text fallback, utterance/sentence granularity, live + final (`echo.rs`, `transcript.rs:597-666`) | S: text containment per mic word (`MeetingUnitEchoVerdictProvider.swift:45-148`, `MeetingEchoDetector.swift:5-47`); legacy energy scorer inactive | n/a | n/a | S: energy only, whole mic segment (`EchoBleedClassifier.swift:364-429`, `SegmentBuilder.swift:137-149`) |
| Double-talk / short / quiet speech | Local if share ≥0.5; burst rule; <3-word entries inside echo utterances always dropped | AEC3 near-end protection; text rule never touches <4-word phrases | n/a | n/a | keep if ≥5 local frames (100 ms) anywhere in segment |
| Mic echo path fit | lag −15..+30 frames, ±60 s window, 10 s blocks; reverb 8 fr/1.5 dB; gain = max(before, after) | AEC3 internal delay estimator (no stats exported) | n/a | n/a | lag −15..+30, 60 s window (±30 s) every 10 s; reverb 8/1.5; gain from ±5 s context |
| Remote echo of your own voice | not handled (system lines never filtered) | not handled; text rule may delete your **mic** words instead | n/a | n/a | not handled (system segments never filtered) |
| Howl / feedback | nothing | nothing (AEC3 incidental) | nothing | LocalVQE incidental (untested) | nothing |
| VAD | S: −60 dB gate + Silero 0.4 to skip ASR | none on meeting path (diarizer activity gates words) | Silero (unused by meetings) | Silero + beta FSMN | none |
| ASR chunking / redundant inference | rolling chunks, final reuses rolling; only incomplete tracks re-run | live EOU + full final re-run (redundant by design) | `AsrManager` sliding window | + seam-gap repair, parallel chunks, disk-backed | full tracks after stop, ≤30 s units; muted/silent spans still transcribed |
| Speaker attribution | mic = You, system = Them; X: Slack names + CAM++ | Sortformer per track (8 slots), "Speaker N", no "You" | Sortformer + fork Nemotron config | Nemotron3Diarizer (GA), CAM++ (beta) | Sortformer per track; badges "Mic"/"System" (`MeetingDocumentModel.swift:80-85`) |
| Rolling/live vs final | live rolling transcript (mic lines wait for system coverage) | live captions (memory only) + final | n/a | n/a | final only |
| Durable artifacts & reprocess | count of suppressed only; no user reprocess (debug CLI) | echo words kept with `isEcho` (`MeetingModels.swift:810`); retry processing | n/a | n/a | raw tracks kept (90 days default); Reprocess button (`MeetingsView.swift:349`); suppressed segments **not stored** |
| Playback | not examined | per-segment | n/a | n/a | per segment from its own source track (`SegmentPlayer.swift`): mic playback includes bleed |
| Editor & copy/export | X: delete lines | rename/merge/reassign + undo; txt/md/json (echo excluded by default) | n/a | n/a | edit text, rename/merge/reassign, delete/restore; md/srt/json; copy transcript / agent prompt |
| Notes/chapters/summaries | title + ≤2-sentence summary; X: live chapters | summaries (cloud or on-device); no chapters | n/a | n/a | notes (title + summary) + chapters (Foundation Models), regenerated after edits |
| Warning/control duplication | single controller state; mute replaces silence warning | echo warning on two canvases; health in pill, captions, home list | n/a | n/a | see §4 D9 |

---

## 4. Divergences and verdicts

Each item compares a Local Voice file and symbol with the upstream equivalent, gives a verdict with its evidence, and links it to synthetic cases or symptoms where there is a connection.

**D1. Real AEC.** `MicrophoneEngineHost.start` (`MicrophoneEngineHost.swift:17-31`, raw input) vs FluidVoice `fv_aec3_process_10ms` and the AEC activation chain (`MeetingCaptureEngine.swift:1042-1104`), and Hex `open_meeting_input` (`voice_processing:false`).
- **Verdict:** **worse than FluidVoice and equivalent to Hex.**
- No energy or text rule in any app recovers local speech quieter than the bleed. Cases C1 and C9 fail in our production path, our replica and the Hex re-implementation alike. Only a canceller that subtracts the far-end reference can keep them.
- FluidVoice's AEC3 is on by default but self-described as pre-production (TODO at `:2842`), and its delay convergence is unobservable (stats −1). So "better" is a design verdict, not a measured one.
- Link: plausibly behind the "weird behavior with mic feedback" complaint (dropped own lines, kept duplicates). Not reproduced on real audio.

**D2. Keep rule for a segment.** Ours keeps a segment when `localFrames >= p.minLocalFrames` (5) (`EchoBleedClassifier.swift:424`). Hex's `assess` keeps at share ≥ 0.5 and drops at share ≤ 0.2 when burst < 25 (`echo.rs:257-268`).
- **Verdict:** **worse for duplicates, better for embedded short speech.** This is a trade-off.
  - *Production path:* when the system track is 400 ms behind the mic (C3b) or the mic lags by 1 s (C7b), ours keeps every bleed sentence: 12–17 spurious "local" frames at the edges clear the 5-frame bar. Hex's rule (re-implementation) drops them.
  - *Scratch variant:* switching our rule to Hex's share/burst rule fixed C3b and C7b. But it also dropped local bursts of 0.2–1.0 s embedded in a 6 s bleed segment, which the shipped rule keeps (§5, variant X).
- Link: reproduces "redundant stuff" (duplicate far-end lines) **if** real setups produce offsets outside −300..+600 ms or edge misalignment. Unverified on real devices.

**D3. Granularity.** We decide per `TranscriptSegment` (sentence or pause split, up to 30 s; `SegmentBuilder.swift:28,83`). Hex groups utterances and rescues sentences. FluidVoice decides per word with ±2 s context.
- **Verdict:** **worse for mixed segments.**
- C8 (1.5 s of your speech inside a 6 s bleed run with no sentence break): our production path keeps all 9 words, about 4.5 s of duplicated far-end text. Hex drops everything, including your words. FluidVoice's text rule drops only the matching words.
- Scratch variant: 0.5 s windows with our own energy rule isolated exactly the local windows (`xxxxKKKxxxxx`), and reduced the misalignment cases to one edge window per sentence.
- Link: "redundant stuff".

**D4. Long mute.** `EchoBleedClassifier.estimateLag` (`:247-282`) correlates mic and system envelopes including digitally silent mic frames, because muted samples are zeroed by `MeetingMuteGate`. Hex does the same and uses a wider ±60 s window.
- **Verdict:** **equivalent flaw; ours degrades less than Hex** (re-implementation).
- *Production path:*
  - 10 s mute: fine.
  - 30 s mute of 120 s: 4 of 14 bleed sentences survive (coupling 0.16 < 0.2 → `lowCoupling` keep).
  - 60 s mute: 6 of 9 survive.
- *Hex re-implementation:* 12 of 14 and 9 of 9 survive.
- *Scratch variant:* skipping mic frames at the −100 dB floor in the lag search fixed every mute case without changing any other result (§5).
- Mute ranges are not persisted to the header (`MeetingSession.swift:364-379` only toggles; `micMuteRanges()` is diagnostics). So the fix should key on exact digital silence, or start persisting the ranges.
- Link: plausible "redundant stuff after I unmuted".

**D5. Low coupling.** Ours returns `.localSpeech/.lowCoupling` (keep) (`:412-414`). Hex returns `Local` when there are ≥10 active frames, else `None`.
- **Verdict:** **equivalent in effect** (both keep). The earlier note that "abstain" differs from Hex was wording, not behaviour.

**D6. Bleed-gain estimate.** Ours takes the 35th percentile of mic − sys over **all** active system frames in ±5 s (`:397-411`). Hex uses only **loud** frames (≥ median), measured **before and after** the segment separately, takes the max, and subtracts the reverberant `remote_at` (`echo.rs:302-337`).
- **Verdict:** **unverified.** No synthetic case separated the two. Hex's comment says this keeps "a speaker mute or volume change on one side" from biasing the estimate, which is plausible for volume changes mid-call. Needs real recordings.

**D7. Remote echo of your own voice** (C5). No app filters system-track segments.
- Ours keeps both your mic line and the far end's copy (production path).
- FluidVoice's text rule (re-implementation) does the worst thing here: it deletes **your mic words** because the app track holds a causal copy within 2 s, and keeps the far end's copy under "Speaker N".
- **Verdict:** **ours is equivalent to Hex and better than FluidVoice's text layer.**
- The proper fix is to suppress a *system* segment that matches an earlier local mic segment with a short, consistent delay. Nobody implements that.
- Link: plausible "redundant stuff" when the far end has no AEC.

**D8. Howl/feedback** (C6). A 1 kHz tone in the mic over bleed: ours keeps it as local (`localEnergy`, 100/100 frames), and keeps whatever ASR emits.
- Hex drops it only incidentally, because "<3 words in an echo utterance" (re-implementation).
- **Verdict:** **equivalent (no handling anywhere).**
- A howl detector would be first-party DSP: a narrowband, high-crest spectral peak sustained over 200 ms or more. Needs recordings of actual feedback to tune.

**D9. UI and warning redundancy** (code reading; not run in the UI for this report).
- *System silence:*
  - The capsule shows it three times at once: the speaker icon in `SourceHealthIndicator`, the orange triangle (`MeetingCapsuleView.swift:211-217`) and the always-visible label (`:232-240`).
  - The menu repeats it with different wording ("⚠︎ System: no audio for N s…", `LocalVoiceApp.swift:79-91`).
  - At stop, `captureWarning` (`AppModel.swift:916-936`) goes into `lastMeetingMessage`, which is shown in the menu (`LocalVoiceApp.swift:76`), the Meetings window footer (`MeetingsView.swift:219`) and the finished capsule (`MeetingCapsuleView.swift:318`).
- *Stale messages:* `lastMeetingMessage` is cleared only by the next start or another message (`AppModel.swift:872`), so a previous meeting's warning lingers in the menu. The same field also carries delete/rename/import errors.
- *Mic silence:* the menu warns about it, but the capsule warns only through the small icon (`captureHealthWarning` ignores mic silence).
- *Mute:* the capsule shows two mute glyphs (`:205-208` plus the indicator).
- *Elapsed time:* shown three times (menu bar label, menu item title, capsule).
- Hex has one controller state, and the mute notice replaces the silence warning.
- **Verdict:** **worse than Hex, similar to FluidVoice.** Plausibly part of "redundant stuff".

**D10. Capture scope.** We use the global tap (`SystemAudioScope.everything`), although `CallDetection.appID` is known for offer-started meetings (`AppModel.swift:1068-1083`). FluidVoice records per app by default; Hex is global on macOS.
- **Verdict:** **mixed.**
- Global taps put other apps' audio (music, notifications) on the "System" track and into the transcript as remote speech. They also make it the echo reference, which is fine for bleed. C10 shows the classifier still keeps quiet local speech over other-app music.
- Per-app scope cleans the transcript, but bleed from other apps is then unexplained and would survive on the mic track.

**D11. Timestamps.** Both our sources are stamped with source host time; Hex stamps system audio at arrival; FluidVoice uses one shared SCK clock.
- **Verdict:** **ours is better than Hex in principle, worse than FluidVoice in principle.** Unverified.
- The real mic-vs-tap offset on built-in speakers, external speakers and Bluetooth speakers is unknown. It decides whether D2/C3/C7 matter in practice.

**D12. Retention of suppressed text.** `SegmentBuilder.suppressingBleed` drops segments; only a count is logged (`MeetingFinalizer.swift:156-158`). FluidVoice keeps words flagged `isEcho` and filters them at export (`MeetingTranscriptExporter.swift:5-20`). Hex keeps only a count.
- **Verdict:** **worse than FluidVoice.** A wrong drop (C1, C9) cannot be seen or restored in our editor, even though the editor already supports `deleteSegment`/`restoreSegment` (`MeetingDocumentModel.swift:42-44`).

**D13. Redundant inference.**
- Ours transcribes every sample of both tracks, including muted zeros and silent system audio (`ASRUnitPlanner` has no gate).
- Hex skips chunks below −60 dB or without Silero speech, and reuses rolling text.
- FluidVoice transcribes everything twice (live, then final).
- **Verdict:** **ours is worse than Hex and better than FluidVoice.** This costs compute and time, not correctness, unless the ASR hallucinates on silence (not tested).

**D14. Live transcript.** We have none: finalize runs after stop. Hex shows a rolling transcript that holds mic lines until the system track has covered them; FluidVoice shows live captions.
- **Verdict:** **feature gap,** not a correctness issue.

---

## 5. Synthetic re-runs

**Signals.** Pseudo-speech (noise carriers with a syllable-rate envelope) at 16 kHz.
- Bleed is the far-end signal delayed (80 ms unless stated), scaled by 0.3 (about −10 dB) and passed through a 10 ms feedback comb.
- Room noise is at about −60 dBFS.
- Transcript text is **hypothetical**: what an ASR would plausibly output. Timings are exact.

**What each column runs:**
- **PROD.** The unmodified `aa31d1f` source exported to a scratch copy, plus one added test (`ZZSyntheticEchoReplayTests.swift`). It runs `MeetingFinalizer.finalize`, then `SegmentBuilder.build`, `suppressingBleed` and `merge`, with a scripted ASR and an empty diarizer.
- **REPLICA.** A byte-identical copy of `EchoBleedClassifier.swift` (SHA-256 `dda2c800…0c65e`, same as `git show aa31d1f:`), called per segment.
- **HEX-RI.** My re-implementation of Hex's `echo.rs` locality/assess and `suppress_microphone_utterances`.
- **FV-text-RI.** My re-implementation of FluidVoice's text rule only. AEC3 is not simulated: it is third-party and was not built.

PROD and REPLICA agreed on **every** line.

| Case | Truth | LV PROD | LV REPLICA (reason) | HEX-RI | FV-text-RI | Status |
|---|---|---|---|---|---|---|
| B0 pure bleed, speakers | 3 bleed | all dropped | `explainedBySystem` lag 4, coupling 1.00 | all dropped | dropped (83–100 % of words) | baseline OK |
| **C1** quiet double-talk (local ≈5 dB under bleed) | local line | **dropped** | `explainedBySystem`, 0/100 local | **dropped** | kept | **reproduced** (LV and Hex) |
| **C2** 80 ms interjection inside a bleed sentence | mixed | dropped | 0 local | dropped | 67 % of words dropped | **reproduced**; arguably acceptable |
| C3a system 200 ms behind mic | bleed | dropped | lag −10 | dropped | dropped | OK |
| **C3b** system 400 ms behind mic | bleed | **all 3 kept** | lag −8 (clamped region), coupling 0.76, 12 local | dropped (share 0.04) | dropped | **reproduced** (duplicates survive) |
| C7a mic lags 700 ms | bleed | dropped | lag 23, 4 local | dropped | dropped | OK (just under the bar) |
| **C7b** mic lags 1000 ms (BT-like) | bleed | **all 3 kept** | lag 25, 17 local | 2 of 3 dropped | dropped | **new reproduction** |
| C4a mute 10 s / 120 s | bleed | all dropped | coupling ≥ 0.22 | all dropped | dropped | OK |
| **C4b** mute 30 s / 120 s | bleed | **4 of 14 kept** | `lowCoupling` 0.16 | **12 of 14 kept** | dropped | **reproduced** (≈half → 4/14 at sentence level) |
| **C4c** mute 60 s / 120 s | bleed | **6 of 9 kept** | coupling 0.12–0.18 | **9 of 9 kept** | dropped | **new reproduction** |
| **C5** far end echoes your voice (250 ms) | mic local + system duplicate | mic kept; **system duplicate kept** | local 69/100 | same | **deletes your mic line**, keeps the duplicate | **reproduced**; FluidVoice is worse here |
| **C6** 1 kHz howl tone in mic | not speech | **kept** | `localEnergy` 100/100 | dropped (only via the <3-word rule) | kept | **reproduced** |
| **C8** 1.5 s local inside a 6 s bleed sentence | mixed | **kept whole** (≈4.5 s duplicated text) | 38 local | dropped whole (None, then text 0.67) | drops 44 % of words (the bleed ones) | **new reproduction** |
| **C9** 300 ms "yeah" at bleed level during remote speech | local | **dropped** | 0/15 local | dropped | kept (<4 words) | **new reproduction** |
| C10 other-app music on global tap; quiet local speech | local | kept | 28 local | kept (None, no text match) | kept | OK |
| C11 you repeat the far end's sentence 0.5 s later | local | kept | 100 local | kept | kept | OK |

**Scratch variants of our classifier** (REPLICA plus a patch in the scratchpad; not proposed code):

| Variant | Fixes | Regressions on this set |
|---|---|---|
| V1: skip mic frames at the −100 dB floor in `estimateLag` | C4b, C4c | none |
| V2: Hex share/burst rule (undecided ⇒ keep) | C3b, C7b | in a separate check, drops 0.2 / 0.4 / 0.6 / 1.0 s local bursts inside a 6 s bleed segment (shipped keeps them) |
| V3: V1 + V2 | C3b, C7b, C4b, C4c | same as V2 |
| V1 + 0.5 s windows, shipped keep rule | C8 local isolated (`xxxxKKKxxxxx`); C3b/C7b reduced to one edge window per sentence | not evaluated on real speech |

Nothing fixes C1, C9 (local speech under the bleed), C5 (system-side duplicate) or C6 (howl).

**Preserved harness:** the scratchpad is temporary, so the harness sources and outputs are kept in [`meetings-echo-harness/`](meetings-echo-harness/README.md), with rebuild commands. The replica output was re-verified there byte for byte.

**Commands** (scratchpad = `/private/tmp/claude-501/-Users-carlosbello--t3-worktrees-local-voice-handoff-user-s-new-requ-60e0684951bd69e1/b054ad17-04c8-4a8b-8f22-7943352fab99/scratchpad`):

- Existing production-path tests in the worktree, all **80 passed**:
  `swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing --filter "EchoBleed|EchoSuppression|MeetingPipeline|MeetingFinalizer|SpeakerAligner|MuteExcisor|MeetingCaptureParity|MeetingParity"`
  - The run covered 8 + 1 + 2 + 6 suites, 28 + 9 + 13 + 30 tests. Log: `<scratchpad>/test1.log`.
  - None of these tests covers C1–C11. The existing echo tests use one setup (60–80 ms delay, loud local speech, `EchoSuppressionTests.swift:8-43`, `EchoBleedClassifierTests.swift:148-196`).
- PROD synthetic run:
  1. `git archive aa31d1f | tar -x -C <scratchpad>/lvcopy`
  2. Add `Tests/LVMeetingsTests/ZZSynthetic*.swift` to that copy.
  3. `swift test … --filter ZZSyntheticEchoReplay`
  - Result: passed in 7.7 s; output is in `<scratchpad>/prod.log` (`PROD` lines).
- Replica plus re-implementations: in `<scratchpad>/harness`, run `swiftc -O -o replica main.swift Cases.swift Reimpl.swift EchoBleedClassifier.swift && ./replica`. Output: `harness/replica.out`.
- Variants: `<scratchpad>/variant` (`main.swift`, `x/`, `y/`), built the same way.
- The earlier harnesses (`.../2aa62988-.../scratchpad/echo/main.swift`, `echo/p2/main.swift`) use the same generator family. Their classifier copies are identical to `aa31d1f`. The cases above supersede them and add a production-path column.

---

## 6. Ranked recommendations (staged for the user to decide; nothing implemented)

1. **Make coupling mute-aware.** *Category: keep ours + small first-party fix.*
   - Leave mic frames at digital silence out of `estimateLag` (and optionally out of the gain context). Ideally also persist mute ranges to the header so finalize knows them exactly.
   - Evidence: V1 fixed C4b/C4c with no regressions on the synthetic set.
   - Risk: low. Validate on one real meeting with a long mute.
2. **Decide below segment level.** *Category: copy-as-idea (FluidVoice word granularity, Hex sentence rescue), keeping our energy signal.*
   - Classify word-sized windows using the `TimedWord`s we already have.
   - Drop runs of bleed words. Rebuild the segment text from the kept words, or split the segment.
   - Evidence: V1 + 0.5 s windows isolated local speech in C8 and shrank the misalignment duplicates.
   - **Needs real recordings** to choose window size and minimum run length (ASR word timings on bleed are not exact).
3. **Persist suppressed segments instead of deleting them.** *Category: copy-as-idea (FluidVoice `isEcho`).*
   - Store suppressed mic segments in the derived transcript with a flag and the decision fields (`reason`, `coupling`, `lag`, `localFrames`).
   - Hide them by default and show "N echo lines hidden — show/restore". The editor's restore operations already exist.
   - This makes C1/C9-type mistakes recoverable and gives users and us diagnostics without logging content.
4. **Log per-meeting echo diagnostics** (lag histogram, coupling, suppressed count; no text). *Category: copy-as-idea (Hex's debug `hex meeting echo` report).*
   - This is the cheapest way to settle D11: whether real mic/tap offsets on built-in speakers, external speakers and Bluetooth stay inside −300..+600 ms.
   - If they don't, widen the lag range or, preferably, measure the offset at start.
5. **Consolidate warnings.** *Category: keep ours, UX cleanup.*
   - Keep one source of truth for capture health, with one cue per surface: drop the duplicate triangle or glyph in the capsule.
   - Clear capture warnings when the user acknowledges them or opens the meeting.
   - Split meeting-capture warnings from delete/rename/import errors.
   - Have mute replace silence everywhere, as Hex does.
6. **Try Apple voice processing for the meeting mic.** *Category: needs a dependency/permission trade-off decision plus real recordings. First-party.*
   - What it is: `AVAudioInputNode.setVoiceProcessingEnabled(true)` (VPIO) on our mic engine.
   - Open questions:
     - It cancels what the *device* plays, and probably not audio other apps play through other routes.
     - It may duck other audio and change the mic level and AGC.
     - It interacts with call apps that also use VP (Hex issue #1518: another app's VP can silence the mic).
     - FluidVoice keeps VPIO only as a fallback, built-in speakers only.
   - **Experiment to settle it:**
     1. Play a scripted far-end recording through Zoom/Meet on built-in speakers while a person reads a script, with three setups: raw mic, VPIO mic, and VPIO + ducking `.min`.
     2. Record both tracks, run finalize, and score duplicated far-end lines and lost local words against the script.
     3. Repeat on an external speaker and a Bluetooth speaker.
   - Keep the energy classifier as a second stage either way (FluidVoice also keeps a text stage after AEC).
7. **WebRTC AEC3 (as in FluidVoice) or FluidAudio `LocalVqeManager`.** *Category: needs a dependency trade-off.*
   - Both are third-party runtimes: AEC3 is BSD-3 + PATENTS C++; LocalVQE is a Core ML model and a beta FluidAudio API. Both conflict with the zero-third-party-runtime rule.
   - They are the only options here that use *our* system tap as the reference, so they handle any output device.
   - Stage only if experiment 6 shows VPIO falls short.
8. **System-side duplicate check for remote echo** (C5). *Category: ours, new idea, needs real recordings.*
   - Mark a system segment as echo when its envelope matches an earlier **local** mic segment at a consistent 100–600 ms network delay, together with text overlap.
   - Do **not** copy FluidVoice's mic-side text deletion, which removes the user's words in this case.
9. **Keep-rule tuning (share/burst).** *Category: needs real recordings.*
   - V2 fixes misalignment duplicates but loses embedded short speech. Prefer recommendations 2 and 4 first and revisit afterwards.
10. **Howl guard.** *Category: ours, needs feedback recordings.* Use narrowband persistence detection with first-party vDSP, and mark such mic spans "not speech" before ASR or attribution.
11. **Skip silent or muted spans before ASR.** *Category: copy-as-idea (Hex −60 dB gate).* Saves compute. A VAD would be a model dependency, but an energy gate is not.
12. **Scope system audio to the call app for offer-started meetings, behind a setting.** *Category: copy-as-idea (FluidVoice per-app SCK); our `.processes` scope already exists.*
    - Trade-off: a cleaner System track, but other apps' audio still bleeds into the mic with no reference.
    - Needs real recordings before it becomes the default.

---

## 7. Limitations

- **Synthetic only.** No real audio was recorded or used; the mic was never opened; no models were downloaded. The ASR text in every case is hypothetical. Real ASR on bleed may produce different words, which changes the text-rule outcomes (Hex fallback, FluidVoice).
- **The PROD column used a scripted ASR and an empty diarizer.** Diarization, Parakeet and `SpeakerAligner` effects on segment boundaries are not exercised.
- **Re-implementations** of Hex and FluidVoice come from reading. They approximate:
  - Hex's live rolling cache (only the final-pass logic was re-implemented) and its exact entry/sentence splitting;
  - FluidVoice's stopword list (my own ~30 words) and its word timing;
  - FluidVoice's AEC3, which was **not** simulated, so the FluidVoice column shows what its text layer would do with residual echo, not end-to-end behaviour.
- **Upstream clones are shallow.** No history, and the fork's 58 commits are inferred from files present only in the fork. I did not read Hex's Rune UI for playback, `voice_processing.swift`, or FluidVoice's UI beyond grep. Warning duplication counts for FluidVoice were not checked visually.
- **Not measured:**
  - real mic-vs-tap offsets for Local Voice (D11);
  - AEC3 delay convergence in FluidVoice (no stats exported);
  - how AirPods are classified by FluidVoice's route classifier;
  - whether Apple VPIO cancels audio from other apps.
- **Local Voice UI behaviour** (D9) comes from reading code at `aa31d1f`; the app was not launched for this report.
- **Other agent's edits.** Another agent was editing Accessibility/dictation code in the same worktree. All meeting citations are at `aa31d1f`; the production-path synthetic run used an exported copy of that commit, not the live worktree.
- **Paths.** Upstream clones are in `/private/tmp/claude-501/-Users-carlosbello--t3-worktrees-local-voice-handoff-user-s-new-requ-60e0684951bd69e1/2aa62988-48f7-4949-865d-7aa19ce15b52/scratchpad/upstreams/{hex,Hex-kitlangton,FluidVoice,FluidAudio-pinned,FluidAudio-latest}`. Harness, logs and reading notes (`hex-notes.md`, `fluid-notes.md`) are in the session scratchpad given in §5. Both locations are temporary.
