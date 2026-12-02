# Synthetic echo/bleed harness (evidence for `../meetings-hex-fluidvoice-comparison.md` §5)

Preserved copies of the scratch harness used in the meeting comparison. It is **not** part of
the package build: SwiftPM only compiles `Sources/` and `Tests/`, so nothing here runs in CI.
Everything is synthetic: generated envelopes, scripted ASR text, and no recorded audio.
On this host, `replica/` reproduced `replica.out` byte for byte, and `variant/`, `x/` and `y/` rebuilt and ran.

| Folder | What it is | How to run (from the repo root) |
|---|---|---|
| `replica/` | REPLICA (the unmodified classifier) plus HEX-RI / FV-text-RI re-implementations, written from reading upstream; no upstream code copied | `cd docs/investigations/meetings-echo-harness/replica && git show aa31d1f:Sources/LVDSP/EchoBleedClassifier.swift > /tmp/EBC.swift && swiftc -O -o /tmp/replica main.swift Cases.swift Reimpl.swift /tmp/EBC.swift && /tmp/replica` (expected output: `replica.out`) |
| `variant/` | V1/V2/V3 scratch variants of our classifier. These are evidence only, not proposed code | `cd variant && swiftc -O -o /tmp/variant main.swift ../replica/Cases.swift EchoBleedVariant.swift && /tmp/variant`. For the share-rule (`x/`) and windowed (`y/`) checks, build from that directory with `main.swift ../../replica/Cases.swift ../EchoBleedVariant.swift` |
| `prod/` | PROD: tests that drive the real `MeetingFinalizer` with a scripted ASR and an empty diarizer | `git archive aa31d1f \| tar -x -C /tmp/lvcopy`, copy `prod/ZZSynthetic*.swift` into `/tmp/lvcopy/Tests/LVMeetingsTests/`, then `swift test --filter ZZSyntheticEchoReplay` (CLT: add the testing plugin path flags). Expected output: `prod.log` |

Licensing: `Reimpl.swift` re-expresses published thresholds and rules from MIT (Hex) and GPL-3.0
(FluidVoice) projects in our own code. No upstream source was copied. Treat it as research
material, not product code.
