// Local file mailbox shared by the desktop app and lvtool.
import Darwin
import Foundation

public enum LocalControl {
    public static let version = 1
    public static let timeout: UInt64 = 2_000_000_000

    public enum Pane: String, Codable, CaseIterable, Sendable {
        case general, output, labs, history, meetings
    }

    public enum Command: Codable, Sendable {
        case status
        case open(Pane)
    }

    public struct Lifecycle: Codable, Equatable, Sendable {
        public enum Dictation: String, Codable, Sendable {
            case idle, recording, transcribing, cleaning, delivering, delivered
            case held, copied, noSpeech, failed, modelMissing
        }

        public enum Meeting: String, Codable, Sendable {
            case idle, starting, recording, stopping
        }

        public let dictation: Dictation
        public let meeting: Meeting

        public init(dictation: Dictation, meeting: Meeting) {
            self.dictation = dictation
            self.meeting = meeting
        }
    }

    public struct Request: Codable, Sendable {
        public let version: Int
        public let id: UUID
        public let issuedAt: UInt64
        public let command: Command

        public let navigationConfirmed: Bool?

        public init(command: Command, navigationConfirmed: Bool = false, issuedAt: UInt64 = DispatchTime.now().uptimeNanoseconds) {
            version = LocalControl.version
            id = UUID()
            self.issuedAt = issuedAt
            self.command = command
            self.navigationConfirmed = navigationConfirmed ? true : nil
        }

        public func isCurrent(after lastRequest: UInt64, now: UInt64) -> Bool {
            version == LocalControl.version && issuedAt > lastRequest
                && now >= issuedAt && now - issuedAt < LocalControl.timeout
        }
    }

    public enum Result: String, Codable, Sendable {
        case ready, opened, busy, confirmationRequired
    }

    public struct Response: Codable, Sendable {
        public let version: Int
        public let id: UUID
        public let result: Result
        public let panes: [Pane]

        public let lifecycle: Lifecycle?

        public init(request: Request, result: Result, lifecycle: Lifecycle? = nil) {
            version = LocalControl.version
            id = request.id
            self.result = result
            panes = Pane.allCases
            self.lifecycle = lifecycle
        }
    }

    public enum ControlError: Error {
        case busy, timedOut, confirmationRequired, lifecycleUnavailable
    }

    public static func send(_ command: Command, navigationConfirmed: Bool = false) async throws -> Response {
        if case .open = command, !navigationConfirmed { throw ControlError.confirmationRequired }
        return try await Mailbox().send(command, navigationConfirmed: navigationConfirmed)
    }

    public static func lifecycleStatus() async throws -> Lifecycle {
        guard let lifecycle = try await send(.status).lifecycle else {
            throw ControlError.lifecycleUnavailable
        }
        return lifecycle
    }

    /// Emits the initial snapshot and later changes until cancellation or a polling error.
    public static func watchLifecycle(onChange: (Lifecycle) throws -> Void) async throws {
        var previous: Lifecycle?
        while true {
            try Task.checkCancellation()
            let current = try await lifecycleStatus()
            if current != previous {
                try onChange(current)
                previous = current
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    package struct Mailbox: Sendable {
        func send(_ command: Command, navigationConfirmed: Bool = false) async throws -> Response {
            try Task.checkCancellation()
            guard let lease = acquire(.client) else { throw ControlError.busy }
            defer {
                clearMessages()
                withExtendedLifetime(lease) {}
            }
            let request = Request(command: command, navigationConfirmed: navigationConfirmed)
            try writeRequest(request)
            while DispatchTime.now().uptimeNanoseconds - request.issuedAt < LocalControl.timeout {
                if let response = readResponse(), response.id == request.id, response.version == LocalControl.version {
                    if response.result == .busy { throw ControlError.busy }
                    if response.result == .confirmationRequired { throw ControlError.confirmationRequired }
                    return response
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw ControlError.timedOut
        }

        private let directory: URL
        private static let messageLimit = 4096

        public init() throws {
            // Query Darwin directly so environment variables cannot redirect either peer.
            var path = [CChar](repeating: 0, count: Int(PATH_MAX))
            let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count)
            guard length > 1, length <= path.count else { throw CocoaError(.fileNoSuchFile) }
            let bytes = path.prefix(length - 1).map { UInt8(bitPattern: $0) }
            let directory = URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self), isDirectory: true)
                .appendingPathComponent("BellaVox-local-control-v1", isDirectory: true)
            try self.init(directory: directory)
        }

        init(directory: URL) throws {
            let path = directory.path
            if mkdir(path, 0o700) != 0 && errno != EEXIST { throw CocoaError(.fileWriteNoPermission) }
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else {
                throw CocoaError(.fileReadNoPermission)
            }
            self.directory = directory
        }

        public enum Role: String, Sendable {
            case app, client
        }

        public final class Lease {
            private let descriptor: Int32

            fileprivate init(_ descriptor: Int32) { self.descriptor = descriptor }

            deinit { close(descriptor) }
        }

        public func acquire(_ role: Role) -> Lease? {
            let flags = O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
            let descriptor = openRegular("\(role.rawValue).lock", flags: flags)
            guard descriptor >= 0 else { return nil }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                close(descriptor)
                return nil
            }
            return Lease(descriptor)
        }

        public func readRequest() -> Request? { read("request.json") }
        public func readResponse() -> Response? { read("response.json") }

        public func writeRequest(_ request: Request) throws {
            try write(request, to: "request.json")
        }

        public func writeResponse(_ response: Response) throws {
            try write(response, to: "response.json")
        }

        public func clearMessages() {
            for name in ["request.json", "response.json"] {
                _ = unlink(directory.appendingPathComponent(name).path)
            }
        }

        private func read<Value: Decodable>(_ name: String) -> Value? {
            let descriptor = openRegular(name, flags: O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard descriptor >= 0 else { return nil }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            guard let data = try? file.read(upToCount: Self.messageLimit + 1),
                  data.count <= Self.messageLimit else { return nil }
            return try? JSONDecoder().decode(Value.self, from: data)
        }

        private func openRegular(_ name: String, flags: Int32) -> Int32 {
            let descriptor = open(directory.appendingPathComponent(name).path, flags, 0o600)
            guard descriptor >= 0 else { return -1 }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid(), info.st_nlink == 1 else {
                close(descriptor)
                return -1
            }
            return descriptor
        }

        private func write(_ value: some Encodable, to name: String) throws {
            try JSONEncoder().encode(value).write(to: directory.appendingPathComponent(name), options: .atomic)
        }
    }
}
