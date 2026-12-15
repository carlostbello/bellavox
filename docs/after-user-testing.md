# Parity work after user testing

Keep the current macOS build focused on reliable dictation, delivery and meeting capture. Defer new permission requests and integrations until users have tested these workflows. This is a backlog, not a list of features shipping in this build.

## Validate the base experience first

- Run fresh setup with microphone access and copy mode. Decline or skip optional permissions. Check shortcut start, stop, cancel, manual paste, history and relaunch. Verify there is no unsolicited Accessibility, Automation or screen recording prompt.
- Use consenting test calls in Teams desktop and browser Zoom or Meet. Compare headphones and speakers, quiet replies, overlapping speech, mute, device changes and a mid-call disconnect. Compare the default and each speakerphone Lab separately. Check local speech loss as well as duplicates in live and final text. [Synthetic replay results](investigations/meetings-echo-harness/build-164.md#recover-overlapping-speech) do not establish real-call accuracy.
- Confirm stop, quit, recovery, reprocess, restore, export and deletion with disposable meetings. Check that the selected audio scope stays narrow, edits survive restore and externally owned notes survive deletion.
- Record failures by build, settings, device class and action. Use synthetic examples in reports. Resolve failures affecting ordinary use before expanding access.

## Enhanced Mode only, after testing

Each future capability below needs a separate, default-off control inside Enhanced Mode. Explain what will be read or changed before the user enables it. Request the minimum necessary macOS permission only from that action. An existing OS grant must never opt users into a new feature. Stop access when disabled or revoked, clear transient context and keep copy mode usable.

| Deferred feature | Boundary to verify before enabling |
|---|---|
| Teams and other call-app participant names and speaking indicators | Scope Accessibility reads to the chosen call window. Keep generic speaker labels when evidence is ambiguous. |
| Browser meeting recognition and site-specific output rules | Limit inspection to the active host. Avoid storing URLs, page contents and browsing history. Evaluate Automation separately if Accessibility is insufficient. |
| Selection-aware rewriting and live insertion | Revalidate target, focus and secure fields. Preserve cancellation and clipboard recovery. Never auto-submit. |
| Direct screen capture, recording and annotation | Require explicit source selection, visible capture state and stop controls. Preserve the existing file and paste workflow without screen access. |

Current setup already offers optional Accessibility for push-to-talk and automatic paste. The app can recognize a grant from an earlier installation. Test the new feature switches with that grant present as well as absent.

## Separate product decisions

- Session-only voiceprints need a validated model, consent and a clear deletion policy. Keep the tested model set unchanged for now.
- Automatic recording and call-end actions need explicit provider policies and a visible override. Microphone activity alone is unreliable evidence of consent or call completion.
- Writable agent tools, arbitrary scripts, remote routing, local network services and cloud processing each need a security and data-flow review. Enhanced Mode alone would not authorize them.
- Per-tab audio isolation and Bluetooth routing depend on the capabilities exposed by macOS and the call app. Other platforms and additional model families remain separate projects.

See the [source comparison](investigations/hex-parity-164.md) for the underlying behavior and limitations.
