# Acceptance and release checks

These are acceptance requirements, not completed tests. The implementation plan must turn them into exact build/test commands and fixtures. Record the tested commit, hardware, OS and model checksums. Do not claim performance parity or managed deployment readiness from static inspection, fake providers, or other projects’ benchmarks.

| Area | Evidence needed before user testing |
| --- | --- |
| Package and model supply chain | Build a signed app suitable for isolated verification and inspect its linked libraries, embedded components and dependency notices. Record model revisions and hashes. Validate missing, wrong and unavailable models fail clearly. No installers, remote code downloads or endpoint tooling required. |
| Local speech | On an approved Apple Silicon runner, transcribe a known local audio fixture with the real model, reject silence, and validate monotonic timings where required. Exercise warm and cold behavior with networking disabled and assets preprovisioned. Use permission-safe fixtures; do not retain or log private audio. |
| Dictation and output | Verify a configured global shortcut into a non-sensitive app, including cancel, target focus changes, a rapid repeat, a clipboard change mid-delivery, and recovery. Verify a hands-free mute boundary is absent from both inference input and retained audio, not merely hidden from the HUD. |
| Apple Intelligence | Check available/unavailable paths, explicit disablement, a timeout or failure, and safe deterministic fallback. Disabling it must not break dictation. |
| Meetings | Verify independent tracks, timestamps after a capture interruption or intentional fixture gap, and individual speaker attribution on a licensed multi-speaker fixture. Verify text edit, rename/merge, segment playback, and export; ensure user edits persist and cancellation does not destroy raw tracks or previous output. |
| Deployment boundary | Verify the app on a clean managed-style Mac or approved Apple Silicon VM, with networking disabled during offline checks, and document actual permissions and their denied/revoked behavior. Keep telemetry, cloud processing, and a local HTTP service out of the build. |

Native build, test, and runtime verification must use an approved isolated execution path. Do not assume an ordinary Linux container can test AppKit, Metal, Core ML, Apple Intelligence, or real global input. If no suitable approved Apple Silicon environment exists, request an explicit exception before running native workloads; state the resulting verification gap rather than substituting a host run or claiming a pass.

The final deep review is independent and applies to the exact candidate SHA. Cover native ownership and bounds, audio/permission handling, what leaves the machine, model provenance, clipboard and paste safety, cancellation, persistence and recovery, and evidence for each test-ready claim. Fix material findings and have the new head re-reviewed before asking the user to test it.
