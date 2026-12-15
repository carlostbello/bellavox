# Synthetic echo/bleed harness (evidence for `../meetings-hex-fluidvoice-comparison.md` §5)

See the [build 171 speakerphone regression](build-171.md) and [build 164 two-voice replay](build-164.md).

Preserved copies of the scratch harness used in the meeting comparison. It is **not** part of
the package build: SwiftPM only compiles `Sources/` and `Tests/`, so nothing here runs in CI.
Everything is synthetic: generated envelopes, scripted ASR text, and no recorded audio.
On this host, `replica/` reproduced `replica.out` byte for byte, and `variant/`, `x/` and `y/` rebuilt and ran.

The regular `swift test --filter EchoSuppressionTests` suite also replays synthetic mic and system
tracks through the production finalizer with scripted ASR. It checks that pure speaker bleed is
removed and a loud local reply over remote speech is kept. This does not verify real speech
recognition, quiet double-talk, or room acoustics. For a device check, compare consenting test calls
with headphones and built-in speakers, using the same script and including a short local reply
during remote speech and a mic mute/unmute. Compare the saved tracks with the transcript; a missing
line in the transcript does not prove it was missing from the recording.

| Folder | What it is | How to run (from the repo root) |
|---|---|---|
| `replica/` | REPLICA (the unmodified classifier) plus HEX-RI / FV-text-RI re-implementations, written from reading upstream; no upstream code copied | `cd docs/investigations/meetings-echo-harness/replica && git show aa31d1f:Sources/LVDSP/EchoBleedClassifier.swift > /tmp/EBC.swift && swiftc -O -o /tmp/replica main.swift Cases.swift Reimpl.swift /tmp/EBC.swift && /tmp/replica` (expected output: `replica.out`) |
| `variant/` | V1/V2/V3 scratch variants of our classifier. These are evidence only, not proposed code | `cd variant && swiftc -O -o /tmp/variant main.swift ../replica/Cases.swift EchoBleedVariant.swift && /tmp/variant`. For the share-rule (`x/`) and windowed (`y/`) checks, build from that directory with `main.swift ../../replica/Cases.swift ../EchoBleedVariant.swift` |
| `prod/` | PROD: tests that drive the real `MeetingFinalizer` with a scripted ASR and an empty diarizer | `git archive aa31d1f \| tar -x -C /tmp/lvcopy`, copy `prod/ZZSynthetic*.swift` into `/tmp/lvcopy/Tests/LVMeetingsTests/`, then `swift test --filter ZZSyntheticEchoReplay` (CLT: add the testing plugin path flags). Expected output: `prod.log` |

Licensing: `Reimpl.swift` re-expresses published thresholds and rules from MIT (Hex) and GPL-3.0
(FluidVoice) projects in our own code. No upstream source was copied. Treat it as research
material, not product code.
