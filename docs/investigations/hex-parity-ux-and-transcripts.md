# Hex parity: UX, motion, menus, dictation and meeting transcripts

Read-only audit, 2026-12-05. BellaVox `handoff-mirror` @ `0eaf374` vs Hex (`anomalyco/hex`) `dev` @ `5025c68`; transcribe.cpp Parakeet sources at Hex's pinned rev `762cd9f9`. This is code reading plus two small Python models of our seam merger and silence gate. Nothing was run on real audio or on screen, so the symptoms below are inferred. Hex paths are from its repo root and ours are from `Sources/`.

Earlier work this builds on: `meetings-hex-fluidvoice-comparison.md` (echo) and `live-transcription-finalize.md` (decoder limit).

## The short version

The features are there, but four pieces of Hex logic were never ported. They account for most of the "messy" and "clunky" feel:

1. **Hex turns sentences into turns, and we don't.** Hex merges same-speaker sentences ≤3 s apart into one paragraph (`src/meeting/turn.rs`) and repairs the stray "`. Capital`" that Parakeet adds at every chunk seam (`src/transcription/engine/pause_casing.rs`). We show one row per sentence, each with its own speaker, badge and timestamp. Exports, notes and chapters work the same way.
2. **Hex cuts audio only at real pauses.** Both dictation (>14.4 s) and live meetings use fixed windows with 1.6 s of overlap, then stitch by exact text match (`LVParakeet/WindowPlanner.swift:47-62`, `SeamMerger.swift`, `LVMeetings/RollingTranscriber.swift:398-436`). Final meeting units are 30 s with no overlap and no seam repair (`ASRUnitPlanner.swift:9-29`). Expect duplicated or lost words, lost periods and fake sentence breaks at every cut.
3. **Hex animates inside a fixed window, and we resize the window.** Hex uses a fixed, transparent window and frame-rate-independent springs (0.30 s, bounce 0.15, `src/rune_hud/spring.rs:42-46`), and hides the window only once the exit animation finishes. Our HUD resizes and re-centres its window on every state change (`LocalVoice/HUD.swift:201-212`). Both overlays appear and disappear with no transition (`orderFrontRegardless` / `orderOut`), and level meters are raw values polled from the main thread.
4. **Hex builds the menu bar menu once and updates items in place.** Hex builds its `NSMenu` once, updates only items that changed, and hides about 18 of its 28 rows until they're needed. Ours is a SwiftUI `MenuBarExtra` that redraws completely every 200 ms during a meeting, because it reads `meetingLevels` and a per-second timer title (`LocalVoiceApp.swift:89`, `:131`). It shows about 17 rows all the time.

Some defaults also differ in ways that make output worse: polished style, filler removal, spoken formatting and spoken numbers are all **on** by default (`LVCore/Text.swift:150-153`), while Hex ships all of them **off**, behind Labs. These features rewrite real words. For example, "It was kind of you" becomes "It was you", "the ER doctor" becomes "the doctor", "fifteen twenty people" becomes "1520 people", and "dash off a note" becomes "- off a note".

---

## 1. Dictation transcripts

Ranked by how much damage each does to the text.

