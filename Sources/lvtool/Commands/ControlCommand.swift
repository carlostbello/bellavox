import Foundation
import BellaVoxControl

enum ControlCommand {
    static let usage = """
    usage: lvtool control status
           lvtool control watch
           lvtool control open general|output|labs|history|meetings --confirm

    Enable Local app control in BellaVox Labs before using this command.
    Successful commands print JSON. Watch prints an initial snapshot and subsequent changes.
    Exit 69 means unavailable. Exit 75 means the app or another client is busy.
    """

    private struct Status: Encodable {
        let version: Int
        let result: LocalControl.Result
        let panes: [LocalControl.Pane]
        let lifecycle: LocalControl.Lifecycle?
    }

    static func run(_ arguments: [String]) async -> Int32 {
        do {
            switch arguments {
            case ["-h"], ["--help"]:
                print(usage)
            case ["status"]:
                let response = try await LocalControl.send(.status)
                try printJSON(Status(version: response.version, result: response.result,
                                     panes: response.panes, lifecycle: response.lifecycle))
            case ["watch"]:
                try await LocalControl.watchLifecycle { lifecycle in
                    try printJSON(lifecycle)
                }
            default:
                guard arguments.count == 3, arguments[0] == "open", arguments[2] == "--confirm",
                      let pane = LocalControl.Pane(rawValue: arguments[1]) else {
                    printError(usage)
                    return 64
                }
                let response = try await LocalControl.send(.open(pane), navigationConfirmed: true)
                try printJSON(response)
            }
            return 0
        } catch LocalControl.ControlError.busy {
            printError("BellaVox or another local control client is busy. Close any open dialog and try again.")
            return 75
        } catch LocalControl.ControlError.confirmationRequired {
            printError("Opening a destination requires --confirm.")
            return 64
        } catch LocalControl.ControlError.lifecycleUnavailable {
            printError("This version of BellaVox does not report lifecycle status.")
            return 69
        } catch LocalControl.ControlError.timedOut {
            if arguments.first == "open" {
                printError("Navigation may have occurred if the reply was lost.")
            }
            printError("No reply from BellaVox. Check that it is running with Local app control enabled.")
            return 69
        } catch is CancellationError {
            return 0
        } catch {
            printError("Local control mailbox unavailable.")
            return 69
        }
    }

    private static func printJSON(_ value: some Encodable) throws {
        var data = try JSONEncoder().encode(value)
        data.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: data)
    }
}
