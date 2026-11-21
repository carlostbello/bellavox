# Local Voice

Local-first dictation and meeting transcription for Apple Silicon Macs. The app is written in Swift. Native inference, where needed, sits behind a small boundary. The deployment target is one signed app with no separately installed runtime; model weights are approved and provisioned independently.

This repository contains the design, the agreed [implementation plan](docs/implementation-plan.md) and a Swift-only candidate implementation (one SwiftPM package, no package dependencies). **Status:** it builds (debug and release, `-warnings-as-errors`) and all 352 headless tests pass on macOS 27 / Swift 6.4 with the Command Line Tools; the ad-hoc-signed bundle passes the codesign, linkage and no-network gates. Nothing that needs model weights, TCC grants or real devices has run yet (see [§8](docs/implementation-plan.md#8-verification-status)). With only the Command Line Tools installed, `swift test` needs `-Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing`. Model weights are never committed; they are provisioned and verified against [`Support/ModelManifest.json`](Support/ModelManifest.json).

## Documentation

- [Product scope and architecture](docs/architecture.md)
- [Hex and FluidVoice comparison](docs/reference-apps.md)
- [Acceptance and release checks](docs/acceptance.md)
- [Implementation plan](docs/implementation-plan.md) (from independent Fable, Astra and Neon planning inputs in [docs/plan-inputs](docs/plan-inputs/))
- [Test plan](docs/test-plan.md) and [fixtures](Fixtures/FIXTURES.md)
- [Third-party and model notices](Support/ThirdPartyNotices.md)

The first testable build targets push-to-talk dictation, safe paste, optional Apple Intelligence cleanup, and a local meeting transcript workflow with speaker labels. This is not a claim of full Hex or FluidVoice parity.
