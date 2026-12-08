# Does live transcription break finalize? (December 2026)

**Report:** "Finalize fails when I use live transcription, succeeds when I don't." The incident
metadata: 28:42 meeting, stopped header present, both CAF tracks kept, 675 rolling segments
through 28:40, `rolling_error` null, no final transcript, UI "Finalize failed. The recording and
any previous transcript are unchanged." Logs were not readable on the user's Mac (`log show`
exit 77). No user audio, transcript or draft was used anywhere in this investigation.

## Result

**Not reproduced as a live-transcription effect.** With identical input, live ON and OFF give
the same finalize outcome every time, on the installed build (`01de99b`) and on the current
branch:

- **Speech the decoder handles:** on `01de99b`, OFF published and 5 of 5 ON trials published. That covers Stop after
  catch-up, Stop with a live ASR unit in flight (2 runs), immediate Stop with 3,078 concurrent
  draft/document reads, and a real-time short control.
- **Audio that trips the speech decoder's loop limit:** on `01de99b`, OFF failed in 6 of 6 runs and
  ON failed in 2 of 2, always with `InferenceError.decodeLimitExceeded`. ON and OFF failed after
  about the same finalize time (36.1 s vs 36.5 s on identical tracks).
- **The same failing input on the current branch** (with the decoder-limit retry, `be6ce08`)
  **publishes with live OFF and ON**, including an in-flight Stop. The current branch also
  publishes the TTS meeting OFF and ON, the ON run with an in-flight Stop and 2,868 concurrent
  reads.

