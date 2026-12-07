# BellaVox: third-party notices

Status: **candidate notices, not a reviewed release notice.** The model assets below are listed
in `ModelManifest.json` with `approvalStatus: "candidate"`. They must pass license and provenance
review before any distribution (see "Release gate" below).

## Code

BellaVox links **no third-party code**. The Swift package has zero package dependencies; the
app uses only Apple system frameworks shipped with macOS and the Xcode toolchain (Foundation,
SwiftUI, AppKit, AVFAudio, CoreAudio, AudioToolbox, CoreML, Accelerate, CryptoKit,
ApplicationServices, FoundationModels, Synchronization, os).

The following projects were studied as **references only**. No source code from them is copied,
adapted or linked:

| Project | License | Use |
| --- | --- | --- |
| FluidAudio (`FluidInference/FluidAudio@e0c6103b`) | Apache-2.0 | Algorithm and interface reference for the Parakeet TDT and Sortformer adapters; implemented independently |
| NVIDIA NeMo (`NVIDIA/NeMo@99c252a7`) | Apache-2.0 | Algorithm reference (Sortformer streaming state, TDT decoding) |
| Hex (`anomalyco/hex@7894cac9`) | MIT | Product behaviour reference |
| FluidVoice | GPL-3.0 | Behaviour reference only; no code was read into the implementation |

If any source is later copied or adapted, this file must name it and carry its license, copyright
and modification notices.

## Dictation sounds

`Sounds/` contains unmodified WAV recordings from [Hex](https://github.com/anomalyco/hex)
at commit `62b89f8`, originally in `resources/audio/sounds/`. The synthesized sets are
the WAVs checked into Hex by its maintainers.

```text
MIT License

Copyright (c) 2026 Christopher Langton

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Model weights (provisioned separately, not inside the app bundle)

The weights are not stored in Git or in `BellaVox.app`. They are provisioned into
`~/Library/Application Support/LocalVoice/Models/` (or `$LV_MODELS_DIR`) and verified file by file
(size and SHA-256) against the signed `ModelManifest.json` before use.

### NVIDIA Parakeet TDT 0.6B v2 (speech recognition)

- Original model: **"parakeet-tdt-0.6b-v2" by NVIDIA Corporation**,
  <https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2>, licensed under the
  **Creative Commons Attribution 4.0 International License (CC BY 4.0)**,
  <https://creativecommons.org/licenses/by/4.0/>.
- Core ML conversion used: **Fluid Inference**, `FluidInference/parakeet-tdt-0.6b-v2-coreml`,
  pinned revision `ee09c569f73759e6d44c9bd16766f477b2b36d39`,
  <https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v2-coreml/tree/ee09c569f73759e6d44c9bd16766f477b2b36d39>.
- Modifications: the original checkpoint has been **converted to Core ML and quantized**
  (6-bit palettized encoder, int8 preprocessor, float16 decoder/joint) by Fluid Inference. Local
  Voice uses the converted files unmodified. The upstream snapshot inspected for reference was
  `nvidia/parakeet-tdt-0.6b-v2@c00e38779b028d48624b08ab3d9909952db43901`; that is not proof of the
  converter's source revision.
- No warranties are given. Neither NVIDIA nor Fluid Inference endorses BellaVox.

### NVIDIA Streaming Sortformer 4spk v2 (speaker diarization)

- Original model: **"diar_streaming_sortformer_4spk-v2" by NVIDIA Corporation**,
  <https://huggingface.co/nvidia/diar_streaming_sortformer_4spk-v2>, licensed under the
  **Creative Commons Attribution 4.0 International License (CC BY 4.0)**,
  <https://creativecommons.org/licenses/by/4.0/>.
- Core ML conversion used: **Fluid Inference**, `FluidInference/diar-streaming-sortformer-coreml`,
  pinned revision `ae9a27ab45dc0aa3abede7d2d6bad2b7a69aa6d1`, file set
  `SortformerNvidiaHigh_v2.mlmodelc/`,
  <https://huggingface.co/FluidInference/diar-streaming-sortformer-coreml/tree/ae9a27ab45dc0aa3abede7d2d6bad2b7a69aa6d1>.
  Conversion credits as published with the export: Benjamin Lee (GradientDescent2718) /
  Fluid Inference.
- Modifications: the original checkpoint has been **converted to Core ML** (mixed float16/float32)
  by the converter above. BellaVox uses the converted files unmodified.
- No warranties are given. Neither NVIDIA nor Fluid Inference endorses BellaVox.

The v2.1 variant (`nvidia/diar_streaming_sortformer_4spk-v2.1`) is under the NVIDIA Open Model
License and is **not** used. If it is ever selected, its notice must include "Licensed by NVIDIA
Corporation under the NVIDIA Open Model License" and a copy of that agreement.

## Release gate: license conflict on the diarizer conversion

The Sortformer Core ML repository is tagged CC-BY-4.0 on Hugging Face, while the embedded
`metadata.json` of its exports states MIT, and the repository names the v2.1 checkpoint (NVIDIA
Open Model License) as its base model. These labels conflict. **No build that includes or
provisions these weights may be distributed until license and provenance review resolves the
conflict** (or the conversion is reproduced from the NVIDIA checkpoint on an approved machine).
The resolution must be recorded in the approved asset manifest and in this file.

The Parakeet export card refers to a LICENSE file that is absent from the pinned listing; the
CC BY 4.0 legal text must be provisioned alongside the weights rather than linked to a missing
file.

## Test fixtures (not shipped)

LibriSpeech (OpenSLR SLR12) and AMI Meeting Corpus excerpts, both CC BY 4.0, are used only for
verification on an approved runner. See `Fixtures/FIXTURES.md`.
