# Test fixtures

Audio fixtures are **not committed**. `Fixtures/audio/` is git-ignored. Fixtures are provisioned
like models: on an approved machine, from public CC BY 4.0 corpora, and their SHA-256 values are
recorded in the table below before any result that uses them is reported. Never use private or
user recordings as fixtures, and never commit audio.

All provisioned audio is converted to **16 kHz, mono, 16-bit PCM WAV**, which is what `lvtool`
loads through `AudioFileLoader.loadCanonical(_:)`.

## Inventory

| File (under `Fixtures/audio/`) | Source | License | Used by | SHA-256 (record on provisioning) |
| --- | --- | --- | --- | --- |
| `librispeech-1089-134686-0000.wav` | LibriSpeech `test-clean`, speaker 1089, chapter 134686, utterance 0000 (OpenSLR SLR12) | CC BY 4.0 | `lvtool transcribe ... --max-wer 0.08` (M1a) | |
| `librispeech-1089-134686-0000.txt` | Reference transcript from `test-clean/1089/134686/1089-134686.trans.txt`, line `1089-134686-0000` | CC BY 4.0 | WER reference | |
| `silence-5s.wav` | Generated: 80,000 samples of digital zero at 16 kHz | n/a (generated) | `--expect-empty`; missing-model exit 3 check | |
| `long-70s.wav` | Concatenation of consecutive `test-clean` utterances `1089-134686-0000` onward, in order, until the total is at least 70 s (no gaps inserted) | CC BY 4.0 | `--assert-monotonic`; window seams (M1a) | |
| `long-70s.txt` | Reference transcripts of the same utterances, space-joined in order | CC BY 4.0 | Seam word drop/duplicate check | |
| `long-70s.utterances.txt` | The exact utterance ids used, one per line, with their sample offsets | n/a | Seam positions | |
| `ami-excerpt.wav` | AMI Meeting Corpus, meeting `ES2002a`, `Mix-Headset` stream, a 90 to 120 s window in which 3 to 4 speakers talk (record the exact start/end seconds) | CC BY 4.0 | `lvtool diarize ... --min-speakers 3` (M2b) | |
| `ami-excerpt.rttm` | Reference speaker turns for the same window, derived from the AMI manual annotations (`ami_public_manual_1.6.2`, CC BY 4.0), times shifted to the excerpt origin | CC BY 4.0 | DER scoring | |

Optional additions for tier 1/3 (same rules): 6 to 10 more `test-clean` utterances between 2 and
30 s for a WER spread, and 3 s of broadband noise generated with a fixed seed for the
silence/noise rejection check.

### Synthetic gap fixture (generated, never provisioned)

The capture-gap check does not need corpus audio. It is generated deterministically in code:

- **Tier 0:** `LVStorageTests` (`CAFTrackTests.writerPlacesChunksByHostTime`) writes chunks with a
  declared 0.2 s `TimelineGap` and asserts the zero-filled offsets; `LVCaptureTests` and
  `LVMeetingsTests` use `LVTestSupport.Signals` (sine/noise with a fixed seed) and `ManualClock`.
- **Tier 1/3 meetings check:** build a two-track fixture from the files above: mic track =
  `librispeech-1089-134686-0000.wav`; system track = `ami-excerpt.wav` with **2.0 s of digital
  silence inserted at t = 30.0 s** and the gap declared as `[30.0, 32.0)`. Expected: every
  transcript timestamp after the gap is shifted by exactly 2.0 s relative to the un-gapped run,
  and timestamps stay monotonic.

## Provisioning (approved machine, outside Git)

Downloading is a provisioning step. Do it only on a machine approved for it, then copy the
converted files to the runner. Nothing here runs in the app or in `swift test`.

1. **LibriSpeech:** download `test-clean.tar.gz` from OpenSLR resource 12
   (<https://www.openslr.org/12>). Record the archive SHA-256. Extract only
   `LibriSpeech/test-clean/1089/134686/`.
2. **AMI:** download `ES2002a.Mix-Headset.wav` from the AMI corpus download page
   (<https://groups.inf.ed.ac.uk/ami/download/>) and the manual annotations
   `ami_public_manual_1.6.2.zip`. Record both SHA-256 values. Read the corpus license page and
   keep its attribution text with the fixtures.
3. Convert and cut with built-in macOS tools and stdlib Python only:

   ```sh
   mkdir -p Fixtures/audio
   # FLAC -> 16 kHz mono Int16 WAV
   afconvert -f WAVE -d LEI16@16000 -c 1 \
       LibriSpeech/test-clean/1089/134686/1089-134686-0000.flac \
       Fixtures/audio/librispeech-1089-134686-0000.wav
   grep '^1089-134686-0000 ' LibriSpeech/test-clean/1089/134686/1089-134686.trans.txt \
       | cut -d' ' -f2- > Fixtures/audio/librispeech-1089-134686-0000.txt

   # 5 s of digital silence
   python3 -I -c 'import wave; w=wave.open("Fixtures/audio/silence-5s.wav","wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(b"\0\0"*80000); w.close()'

   # AMI: resample the excerpt window (example: 300.0 s to 400.0 s; record what you choose)
   afconvert -f WAVE -d LEI16@16000 -c 1 ES2002a.Mix-Headset.wav /tmp/ami16k.wav
   python3 -I -c 'import wave,sys; s,e=300.0,400.0; r=wave.open("/tmp/ami16k.wav"); r.setpos(int(s*16000)); d=r.readframes(int((e-s)*16000)); w=wave.open("Fixtures/audio/ami-excerpt.wav","wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(d); w.close()'
   ```

   `long-70s.wav` is built the same way: convert each utterance with `afconvert`, then append
   their frames in id order with the stdlib `wave` module, writing the ids and start offsets to
   `long-70s.utterances.txt`.
4. Record hashes and paste them into the table above (the table, not the audio, is committed):

   ```sh
   shasum -a 256 Fixtures/audio/*
   ```

5. LibriSpeech references are upper-case without punctuation. WER must be computed after
   case-folding and stripping punctuation from both sides; check that `lvtool transcribe`
   (agent B1) does this before trusting a WER number. Do not edit the reference text by hand.

## Attribution

- LibriSpeech ASR corpus, V. Panayotov, G. Chen, D. Povey, S. Khudanpur, 2015. OpenSLR SLR12,
  CC BY 4.0.
- AMI Meeting Corpus, University of Edinburgh and the AMI Consortium, CC BY 4.0.

## callbridge/chromium-synthetic-meet.jsonl

Envelopes (one JSON object per line, as posted by `lvtool call-bridge`) captured from a real
Chrome for Testing run with the real Meet Call Bridge extension and the real bundled `lvtool`
native host, driven against a **synthetic** Meet-like page served locally by Playwright
(`Support/ChromeExtension/tests/chromium-synthetic-meet.e2e.js`); no Google service was
contacted. Contains only random ids, sequence numbers and phases. Replayed by
`CapturedChromiumBridgeReplayTests`.
