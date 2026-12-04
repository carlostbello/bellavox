# Stopping a recording when the call ends

BellaVox can stop a meeting recording on its own when **the call it is recording positively
ends**. This is optional and off by default. The first supported provider is **Google Meet in
Google Chrome**, using a small first-party Chrome extension. Every other case keeps today's
manual Start/Stop.

## What counts as "the call ended"

| What happened | Signal | BellaVox does |
| --- | --- | --- |
| You press Meet's **Leave call** button, and the tab stays open on Meet's post-call screen | Extension sees your own click on Leave, then the in-call controls go away | **Stops** (confirmed) |
| You **close the Meet tab** (or its window) | Chrome `tabs.onRemoved` for that tab | **Stops** (confirmed) |
| The Meet tab **navigates away**: another meeting, Meet's home screen, or another site | Chrome `tabs.onUpdated`: the tab's meeting changed or its URL is no longer on meet.google.com | **Stops** (confirmed) |
| The in-call controls disappear **without** you pressing Leave (network reconnect, removed by the host, host ended the call for everyone, Meet changed its page) | Extension: `uiGone` | Shows an **"Unconfirmed: the call may have ended"** reminder with Stop; keeps recording |
| The tab reloads and is back on the join screen | Extension: `lobby` | Unconfirmed reminder; keeps recording |
| **Chrome quits or crashes**, or the extension is turned off or reloaded | The native host's input closes (`disconnected`) or reports stop arriving (`bridgeSilent`) | Unconfirmed reminder; keeps recording |
| Silence, everyone muted, a quiet stretch, audio paused, Bluetooth switch | (No signal: audio is never an input to this feature) | Nothing |
| The call app or browser stops using the microphone | Existing mic-activity detector | Unconfirmed hint only (as before); never stops |
| A calendar event's end time passes | (Not used) | Nothing |

Why Chrome quitting is not a confirmed stop: the bridge can't tell "Chrome quit while you were
in the call" apart from "the extension's worker restarted" or "the extension was updated". A
browser process exit or microphone release also can't say *which tab* ended. A future version
could treat a confirmed Chrome app termination as an exit (from `NSWorkspace` termination
notifications, which need no extra permission), but only for a call bound to that browser. That
is not implemented.

Native call apps (Zoom, Teams, FaceTime …) are **not** covered. BellaVox knows only that they
hold the microphone, which isn't a reliable end signal. A dedicated app quitting could be added
later as a confirmed exit for a recording explicitly bound to that app. It is not implemented,
and leaving a call while the app keeps running would still not be detected.

## Which call a recording follows

- The recording binds to **exactly one** Meet call session in progress. If one call is already
  in progress when you press Start, it binds right away. Otherwise it binds to the first call
  you join while recording.
- If **two or more** Meet calls are in progress before it binds, that recording stays
  **manual-only** until it ends ("more than one Google Meet call is open").
- Once bound, other Meet tabs are ignored. Closing or leaving an unrelated tab does nothing.
- Each recording binds afresh. An exit for an earlier call, or an event delivered late after an
  app restart, can't stop a different recording. Events are ordered per call (`seq`) and per
  native-host process (`hostSeq`). Duplicates and older replays are dropped.
- Binding happens only on a **complete snapshot** (the heartbeat the extension sends after every
  batch of changes), never on a lone phase change. A call that was already in progress in another
  tab is therefore known before anything binds, and turns into a conflict instead of a binding.
- Every message carries the time the extension **observed** it. An exit observed before the
  current recording started can't stop it, even if it is delivered late (for example, a call left
  while idle whose notification arrived after the next recording bound to that call). The same
  applies to a buffered replay after an app restart.
- In the extension, a late report from a tab's previous page (an earlier meeting in the same tab)
  is dropped. The tab's current URL from the tabs API, plus a per-page-load id, decide which page
  is current. So a stale report can never invent a "navigated away" for the current meeting.
- A Leave click stays "armed" only while it can still lead to leaving. If no menu or dialog is
  open and the call controls are still there 3 s after the click (or after Meet's host chooser
  closed), the Leave was cancelled and is forgotten. A later reconnect then gives the unconfirmed
  reminder, not a stop. If Meet takes longer than 3 s to remove the controls after a plain Leave,
  the result is the same fail-safe reminder.
- Manual Stop, a confirmed exit and a total source loss can race. Only the first one stops the
  recording (`MeetingStopGate`), so it drains and finalizes **once**. Callers that lose the
  race (e.g. quitting the app during an automatic stop) wait for that drain to finish. A stop
  meant for one recording is checked against the session atomically
  (`MeetingSession.stop(expecting:)`), so it can never stop a newer recording. The finished card says why
  it stopped ("Stopped automatically: you left the Google Meet call.").

The capsule shows the state while recording:

- "Auto-stop on…"
- "Auto-stop will follow the Google Meet call you join…"
- "Manual stop: …"
- The orange "Unconfirmed: …" reminder, which keeps recording until you stop it.

## Setup