| # | Gap | Hex | Ours | Symptom | Fix | Effort |
|---|---|---|---|---|---|---|
| D1 | Text defaults | Fillers, formatting and symbols are Labs-only and off (`src/labs/gates.rs:224-238`). The filler list is `um umm uh uhh erm er ah`. | All on, plus `uh-huh`, `uh-uh`, `err`, `mm`, `hmm`, discourse words and "kind of"/"sort of" hedges (`LVText/FillerWords.swift:28-53,126-142`) | Real words are deleted or turned into symbols | Match Hex's defaults. If the options stay, port Hex's 7-word list and its case rule, and add idiom guards | S |
| D2 | Long-dictation windowing | Pause-aware pieces of 12–30 s, cut at pause midpoints with no overlap (transcribe.cpp `longform.cpp:84-105`, `engine/pause_chunks.rs`) | Fixed 11.2 s ownership with ±1.6 s context, merged when text matches exactly (`WindowPlanner.swift:47-62`, `SeamMerger.swift:42-89`) | Our Python model of the merger gave "their there" (duplicate), "ask one else" (lost word) and "today Then" (lost period) | Cut at the quietest point using the existing `ASRUnitPlanner`/pause finder, with no overlap, and port `pause_casing::join` | M |
| D3 | Decoder loop guard | Skips one frame after 10 symbols on the same frame (`decoder.cpp:1100-1225`) | Throws `decodeLimitExceeded` (`TDTGreedyDecoder.swift:92-94`). Dictation doesn't catch it (`DictationCoordinator.swift:424`) | The whole dictation is lost and nothing is pasted | Advance `t` by one instead of throwing. Update `TDTGreedyDecoderTests.swift:55` | S |
| D4 | Continuation join | `src/continuation.rs` adds a space and fixes case when one paste continues the last | None | "…today.Next" | Port `continuation.rs` | S–M |
| D5 | Release tail | 200 ms, extended up to 600 ms while speech continues (`src/dictation.rs:157-176`) | Fixed 0.2 s (`LVCore/Audio.swift:99`) | The last word is clipped | Adaptive tail | S–M |
| D6 | Silence gate | Loudest 30 ms frame plus a relative noise floor, then Silero (`src/dictation.rs:520-575`) | RMS over the whole clip < 0.003, about −50 dBFS (`LVDSP/Silence.swift:26-31`) | Quiet speech, or speech with long pauses, is discarded | Port `LevelGate` | S |
| D7 | Cleanup validator | Negations and digits must match exactly, added words are capped, preambles are rejected (`src/dictation/apple_cleanup.rs:249-390`) | 60 % overlap, and "not" counts as a stop word (`LVText/CleanupValidator.swift:22-25,104`) | "I do not want" → "I want" passes | Port Hex's rejection rules | S |
| D8 | Smaller gaps | 500 ms clipboard restore with lazy promise, dropouts ≤250 ms filled with silence, short clips padded to 1.5 s, ~110 casing abbreviations | 180 ms restore, dropouts spliced shut, overlapping segments duplicated, no padding, 17 abbreviations, "Spell as" terms recasing common words ("slack" → "Slack") | Old clipboard pasted in slow apps, mangled audio around dropouts | Port each | S each |

There is also one risk we haven't verified: every window is zero-padded to 15 s (`ParakeetSession.swift:60-80`). If the Core ML preprocessor normalizes over the padding, short clips will be badly normalized. An A/B test against a reference mel on 1.5 s and 3 s clips would settle it.

Several tests assert the current behaviour, so they need to change along with the fixes: `VocabularyAndWindowTests.swift:174` expects the seam duplicate, and `TDTGreedyDecoderTests.swift:55` expects the throw. There are no guard tests for filler idioms, bad year conversions, quiet speech, dropouts or continuation.

## 2. Meetings and live transcripts

The root problem is that **Hex has one pipeline and we have two**. Hex's final transcript reuses the live output for every track that completed (`src/meeting/transcript.rs:1080-1125`), so nothing changes after Stop. We re-transcribe from scratch with different chunking, different sentence rules (1.5 s pauses vs 0.6 s live) and per-word diarization. As a result, text, boundaries and labels all change after Stop, and the compute is doubled.

