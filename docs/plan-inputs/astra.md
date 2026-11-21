# Astra: first-party inference feasibility and asset/build policy

Research date: 2026-11-20. Contribution to planning, not an implementation or a performance certification.
Read in full: `README.md`, `docs/architecture.md`, `docs/reference-apps.md`, and `docs/acceptance.md`.
Research used public model cards, repository APIs, text metadata/MIL graphs, and permissively licensed reference source; no model binaries, weights, native execution, builds, or tests were downloaded/run.

## Decision

Choose **first-party, model-specific Swift adapters over Core ML**: Parakeet TDT 0.6B v2 for English ASR and streaming Sortformer 4spk v2.1, using its high-context export for post-meeting processing.
Ship no SwiftPM dependencies, Python, NeMo, FluidAudio, SentencePiece library, generic tensor runtime, inference subprocess, or local HTTP service.
Apple frameworks suffice for execution and glue: CoreML, Accelerate, AVFoundation, Foundation, CryptoKit, and the application frameworks already required by the product.
This is technically credible from inspected interfaces; it remains conditional on asset approval and real inference acceptance on an approved isolated Apple Silicon runner.
Do not represent public availability or an HF license tag as approval. The Sortformer license discrepancy below is an asset-release gate.
Keep pinned, trimmed `transcribe.cpp` + `ggml` as a measured fallback if this narrow adapter cannot meet accuracy, latency, memory, or maintenance requirements.
Do not replace Parakeet with SpeechAnalyzer, replace diarization with track labels, or rewrite a tensor engine to avoid one dependency.
Optional FoundationModels cleanup is downstream of transcription; deterministic Swift cleanup must work with Apple Intelligence disabled/unavailable, and must preserve original timed words.

## Exact candidate pins and provenance

| Role | Repository | Immutable revision | Selection |
| --- | --- | --- | --- |
| Selected ASR export | `FluidInference/parakeet-tdt-0.6b-v2-coreml` | `ee09c569f73759e6d44c9bd16766f477b2b36d39` | `Preprocessor`, `Encoder`, `Decoder`, `JointDecision` compiled bundles and `parakeet_vocab.json` |
| Selected diarizer export | `FluidInference/diar-streaming-sortformer-coreml` | `ae9a27ab45dc0aa3abede7d2d6bad2b7a69aa6d1` | Root `SortformerNvidiaHigh_v2.1.mlmodelc`; do not select similarly named v2, V2, or v3/palettized files |
| Alternative ASR, not provisioned | `FluidInference/parakeet-tdt-0.6b-v3-coreml` | `7dd20fe6b1797d35f5e3307e8b1732d9a178edfe` | Multilingual expansion only; different vocabulary/blank contract |
| Alternative diarizer, not provisioned | `FluidInference/speaker-diarization-coreml` | `7eab74f3463c736418d0eb10296261ae581146c9` | Community-1 segmentation + embedding + clustering if four-speaker scope is insufficient |
| ASR upstream reference | `nvidia/parakeet-tdt-0.6b-v2` | `c00e38779b028d48624b08ab3d9909952db43901` | Current inspected upstream snapshot, **not proof** of the converter's original source revision |
| Diarizer upstream reference | `nvidia/diar_streaming_sortformer_4spk-v2.1` | `cd03eee90fbec18297ac31b8c21546e596b7f71c` | Same provenance caveat; obtain converter/checkpoint lineage for approval |

