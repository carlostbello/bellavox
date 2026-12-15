# Local app control

In a running BellaVox app, turn on **Local app control** in **Labs**. The Lab is off by default. Run the bundled CLI as your regular macOS user.

```sh
LVTOOL=/Applications/BellaVox.app/Contents/MacOS/lvtool
"$LVTOOL" control status
"$LVTOOL" control watch
"$LVTOOL" control open meetings --confirm
```

- **Status** prints one JSON object with `version`, `result` (`ready`), supported `panes`, and a `lifecycle` snapshot. Older apps may omit `lifecycle`.
- **Watch** prints the initial lifecycle snapshot and one JSON line per observed change. It samples about once a second and can miss brief transitions between samples. Stop it with Ctrl-C. A failed poll ends the watch.
- **Open** brings the desktop window forward and selects `general`, `output`, `labs`, `history`, or `meetings`. Every open requires `--confirm`. The app refuses to navigate during onboarding or while a dialog or sheet is open. The response includes the mailbox request `id` and `result` (`opened`).

A lifecycle snapshot contains only `dictation` and `meeting` phase names, for example `{"dictation":"idle","meeting":"recording"}`. Dictation phases are `idle`, `recording`, `transcribing`, `cleaning`, `delivering`, `delivered`, `held`, `copied`, `noSpeech`, `failed`, and `modelMissing`. Meeting phases are `idle`, `starting`, `recording`, and `stopping`. They describe the capture session through track closure. Lifecycle output never includes transcripts, titles, file paths, or record IDs.

Exit 64 indicates invalid arguments or missing confirmation. Exit 69 indicates an unavailable mailbox, missing reply, or an app without lifecycle support when watching. Exit 75 indicates a busy app or client. A timeout can leave the navigation outcome uncertain.

The app polls a private mailbox in the macOS per-user temporary directory while the Lab is enabled. Requests expire after two seconds. The mailbox trusts processes running as the same macOS user and serializes requests. Each watch poll releases the client lock before sleeping. Turn off the Lab to stop processing requests. Use the CLI bundled with your running app. The offline commands and read-only stdio MCP interface are independent of this Lab.

## Swift client

Link the optional `BellaVoxControl` SwiftPM library from this checkout. Use `lifecycleStatus()` for a snapshot or `watchLifecycle(onChange:)` for the initial snapshot and changes. Cancel the task running the watch to stop it. Ask the user before passing `navigationConfirmed: true` to open a destination.

```swift
import BellaVoxControl

let lifecycle = try await LocalControl.lifecycleStatus()
print(lifecycle.meeting)
try await LocalControl.watchLifecycle { snapshot in
    print(snapshot.dictation, snapshot.meeting)
}
```

After the user confirms navigation:

```swift
_ = try await LocalControl.send(.open(.output), navigationConfirmed: true)
```

## Calling from a script

```python
import json
import subprocess

lvtool = "/Applications/BellaVox.app/Contents/MacOS/lvtool"
reply = subprocess.run(
    [lvtool, "control", "status"],
    check=True,
    capture_output=True,
    text=True,
)
status = json.loads(reply.stdout)
print(status["lifecycle"]["meeting"])
```
