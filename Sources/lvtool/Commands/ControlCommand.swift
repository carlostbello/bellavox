import Foundation
import BellaVoxControl

enum ControlCommand {
    static let usage = """
    usage: lvtool control status
           lvtool control open general|output|labs --confirm

    Enable Local app control in BellaVox Labs before using this command.
    Successful commands print a versioned JSON response. Exit 69 means unavailable;
    exit 75 means the app or another client is busy.
    """

    static func run(_ arguments: [String]) async -> Int32 {
        let command: LocalControl.Command
        switch arguments {
        case ["-h"], ["--help"]:
            print(usage)
            return 0
        case ["status"]:
            command = .status
        default:
            guard arguments.count == 3, arguments[0] == "open", arguments[2] == "--confirm",
                  let pane = LocalControl.Pane(rawValue: arguments[1]) else {
                printError(usage)
                return 64
            }
            command = .open(pane)
        }

        do {
            let response = try await LocalControl.send(command)
            let data = try JSONEncoder().encode(response)
            print(String(decoding: data, as: UTF8.self))
            return 0
        } catch LocalControl.ControlError.busy {
            printError("BellaVox or another local control client is busy. Close any open dialog and try again.")
            return 75
        } catch LocalControl.ControlError.timedOut {
            printError("No reply from BellaVox. Check that it is running with Local app control enabled. Navigation may have occurred if the reply was lost.")
            return 69
        } catch {
            printError("Local control mailbox unavailable.")
            return 69
        }
    }
}
