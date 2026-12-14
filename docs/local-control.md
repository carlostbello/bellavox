# Local app control

In a running BellaVox app, turn on **Local app control** in **Labs**. The Lab is off by default. Run the bundled CLI as your regular macOS user.

```sh
LVTOOL=/Applications/BellaVox.app/Contents/MacOS/lvtool
"$LVTOOL" control status
"$LVTOOL" control open general --confirm
"$LVTOOL" control open output --confirm
"$LVTOOL" control open labs --confirm
```

Status reports whether the running app is responding and which panes it supports. Opening a pane brings the desktop window forward and selects that pane. The app refuses to navigate during onboarding or while a dialog or sheet is open. Successful commands return JSON with protocol `version`, request `id`, `result` (`ready` or `opened`), and supported `panes`. Exit 64 indicates invalid arguments, 69 indicates an unavailable mailbox or a missing reply, and 75 indicates a busy app or client. A timeout can leave the navigation outcome uncertain.

The app polls a private mailbox in the macOS per-user temporary directory while the Lab is enabled. Requests expire after two seconds. The mailbox trusts processes running as the same macOS user and serializes CLI requests. Turn off the Lab to stop processing requests. There is no socket, network service, or additional macOS permission. Control is limited to status and the three settings panes. The existing offline commands and read-only stdio MCP interface are independent of this Lab.

## Swift client

Link the optional `BellaVoxControl` SwiftPM library from this checkout. It needs no speech models and exposes only status and explicit navigation. Ask the user before opening a pane. The client throws `LocalControl.ControlError.busy` or `.timedOut` for contention or no response; a timeout does not guarantee the app didn't act.

```swift
import BellaVoxControl

let status = try await LocalControl.send(.status)
if status.panes.contains(.output) {
    _ = try await LocalControl.send(.open(.output))
}
```

## Calling from a script

Use the CLI as the interface for local integrations. This Python example uses only the standard library.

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
print(status["panes"])
```