| # | Gap | Hex | Ours | Symptom | Fix | Effort |
|---|---|---|---|---|---|---|
| M1 | Turn merging + seam casing | `turn.rs:5,36-100`, `pause_casing.rs:15-58`. Every reader uses `coalesce_transcript` | One row per segment (`SegmentBuilder.swift:83`, `MeetingsView.swift:549-593`, `TranscriptExporter.swift:44-85`) | A 30 s monologue becomes 4–8 rows, each with a repeated header | A pure turn builder used in the view, exports, notes and chapters. Keep segment ids on each turn so edit, delete and playback still work | S–M |
| M2 | Per-word speaker labels | Labels a whole turn or track, falling back to "Them" | Per word: coverage ≥0.5, mean ≥0.5 and margin ≥0.15, otherwise `.unknown`. Every label change splits the segment (`SpeakerAligner.swift:21,177-190`) | One-word "Unknown speaker" rows and speaker flips mid-sentence | One speaker per sentence by majority of duration. Absorb `.unknown`. Fall back to "Them" | S |
| M3 | Mic diarized | Mic is always "You" | Sortformer runs on both tracks (`MeetingFinalizer.swift:254-271`) | You show up as "Speaker N", sometimes as two speakers, and bleed gets its own speaker | Label the mic "You" and skip Sortformer on it | S |
| M4 | Final ≠ live | Live output reused per completed track | Full re-transcription (`MeetingFinalizer.swift:141-197`) | The transcript changes after Stop, and editing waits about 2 min | Reuse the draft per track; run the offline pass only for incomplete tracks; use diarization only to assign labels | M–L |
| M5 | Live retraction + scroll | Mic text stays once shown; it waits only while system capture stalls >5 s (`rolling.rs:614-626`). Follows only when pinned to the bottom (`detail.rs:236-247`) | Commits mic text unverified after 5 s, then retracts it (`RollingTranscriber.swift:640-671`). Always jumps to the last row (`MeetingsView.swift:560-568`) | Lines vanish. Late rows are inserted above text you've read. The view scrolls you away while you read | Port the stall-based wait, never retract, and follow only when pinned to the bottom | S |
| M6 | Live chunking | 3/6/14 s chunks cut at real pauses (600/480 ms), at breath valleys or at remote hand-offs; 2 s overlap only on hard cuts (`chunker.rs:14-45,289-489`) | Windows of 3.2 s or more, ending at the live edge mid-word, with 1.6 s overlap merged at every window | Lower live accuracy and doubled or dropped words at seams | Port the chunker and `PauseSegmenter::for_meeting`. Keep `RollingSeamMerger` only for hard cuts | M |
| M7 | Silence gate / VAD / quiet mic | Gates each 20 ms frame at −60 dB, runs Silero, and boosts a quiet mic up to +30 dB (`chunk_level.rs`) | Whole-window RMS (the dictation gate reused) | Your side goes missing when Teams or Zoom voice-processes the mic. Noise turns into stray "Thank you." rows | Per-frame gate plus the boost; an energy VAD for now | S–M |
| M8 | Echo lag | ±60 frames (`echo.rs:23-24`) plus a fuzzy text fallback (`echo_words.rs`) | ±30 (`EchoBleedClassifier.swift:184-185`) | Duplicated far-end lines with Bluetooth (case C7b) | Widen the lag to 60, then re-run the harness. Port the text fallback later | S / M |
| M9 | Stop flush | Drains the pending audio, then `finish()` (`rolling.rs:386-409`) | Cancels the in-flight window (`RollingTranscriber.swift:293-300`) | The last 5–13 s is missing until finalize finishes | Flush the tail at Stop | S |
| M10 | Notes input | `[mm:ss] You:` turns, sampled to fit the context (`notes.rs:29-57,137-200`) | Bare lines with no speaker or time (`MeetingIntelligence.swift:137-207`) | The summary misattributes who said what | Feed it turns | S |
| M11 | Live reload | Incremental | The editor reloads the whole document from disk on every publish (`AppModel.swift:1347-1359`) | Jank in long meetings | Apply the delta | S |

**Should we port Hex exactly?** For the mic, yes: always "You". For the system track, keep Sortformer only to assign labels, one speaker per sentence, falling back to "Them". Plain "Them" is never messier than a bad diarization. For live vs final, port Hex's single pipeline (chunker plus reuse of the draft). That also removes M6's seam problems in the final transcript and the mismatched sentence rules.

**The quickest way to confirm M1–M2 on real data** is to count the segments with ≤2 words and the `.unknown`/`.overlap` labels in one real `derived.json`.

## 3. HUD, capsule and motion ("not smooth")

