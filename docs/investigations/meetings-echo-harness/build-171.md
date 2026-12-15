# Loud speakerphone copies, December 15, 2026

Public main and the reported build 171 were both `d3ec157a49322177740982843350b9ad06375b18`.
The earlier candidate `86ac0f3723df94d6500751307494fa7e3c1b1a8a` had the same tree.
The screenshots establish duplicate text. They cannot tell us the audio delay, room response,
gain, stage of processing or which settings were active when that stage started.

## Where the switches take effect

Source references are under `Sources/` at build 171.

* `LocalVoice/DesktopLabsView.swift`, `WindowManager.swift:256` and `AppModel.swift:1271`
  update the in-memory settings snapshot before the debounced disk save.
  `Composition.swift:67–73,287` and `AppModel.swift:1767–1778` sample it when creating
  the rolling transcriber. Changing a switch mid-call leaves that instance unchanged.
* Reduce enables grouped transcript reconciliation. Recover enables that too and attempts
  pre-recognition subtraction on the mic decoder input. Missing or short references and
  uncertain fits return the input unchanged. The direct fit has a 0.45 gain limit before
  mic amplification (`LVMeetings/ReferenceReduction.swift:8–34`). Excluding dictation
  from the mic does not control these checks.
* `LVMeetings/RollingTranscriber.swift:574–650` waits for advancing System coverage,
  releases stalled results and can reconsider 30 seconds of published mic text with
  180 seconds of energy history. Corrections invalidate cursors from the rewrite point.
  A preview can still show copies before the reference arrives.
* `LocalVoice/MeetingsView.swift:543`, `AppModel.swift:2250` and `Composition.swift:211–217`
  construct a finalizer with current settings for each job, including Reprocess.
  Changing a setting alone leaves a saved transcript unchanged.
  `LVMeetings/MeetingFinalizer.swift:98–132,174–179` requires two nonempty tracks for
  cross-track filtering. If either the job or draft uses experimental mic processing,
  the finalizer decodes Mic again, even with a complete draft. It can reuse a covered
  System draft. Without a draft it decodes both tracks. Reconciliation is bounded by
  shared coverage. Missing audio cannot be reconstructed from displayed text.

## Reproduction and change

The new 77-second test uses synthetic speech with simulated capture and clock, real
manifest-verified Parakeet and Sortformer, temporary storage and production transcription.
It passes the settings directly. The UI wiring above was checked in source.
Remote clips start at 14–24, 48–53.1, 66 and 71 seconds. Mic receives a loud 0.76 copy
80 ms later and a 0.035 reflection at 120 ms. These are experimental choices.
A quiet and a normal independent line start at 31 and 38 seconds. Another voice repeats
the two-word and one-word replies at 57 and 59 seconds. These controls are separated
from playback. The earlier suite covers simultaneous speech.

Build 171's grouped matcher required at least 6 dB attenuation on its normal coupled path.
The direct copy here is only about 2.4 dB down. It also exceeded Recover's direct fit limit.
The older text comparison searched within bounded System groups, with contiguous words,
a narrow plural exception and endpoint checks. Different line breaks alone need not fail.
In this replay the decoder combined four System rows into one Mic row and joined two
short answers. A separate deterministic test forces a three-second difference in displayed
starts, a missing internal reference word, a cross-line continuation, separate short
fragments and a simultaneous prefix. Displayed starts measure sentence cuts, not PCM lag.

The added opt-in path in `LVMeetings/AlignedEcho.swift` checks timed words across System
lines after lag correction. It permits one omitted internal System word for six or more
mic words. It never skips an extra mic word. Fragments under four words require a contiguous
match to a longer verified sentence. `LVDSP/EchoBleedClassifier.swift` checks local
correlation ≥0.93, stable attenuation and independent energy bursts. Only complete matched
mic sentences are removed. Existing rules still apply independently. Raw audio, System
text, switches and defaults are unchanged. Disable both Labs and reprocess with retained
tracks to return to standard filtering.

| Measurement | Build 171 | Local change |
|---|---:|---:|
| Reduce, pre-stop Mic rows starting before 60 s, including four controls | 10 | 4 |
| Reduce, copied remote markers in each complete output | 10/10 | 0/10 |
| Recover enabled, copied remote markers in each complete output | 10/10 | 0/10 |
| System markers retained, either setting | 10/10 | 10/10 |
| Independent Mic controls at expected times, either setting | 4/4 | 4/4 |

Complete outputs are saved draft, final after live, standalone final and reprocess.
Counts are per output. A marker represents one remote clip, regardless of sentence cuts.
The pre-stop snapshot covered 65.78 seconds. It excludes the last two clips.

## Broader controls

The [earlier paired replay](build-164.md) was rerun with both settings. Each of its 27
cases agreed across draft, final after live and standalone final. These scores were
unchanged from the published baseline. Results measure expected words present in
the output, including recognition failures.

| Older suite | Reduce alone | Recover enabled |
|---|---:|---:|
| Wrong-track copies in 22 primary mixes | 7 | 0 |
| Local turns with required markers | 5/13 | 13/13 |
| Deliberate repeat proxies retained | 2/2 | 2/2 |
| Clipping probes with residual mic text | 0/3 | 0/3 |

Reduce still leaked copies in the gap, muteReply, muteQuiet, clearReply, muteClearReply,
soft and muteSoft mixes. Neither editing speaker names nor grouping transcripts can
restore a quiet reply absent from the decoder output.

Four additional probes reproduced the earlier limitations. Reduce retained only the drift
case and leaked a copy over the quiet sentence. Recover also retained the quiet sentence
and short reply. Both missed the local markers with a second reflection. Recover emitted
one unverified Mic row in that room simulation.

## Repeat locally

From the repository root on macOS with the pinned assets in LV_MODELS_DIR and the same
installed voices, run the following. The renderer writes synthetic WAVs in .build/echo.
The test rejects changed PCM hashes. On the Command Line Tools runner each Swift test
invocation also needed `-Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing`. For the baseline use the same test files and renderer
over the unmodified build 171 production sources. The new expectations should fail there.

```sh
docs/investigations/meetings-echo-harness/render-boundaries.sh
swift test --filter AlignedEchoTests
for recovery in 0 1; do
  LV_BOUNDARY_REPLAY=1 LV_REFERENCE_REDUCTION="$recovery" swift test --filter boundaryReplay
done
```

This is a controlled regression, with no physical speakerphone test. Variable gain,
room reflections, stale references, divergent recognition and isolated short copies
can still defeat the filter. It cannot recover words the recognizer missed. A useful
next check is a consenting dummy call reading this script through speakers with Reduce
selected before Start. Compare preview, final and reprocess by build, timestamp and
duplicate or missing marker counts. No private transcript or call audio is needed.