English-only scope favors v2's 1,024 text tokens over v3's 8,192; the v2 export also has a compact, explicit split-model interface.
Use the selected encoder's existing 6-bit palettized export, not an unreviewed re-quantization. The preprocessor is int8-linear, decoder/joint float16 internally; external tensors remain float32/int32.
FluidAudio source reference: [`e0c6103bc87a88d25276cad491c86e757f58c865`](https://github.com/FluidInference/FluidAudio/tree/e0c6103bc87a88d25276cad491c86e757f58c865), Apache-2.0; study algorithms/interfaces and implement independently.
NeMo algorithm reference: [`99c252a77e7a1f57319618539882faa0d9c1abd2`](https://github.com/NVIDIA/NeMo/tree/99c252a77e7a1f57319618539882faa0d9c1abd2), especially `nemo/collections/asr/modules/sortformer_modules.py`; a research reference, not an application dependency.
Hex MIT behavior reference remains [`7894cac951512bf40cd75d305293dc052d1ad6d5`](https://github.com/anomalyco/hex/tree/7894cac951512bf40cd75d305293dc052d1ad6d5). FluidVoice GPLv3 is behavior-only: do not copy its code.

## Licenses and notices: keep code, conversion, and checkpoint rights separate

- Parakeet v2 upstream and Core ML cards both specify **CC-BY-4.0**. Include the license, NVIDIA and Fluid Inference attribution, original and conversion URLs/revisions, and a statement identifying the converted/quantized form and our subsequent changes, if any.
- The v2 card refers to a LICENSE file, but no LICENSE exists in the inspected export listing. Provision the authoritative CC-BY-4.0 text and a reviewed attribution notice separately; do not ship a broken license link as the notice.
- Sortformer upstream explicitly uses the **NVIDIA Open Model License**. Its conversion card says CC-BY-4.0, while `SortformerNvidiaHigh_v2.1.mlmodelc/metadata.json` says MIT and names Benjamin Lee. These are conflicting scopes, not interchangeable licenses.
- Approval must establish conversion provenance and applicable additional conversion terms; the upstream NVIDIA terms cannot be erased by the HF tag or embedded MIT string. Preserve all applicable notices and record the resolution in the approved asset pack.
- The inspected [NVIDIA license](https://www.nvidia.com/en-us/agreements/enterprise-software/nvidia-open-model-license/) has release date October 24, 2025. It requires an agreement copy and a Notice containing **“Licensed by NVIDIA Corporation under the NVIDIA Open Model License”** when distributing the model; also review its incorporated Trustworthy AI terms and other use conditions. Preserve the exact reviewed versions, not only live URLs.
- Attribute NVIDIA NeMo, Fluid Inference, and the converter credits Benjamin Lee / GradientDescent2718 as applicable. Do not claim NVIDIA/FluidInference endorsement. The Cosmos-specific branding clause does not make this a Cosmos model.
- The pyannote alternative is a mixed-scope repository: the named Community-1 set is scoped CC-BY-4.0; legacy `pyannote_segmentation` is MIT (CNRS 2023), and legacy WeSpeaker weights are CC-BY-4.0. Read its pinned `NOTICE.md`, `PROVENANCE.md`, and `provenance.json` before selecting files.
- Studying Apache/MIT code does not require linking it. If implementation later copies/adapts actual source, identify that dependency honestly and preserve its license, copyright, modification notices, and applicable NOTICE content; independent implementation is the intended route.

## Complete selected export inventory

All sizes below are bytes. `L` means SHA-256 reported by the HF tree API's `lfs.oid`; `T` means SHA-256 computed over fetched UTF-8/text-file bytes in memory.
No binary payload was fetched to verify an LFS claim. Provisioning must hash the actual delivered bytes. Git blob SHA-1 and Xet hashes are **not** file SHA-256.
Paths in the first table are relative to the selected v2 ASR repository/revision above; retain every listed bundle leaf, including analytics and MIL files.

| Path | Bytes | SHA-256 | Evidence |
| --- | ---: | --- | --- |
| `Preprocessor.mlmodelc/analytics/coremldata.bin` | 243 | `03ab3c1327a054c54c07a40325db967ec574f2c91dcc8192bfa44aa561bcf2d8` | L |
| `Preprocessor.mlmodelc/coremldata.bin` | 494 | `d88ea1fc349459c9e100d6a96688c5b29a1f0d865f544be103001724b986b6d6` | L |
| `Preprocessor.mlmodelc/metadata.json` | 2974 | `fb16c581ff5e1b962e7cb2181ed892cd32f9f84c12b6e80ff3e089f28e35bcbb` | T |
| `Preprocessor.mlmodelc/model.mil` | 27166 | `3e06d16fd061294c8a75be68c43a3b1ed1f593d4a9c35249e9cdbccadc59721e` | T |
| `Preprocessor.mlmodelc/weights/weight.bin` | 298880 | `a5f7df6c7f47147ae9486fe18cc7792f9a44d093ec3c6a11e91ef2dc363c48dc` | L |
| `Encoder.mlmodelc/analytics/coremldata.bin` | 243 | `42e638870d73f26b332918a3496ce36793fbb413a81cbd3d16ba01328637a105` | L |
| `Encoder.mlmodelc/coremldata.bin` | 485 | `4def7aa848599ad0e17a8b9a982edcdbf33cf92e1f4b798de32e2ca0bc74b030` | L |
| `Encoder.mlmodelc/metadata.json` | 2926 | `58222fbc48c13c49d9715567803cd50cb9c23e4360462e0f8ffcea59a2c73c63` | T |
| `Encoder.mlmodelc/model.mil` | 959769 | `ed7b19156ca29fa7dfd6891deb9fda4b0e8893f68597c985d135736546a43808` | T |
| `Encoder.mlmodelc/weights/weight.bin` | 445187200 | `4adc7ad44f9d05e1bffeb2b06d3bb02861a5c7602dff63a6b494aed3bf8a6c3e` | L |
| `Decoder.mlmodelc/analytics/coremldata.bin` | 243 | `46de1a6fe2e49d19a2125bc91acf020df7f2aea84ba821532aade8427a440b05` | L |
| `Decoder.mlmodelc/coremldata.bin` | 554 | `d200ca07694a347f6d02a3886a062ae839831e094e443222f2e48a14945966a8` | L |
| `Decoder.mlmodelc/metadata.json` | 3427 | `90a279b822496316458febc0ce761ab05954fadd9d66aa97bea077a35fc8f2b2` | T |
| `Decoder.mlmodelc/model.mil` | 13106 | `7b95a5a6b672c652000348a67b6d4d92bb8e176b978c6666fe73c28a4d7ec579` | T |
| `Decoder.mlmodelc/weights/weight.bin` | 14429952 | `27d26890221d82322c1092fd99d7b40578e435d5cf4b83c887c42603caf97aba` | L |
| `JointDecision.mlmodelc/analytics/coremldata.bin` | 243 | `f1183ba213bb94a918c8d2cad19ab045320618f97f6ca662245b3936d7b090f7` | L |
| `JointDecision.mlmodelc/coremldata.bin` | 534 | `e2c6752f1c8cf2d3f6f26ec93195c9bfa759ad59edf9f806696a138154f96f11` | L |
| `JointDecision.mlmodelc/metadata.json` | 2936 | `ba8d309417b9acd4a175fdb15687de6a941db2f5b06666a60e7cf3cc8e2d3c3c` | T |
| `JointDecision.mlmodelc/model.mil` | 9722 | `93bf82042235127cb81ab537dcae47a1c2e7e242ce4ffdaf772981b45eedc4f0` | T |
| `JointDecision.mlmodelc/weights/weight.bin` | 3453388 | `ca22a65903a05e64137677da608077578a8606090a598abf4875fa6199aaa19d` | L |
| `parakeet_vocab.json` | 18762 | `57019fe3c745772ca83a1b048a4bb951cd51329504ea33d4d83316b96e279a97` | T |

ASR total: **464,413,247 bytes**, excluding separately packaged notices. Do not fetch the repository's obsolete/alternative ParakeetEncoder, RNNTJoint, or Melspectogram bundles. Its `config.json` is `{}` and supplies no usable decode contract.
The next table is relative to `SortformerNvidiaHigh_v2.1.mlmodelc/` at the selected diarizer pin.

| Path under that bundle | Bytes | SHA-256 | Evidence |
| --- | ---: | --- | --- |
| `analytics/coremldata.bin` | 202 | `ceea71a83db34972fc026fe3e047f7382be7774cabcb4e6a5312e14f1e23dcab` | L |
| `coremldata.bin` | 1101 | `f2b71d81bfc04b1ad336a04dc7bccf96eba0606ca019caf7fc60530131a3812f` | L |
| `metadata.json` | 5193 | `ebe3e1e546b9daeae5b1fad50f1dac865175f2081c65ceaab636042c1cc03e15` | T |
| `model0/analytics/coremldata.bin` | 108 | `5a8281049b2a65a3be541cfd9f949e84b8fe1c5251ce90e46da1626fed54e58a` | L |
| `model0/coremldata.bin` | 642 | `57acc3d7b2bc531b540943d67ac902482f92f9f92a6298e6d2028e751d8202eb` | L |
| `model0/model.mil` | 63603 | `378ac8b7e19ccebf78c07ce2b0f513220a6a289ad6f0a7b3d52edb552db9a78b` | T |
| `model0/weights/0-weight.bin` | 8948544 | `88a98803e35186b1dfb41d7f748f7cee5093bb6efeb117f56953c17549792fa4` | L |
| `model1/analytics/coremldata.bin` | 108 | `5a8281049b2a65a3be541cfd9f949e84b8fe1c5251ce90e46da1626fed54e58a` | L |
| `model1/coremldata.bin` | 607 | `5baa07494b68afa0d891aec66e99849bddd06593a51a855e128eb73993a6f3b7` | L |
| `model1/model.mil` | 3024497 | `b6999fbaa4706db559eef058ae1d8354ae9e04cd0729b5906c87d9feec44123e` | T |
| `model1/weights/1-weight.bin` | 243205696 | `ebc87598641cbf2235145dd6d7bf314eeda17341e78b1d0cc9d15bcddad7b3fb` | L |

Diarizer total: **255,250,301 bytes**. Combined selected inference files: **719,663,548 bytes**, approximately 686.3 MiB; this is disk payload, not peak resident memory.
Recompilation contingency, approved build machine only: the same pin also supplies `SortformerNvidiaHigh_v2.1.mlpackage/` with these four leaves; do not ship both representations by default.

| Package-relative path | Bytes | SHA-256 |
| --- | ---: | --- |
| `Manifest.json` | 617 | `f1ec425a821e7f275de425f1bcdcda3fb207435a715f883bba687016205ce252` |
| `Data/com.apple.CoreML/model.mlmodel` | 1086974 | `874e3b65db620c44fb42247d1d7362c6414a003df366c75a070fcb9918fadf7e` |
| `Data/com.apple.CoreML/weights/0-weight.bin` | 8948544 | `88a98803e35186b1dfb41d7f748f7cee5093bb6efeb117f56953c17549792fa4` |
| `Data/com.apple.CoreML/weights/1-weight.bin` | 243205696 | `ebc87598641cbf2235145dd6d7bf314eeda17341e78b1d0cc9d15bcddad7b3fb` |

Only the package Manifest hash was calculated from text; its remaining hashes are LFS metadata. Fresh compilation creates a different compiled-file inventory requiring new hashes and approval.
No corresponding modern split `.mlpackage` set was listed for the selected v2 ASR pin. Failure to load its compiled artifacts requires obtaining approved source packages/reconversion or an explicit route decision, not arbitrary substitution from v3.

## Verified Core ML interface contracts

Treat these as versioned contracts, checked against `MLModel.modelDescription` at load; malformed output is a typed failure, never an unchecked buffer access.
Dimensions are batch/channel/time as written, not a convention inferred from another model. Respect `MLMultiArray.strides` and copy into owned contiguous storage where necessary.

| Bundle | Inputs | Outputs |
| --- | --- | --- |
| `Preprocessor.mlmodelc` | `audio_signal`: Float32 `[1,N]`, declared range `1...240000`; `audio_length`: Int32 `[1]` | `mel`: Float32, metadata shape `[]` (unspecified), MIL `[1,128,T]`; `mel_length`: Int32 `[1]` |
| `Encoder.mlmodelc` | `mel`: Float32 `[1,128,1501]`; `mel_length`: Int32 `[1]` | `encoder`: Float32 `[1,1024,188]`; `encoder_length`: Int32 `[1]` |
| `Decoder.mlmodelc` | `targets`: Int32 `[1,1]`; `target_length`: Int32 `[1]`; `h_in`, `c_in`: Float32 `[2,1,640]` each | `decoder`: Float32 `[1,640,1]`; `h_out`, `c_out`: Float32 `[2,1,640]` each |
| `JointDecision.mlmodelc` | `encoder_step`: Float32 `[1,1024,1]`; `decoder_step`: Float32 `[1,640,1]` | `token_id`, `duration`: Int32 `[1,1,1]`; `token_prob`: Float32 `[1,1,1]` |
| `SortformerNvidiaHigh_v2.1.mlmodelc` | `chunk`: Float32 `[1,3048,128]`; `chunk_lengths`: Int32 `[1]`; `spkcache`: Float32 `[1,188,512]`; `spkcache_lengths`: Int32 `[1]`; `fifo`: Float32 `[1,40,512]`; `fifo_lengths`: Int32 `[1]` | `speaker_preds_out`: Float32 `[1,609,4]`; `chunk_pre_encoder_embs_out`: Float32 `[1,381,512]`; `chunk_pre_encoder_lengths_out`: Int32 `[1]` |

The selected Sortformer is a two-stage Core ML pipeline. It exposes **no NEST output** in its actual metadata; do not build against the card's advertised `nest_encoder_embs` or its erroneous `[1,609,128]` speaker output.
ASR metadata reports minimum macOS 14 and conversion with coremltools 9.0b1; Sortformer reports macOS 13. Neither is evidence that these exact artifacts load/work correctly on macOS 26.
Prefer `.cpuAndNeuralEngine` for the initial ASR encoder candidate and `.cpuOnly` for decoder/joint; evaluate preprocessor and Sortformer with `.all` versus `.cpuAndNeuralEngine` on the runner. Freeze the measured configuration per component; these are test candidates, not asserted fastest settings.
Core ML may select CPU even with an accelerated configuration. Record requested configuration and measured behavior; never advertise guaranteed ANE residency.

## Parakeet pipeline: exact ownership and greedy decode

1. Swift converts capture/file PCM to finite Float32 mono 16 kHz with AVAudioConverter, preserves the capture-to-sample timeline, and applies muted ranges before every consumer. Reject empty input before inference; treat silence as no text.
2. **ASR mel preprocessing belongs to the pinned Core ML Preprocessor**, not to a hand-recreated Swift mel frontend in the first implementation. Pad its physical audio buffer to 240,000 samples while passing the true `audio_length`; this supplies the encoder's fixed 1,501 mel columns.
3. The inspected preprocessor graph applies approximately 0.97 pre-emphasis, reflect padding of 256 samples per side, 512-point spectral convolutions with hop 160, 128 filterbank bins, log with additive `2^-24`, and per-feature mean/sample-standard-deviation normalization over the declared valid frames, then zeros invalid columns. Do not normalize the PCM or mel a second time.
4. Its text graph derives `mel_length = floor(audio_length / 160) + 1`. Assert actual `mel` shape after prediction; use returned lengths and fail if the output is incompatible. Very short/silent clips need explicit fixtures: range metadata alone does not prove numerical validity.
5. Run Encoder with that mel/length. Bound valid encoder frames by both `encoder_length` and `ceil(realSampleCount / 1280)`, never by the allocated 188-frame extent alone; every accepted output length must also lie within the allocated shape.
6. Initialize the predictor once per independently decoded window: zero `h`/`c`, `targets=[[1024]]`, `target_length=[1]`. Store returned projection **and** returned `h_out`/`c_out` together. Blank is the start symbol, not a printable word.
7. At encoder frame `t`, extract the 1,024-dimensional vector into `encoder_step` and call JointDecision with the cached 640-dimensional predictor projection. JointDecision already computes token argmax and token softmax probability; no Swift softmax or general tensor operations are needed.
8. The inspected joint graph has 1,030 logits: token logits `[0..<1025]` (1,024 text tokens plus blank 1024) and five duration logits `[1025..<1030]`. `duration` is the winning **bin index**; map it through `[0,1,2,3,4]` encoder frames, not `[1,2,3,4,5]`.
9. For nonblank, append `(tokenID, emissionFrame=t, durationFrames=d, probability)`; run Decoder with this token and the previously committed LSTM state, committing its new projection/h/c exactly once. A zero duration permits another text token at the same acoustic frame.
10. For blank, emit nothing and **do not update h/c or rerun the predictor**. Advance `t` by `max(1,d)` to prevent blank-zero loops. For nonblank advance by `d`; emission must occur before deciding whether this advance passes the final frame.
11. Set a per-frame symbol cap of 10 and a bounded window token budget (e.g. 2,048). A cap hit produces an explicit incomplete/decode-limit result, not silently successful truncated text. Check cancellation around each Core ML prediction and each joint iteration.
12. Avoid reference implementation heuristics such as ending a meeting window after five blanks, forcing all nonblank zero durations to one, or dropping a final token whose duration exits the window. Validate the simple greedy policy against a pinned model oracle before considering tuned heuristics.

Implementation-oriented pseudocode (new specification, not copied source):

```swift
var state = try predictor(token: 1024, h: zeros, c: zeros) // projection + h + c
var t = 0
var emittedHere = 0
while t < validFrames {
    try checkJobCancellationAndIdentity()
    let decision = try joint(frame: encoderFrame(t), projection: state.projection)
    try validateTokenProbabilityAndDuration(decision) // token 0...1024, bin 0...4
    let d = [0, 1, 2, 3, 4][decision.durationBin]
    if decision.token == 1024 {
        t += max(1, d); emittedHere = 0
    } else {
        try enforceBudgets(emittedHere: emittedHere, total: tokens.count)
        tokens.append(TimedToken(decision, frame: t, duration: d))
        state = try predictor(token: decision.token, h: state.h, c: state.c)
        emittedHere += 1
        t += d
        if d > 0 { emittedHere = 0 }
    }
}
```

Validate finite probabilities and state tensors; an invalid token/bin or incompatible tensor is an error. Small floating point probability excursions may be clamped only within a documented tolerance; NaN is not silence.
The v2 vocabulary has **1,031 JSON keys**, including `1024: "▁warming"` through `1030: "▁urge"`. These do **not** enlarge the selected joint's text vocabulary. Record an explicit adapter rule: use only IDs `0...1023`; handle ID 1024 as blank before lookup; ignore the seven surplus JSON entries. Verify this exception against the upstream tokenizer on the approved provisioning machine before approval.
For decoding, parse the pinned ID-to-piece JSON with Foundation; concatenate SentencePiece pieces in token order, translate `▁` to word boundaries/spaces, trim only the initial boundary, preserve case/punctuation, and surface `<unk>` as uncertainty. No SentencePiece encoder/library is needed for greedy ID-to-text output; vocabulary biasing is deferred.
Group pieces into words at `▁`; attach standalone punctuation to its adjacent word without inventing acoustic words. Persist original token indices so later dictionary/cleanup changes do not destroy alignment evidence.
Token start is `windowStartSeconds + emissionFrame * 0.080`; estimate token end with `max(durationFrames,1) * 0.080`, bounded by real audio extent. Word start/end aggregate constituent pieces; normalize conflicting adjacent estimated ends without reordering starts. These are 80 ms emission-based estimates, **not forced alignment** or exact phonetic boundaries.

## Long audio: bounded independent ASR windows, persistent diarizer state

Use 11.2-second ownership intervals (140 encoder frames), plus up to 1.6 seconds of real left/right context; each ASR window is at most 14.4 seconds, within the 15-second physical input.
Keep all interval boundaries on 1,280-sample/80 ms multiples; initial/final windows truncate context at actual recording boundaries, then zero-pad only for the fixed ASR model input.
Reset ASR predictor state for every overlapping window. Replaying overlap while carrying the previous final predictor state would consume language history twice. Stateful decoding is a later optimization with its own boundary tests.
Decode entire windows; build whole words before ownership selection. Assign a word to the interval containing its midpoint, keeping its full text and timing. Retain neighboring-window hypotheses as seam evidence until both intervals are processed.
At seams, sequence-align matching words/tokens in the common audio interval with time tolerance (initial candidate 640 ms), choose the rendition farther from a model-window edge, and deduplicate only matched occurrences. Never globally collapse repeated words; “very very” and an actual repeated phrase must survive.
For contradictory or split words near a seam, run one bounded boundary-centered re-decode and replace only that seam region; preserve uncertainty if it remains inconsistent. Tune the ownership/seam policy with real repeated-word and word-across-boundary fixtures.
Store absolute sample origins and a piecewise monotonic capture-time map. A device interruption is an explicit gap, not permission to concatenate time; zero-fill known missing intervals for inference or mark them unavailable, preserving the same meeting timeline.
Stream from local track files using bounded ring buffers; never allocate one hour of PCM/mel in RAM. Checkpoint derived chunks atomically and preserve originals/prior transcripts on cancellation or failure.
One scheduler owns model calls. Yield between ASR windows and Sortformer predictions; dictation has priority. Cancelled work may finish a Core ML call but cannot publish or paste after job identity changes.

## Sortformer preprocessing and state update: actual diarization

Use a single chronological diarization session per analysis stream, preserving its speaker cache/FIFO over the whole meeting; resetting at ASR windows would make speaker IDs unstable.
Keep microphone/system recordings independent. Build an aligned analysis mix with documented gains and clipping protection; use timestamp/correlation evidence to suppress obvious duplicated playback echo, retaining source provenance separately. Two people sharing system audio must still receive separate model speaker slots.
If echo cannot be resolved confidently, mark affected attribution uncertain; a source name or energy dominance is not a substitute for speaker inference. Overlapping speech may be detected without ASR recovering both simultaneous utterances.
**Diarizer mel belongs to first-party Swift/Accelerate**, because the chosen Sortformer takes mel features and does not ship the Parakeet-normalized frontend contract.
Reference frontend parameters: 16 kHz, pre-emphasis 0.97, symmetric Hann 400 samples centered in a 512-point FFT, hop 160, magnitude-squared spectrum, 128 Slaney-spaced/area-normalized filters over 0–8 kHz, natural log of energy plus `2^-24`, no dither and no per-feature normalization.
Retain the previous real sample for pre-emphasis across blocks; center-pad the complete stream with zeros after filtering and maintain the FFT/window origin. This differs from the ASR export's reflect padding and normalization: **do not reuse ASR mel**.
There is a reference boundary subtlety: FluidAudio's helper counts `1 + floor((N + 512 - 400)/160)` frames, rather than blindly using `1 + floor(N/160)`. Match the selected conversion/oracle on frame count, centering, filter coefficients, FFT scaling, and final padding before approving the Swift frontend; metadata alone cannot settle frontend parity.
Use a bounded incremental implementation equivalent to the accepted whole-stream frontend, with explicit final drain. Chunk size must not alter the resulting mel sequence. Synthetic impulse/sinusoid/silence and arbitrary split-point fixtures are required.
High-context parameters are `C=340`, `L=1`, `R=40`, speaker cache capacity 188, FIFO capacity 40, subsampling 8. A full input spans 3,048 mel frames, commits 27.2 seconds, and uses up to 3.2 seconds of future context; this is suitable for post-call work, not low-latency speaker labels.
At beginning/end use actual context, not fake context lengths: `lcMel=min(8,start)`, `rcMel=min(320,remainingAfterCore)`, copy valid features into the fixed tensor and zero the tail. `chunk_lengths` counts valid **mel** frames; cache/FIFO lengths count **80 ms embeddings**.
Initialize cache/FIFO arrays to zero and lengths to zero. Core output is packed after **actual** cache and FIFO lengths, not automatically at fixed offset `188+40`; verify that packing with the selected model on the runner.
For each call, validate returned embedding length; take valid chunk embeddings, compute `lc=(lcMel+4)/8`, `rc=(rcMel+7)/8` using integer division, and `core=validEmbeddingCount-lc-rc`. Reject negative/oversized values; verify tail coverage against exact sample duration.
Refresh predictions for valid old FIFO frames from `speaker_preds_out`; retain cache selection predictions after compression as specified by the reference algorithm. Extract current core probabilities starting at `oldCacheLength+oldFifoLength+lc`; keep right context tentative, never publish it twice.
Append only core embeddings/probabilities to FIFO; exclude left/right contexts. If FIFO exceeds 40, pop `min(fifoCount, max(updatePeriod, fifoCount-40))` oldest frames and append them to speaker-cache candidates.
The export metadata says update period 300, but FluidAudio's configuration initializer clamps it to at least C, hence **340**. Pin effective period 340 for the initial reference-compatible adapter and record both values; compare with the intended NVIDIA recipe during parity validation instead of silently assuming they agree.
Maintain a mean silence embedding from popped frames whose summed speaker probabilities are below 0.2. Compress cache candidates when they exceed 188; simply retaining the latest 188 frames loses the designed speaker memory.
Compression specification: for each frame/speaker use `log(max(p,0.25)) - log(max(1-p,0.25)) + sum_j(log(max(1-p_j,0.25))) - log(0.5)`; mask p<=0.5 and nonpositive scores when enough positive scores exist for that speaker.
With 188 slots/4 speakers and 3 silence slots per speaker, the per-speaker speech target is 44; strong/weak/min-positive counts are floor(44×0.75)=33, floor(44×1.5)=66, and floor(44×0.5)=22. Add 0.05 to candidates beyond the previous cache capacity; boost each speaker's top 33 by `-2*log(0.5)` then top 66 by `-log(0.5)`.
Add three silence candidate rows scored +infinity for each speaker; flatten scores in speaker-major order, choose top 188 deterministically, sort selected flat indices, then reduce modulo candidate-frame count. Substitute mean-silence embeddings and zero activity for disabled/silence candidates; retain selected speech embeddings and associated predictions. Do not silently deduplicate repeated selected frame indices.
The above is narrow fixed-size array arithmetic in Swift/Accelerate. Compare intermediate selected indices, probabilities, FIFO, cache, and silence mean to pinned reference traces, including ties and first compression. No general clustering/runtime package is necessary for this Sortformer route.
Finalization must drain every partial core and the remaining right-context region exactly once, truncate output to true audio extent, and preserve explicit gaps. Persist frame-probability chunks and state checkpoints with model/adapter versions for resumable processing.

## Speaker turns and word alignment

Sortformer outputs independent per-speaker probabilities, not a four-way softmax. Validate them as probabilities; do not apply sigmoid again or select only the largest speaker on every frame.
Start with independently thresholded slots using hysteresis (candidate onset 0.60, offset 0.40), bridge inactive gaps <=160 ms, and remove activity islands <160 ms. These are proposed calibration values, not upstream accuracy guarantees; preserve raw probabilities for retuning and short-interjection review.
Represent each slot's active ranges as half-open intervals on the common 80 ms timeline; preserve simultaneously active slots as overlap. No active slot means silence/unknown, not an invented fifth person.
Assign meeting-scoped stable UUIDs to first confidently observed slots, displaying Speaker 1…4 in first-occurrence order. User names are metadata; never infer real-world identity from voice. Cache resets create a new attribution epoch unless continuity is proven.
For each ASR word interval W, integrate per-speaker probabilities over intersecting frame spans and divide by word duration. Also calculate active-turn coverage `length(W ∩ turns_s)/length(W)`; use interval intersection, not nearest-turn midpoint alone.
Initial assignment policy: require >=50% active coverage, mean activity >=0.5, and >=0.15 probability margin over runner-up; otherwise Unknown. If two slots each have >=30% overlapping active coverage during W, retain an Overlap attribution with both candidates rather than pretending one won. Tune against annotated fixtures.
Do not turn this probability into a calibrated confidence claim. Retain all candidate scores and original words; a high ASR probability does not establish speaker certainty.
Build readable segments at speaker changes, gaps, and sentence boundaries; preserve word timings for playback. Renames/merges/edit overlays attach to stable IDs and survive reprocessing; cleanup rewrites cannot silently inherit fabricated word timestamps.
Four slots mean a genuine **four-speaker limitation per continuous analysis stream**, not merely four simultaneous speakers with unlimited identity memory. Five-plus-person meetings are unsupported for reliable individual attribution by this chosen model; unknown labels cannot reliably detect all merges.
If ordinary product acceptance requires more than four participants, this selection must change before release: use the pinned Community-1 Core ML segmentation/FBank/embedding set with independently implemented embedding extraction, clustering/resegmentation and speaker-count handling, or another validated real diarizer. Do not mask the limit with You/Them.

## Asset manifest and explicit local provisioning

Create an application-owned immutable asset-pack schema, with a trusted manifest digest embedded in the signed app (or a detached signature checked against an embedded key). A user-supplied manifest must not authorize its own hashes or arbitrary models.
Illustrative JSON **excerpt**, not a complete/approved manifest; production `files` must enumerate all 32 selected inference files above plus all notice/config leaves, each with byte length and SHA-256. No wildcard entries or placeholder hashes are allowed.

```json
{
  "schemaVersion": 1,
  "assetSetId": "parakeet-v2-sortformer-high-v21-pilot-1",
  "approvalStatus": "candidate",
  "platform": {"architecture": "arm64", "minimumMacOS": "26.0"},
  "adapterContract": "local-voice-coreml-v1",
  "sources": {
    "asr": {"repo": "FluidInference/parakeet-tdt-0.6b-v2-coreml", "revision": "ee09c569f73759e6d44c9bd16766f477b2b36d39"},
    "diarizer": {"repo": "FluidInference/diar-streaming-sortformer-coreml", "revision": "ae9a27ab45dc0aa3abede7d2d6bad2b7a69aa6d1"}
  },
  "contracts": {
    "asr": {"sampleRate": 16000, "blankId": 1024, "textTokenRange": [0,1023], "durationBins": [0,1,2,3,4], "frameSamples": 1280},
    "diarizer": {"chunk": 340, "left": 1, "right": 40, "fifo": 40, "cache": 188, "effectiveUpdatePeriod": 340, "speakers": 4}
  },
  "files": [
    {"source": "asr", "path": "Encoder.mlmodelc/weights/weight.bin", "bytes": 445187200, "sha256": "4adc7ad44f9d05e1bffeb2b06d3bb02861a5c7602dff63a6b494aed3bf8a6c3e"}
  ],
  "notices": ["Notices/CC-BY-4.0.txt", "Notices/NVIDIA-Open-Model-License.txt", "Notices/Attribution.txt"],
  "provisioning": "explicit-local-import-only"
}
```

The real manifest also records exact input/output contracts above, chosen compute configuration, conversion provenance, upstream/checkpoint identifiers, license-review resolution, calibration version, and runner evidence. `candidate` is never loadable in a release build.
A separate reviewed provisioning script may run **only on an approved machine with explicit provisioning authorization**: fetch fixed-revision allowlisted paths, enforce expected sizes, calculate every SHA-256, capture licenses/provenance, reject LFS pointer stubs, and produce a versioned pack plus verification report. It must never fetch arbitrary `main` or execute repository scripts automatically.
Document that script and its exact invocation in the implementation phase; do not run it here. No first-launch or background downloader exists in the shipped app, and no Python/git/HF CLI is required on the user's Mac.
An explicit folder/pack import copies into a staging directory under Application Support. Reject traversal, absolute paths, symlinks, duplicate normalized paths, and unexpected leaves; stream SHA-256 with CryptoKit and compare both size and digest before Core ML sees any file.
Publish atomically only after the complete pack verifies. Load only the private verified copy, retain the previously valid pack until no job references it, and reverify on subsequent activation/relaunch; do not trust size/mtime alone for mutable files.
Keep Core ML's generated caches distinct from the immutable source pack. Runtime Core ML specialization is normal OS behavior, not permission to install tooling, spawn a compiler, or modify approved source weights.
Transporting a new manifest alongside modified weights does not make them trusted: new pack approval updates the signed allowlist/signature. Record an asset-set fingerprint with each derived transcript for reproducibility.

## Missing/wrong/unavailable asset behavior and build policy

- Missing ASR or any of its four components/vocabulary: dictation/transcription unavailable with the exact missing asset-set/component named and an explicit local import path; never silently fall back to Apple Speech or remote ASR.
- Missing diarizer: meeting capture may remain available as recording-only with clear status, but speaker-labeled finalization is unavailable. Preserve tracks/previous output and permit later retry; do not label a You/Them transcript as diarized.
- Wrong length/hash, unapproved revision, invalid vocabulary contract, or schema mismatch: reject/quarantine the staging pack and retain the active good version. Never attempt inference to “see if it works.”
- Core ML load/compute failure, OS incompatibility, insufficient memory, nonfinite output, or inference failure: return typed component/job error, keep prior artifacts, and offer retry/reprovisioning. An alternate compute configuration is allowed only if already approved for that pack.
- Model disappearance/corruption during work: abort that job without publishing partial success; leave raw tracks and previously committed transcript intact. Cancellation and failure must never trigger paste.
- All native build/test/inference, Core ML compilation, linking inspection, signing, notarization, and actual runtime benchmarking belong on an approved isolated macOS arm64 environment. No host exception was granted and none was used here.
- Produce one signed app with an arm64 deployment target of macOS 26; provision models separately or include the same verified pack in a distribution variant. Neither choice adds an employee-machine runtime installer.
- Audit generated dependency/link inventories: Apple frameworks only on the preferred route, zero `.package(...)` dependencies, no embedded Python/runtime/downloader, and no endpoint build tools. Include reviewed model notices in both the app UI and pack.
- No suitable approved runner means the milestone is “design/metadata complete; native verification blocked,” not “ready to test.” Model cards' speed/memory claims are not our benchmark evidence.

## Feasibility gate and fallback trigger

First implement narrow units: `LocalAssetStore`, `ParakeetV2CoreMLAdapter`, `TDTGreedyDecoder`, `SortformerMelFrontend`, `SortformerSession`, `SpeakerTurnBuilder`, and `WordSpeakerAligner`, behind an app-private inference protocol.
Before the full app depends on them, require real-model runner evidence: known speech and silence, expected text/token coverage, monotonic bounded word timings, all ASR seam positions, short clips, tail flush, cache overflow, two/three/four people sharing one track, overlap, an hour-long timeline with gaps, cancellation and every asset error above.
Compare frontend features, token IDs, decoder states, duration decisions, diarizer probabilities/cache choices against pinned oracle traces on licensed fixtures; exercise cold/warm startup and all core paths with networking disabled. Reference-only Python tooling may live on the approved verification machine, never in the application.
Set numeric release budgets before judging the route; suggested pilot targets to ratify are warm stop-to-text p95 <=1.5 seconds for <=10-second utterances, post-meeting processing faster than real time, and <=2 GiB peak app resident memory on the chosen minimum-memory Mac. These are proposals, not measured results or existing acceptance requirements.
Accuracy approval needs both word error and speaker-attributed word error/DER with stated overlap/collar rules; specifically test same-track speaker distinction and cross-chunk identity continuity. Never pass a model by generic “it returns text” tests.
If approved exports cannot load, frontend/decode parity cannot be reached within a bounded feasibility milestone, or measured budgets fail after profiling the narrow adapter, evaluate the pinned fallback rather than adding FluidAudio wholesale or writing a tensor runtime.
Fallback reference: `anomalyco/transcribe.cpp@60bed89dab84f7c1fddc3a17ad7fa8a27ddfba19`; vendored `ggml/UPSTREAM` records `ggml-org/ggml@d7cb574130e6f01ad25b3289685489200febcd74` plus four listed downstream patches. The exact vendored ggml tree is `d07c9c549b0b1d8fb67a7ee2edcb80675c0cb6b2` (tree ID, not an upstream commit).
Retain only selected Parakeet/Sortformer families in both source lists and registry; static arm64 archives, CPU/Metal only, embedded shaders, no dynamic backend discovery, Vulkan, unrelated architectures, examples, servers, or endpoint tooling. Review the four ggml patches individually; document any removal as a new downstream delta.
Preserve transcribe.cpp MIT (2026 authors) and ggml MIT (2023–2026 authors), plus all model licenses. Its GGUF/other weights need their own pinned provenance/hash manifest; the Core ML asset inventory does not authorize them, and changing runtime does not solve Sortformer's license/speaker limit.

## Disagreements / risks

- “Core ML loads the model” understates the work: ASR decode, bounded-window seams, Sortformer preprocessing/cache compression, and alignment are the adapter; omitting them fails the product.
- A four-slot Sortformer is a defensible first pilot only if the meeting scope explicitly accepts that ceiling. Broader meetings require a different diarizer; the current product documents do not establish a universal four-person limit.
- Export license labels conflict; converter provenance and actual executable compatibility remain unverified. The selected assets are candidates, not approved redistribution artifacts.
- The vocabulary has surplus IDs; the Sortformer card has incorrect output names/shapes; update-period metadata and Swift configuration differ; frontend boundary formulas need oracle verification. Pinning filenames alone is insufficient.
- Quantized/precompiled exports from an outside publisher still constitute a model supply-chain dependency. Avoiding SwiftPM reduces code dependencies, not the need for provenance, artifact review, and update discipline.
- Word times are TDT emission estimates, overlap can exceed single-stream ASR's recovery ability, and real speaker identities can drift despite stable slot IDs. Preserve Unknown/Overlap and editable corrections; do not claim parity with FluidVoice's production Nemotron workflow.

## Primary evidence links

- [Pinned Parakeet v2 card and files](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v2-coreml/tree/ee09c569f73759e6d44c9bd16766f477b2b36d39), [recursive inventory API](https://huggingface.co/api/models/FluidInference/parakeet-tdt-0.6b-v2-coreml/tree/ee09c569f73759e6d44c9bd16766f477b2b36d39?recursive=true&limit=1000), [upstream card](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2/blob/c00e38779b028d48624b08ab3d9909952db43901/README.md).
- [Pinned Sortformer files](https://huggingface.co/FluidInference/diar-streaming-sortformer-coreml/tree/ae9a27ab45dc0aa3abede7d2d6bad2b7a69aa6d1), [actual high-v2.1 metadata](https://huggingface.co/FluidInference/diar-streaming-sortformer-coreml/blob/ae9a27ab45dc0aa3abede7d2d6bad2b7a69aa6d1/SortformerNvidiaHigh_v2.1.mlmodelc/metadata.json), [upstream card/license](https://huggingface.co/nvidia/diar_streaming_sortformer_4spk-v2.1/blob/cd03eee90fbec18297ac31b8c21546e596b7f71c/README.md).
- [Parakeet reference adapter](https://github.com/FluidInference/FluidAudio/tree/e0c6103bc87a88d25276cad491c86e757f58c865/Sources/FluidAudio/ASR/Parakeet/SlidingWindow/TDT), [Sortformer reference adapter](https://github.com/FluidInference/FluidAudio/tree/e0c6103bc87a88d25276cad491c86e757f58c865/Sources/FluidAudio/Diarizer/Sortformer), [mel reference](https://github.com/FluidInference/FluidAudio/blob/e0c6103bc87a88d25276cad491c86e757f58c865/Sources/FluidAudio/Shared/AudioMelSpectrogram.swift).
- [Pyannote alternative license scopes](https://huggingface.co/FluidInference/speaker-diarization-coreml/blob/7eab74f3463c736418d0eb10296261ae581146c9/NOTICE.md), [fallback ggml provenance](https://github.com/anomalyco/transcribe.cpp/blob/60bed89dab84f7c1fddc3a17ad7fa8a27ddfba19/ggml/UPSTREAM), [CC-BY-4.0 legal text](https://creativecommons.org/licenses/by/4.0/legalcode).