| # | Gap | Hex | Ours | Fix | Effort |
|---|---|---|---|---|---|
| U1 | No enter/exit | Content enters at 0.30 s/0.10 and leaves at 0.24 s with 0.92 scale and 3 pt blur (`capture_capsule/tuning.rs:47-59`); the window hides only after the exit finishes | `orderFrontRegardless`/`orderOut` (`HUD.swift:213,219`; `MeetingCapsuleView.swift:111,148`) | Keep the panel ordered in, animate opacity, scale and blur, and `orderOut` on completion | S |
| U2 | HUD window resizes per state | Fixed 320×128 window; the plate animates 112→76 pt inside it (`rune_hud.rs:66-70`, `dot_scope.rs:153-188`) | `setContentSize(fittingSize)` and re-centre on every state (`HUD.swift:201-212`). The hosting view is the content view, which is the same bug c346d83 fixed for the capsule | Fixed canvas, `sizingOptions = []`, animate the pill width | S–M |
| U3 | Level meter | dB, then auto-level (40 ms rise, 3 s fall, noise-floor follow), a 35/95 ms voice follower and a 240 Hz simulation (`dot_scope.rs:417-494`, `scope.rs:128-147`); the capsule bars rise instantly and fall at 3/s | Raw linear RMS ×4 on a 30 Hz main-thread `Task.sleep` loop (`HUD.swift:222-233,307-319`); meeting bars poll at 5 Hz through an actor hop (`AppModel.swift:311-324`) | One shared level follower driven by `TimelineView`/display link | M |
| U4 | Processing state | 1.8 s text shimmer and an 8-dot spinner | A static waveform icon (`HUD.swift:78`) | Shimmer or spinner | S |
| U5 | Done moment | Done shows for 100 ms with a 0.3 s wipe; failure turns coral for 600 ms (`dictation/indicator.rs:16-25,747-860`) | A paste goes straight to idle and vanishes (`DictationCoordinator.swift:516-518`) | Add a done/failed beat | S |
| U6 | Capsule hover | Opens at 0.28 s and closes at 0.24 s with no bounce, width leading at 0.82×; content stagger 25 ms (`meeting_capsules/stage.rs:14-61`); the throw glides to a corner at 0.32 s | `.snappy` (bouncy), a 0.25 s collapse poll, and the window shrinks at a fixed 0.3 s while the collapse is still settling (`MeetingCapsuleView.swift:177-209,317`; `CapsulePlacement.swift:89`), so corners and overshoot get clipped | Hex's springs, and ideally a fixed window | S / M |
| U7 | Look | Always a dark plate, `#111114` at 0.94 with a 0.11 white rim (`docs/design-system.md:15-17`) | A system material in panels that are never key, which probably renders flat; the window shadow is never invalidated | Dark plate with a SwiftUI shadow | S |
| U8 | Reduced Motion | 0.16 s fade only | Not handled | Respect `accessibilityReduceMotion` | S |
| U9 | Placement | 6 pt under the menu bar on the pointer's screen (`hud_placement.rs:12`) | Bottom +56 on `NSScreen.main` | Use the screen under the pointer | S |
| U10 | Details | 1.6 s breathing dot plus an expanding ring; `.canJoinAllApplications`; re-homing across Spaces | A 0.9 s opacity blink from a repeating animation in `onAppear`; no Spaces handling | Port each | S |

The anti-patterns behind most of the jank:
- visuals driven by main-thread `Task.sleep` loops;
- animating by changing the window frame;
- implicit `.animation` on values that update at the sample rate;
- recomputing whole views at 30 Hz (HUD) or 5 Hz (capsule).

## 4. Menus and windows ("clunky")

| # | Gap | Hex | Ours | Fix | Effort |
|---|---|---|---|---|---|
| W1 | Menu redraws while open | One `NSMenu`, items updated only when they change, refreshed in `menuNeedsUpdate:` (`src/macos_rune/status_item.rs:158-168,643-820,1266-1269`) | `MenuBarExtra` reading `meetingLevels` (200 ms) and a per-second title, so it flickers, loses the hover highlight and jitters in width | An AppKit `NSStatusItem` + `NSMenu` controller. For now, remove the levels and the timer title from the menu | M (S for now) |
| W2 | Menu density | 28 rows, about 18 hidden until needed; at idle it shows roughly Paste Last / Speech Model ▸ / Settings… ⌘, / Updates / Quit. Order is "coming up → happening now → actions → app" (`status_item.rs:362-391,487-511`) | About 17 rows always visible: ASCII level bars, long warning sentences as menu items, items usually disabled, Demo Mode, Setup Assistant | Trim to Hex's layout | S |
| W3 | Meeting section | "Recording · ‹title› · 12:34 · Mic muted" (opens the meeting), Stop & Transcribe, Mute, Copy Section ▸, Copy Last Meeting (`status_item.rs:928-1014`) | One toggle with the timer in its title; mute only in the capsule | Port | S–M |
| W4 | Submenus and calendar | Speech Model ▸, Copy Recent ▸, Vocabulary ▸, and an Upcoming section that joins calls (`calendar_menu.rs`) | No submenus. `upcomingMeetings()` exists (`LVCapture/CalendarMeetingMonitor.swift:178`) but is never shown | Port | S–M |
| W5 | Window model | One window with a 220 pt sidebar; instant pane switch on mouse-down, ⌘1–9, ⌘K settings search, Esc closes the top layer, a reopen handler | Four separate windows, destroyed on close and rebuilt and re-centred on open (`WindowManager.swift:36,76-85`); no frame autosave, no ⌘,, no reopen handler, and the Dock icon pops in and out | For now: `setFrameAutosaveName`, keep windows alive, add ⌘, and `applicationShouldHandleReopen`. Later: one window with a sidebar | S / L |
| W6 | Settings | Panes, one-phrase descriptions, an Advanced disclosure, Vocabulary in a sheet, retention presets | One giant `Form` (`SettingsView.swift:16-308`) that saves on every keystroke; retention steppers go from 0 to 3650 in steps of 1 | Split into panes and presets | M |
| W7 | Paste Last picker | Opens from rows already loaded with a 120/100 ms fade (`paste_picker.rs:22-24`) on the pointer's screen; tap pastes, hold browses; the card height is fixed | Waits for `reloadHistory()` and a 150 ms sleep, pops in on `NSScreen.main`, and shows the heavy diff in the preview (`PasteLastPickerView.swift:77-82`, `LocalVoiceApp.swift:152-158`) | Preload, fade, use the pointer's screen | S–M |
| W8 | History/Meetings polish | Single-line rows with relative time and hover Copy; empty states with an icon and a hint; delete confirmed inline; meetings grouped by Today/Yesterday | Two-line rows, absolute dates, the diff and the raw text both shown, delete through a modal dialog, an ungrouped list, stacked banners | Port | S–M |
| W9 | Onboarding | Welcome → Setup → Try it → Done; auto-advances 700 ms after the checks pass (`onboarding.rs:20`) | Four static pages with no transitions and no practice step | Port | M |
| W10 | Small bugs | Shows the user's saved binding | The menu always shows ⌥⇧V even when that setting is off (`LocalVoiceApp.swift:124`); no ⌘, on Settings | Fix | S |

