# Local Voice

Local-first dictation and meeting transcription for Apple Silicon Macs. The app is written in Swift. Native inference, where needed, sits behind a small boundary. The deployment target is one signed app with no separately installed runtime; model weights are approved and provisioned independently.

This repository starts with design and research. No app or model is included in the initial commit.

## Documentation

- [Product scope and architecture](docs/architecture.md)
- [Hex and FluidVoice comparison](docs/reference-apps.md)
- [Acceptance and release checks](docs/acceptance.md)

The first testable build targets push-to-talk dictation, safe paste, optional Apple Intelligence cleanup, and a local meeting transcript workflow with speaker labels. This is not a claim of full Hex or FluidVoice parity.