The one failure mode found is the decoder-limit abort. Live mode doesn't cause it; the audio
does. `01de99b` (installed on the user's Mac) has no retry, so one looping 30 s chunk anywhere in
either track fails the whole finalize, and before `8bb9363` that showed the generic message the
user saw. This matches the incident, but it is not proof: without the user's logs or a fresh
failure on a build with stage diagnostics, the incident's own cause can't be confirmed.

Why live ON might *look* correlated (hypotheses, unverified):

- Meetings recorded with live ON are the long, many-voice real calls, so more audio means more
  chances to hit a looping chunk. Short or solo tests are less likely to.
- The live draft shows the decoder hitting the same limit and skipping it silently: the smoke
  run logged `decodeLimitExceeded` twice in the live path. Before `be6ce08`, finalize had no
  such skip.

## Method

The harness is `Tests/LVPipelineReproTests/LiveFinalizeReproTests.swift`. It is opt-in and
uses the production pipeline; only the audio source is substituted:

- **Capture:** paced two-track audio goes into a real `MeetingSession` and `CAFTrackWriter`, on
  a fresh `FileMeetingStore` temp root per trial. Each trial uses a new `InferenceScheduler`,
  so engines cold-load as in the app.
- **ON arm:** the real `RollingTranscriber` runs with the real scheduler, Parakeet and
  `saveRolling` draft storage.
- **Stop:** the same order as `AppModel.stopMeeting` at `01de99b`: rolling `stop()` (cancels the
  in-flight unit), then `session.stop()` (drain, final header, lock release).
- **Finalize:** the real `MeetingFinalizer` on the same scheduler, with the pinned Parakeet and
  Sortformer weights already provisioned on this host.
- **Observation:** a pass-through scheduler records live units in flight and cancelled at Stop.
  Each report has track SHA-256 (proves matched OFF/ON input), draft revision and coverage, lock
  state after Stop, concurrent read errors, sanitized failure, published segments and timings.

The `01de99b` runs used a detached scratch worktree of that commit, plus this harness and the
synthetic generator. Inputs:

- **"synthetic":** `SyntheticSpeech` (deterministic, wordless, speech-like). It trips the
  decoder limit on every seed tried, so it fails on `01de99b` regardless of live mode.
- **"tts":** a 28:42 dialogue rendered locally with macOS `say` (three voices, made-up meeting
  sentences from a fixed word list, 234 clips, 16 kHz), with 12% speaker bleed into the mic.
  This is realistic speech with nothing private in it.

Speeds are multiples of real time (×8 for ON arms, so live transcription keeps up; it covered
up to 1,717 of 1,722 s; ×1 for the short control). `inflight` trials stop at the first live unit
in flight after 90% of the audio has been fed, so their tracks are shorter.

| build | trial | input | mic sha | draft segs | live unit in flight at Stop | lock after Stop | outcome | failure | finalize s |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 01de99b | off-120s-x50.0-idle-s7 | synthetic | 80661d5d | – | no | released | failed | InferenceError.decodeLimitExceeded | 5 |
| 01de99b | off-1722s-x200.0-idle-s1 | synthetic | 17a2fa21 | – | no | released | failed | InferenceError.decodeLimitExceeded | 36 |
| 01de99b | off-1722s-x200.0-idle-s2 | synthetic | 3a37b4e1 | – | no | released | failed | InferenceError.decodeLimitExceeded | 39 |
| 01de99b | off-1722s-x200.0-idle-s3 | synthetic | d2fd0e08 | – | no | released | failed | InferenceError.decodeLimitExceeded | 39 |
| 01de99b | off-1722s-x200.0-idle-s4 | synthetic | 62e232f5 | – | no | released | failed | InferenceError.decodeLimitExceeded | 52 |
| 01de99b | off-1722s-x200.0-idle-s5 | synthetic | c0e89599 | – | no | released | failed | InferenceError.decodeLimitExceeded | 42 |
| 01de99b | on-1722s-x8.0-idle-s1 | synthetic | 17a2fa21 | 263 | no | released | failed | InferenceError.decodeLimitExceeded | 36 |
| 01de99b | on-1722s-x8.0-inflight-s1 | synthetic | 5834cab4 | 213 | yes (cancelled) | released | failed | InferenceError.decodeLimitExceeded | 33 |
| 01de99b | off-120s-x50.0-idle-s0 | tts | 8b950f9e | – | no | released | published | – | 11 |
| 01de99b | off-1722s-x200.0-idle-s0 | tts | 5767169f | – | no | released | published (960 segs) | – | 130 |
| 01de99b | on-120s-x1.0-inflight-s0 | tts | 118f898f | 21 | yes (cancelled) | released | published | – | 10 |
| 01de99b | on-1722s-x8.0-idle-s0 | tts | 5767169f | 467 | no | released | published (960 segs) | – | 130 |
| 01de99b | on-1722s-x8.0-inflight-s0 | tts | aacca61e | 429 | yes (cancelled) | released | published | – | 116 |
| 01de99b | on-1722s-x8.0-inflight-s0 (repeat) | tts | aacca61e | 418 | yes (cancelled) | released | published | – | 116 |
| 01de99b | on-1722s-x8.0-immediate-s0-reads | tts | 5767169f | 471 | yes (cancelled) | released | published (960 segs), 3,078 reads, 0 errors | – | 131 |
| current | off-1722s-x200.0-idle-s1 | synthetic | 17a2fa21 | – | no | released | published | – | 116 |
| current | on-1722s-x8.0-idle-s1 | synthetic | 17a2fa21 | 262 | no | released | published | – | 116 |
| current | on-1722s-x8.0-inflight-s1 | synthetic | ca49425e | 245 | yes (cancelled) | released | published | – | 103 |
| current | off-1722s-x200.0-idle-s0 | tts | 5767169f | – | no | released | published | – | 131 |
| current | on-1722s-x8.0-inflight-s0-reads | tts | a73b3894 | 430 | yes (cancelled) | released | published (871 segs), 2,868 reads, 0 errors | – | 122 |

In every ON trial the live draft was still on disk after finalize; nothing deleted it. Model
loading never failed: every engine load succeeded cold, so no transient load error appeared.

## Ruled out by code reading (no run needed)

- **Decoder state left over from the cancelled live unit:** `TDTGreedyDecoder.decode` resets
  the predictor at the start of every window, and the encoder input is rewritten per window.
- **Cancellation reaching finalize's jobs:** `InferenceWorker.cancel(job:)` matches only the live
  unit's own `JobID`. A cancelled job surfaces as `CancellationError`, which shows "Cancelled…",
  not the user's message.
- **Header race:** live intelligence writes (`updateIntelligence`) and the stop's final header
  are serialized on the session and store actors. A late update after Stop is rejected
  (`currentMeeting` is nil).
- **Draft I/O:** `loadDocument` ignores an unreadable draft, and the finalizer never reads or
  writes `rolling.json`.

## Not covered

- Apple Intelligence live notes and chapters: the harness runs without them; the app enables
  them only with the Apple Intelligence setting.
- The real capture engine and devices, memory pressure on the user's Mac, dictation during
  finalize, and real Teams audio.

## What would settle the incident

After upgrading to a build containing `8bb9363` and `be6ce08`:

- Finalize should no longer fail on decoder loops, unless more than a quarter of a track loops.
- If it still fails, the message names the stage, track and chunk start, for example "Finalize
  failed while transcribing the microphone track (chunk starting at 7m 18s): speech decoder
  reached its safety limit". A screenshot of that message is enough. It contains no transcript
  text or paths.
- Retrying **Finalize** on the existing meeting after upgrading re-runs from the kept tracks,
  without replaying or sharing anything. That's the user's choice, and it doesn't need to be done
  for this investigation.

Re-running the harness:

```sh
LV_REPRO=1 LV_MODELS_DIR="$HOME/Library/Application Support/LocalVoice/Models" \
LV_REPRO_OUT=/tmp/repro LV_REPRO_TRIALS="off:1722:200:idle:1,on:1722:8:inflight:1" \
swift test --filter LiveFinalizeReproTests   # + LV_REPRO_AUDIO=<dir with mic.s16/system.s16>
```

## B2 pause-aware live and offline pipeline

A three-minute replay used the same two recorded CAF files for the `f1a92d0` baseline and
the new pipeline. macOS `say` rendered Samantha on the mic and Daniel and Karen on the
system track. The script includes pauses, simultaneous mic and system speech, and a fast
monologue whose longer breaths are shortened to exercise the hard-cut fallback. The
capture harness mixes the system track into the mic at 12% with a 40 ms delay. Both arms
used Parakeet and Sortformer, fed audio at 8× pace, and stopped immediately after the last
capture batch.

B2 reused both complete drafts. The finalizer changed system speaker labels while
preserving each segment's text, ID, bounds and word timings. The B2 live-off arm decoded
34 chunks, published with the same word error rates, and took 14.2 seconds to finalize.

| Measure | Track | Baseline | B2 |
| --- | --- | ---: | ---: |
| Live and final text and boundaries equal | Mic | No | Yes |
| Live and final text and boundaries equal | System | No | Yes |
| Live word error rate | Mic | 6.29% | 1.26% |
| Final word error rate | Mic | 10.69% | 1.26% |
| Live word error rate | System | 1.67% | 1.25% |
| Final word error rate | System | 1.67% | 1.25% |
| Estimated mid-word chunk ends | Mic | 2 / 23 | 0 / 19 |
| Estimated mid-word chunk ends | System | 3 / 15 | 2 / 14 |
| ASR calls during finalize | Both | 14 | 0 |
| Finalize wall time | Both | 11.1 s | 5.3 s |

Word error rate uses each track's TTS script. The seam count estimates where an audible
ASR chunk ends inside a word. Both arms use the baseline offline word alignment, with
the cut at least 40 ms inside an estimated word and at least −55 dBFS in 10 ms of clean
TTS on both sides of the cut. The acoustic check rejects word timings that extend into
silence. The remaining two estimated B2 cuts were hard cuts on the system track, and
both transcripts contain the whole word after stitching. During the monologue, the
system track decoded 45.14–59.14 s and 57.14–73.14 s with the expected two-second overlap.
The baseline's window boundaries vary slightly with the rolling poll timing.

The 28m42s synthetic recording was finalized from CAF with no live draft. The
production offline finalizer made 192 real Parakeet calls in 27.5 seconds, with no
decoder-limit failures, and published the derived transcript. Unit tests exercise
decoder retries and draft recovery. Hex's remote-speaker hand-off cuts (fed by its Labs
call-app speaker watchers, e.g. Slack huddle tiles) were not kept: BellaVox has no
call-app watcher, so the chunker cuts on pauses, breath valleys and hard cuts only.

Reproduce on macOS with the three named voices and the provisioned models. Use the
same generated fixture for both builds. To measure a pre-B2 revision, copy the test
harness and `WordErrorRate.swift` into that checkout and omit the read of
`draft.completeBySource`, which B2 adds. Save the baseline JSON on its own run, then
use it as the fixed seam reference for the B2 run.

```sh
swift Scripts/make-pause-meeting.swift /tmp/pause-audio
export LV_REPRO=1 LV_REPRO_AUDIO=/tmp/pause-audio
export LV_MODELS_DIR="$HOME/Library/Application Support/LocalVoice/Models"
export LV_REPRO_TRIALS=on:180:8:immediate:0,off:180:8:immediate:0
export LV_REPRO_EXPECT_REUSE=1
export LV_REPRO_SEAM_REFERENCE=/tmp/pause-before/00-on-180s-x8.0-immediate-s0.json
export LV_REPRO_OUT=/tmp/pause-after
swift test --filter LiveFinalizeReproTests \
  -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
```