1. BellaVox **Settings → Stop when the call ends**: click **Set Up Chrome Connector…**. This
   writes one file, `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/app.bellavox.call_bridge.json`.
   That file lets only this extension (id `behllphedacfddfoohpckoimehnljfbn`) launch
   `BellaVox.app/Contents/MacOS/lvtool`. Finder then shows the bundled extension folder.
   - The same can be done from Terminal: `lvtool call-bridge install|status|uninstall`.
2. In Chrome, open `chrome://extensions`, turn on **Developer mode**, click **Load unpacked**, and
   choose `BellaVox.app/Contents/Resources/ChromeExtension/meet-call-bridge`.
3. Turn on **Stop recording when I leave a Google Meet call (Chrome)**.

### Permissions this needs

- **Chrome extension:** `nativeMessaging`, `storage` (session storage only), and host access to
  `https://meet.google.com/*` only. It has no `tabs`, `history`, `scripting` or `<all_urls>`
  permission. It sets `connect-src 'none'` and loads no remote code.
- **macOS:** none new. No Accessibility, no Apple Events/Automation, no admin rights. The
  connector is a per-user file, and messages travel as local same-user distributed
  notifications. The app's existing Microphone / System Audio permissions are unchanged.

### Managed (company) devices

These Chrome policies, if set by the organization, stop it from working. Stopping then stays
manual and the capsule says so:

- `ExtensionInstallBlocklist` / `ExtensionInstallAllowlist`, or `DeveloperToolsAvailability`,
  which block **Load unpacked**;
- `NativeMessagingUserLevelHosts = false`, which ignores per-user host manifests;
- `NativeMessagingBlocklist` / `NativeMessagingAllowlist`.

Don't work around these. An administrator would have to allow the extension id and host name
`app.bellavox.call_bridge`, or force-install a packaged build of the extension.

## Privacy

- The extension sends only a **random call-session id** and a **phase**: `inCall`, `lobby`,
  `uiGone`, `left`, `tabClosed` or `navigatedAway`. It never sends URLs, meeting codes, titles,
  names, captions or audio. The meeting code is used only inside the extension, to tell "same
  meeting reloaded" from "another meeting", and is never sent.
- The app rejects messages with unknown fields or malformed ids (`CallBridgeMessage.decode`).
  The host never writes to stdout or disk.
- Nothing is uploaded. There are no sockets and no network APIs (`Scripts/check-no-network.sh`
  still passes).
- Any local process running as you can post the same notification. The most a forged one can do
  is stop a recording bound to that exact random call id. Such a process could press Stop anyway.

## Leaving with the tab open vs closing it vs app termination

- **Leave with the tab open:** confirmed only through your activation of Meet's Leave control,
  followed by the in-call controls disappearing for 1.5 s within 30 s. The control is found by
  the language-independent `call_end` icon or an English "Leave call" label. On Meet's host
  "End the call for everyone / Just leave" chooser, a click inside the menu keeps the intent.
  Escape or a click elsewhere cancels it.
- **Close the tab:** always confirmed for the bound tab, including when its window closes.
- **Chrome / app termination:** not confirmed (see above). You get an unconfirmed reminder.

## Fragility and verification status

- **Leave detection depends on Meet's page structure** (the `call_end` icon or the label). If
  Google changes it, the extension stops seeing calls: you'd get "no Google Meet call reported"
  and stopping stays manual. Or, if a change made the controls vanish mid-call, you'd get an
  unconfirmed reminder. Neither case stops a recording. Tab close and navigation use Chrome APIs
  and don't depend on Meet's page.
- **Verified:**
  - 19 Node tests of the extension's pure logic, using simulated page states:
    `node --test Support/ChromeExtension/tests/*.test.js`.
  - 33 Swift tests of the binder, protocol, native host, banners and the captured replay, using simulated events sent
    through the real framing/envelope path.
  - A real Chrome for Testing run with the real extension and the real bundled `lvtool` host, against a synthetic Meet-like page served locally (no Google contact). It produced `left` (Leave with the tab open), `tabClosed`, `navigatedAway`, and `uiGone` → `inCall` → `lobby` exactly as designed. The capture is replayed by `CapturedChromiumBridgeReplayTests` (Fixtures/callbridge/chromium-synthetic-meet.jsonl).
  - The built `lvtool` binary, driven like Chrome drives it: it forwards valid frames as
    notifications, rejects a URL-carrying frame, posts `disconnected` once, writes nothing to
    stdout, and refuses a different extension origin.
- **Not verified:** a real Chrome + Google Meet call. Loading the extension and joining a call
  needs a signed-in Google account and an interactive Chrome, which weren't available.
  Before relying on it, do a two-person dummy call, or a solo call in a meeting you create, and
  check:
  1. the capsule says "Auto-stop on";
  2. pressing Leave stops the recording;
  3. a new recording plus closing the tab stops it;
  4. a reload shows the unconfirmed reminder and doesn't stop.

## Already-recorded tails (recommendation, not implemented)

When a recording ran past the end of the meeting, the safe fix is **non-destructive**. Add a
"Trim end at…" action that saves a cutoff time in the meeting's edits. Exports, MCP and copy
would then hide transcript rows after the cutoff, and could optionally redact them from notes.
The raw tracks and drafts would stay untouched until the user explicitly deletes the audio.
Nothing in this change alters or deletes existing audio, transcripts, drafts or retention.
