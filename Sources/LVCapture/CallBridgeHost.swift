import Foundation

/// App side: receives `CallBridgeEnvelope`s posted by the native host (`lvtool call-bridge`)
/// as local distributed notifications. Malformed payloads are dropped silently.
///
/// Distributed notifications are same-user, same-Mac only. Any local process running as the
/// user could post one; the worst a forged envelope can do is stop a recording that is bound to
/// that exact random call id, which a same-user process could do through the UI anyway.
public final class CallBridgeListener: @unchecked Sendable {
    private let center = DistributedNotificationCenter.default()
    private var observer: (any NSObjectProtocol)?
    private let handler: @Sendable (CallBridgeEnvelope) -> Void

    public init(handler: @escaping @Sendable (CallBridgeEnvelope) -> Void) {
        self.handler = handler
    }

    public func start() {
        guard observer == nil else { return }
        let handler = self.handler
        observer = center.addObserver(
            forName: Notification.Name(CallBridgeEnvelope.notificationName), object: nil, queue: .main
        ) { note in
            guard let text = note.userInfo?[CallBridgeEnvelope.userInfoKey] as? String,
                  let envelope = CallBridgeEnvelope.decode(text) else { return }
            handler(envelope)
        }
    }

    public func stop() {
        if let observer { center.removeObserver(observer) }
        observer = nil
    }

    deinit { stop() }
}

/// Native-host side: posts envelopes for the app.
public enum CallBridgePoster {
    public static func post(_ envelope: CallBridgeEnvelope) {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(CallBridgeEnvelope.notificationName),
            object: nil,
            userInfo: [CallBridgeEnvelope.userInfoKey: envelope.encoded()],
            deliverImmediately: true
        )
    }
}

/// Registers / removes the per-user Chrome native messaging host manifest that lets the
/// BellaVox extension (and only it) launch `lvtool call-bridge`. Writes one JSON file under
/// `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/`; needs no admin rights,
/// Accessibility, Automation or any other TCC permission.
///
/// Managed Chrome may refuse it: `NativeMessagingUserLevelHosts = false`,
/// `NativeMessagingBlocklist`, or an extension install/allow-list policy that blocks unpacked
/// extensions. Then the bridge never connects and BellaVox stays manual-stop only.
public enum ChromeNativeHostInstaller {
    public static let hostName = "app.bellavox.call_bridge"
    /// Fixed by the `key` in the extension's manifest.json.
    public static let extensionID = "behllphedacfddfoohpckoimehnljfbn"
    public static var allowedOrigin: String { "chrome-extension://\(extensionID)/" }

    public static func defaultDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/Google/Chrome/NativeMessagingHosts", isDirectory: true)
    }

    public static func manifestURL(in directory: URL) -> URL {
        directory.appendingPathComponent("\(hostName).json")
    }

    public static func manifestData(executable: URL) throws -> Data {
        let object: [String: Any] = [
            "name": hostName,
            "description": "BellaVox call lifecycle bridge (local only)",
            "path": executable.path,
            "type": "stdio",
            "allowed_origins": [allowedOrigin],
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }

    public enum InstallState: Equatable, Sendable {
        case notInstalled
        case installed
        /// Installed, but for a different executable (moved or reinstalled app).
        case stale
    }

    public static func state(executable: URL, directory: URL) -> InstallState {
        guard let data = try? Data(contentsOf: manifestURL(in: directory)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .notInstalled }
        let origins = object["allowed_origins"] as? [String] ?? []
        guard object["path"] as? String == executable.path, origins == [allowedOrigin] else { return .stale }
        return .installed
    }

    public static func install(executable: URL, directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try manifestData(executable: executable).write(to: manifestURL(in: directory), options: .atomic)
    }

    public static func uninstall(directory: URL) throws {
        let url = manifestURL(in: directory)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}

/// The native host's pure core: stdin bytes in, validated envelopes out. Invalid messages are
/// dropped (never forwarded, never echoed); an oversized frame ends the session, because the
/// stream can't be resynchronised. `finish()` yields the final `.disconnected` exactly once.
public struct CallBridgeNativeHost: Sendable {
    public let bridge: String
    private var framer = NativeMessageFramer()
    private var nextSeq = 1
    private var finished = false
    public private(set) var dropped = 0

    public init(bridge: String = CallBridgeNativeHost.makeBridgeID()) {
        self.bridge = bridge
    }

    public static func makeBridgeID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// Envelopes for the complete frames in `data`. Throws on an oversized frame.
    public mutating func consume(_ data: Data) throws -> [CallBridgeEnvelope] {
        guard !finished else { return [] }
        var out: [CallBridgeEnvelope] = []
        for frame in try framer.append(data) {
            guard let message = try? CallBridgeMessage.decode(frame) else {
                dropped += 1
                continue
            }
            out.append(CallBridgeEnvelope(bridge: bridge, hostSeq: nextSeq, body: .message(message)))
            nextSeq += 1
        }
        return out
    }

    public mutating func finish() -> CallBridgeEnvelope? {
        guard !finished else { return nil }
        finished = true
        defer { nextSeq += 1 }
        return CallBridgeEnvelope(bridge: bridge, hostSeq: nextSeq, body: .disconnected)
    }

    /// Chrome launches a native host as `<path> chrome-extension://<id>/ [--parent-window=N]`.
    public static func isChromeLaunch(_ arguments: [String]) -> Bool {
        arguments.first?.hasPrefix("chrome-extension://") == true
    }
}

extension ChromeNativeHostInstaller {
    public static func isChromeLaunchArgument(_ argument: String?) -> Bool {
        guard let argument else { return false }
        return CallBridgeNativeHost.isChromeLaunch([argument])
    }
}
