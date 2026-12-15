# Speakerphone replay, December 14, 2026

This tests a hypothesis, not a diagnosis of a particular call. No call, microphone, speaker output,
user transcript, Accessibility, Automation, connector, voiceprint or third-party runtime is involved.
Only BellaVox was run. Hex was inspected as source, not benchmarked. No FluidVoice code was used.

## Which path runs?

Paths below are relative to the linked immutable trees. GitHub's latest release endpoint and
`git ls-remote` agreed on [Hex v3.8.1, December 11](https://github.com/anomalyco/hex/tree/48df8ee66f84a9aff86f8dfecb386b3daf4fd06c).
[Hex dev](https://github.com/anomalyco/hex/tree/cc3e571d52dec976108b7b52a3a0c0d5d01686ff)
has the same classifier, word filter, rolling cache and finalizer. Line numbers are dev unless noted.

* `src/app_settings/meetings.rs:408,414,440,602`, `src/app_settings/labs.rs:780,834,841`:
  meetings off by default in release (developer/policy exception); speaker names on. Labs
  voice isolation, mic mute, dictation exclusion, diarization and source selection off; default All.
  `src/meeting/macos.rs:173,195,219`, `src/meeting/audio_source.rs:65`, `src/meeting/capture.rs:1087`:
  Core Audio process tap, ScreenCaptureKit fallback only for All, selected/call mic.
  `src/audio/open.rs:618,633` (stable 613,628), `src/labs/gates.rs:518`: meeting mic voice
  processing **off**, including fallback. Dictation isolation is not meeting PCM cancellation.
* `src/meeting/capture.rs:179,212`, `capture/clock.rs:39`, `audio_writer.rs:19,31`, `tests.rs:1329`
  (last three relative to `src/meeting`): preserve elapsed time through mute/exclusion with zeros,
  compensate delivery delay. Stable pads gaps from one second; dev also pads from 20 ms on
  stream replacement. No whole-session pause found on this route. A pause in *speech* is different:
  `src/meeting/transcript/chunker.rs:14`, `transcript.rs:70,190,371,424` stitch timed words from
  3/6/14 s chunks with 2 s overlap into sentences at punctuation or 600 ms pauses.
* Compared with [the December 2 audit pin](https://github.com/anomalyco/hex/tree/82d4223c789fb76cf98210ba5266bd3524518f98),
  `src/meeting/echo.rs:15,24,216,260,273,291,337` now searches −300…+1200 ms (was +600),
  caps the floor at −50 dB and prefers the lower side gain. 20 ms energies, ±60 s correlation,
  ±5 s gain/noise, 9 dB margin. At least half local is Local; at most 20% without a burst is Bleed;
  ambiguous evidence can fall back to text. Not a waveform filter or a howl detector.
* `src/meeting/transcript.rs:65`, `transcript/echo_words.rs:9,32,46,67,107`: unflagged post-ASR
  suppression groups mic sentences up to 700 ms apart. Bleed drops. Unlike old `transcript.rs:625`,
  Local no longer vetoes an ordered copy of ≥3 words or a ≥2-word tail of a longer remote turn.
  Unknown can also match ≥60% of tokens for ≥3 words. Nearby comparison window 2.5 s, 500 ms
  lead allowance. Noncopy local sentences can survive a dropped turn. Words supply evidence;
  the removal unit is an entry. Verbatim replies are a risk, not proof of identity.
* `src/meeting/transcript/rolling_cache.rs:91,150,339,401`, `finalize.rs:88,156,170,205`:
  live waits for advancing reference coverage and revisits the tail; final can reuse complete tracks,
  rebuild missing ones from WAV and rejoin/filter. `src/meeting/speakers.rs:538`,
  `speakers/naming.rs:514,602,684,813,847`: mic You, system Them or named/clustered. App evidence
  via Accessibility and optional remote diarization don't unmix voices on the mic.
* `src/meeting/echo.rs:503,519,563,580,595`, `transcript.rs:2749,2794`, `transcript/rolling.rs:850`
  cover lag, mixed speech, local bursts, headphones and incremental parity. Ignored
  `echo_replay_tests.rs:1,219` and `live_replay_tests.rs:1,144` need external data; a recording's
  own transcript isn't independent truth.

### Alternatives checked at their public HEADs

These are source comparisons only, not measured results or claims about shipped defaults.

* [FluidVoice](https://github.com/altic-dev/FluidVoice/tree/bc78dd888bac8aa1adfb1214bcb8c0eb6e27b761),
  `Sources/Fluid/Services/Meeting/MeetingCaptureEngine.swift:113,584,1058,1231,2841`: the
  pre-production AEC3 path can feed system render audio to the canceller. Route admission and
  a kill switch matter. `Backend/MeetingUnitEchoVerdictProvider.swift:36,122,135` separately
  compares overlapping application and mic units with a causal word check. AEC and transcript
  deduplication are different layers. Not a dependency-free drop-in.
* [Transcriber](https://github.com/moritzjuliankrause/Transcriber/tree/964dc6680d7931f415b9cd663ed3949e076a1870),
  `Sources/Transcriber/Audio/EchoGate.swift:67,98,123` gates mic frames from delay, gain and
  correlation; `Transcription/EchoDeduplicator.swift:14,27,37` also offers timed token-set
  matching (≥3 tokens, ≥60% of smaller set, 1.5 s slack). This can match a reply that reorders
  the same words or includes new ones. Don't blank mic audio or adopt unordered deletion here.
* [Meeting Transcriber](https://github.com/pasrom/meeting-transcriber/tree/60c0b9e23b9287d481fd00cbd89a8ef3a2cd1059),
  `app/MeetingTranscriber/Sources/PipelineQueue+EchoCancellation.swift:29,99,118,189`: stages a
  LocalVQE result and checks removal before adopting it as the working mic track. Here the
  safety check is instead on the original two envelopes and matching text, without a new model.

### BellaVox

[BellaVox build 164](https://github.com/carlostbello/bellavox/tree/d196758748100dd7c654621ab4f253b257ce4b99), paths under `Sources/`:

* `LocalVoice/Composition.swift:122,194,250`, `LVCapture/MeetingCaptureEngine.swift:14,147,225,302`,
  `LVStorage/CAFTrackWriter.swift:81,112`: separate mic and system (default everything), mute zeros,
  timestamp placement with gap padding. No meeting AEC. `LVMeetings/SegmentBuilder.swift:46,80,114,157`
  forms sentences, assigns the mic a fixed identity, labels system sentences by word-duration vote.
  `MeetingFinalizer.swift:203` runs Sortformer **only on system**; `LocalVoice/MeetingsView.swift:909`
  supports renaming. A leaked remote sentence kept on mic looks local regardless of remote clustering.
* `LVDSP/EchoBleedClassifier.swift:179,250,330,367`: ±1.2 s lag, 60 s blocks every 10 s,
  capped floor and lower side gain; five locally loud frames retain a whole sentence. System-active
  frames with mic at floor still enter correlation and gain. `LVMeetings/RollingTranscriber.swift:483,545`
  delays mic decisions while system advances, uses bounded history, releases on stalls.
  `MeetingFinalizer.swift:100,121,141,168` reuses complete drafts without filtering mic twice;
  independently decoded mic gets the shared filter. Don't extrapolate the older audit's lag failures.

## Reproduce without a microphone

From the experimental tree on Apple Silicon with the provisioned manifest models and installed
local voices. File output only. The test checks SHA-256 of the exact signed 16-bit mono PCM after
the 4096-byte `say` WAV header, failing closed on voice or format drift. Generated clips stay in
ignored build storage. The test uses the same mixers with the switch off and on.

```sh
mkdir -p .build/echo
say -v Samantha -r 165 -o .build/echo/remote.wav --data-format=LEI16@16000 'The silver train will arrive at the station before sunset.'
say -v Daniel -r 165 -o .build/echo/local.wav --data-format=LEI16@16000 'Please bring the purple folder to my office tomorrow.'
say -v Daniel -r 165 -o .build/echo/reply.wav --data-format=LEI16@16000 'Yes.'
say -v Samantha -r 180 -o .build/echo/other.wav --data-format=LEI16@16000 'We planted seven yellow flowers beside the kitchen window.'
export LV_MODELS_DIR="$HOME/Library/Application Support/LocalVoice/Models"
for arm in '1 0' '0 0' '0 1'; do
  LV_ECHO_RAW="${arm% *}" LV_ECHO_EXPERIMENT="${arm#* }" LV_ECHO_REPLAY=1 swift test \
    -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing \
    --filter SpeakerphoneReplayTests || break
done
```

Only capture and clock are simulated: `PacedCapture` (100 ms packets, 24×), `ManualClock`, fresh
temporary sessions, production CAF, scheduler, manifest-verified Parakeet and Sortformer, rolling
Stop drain and persisted draft, final after live, separate offline final without a draft. Short
trials often drain at Stop; these aren't real-time latency measurements. Raw means **unfiltered ASR**,
not perfect recognition. Models: `Support/ModelManifest.json` asset set
`parakeet-tdt-v2-sortformer-high-v2-pilot-1`, ASR `ee09c569f73759e6d44c9bd16766f477b2b36d39`,
diarizer `ae9a27ab45dc0aa3abede7d2d6bad2b7a69aa6d1`.

## Results and decision

Tested code: `82e49983857cbf8043e1d1a4b87a16bd37fa4799`, direct child of build 164.
The three views agreed on the metrics below: persisted Stop draft, final using live work,
and fresh offline final. The scheduler observer checked zero final ASR calls with live on and
positive calls for fresh finalization. Both finals checked the diarizer descriptor. These are
**24 primary mixes, not 72 independent calls**, plus three clipping probes below. A copy is a remote
phrase on mic with all four markers (silver/train/station/sunset or yellow/flowers/kitchen/window)
while present on system. A near-copy with a missing verb still counts. Local = all four distinct
local markers (purple/folder/office/tomorrow) or the word yes. This measures source errors, not
speaker identification, DER or WER. Two intentional identical-text stress cases are scored separately.

| Mix (count) | Mic copies: raw → stock → experiment | True local turns: raw → stock → experiment |
|---|---|---|
| Mic only, system only, headphones-like independent speech (3) | 0 → 0 → 0 | 2 → 2 → 2 of 2 |
| Bleed, −400 ms, +1 s (3) | 3 → 0 → 0 | — |
| Strong double-talk, with/without mute (2) | 0 → 0 → 0 | 2 → 2 → 2 of 2 |
| Quiet/soft overlap, with/without mute (4) | 4 → 2 → 2 | 0 → 0 → 0 of 4 |
| Early/late overlapping Yes, with/without mute (4) | 4 → 3 → 3 | 0 → 0 → 0 of 4 |
| Post-mute normal, new phrase/gain, −400 ms, +1 s (4) | 4 → 4 → 0 | — |
| Post-mute 400 ms dropout mid-phrase (1) | 1 → 1 → 1 | — |
| Post-mute copy followed by separate Yes (1) | 1 → 1 → 0 | 1 → 1 → 1 of 1 |
| Total excluding deliberate identical repeats (22) | **17 → 11 → 6** | **5 → 5 → 5 of 13** |

All 78 scored primary remote phrase occurrences stayed on system (four markers each; excludes five
lead-in phrases for the alternate-text case). In the two identical repeats, a stronger copy of the
same clip at +700 ms stands in for a deliberate repeat, not an independently voiced reply. Mic text
survived 2/2 raw, 1/2 stock, 1/2 experimental: the unmuted repeat is already lost in build 164.
No additional recognized local turns were lost. **Eight overlapping local lines were never
recognized even without suppression.** This is not evidence of reliable separation of quiet talkers.

Each clip starts at 1 s, or 21 s after five remote phrases 4 s apart with mic zeroed. Default
bleed is +60 ms ×0.18 (alternate ×0.28), plus a reflection 40 ms later ×0.035. Local starts
+200 ms ×0.8, quiet ×0.09 or soft ×0.24. Yes starts +1 s ×0.45, +2.8 s or +3.8 s ×0.8.
Dropout is zeroed PCM, not a hardware restart. The isolated controls use silent opposite tracks.
No consenting physical call setup was available. Room paths, Teams processing, clocks, clipping,
different voices/languages, returned far-end echo and feedback oscillation remain unverified.

### Hex-style fragment ablation

Three additional post-mute probes cut the mic copy at +2.2 s (prefix), before +0.8 s (suffix),
or both (middle). Use mic entries here, **not** the four-marker metric: a clipped phrase lacks
some markers by construction. Stock kept a nine-word prefix and seven-word suffix. Requiring
whole-sentence equality also kept both. Matching the entire mic entry against a contiguous
remote run with aligned endpoints removed both, with no other change in primary metrics. The
middle produced no stock mic entry and is not counted as an improvement. Each system track
kept all six phrases in each view. This compares our implementations, not a run of Hex.

The matching concept comes from Hex `src/meeting/transcript/echo_words.rs:107`. We deliberately
keep a higher word minimum, no fuzzy or bag match, and require an independent acoustic fit.
The deliberate repeat after mute has matching text: text alone is not sufficient. The unit test
`postMuteCopyRequiresBothSignalAndMatchingSentence` also exercises extra and reordered words,
short answers, a loud interruption, stale/missing references and the off switch.

### Opt in and roll back

**Keep off by default.** On this branch only, launch the experimental binary with
`LV_ECHO_EXPERIMENT=1` to opt in. Quit and relaunch without it to revert for new work.
This isn't a persisted preference or an instruction to install. Complete saved drafts can be reused;
changing the flag does not restore filtered text to an existing draft. No PCM, raw track retention,
speaker IDs, edit format, cursor rules or permission changes. No new name inference.

The extra rule runs only for mic sentences stock would keep. At least one cumulative second
at the digital floor while system is active in the preceding five seconds suggests an unreliable
block fit, not proof of mute. Refit **only on the candidate span**, trimming digital floor at
the edges without closing interior gaps. Require ≥1 s active reference,
correlation ≥0.98, median attenuation ≥6 dB, no mic frame above −50 dBFS exceeding the delayed
reverberant prediction by >6 dB, and an already available contiguous system run matching all
normalized mic words (≥4) with both endpoints within 500 ms after lag correction. No partial-token deletion,
new wait or retraction. A dropout that changed the words was deliberately left alone.
These thresholds are conservative hypotheses on a small synthetic set, not calibrated probabilities.
Identical highly correlated simultaneous speech can still be mistaken for a copy. Before enabling
by default, compare consenting headphone/speakerphone calls with short replies, real mute and
route changes; independently annotate both sources. Don't widen deletion rules to compensate for
words the recognizer never emitted.

## Speakerphone Lab

The follow-up experiment uses the same fixtures, pins and marker scoring. With the setup above, run

```sh
LV_ECHO_RAW=0 LV_ECHO_EXPERIMENT=0 LV_ECHO_PARITY=1 LV_ECHO_REPLAY=1 swift test \
  -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing \
  --filter SpeakerphoneReplayTests
```

Enable **Labs → Reduce speakerphone duplicates** before recording. To revert, disable it and
remove any environment overrides. Existing transcripts stay as published. The earlier
post-mute experiment is independent and was disabled for this arm.

Like Hex, the Lab groups nearby sentences (up to 700 ms apart) and checks ordered words.
BellaVox protects local acoustic evidence even when the words match. For uncertain evidence
it uses a lag-aligned comparison allowing a single plural variation. Rolling transcription
can reconsider the last 30 seconds when system evidence arrives. Retraction resets affected
readers. Finalization decodes the microphone again with the full reference, adding ASR cost.
See `SegmentBuilder.swift`, `RollingTranscriber.swift` and `MeetingFinalizer.swift` under
`Sources/LVMeetings`. This filters transcript entries. It cannot cancel feedback, recover
words missing from recognition or identify a person.

| Measure | Build 164 | Earlier experiment | Speakerphone Lab |
|---|---:|---:|---:|
| Wrong-track copies across 22 mixes, lower is better | 11 | 6 | 7 |
| Local turns retained out of 13 | 5 | 5 | 5 |
| Deliberate repeat proxies retained out of 2 | 1 | 1 | 2 |

Draft, final after live and standalone final agreed on these measures. The Lab removed all
four ordinary post-mute copies and the copy preceding a separate Yes. One extra copy survived
in the quiet/soft group compared with stock. Seven copies remained across quiet/soft
overlap (3), overlapping replies (3) and a mid-phrase dropout (1). Controls, strong double-talk
and the three basic bleed/offset cases had no copies. All three clipping probes had no mic
text and system markers remained intact. Eight quiet or short overlapping turns were already
missing in raw ASR. The two repeat proxies use the same waveform and do not establish safety
for real replies. Keep the Lab opt-in pending independently labelled speakerphone calls.

## Recover overlapping speech

This separate, default-off Lab includes the grouped transcript filter. It goes beyond the
inspected Hex meeting path by trying to remove playback **before microphone recognition**.
It changes only a temporary decoder input. No driver, input route, permission, recording
format, model, or original sample timestamp changes. This does not mute playback, prevent
acoustic feedback or establish anyone's identity.

For each bounded microphone ASR chunk, `LVMeetings/ReferenceReduction.swift` reads the
same sample range of system audio. It searches normalized correlation across disjoint
32 ms windows at 16 kHz, between −500 ms and +1200 ms. It checks for a common delay
and consistent attenuation, then estimates one possible early reflection. A joint least
squares fit must explain over 99.9% of the energy in at least four windows with consistent
coefficients. Missing reference data or an uncertain fit leaves the decoder input alone.
Subtraction preserves digital zeros and skips 20 ms blocks whose energy would rise.
When this Lab is on, raw energy alone cannot discard a sentence after the decoder may have
heard a different signal. The grouped text and lag checks still run. Partial reference
availability can produce different live and final text. This adds CPU and bounded CAF reads.

### Reproduction and limits

Use the four hashed synthetic clips, model directory and plugin flags above. For the
original cases, leave `LV_REFERENCE_PROBES` unset. Set it to 1 for four additional mixes.
The two arms below use the same experimental transcript matcher. Build 164 is the
separate stock run above. Only BellaVox was executed.

```sh
for probes in 0 1; do
  for reduction in 0 1; do
    LV_REFERENCE_PROBES="$probes" LV_REFERENCE_REDUCTION="$reduction" \
      LV_ECHO_RAW=0 LV_ECHO_EXPERIMENT=0 LV_ECHO_PARITY=1 LV_ECHO_REPLAY=1 swift test \
      -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing \
      --filter SpeakerphoneReplayTests || exit 1
  done
done
```

| Outcome | Stock | Transcript Lab | Recover overlapping speech |
|---|---:|---:|---:|
| Wrong-track marker copies across 22 mixes | 11 | 7 | 0 |
| Local turns with all expected markers | 5/13 | 5/13 | 13/13 |
| Deliberate identical repeat proxies retained | 1/2 | 2/2 | 2/2 |
| Clipping probes with residual mic text | 2/3 | 0/3 | 0/3 |

The first 27 cases informed the design. They strongly favor a linear, stable echo path.
An intermediate implementation left unexpected text at −400 ms. Requiring the joint
fit corrected this case without relaxing the no-text check. Draft, final after live, and
offline final agreed on the scored markers. All expected system markers survived.

Four additional mixes used the alternate phrase, a 2,731-sample direct delay and a
393-sample reflection offset. Transcript filtering alone kept the drift case and missed
the other three local turns. Signal reduction also kept the quiet sentence and the short
reply. The room probe added another reflection at 1,313 samples. Both arms missed the
expected local markers there. Signal reduction produced one unverified mic segment in
that case. These are new mixes of the same voices, not an independent speaker corpus.
Marker counts cannot establish word accuracy or safety on actual devices. Clock drift,
nonlinear playback, gain changes, many reflections or a microphone that captures the
same program material intentionally may defeat the fit or cause speech loss.

To roll back, disable both speakerphone Labs and clear environment overrides. Reprocess
while raw tracks remain available. New experimental drafts carry an optional flag so the
finalizer will read the original microphone track instead of reusing filtered mic text.
Older drafts without this marker retain their previous reuse behavior. Existing published
transcripts stay untouched until explicitly reprocessed.