## 5. Suggested order

**Phase 1, transcript quality (about 3 days, all S).** This is the highest return, and almost none of it touches ASR.
- D1 Hex text defaults
- D3 decoder skips a frame instead of throwing
- M1 turns + seam casing
- M2 sentence-level speakers
- M3 mic = You
- M5 no retraction, pinned-only scroll
- M9 Stop flush
- M8 lag 60
- M10 notes input

**Phase 2, feel (about 3–4 days).**
- U2 fixed HUD canvas, U1 enter/exit, U5 done beat, U8 Reduced Motion
- W1 interim: levels and timer out of the menu
- W2 trim the menu
- W5 interim: autosave, keep windows alive, ⌘,, reopen
- W10

**Phase 3, smoothness and polish (about 1 week).**
- U3 shared level follower, U4 shimmer, U6/U7 capsule springs and dark plate
- W1 AppKit status menu with W3/W4
- W7 picker
- W6 settings panes
- D4 continuation, D5 adaptive tail, D6/M7 level gate and quiet-mic boost, D7 cleanup guard

**Phase 4, structural (1–2 weeks).**
- D2 + M6 pause-aware chunker shared by dictation and live, with `pause_casing` at joins
- M4 a single live/final pipeline
- W5 one window with a sidebar
- W9 onboarding

Each phase needs on-device checks that this host can't do: there are no Screen Recording, Accessibility or event-post grants. Phase 1 can be verified with the `LV_REPRO` harness and the `say` TTS tracks, plus a real `derived.json`.

## Status (2026-12-07)

Everything in sections 1–4 landed on `work/hex-parity`. Each workstream was implemented by a delegate, then reviewed and merged with these review fixes:

| Workstream | Audit IDs | Merge | Review fixes |
|---|---|---|---|
| A: dictation | D1–D8 | `b3312af` | `f1a92d0` adds seam casing in turns and the newline rule |
| A2: Hex test fixtures | D1, D4, D6, D7 | `9a8beb2` | `81132e9` drops the Spanish commands (English-only model) |
| B1: meetings | M1–M3, M5, M7–M11 | `07ced70` | `f1a92d0` drops the no-op live delta |
| B2: one pipeline | M4, M6 | `e114a76` | `7456739` drops the Slack huddle watcher and hand-off cuts |
| C: HUD and capsule | U1–U10 | `10ad9ed` | — |
| D: menus, windows, Accessibility | W1–W10 | `fb2a487` | `1f1c1b0` puts turn controls on one row |

Deliberate deviations from Hex:
- No Spanish spoken commands.
- No remote-speaker hand-off cuts, because BellaVox has no call-app watcher.
- Speakers on the system track still come from Sortformer, applied per sentence. Hex labels the whole system track "Them".

Not verified on this host:
- physical pointer hover and drag;
- granting Accessibility;
- a real Teams call;
- switching Spaces.
