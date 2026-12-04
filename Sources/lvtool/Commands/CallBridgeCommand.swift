// `lvtool call-bridge`: the Chrome native messaging host for the optional BellaVox Meet call
// bridge extension, plus install/uninstall/status of its per-user host manifest.
//
// As a host (Chrome runs `lvtool chrome-extension://<id>/`): reads length-prefixed JSON from
// stdin, validates each message (random ids and a coarse call phase only), and forwards it to
// the running BellaVox app as a local distributed notification. Writes nothing to stdout (the
// protocol channel) and nothing to disk; no sockets or network APIs.

import Foundation
import LVCapture

enum CallBridgeCommand {
    static let help = """
    usage: lvtool call-bridge install|uninstall|status [--dir <NativeMessagingHosts dir>]

    Optional Google Meet (Chrome) call-exit signal for BellaVox recordings.
      install    write the per-user Chrome native messaging host manifest pointing at this lvtool
      uninstall  remove it
      status     show whether it is installed for this lvtool

    Then load the BellaVox Meet Call Bridge extension (BellaVox.app/Contents/Resources/
    ChromeExtension/meet-call-bridge) from chrome://extensions with Developer mode, and turn on
    "Stop recording when I leave a Google Meet call" in BellaVox Settings.
    Extension id: \(ChromeNativeHostInstaller.extensionID)
    """

    static func run(_ args: [String]) async -> Int32 {
        if ChromeNativeHostInstaller.isChromeLaunchArgument(args.first) {
            return host(origin: args.first ?? "")
        }
        let directory = argValue(args, "--dir").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? ChromeNativeHostInstaller.defaultDirectory()
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
        switch args.first {
        case "install":
            do {
                try ChromeNativeHostInstaller.install(executable: executable, directory: directory)
                print("installed \(ChromeNativeHostInstaller.manifestURL(in: directory).path)")
                return 0
            } catch {
                printError("install failed: \(type(of: error))")
                return 2
            }
        case "uninstall":
            do {
                try ChromeNativeHostInstaller.uninstall(directory: directory)
                print("removed")
                return 0
            } catch {
                printError("uninstall failed: \(type(of: error))")
                return 2
            }
        case "status":
            switch ChromeNativeHostInstaller.state(executable: executable, directory: directory) {
            case .installed: print("installed")
            case .stale: print("installed for a different lvtool (run install again)")
            case .notInstalled: print("not installed")
            }
            return 0
        case "--help", "-h", "help":
            print(help)
            return 0
        default:
            printError(help)
            return 64
        }
    }

    /// Native messaging host loop. Only the BellaVox extension's origin is served.
    static func host(origin: String) -> Int32 {
        guard origin == ChromeNativeHostInstaller.allowedOrigin else { return 64 }
        var core = CallBridgeNativeHost()
        let stdin = FileHandle.standardInput
        while true {
            let chunk = stdin.availableData
            if chunk.isEmpty { break } // EOF: Chrome closed the port, quit or crashed
            do {
                for envelope in try core.consume(chunk) { CallBridgePoster.post(envelope) }
            } catch {
                break
            }
        }
        if let last = core.finish() { CallBridgePoster.post(last) }
        return 0
    }
}
