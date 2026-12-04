# When a call ends: what BellaVox does today, and what a Teams auto-stop would need

BellaVox never stops a recording on its own because a call *might* have ended. Manual Start/Stop
is the contract. This note records the current behaviour and the evidence a future, opt-in
"stop when the Teams call ends" would need. The short-lived Google Meet Chrome connector was
removed because it only covered a provider the user rarely uses.

## Today

- **Call detection is mic-holding, not speech.** `MicrophoneActivityMonitor` polls Core Audio
  once a second for the processes holding microphone input, and `LVCapture.CallDetector`
  turns that into `callDetected` / `callEnded`. A call is "ended" after 3 s without the app on
  the mic. Silence or a quiet room doesn't count, as long as the app keeps the mic open.
- **For a recording started from the "Call detected" offer**, `callEnded` for that same app
  sets `callEndedWhileRecording`. The capsule expands and shows an **"Unconfirmed"** Stop
  reminder. Recording continues until the user presses Stop. Recordings started manually
  aren't bound to any app and get no reminder.
- **Stopping is single-owner** (`MeetingStopGate`). Manual Stop, quit and total source loss
  drain and finalize a recording once, and a stop meant for one recording can't stop another
  (`MeetingSession.stop(expecting:)`).

## Why mic release is not "left the call"

Mic release and leaving are different events:

- Teams may release the mic on **mute** (implementation-dependent), on **reconnect**, or when
  the input **device switches** (AirPods connect/disconnect, dock), and re-acquire it seconds
  later. All of these look exactly like leaving.
- Teams may **keep** the mic after Leave (lobby/preview, a second meeting, a call-me-back
  flow). In that case nothing would fire.
- **Silence while the mic is held** is a third, different case. It is not a release, so it
  never fires. Using audio level to end a recording is out of scope by design.

## What an opt-in Teams auto-stop would need (future pass)

Evidence to gather on the user's own Teams desktop, with no audio recorded: log only
mic-holding transitions and timestamps.

1. Leave the call, both host and attendee. Does Teams release the mic within N s, every time?
2. Mute and unmute (Teams mute, and the hardware/OS mute). Is the mic released?
3. Network drop and reconnect, and switching the input device mid-call. Is the release
   transient, and how long does the gap last?
4. Lobby, pre-join preview, and back-to-back meetings. Is the mic held without a call?
5. Teams quitting or crashing (`NSWorkspace` termination of the bound app). This is the
   strongest signal, but only for a recording explicitly bound to that real process, and it
   says nothing about leaving with Teams still running.

If (1) is reliable and (2)–(4) produce short gaps only, a reasonable design is an opt-in
**countdown**: on release of the bound app, show "Teams released the microphone — stopping in
30 s" with **Keep Recording** and **Stop now**. Cancel the countdown if the app re-acquires the
mic. Never apply it to manually started recordings, and never treat silence as release. Until
that evidence exists, the reminder stays a reminder.
