# BellaVox artwork and upgrade

Private dictation and meeting notes for Mac.

## Artwork

The asymmetric waveform traces a V and returns to a level line. The app icon places it in mint on a deep navy tile. The in-app BellaVox lettering is drawn as editable paths with no font dependency. The mark and lettering use template tinting so they follow the surrounding appearance. In the menu bar, the same template behavior leaves selection and contrast to macOS.

| Menu state | Shape | App state |
| --- | --- | --- |
| Ready | Waveform | Ready, no speech with a ready model, or a result copied |
| Recording | Waveform and dot | Live dictation or meeting recording |
| Muted | Slashed waveform | Muted dictation or meeting microphone |
| Processing | Three dots and waveform contour | Transcribing, cleaning or delivering dictation |
| Attention | Warning triangle | Held dictation, failure or missing speech model |

The live meeting timer remains beside the menu image. Overlay text, warning symbols, and the meeting recording indicator continue to carry recording and recovery information.

## Generate or replace assets

1. Edit the SVG paths in [Support/Brand](../Support/Brand). Keep the canvases square for the icon and mark, 148 × 34 for the wordmark, and 20 × 18 for the menu states. The mark and menu SVGs use transparent backgrounds and black artwork.
2. Run `swift Scripts/generate-brand.swift` from the repo root on macOS with Apple Command Line Tools. AppKit loads the SVGs, Core Graphics draws into fixed-size sRGB buffers, and `iconutil` packs the standard macOS icon sizes. There are no external fonts, downloads or packages.
3. Review and commit the source SVGs, [AppIcon.icns](../Support/AppIcon.icns), and [generated in-app artwork](../Sources/LVBrandAssets/Artwork). Rerunning the generator on the same Apple toolchain should reproduce the bytes. Verify both light and dark appearance at actual menu size, then package and sign again.

`Scripts/make-app.sh` seals the ICNS and generated artwork inside the app. SwiftPM copies the same runtime images for checkout launches. The PNGs in `Artwork` are generated outputs.

## Compatibility and replacement

- The primary SwiftPM product, packaged executable, bundle filename and display name are BellaVox. `swift run BellaVox` is the new checkout command. `swift run LocalVoice` is a compatibility product built from the same app target.
- The bundle ID is `app.localvoice.LocalVoice`. Installed settings, history, meetings and models still use `~/Library/Application Support/LocalVoice`. The model manifest, its approval flow, and the existing `LV_*` variables use their existing contracts.
- `lvtool` remains available through SwiftPM and in `Contents/MacOS/lvtool`. The MCP server name, tools, stdio transport and `localvoice-meeting://` resources keep the existing identifiers. Update clients that reference an absolute path inside `LocalVoice.app` to use the equivalent path inside `BellaVox.app`.
- For an approved upgrade, quit the installed Local Voice app before replacing it with BellaVox. Install one copy for the shared bundle ID. Sign with the same stable identity when permission continuity matters. An ad-hoc build is suitable for local verification and can have a different designated requirement. Calendar access still uses the existing entitlement, and Accessibility-enhanced dictation remains opt-in.
