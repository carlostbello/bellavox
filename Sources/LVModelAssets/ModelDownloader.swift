import CryptoKit
import Foundation
import LVCore
import Observation
import Synchronization

/// The only app network entry point. Each initial request is built from the manifest.
public struct ModelDownloader: Sendable {
    public struct Progress: Sendable, Equatable {
        public enum Stage: Sendable, Equatable { case downloading, verifying }
        public let kind: ModelKind
        public let stage: Stage
        public let bytes: Int64
        public let total: Int64
        public let overallBytes: Int64
        public let overallTotal: Int64
        public let resumedBytes: Int64

        public init(kind: ModelKind, stage: Stage, bytes: Int64, total: Int64, overallBytes: Int64, overallTotal: Int64, resumedBytes: Int64 = 0) {
            self.kind = kind
            self.stage = stage
            self.bytes = bytes
            self.total = total
            self.overallBytes = overallBytes
            self.overallTotal = overallTotal
            self.resumedBytes = resumedBytes
        }

        public var fraction: Double { total > 0 ? Double(bytes) / Double(total) : 0 }
        public var percent: Int { Int(fraction * 100) }
        public var overallPercent: Int { overallTotal > 0 ? Int(Double(overallBytes) / Double(overallTotal) * 100) : 0 }
    }

    private let store: ModelAssetStore
    private let endpoint: ModelEndpoint
    private let protocolClasses: [AnyClass]

    public init(store: ModelAssetStore) {
        self.init(store: store, mirror: ProcessInfo.processInfo.environment["HF_ENDPOINT"], protocolClasses: [])
    }

    /// URLProtocol injection for tests. Production sessions use Foundation's HTTPS transport.
    init(store: ModelAssetStore, mirror: String?, protocolClasses: [AnyClass]) {
        self.store = store
        self.endpoint = ModelEndpoint(mirror: mirror)
        self.protocolClasses = protocolClasses
    }

    public func download(
        _ kinds: [ModelKind],
        progress: @escaping @Sendable (Progress) -> Void = { _ in },
        installed: @Sendable (VerifiedComponent) async throws -> Void = { _ in }
    ) async throws {
        try store.checkApproval()
        try ManifestValidator.validate(store.manifest)
        guard let root = store.importRoot else { throw DownloadError.noDestination }
        // Validate the entire selection before opening any connection.
        let components = try kinds.map { kind in
            let component = try store.component(kind)
            return (component, try component.files.map { try endpoint.artifact(component.source, path: $0.path) })
        }
        var overallTotal: Int64 = 0
        for (component, _) in components {
            for file in component.files {
                let (sum, overflow) = overallTotal.addingReportingOverflow(file.bytes)
                guard !overflow else { throw ModelError.manifestInvalid("total download size exceeds Int64") }
                overallTotal = sum
            }
        }
        let downloadTotal = overallTotal

        let lock = try ModelDirectoryLock(root: root)
        defer { lock.release() }
        var completed: Int64 = 0
        for (component, artifacts) in components {
            try Task.checkCancellation()
            let preceding = completed
            let total = component.files.reduce(Int64(0)) { $0 + $1.bytes }
            let report: @Sendable (Progress.Stage, Int64, Int64) -> Void = { stage, bytes, resumed in
                progress(Progress(kind: component.kind, stage: stage, bytes: bytes, total: total,
                                  overallBytes: preceding + bytes, overallTotal: downloadTotal, resumedBytes: resumed))
            }
            report(.downloading, 0, 0)
            let directory = try await install(component, artifacts: artifacts, root: root, report: report)
            completed += total
            try await installed(VerifiedComponent(assetSetId: store.manifest.assetSetId, component: component, directory: directory))
        }
    }

    /// Removes only managed assets, including interrupted downloads. The app unloads the engine first.
    public static func remove(_ kind: ModelKind, from store: ModelAssetStore) throws {
        try ManifestValidator.validate(store.manifest)
        let component = try store.component(kind)
        guard let root = store.importRoot else { throw DownloadError.noDestination }
        let lock = try ModelDirectoryLock(root: root)
        defer { lock.release() }
        let fm = FileManager.default
        for url in [stagingRoot(component, in: root), root.appendingPathComponent(component.directory, isDirectory: true)] {
            if ComponentVerifier.entryType(atPath: url.path) != .missing { try fm.removeItem(at: url) }
        }
    }

    private static func stagingRoot(_ component: ModelManifest.Component, in root: URL) -> URL {
        root.appendingPathComponent(".\(component.directory).download", isDirectory: true)
    }

    private func install(
        _ component: ModelManifest.Component, artifacts: [ModelEndpoint.Artifact], root: URL,
        report: @escaping @Sendable (Progress.Stage, Int64, Int64) -> Void
    ) async throws -> URL {
        let destination = root.appendingPathComponent(component.directory, isDirectory: true)
        let work = Self.stagingRoot(component, in: root)
        let total = component.files.reduce(Int64(0)) { $0 + $1.bytes }
        if ComponentVerifier.entryType(atPath: destination.path) != .missing {
            report(.verifying, total, 0)
            do {
                try ComponentVerifier.verify(destination, component: component, useReceipt: true, checkCancellation: Task.checkCancellation)
                try Task.checkCancellation()
                try? FileManager.default.removeItem(at: work)
                return destination
            } catch {
                try Task.checkCancellation()
                // Keep the old directory in place until its replacement is fully verified.
            }
        }

        let revision = work.appendingPathComponent(component.source.revision, isDirectory: true)
        let staging = revision.appendingPathComponent("component", isDirectory: true)
        for directory in [work, revision, staging] { try ModelImporter.createPrivateDirectory(directory) }

        var complete: Int64 = 0
        for (index, file) in component.files.enumerated() {
            try Task.checkCancellation()
            let preceding = complete
            let staged = staging.appendingPathComponent(file.path)
            let partial = revision.appendingPathComponent("\(index).partial")
            var parent = staging
            for part in file.path.split(separator: "/").dropLast() {
                parent.appendPathComponent(String(part), isDirectory: true)
                try ModelImporter.createPrivateDirectory(parent)
            }
            switch ComponentVerifier.entryType(atPath: staged.path) {
            case .regular:
                let result = try ComponentVerifier.sha256Hex(of: staged, checkCancellation: Task.checkCancellation)
                if result.bytes == file.bytes, result.hex == file.sha256 {
                    complete += file.bytes
                    report(.downloading, complete, 0)
                    continue
                }
                try FileManager.default.removeItem(at: staged)
            case .missing: break
            default: throw ModelError.unsafePath(component: component.id, path: file.path)
            }
            try await fetch(file, artifact: artifacts[index], into: partial) { report(.downloading, preceding + $0, $1) }
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: partial, to: staged)
            complete += file.bytes
        }

        report(.verifying, total, 0)
        try ComponentVerifier.verify(staging, component: component, useReceipt: false, checkCancellation: Task.checkCancellation)
        try Task.checkCancellation()
        try ModelImporter.publish(staging, to: destination)
        try? FileManager.default.removeItem(at: work)
        return destination
    }

    private func fetch(
        _ file: ModelManifest.FileEntry, artifact: ModelEndpoint.Artifact, into partial: URL,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        for attempt in 0...1 {
            try Task.checkCancellation()
            do {
                let transfer = try FileTransfer(file: file, partial: partial, artifact: artifact, progress: progress)
                try await transfer.run(protocolClasses: protocolClasses)
                return
            } catch let error as DownloadError where error.invalidPartial {
                if ComponentVerifier.entryType(atPath: partial.path) == .regular {
                    try FileManager.default.removeItem(at: partial)
                }
                if attempt == 1 { throw error }
                progress(0, 0)
            }
        }
    }

    public static func message(for error: any Error) -> String {
        if let failure = error as? DownloadError { return failure.localizedDescription }
        if case ModelError.unavailable(_, let reason) = error { return reason }
        if case ModelError.manifestInvalid(let reason) = error { return reason }
        if case ModelError.hashMismatch(_, let path) = error { return "The SHA-256 checksum did not match for \(path). Try again." }
        if case ModelError.unsafePath(_, let path) = error { return "The model folder contains an unsafe path at \(path)." }
        let nsError = error as NSError
        if (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC))
            || (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError)
            || (nsError.userInfo[NSUnderlyingErrorKey] as? POSIXError)?.code == .ENOSPC {
            return "The disk is full. Free some space, then retry."
        }
        if let failure = error as? URLError {
            switch failure.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .timedOut, .dnsLookupFailed:
                return "Could not reach the model server. Check your connection, then retry. Download progress is kept."
            default:
                return "Model download failed. \(failure.localizedDescription)"
            }
        }
        return "Could not prepare the model. \(error.localizedDescription)"
    }
}

private enum DownloadError: LocalizedError {
    case noDestination, invalidResponse, redirect, status(Int), range, size(String), hash(String), lfs(String), partial(String)

    var invalidPartial: Bool {
        switch self {
        case .range, .size, .hash, .lfs: true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .noDestination: "No writable model folder is configured."
        case .invalidResponse: "The model server returned an invalid response."
        case .redirect: "The model server redirected outside the allowed download paths."
        case .status(let code): "The model server returned HTTP \(code). Try again."
        case .range: "The model server returned an invalid byte range."
        case .size(let path): "The download size did not match the manifest for \(path)."
        case .hash(let path): "The SHA-256 checksum did not match for \(path). The bad copy was removed."
        case .lfs(let path): "The server returned a Git LFS pointer instead of the model file \(path)."
        case .partial(let path): "Could not safely open the partial download for \(path)."
        }
    }
}

struct ModelEndpoint {
    private static let defaultOrigin = URLComponents(string: "https://huggingface.co")!
    let origin: URLComponents

    init(mirror: String?) {
        let value = mirror?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let parsed = URLComponents(string: value), Self.isHTTPS(parsed),
           parsed.query == nil, parsed.fragment == nil, !parsed.path.contains(".."),
           !parsed.path.contains("\\") {
            origin = parsed
        } else {
            origin = Self.defaultOrigin
        }
    }

    struct Artifact: Sendable {
        let url: URL

        /// The task starts at the pinned resolve URL. Redirects can use Hugging Face's CDN,
        /// while a configured mirror can redirect within its own host.
        func allowsRedirect(to candidate: URL, hops: Int) -> Bool {
            guard hops < 5, let originalHost = url.host?.lowercased(),
                  let next = URLComponents(url: candidate, resolvingAgainstBaseURL: false),
                  ModelEndpoint.isHTTPS(next), let host = next.host?.lowercased(),
                  !next.path.contains(".."), !next.path.contains("\\") else { return false }
            return host == originalHost
                || (originalHost == "huggingface.co" && (host == "hf.co" || host.hasSuffix(".hf.co")))
        }
    }

    func artifact(_ source: ModelManifest.Source, path: String) throws -> Artifact {
        let repoParts = source.repo.split(separator: "/", omittingEmptySubsequences: false)
        let validPart: (Substring) -> Bool = { part in
            part.range(of: #"\A[A-Za-z0-9_][A-Za-z0-9._-]*\z"#, options: .regularExpression) != nil
                && !part.contains("..")
        }
        guard repoParts.count == 2, repoParts.allSatisfy(validPart),
              source.revision.utf8.count == 40, source.revision.utf8.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0)
              }),
              ManifestValidator.isSafeRelativePath(path),
              path.split(separator: "/").allSatisfy(validPart) else {
            throw ModelError.manifestInvalid("invalid pinned download location for \(path)")
        }
        let prefix = origin.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let base = prefix.isEmpty ? "" : "/" + prefix
        var result = origin
        result.path = "\(base)/\(source.repo)/resolve/\(source.revision)/\(path)"
        guard let url = result.url, Self.isHTTPS(result), result.host == origin.host,
              !result.path.contains("..") else {
            throw ModelError.manifestInvalid("invalid HTTPS download URL for \(path)")
        }
        return Artifact(url: url)
    }

    private static func isHTTPS(_ parts: URLComponents) -> Bool {
        parts.scheme?.lowercased() == "https" && parts.host?.isEmpty == false && parts.user == nil && parts.password == nil
    }
}

/// One data task per file. Delegate state is used only on URLSession's serial delegate queue
/// after run starts, so the file writer, digest and completion have a single owner.
private final class FileTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let pointer = Data("version https://git-lfs.github.com/spec/".utf8)
    private let file: ModelManifest.FileEntry
    private let artifact: ModelEndpoint.Artifact
    private let handle: FileHandle
    private let progress: @Sendable (Int64, Int64) -> Void
    private var digest = SHA256()
    private var count: Int64 = 0
    private var prefix = Data()
    private var lastProgress = ContinuousClock.now
    private var failure: (any Error)?
    private var continuation: CheckedContinuation<Void, any Error>?
    private var redirectHops = 0

    init(file: ModelManifest.FileEntry, partial: URL, artifact: ModelEndpoint.Artifact,
         progress: @escaping @Sendable (Int64, Int64) -> Void) throws {
        self.file = file
        self.artifact = artifact
        self.progress = progress
        let fd = open(partial.path, O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_RDWR, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        super.init()
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1 else {
            throw DownloadError.partial(file.path)
        }
        guard metadata.st_size <= file.bytes else { throw DownloadError.size(file.path) }
        // Rehash all saved bytes before sending Range and continue that same digest with new bytes.
        while let data = try autoreleasepool(invoking: { try handle.read(upToCount: ComponentVerifier.chunkSize) }), !data.isEmpty {
            try Task.checkCancellation()
            try inspectPrefix(data)
            digest.update(data: data)
            count += Int64(data.count)
        }
        guard count == metadata.st_size else { throw DownloadError.size(file.path) }
    }

    func run(protocolClasses: [AnyClass]) async throws {
        progress(count, 0)
        if count == file.bytes {
            try finish()
            return
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = protocolClasses.isEmpty ? nil : protocolClasses
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: artifact.url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if count > 0 { request.setValue("bytes=\(count)-", forHTTPHeaderField: "Range") }
        let cancellation = Mutex<(task: URLSessionDataTask?, canceled: Bool)>((nil, false))
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Register completion before cancellation can reach the data task.
                self.continuation = continuation
                let task = session.dataTask(with: request)
                cancellation.withLock { state in
                    state.task = task
                    if state.canceled { task.cancel() } else { task.resume() }
                }
            }
        } onCancel: {
            cancellation.withLock { state in
                state.canceled = true
                state.task?.cancel()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, artifact.allowsRedirect(to: url, hops: redirectHops) else {
            failure = DownloadError.redirect
            completionHandler(nil)
            return
        }
        redirectHops += 1
        // Use only headers constructed locally, even if Foundation supplies different redirect headers.
        var next = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        next.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if count > 0 { next.setValue("bytes=\(count)-", forHTTPHeaderField: "Range") }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        do {
            if let failure { throw failure }
            guard let http = response as? HTTPURLResponse else { throw DownloadError.invalidResponse }
            switch http.statusCode {
            case 200:
                if count > 0 {
                    // A server ignoring Range returned the whole object. Restart from byte zero.
                    try handle.truncate(atOffset: 0)
                    try handle.seek(toOffset: 0)
                    count = 0
                    digest = SHA256()
                    prefix = Data()
                    progress(0, 0)
                }
            case 206:
                let expected = "bytes \(count)-\(file.bytes - 1)/\(file.bytes)"
                guard http.value(forHTTPHeaderField: "Content-Range") == expected else { throw DownloadError.range }
                if count > 0 { progress(count, count) }
            case 416 where count > 0: throw DownloadError.range
            default: throw DownloadError.status(http.statusCode)
            }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            try inspectPrefix(data)
            guard Int64(data.count) <= file.bytes - count else { throw DownloadError.size(file.path) }
            try handle.write(contentsOf: data)
            digest.update(data: data)
            count += Int64(data.count)
            let now = ContinuousClock.now
            if count == file.bytes || lastProgress.duration(to: now) >= .milliseconds(100) {
                lastProgress = now
                progress(count, 0)
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let result = Result {
            if let failure { throw failure }
            if let error {
                if (error as? URLError)?.code == .cancelled { throw CancellationError() }
                throw error
            }
            try finish()
        }
        let completion = continuation
        continuation = nil
        completion?.resume(with: result)
    }

    private func inspectPrefix(_ data: Data) throws {
        guard prefix.count < Self.pointer.count else { return }
        prefix.append(data.prefix(Self.pointer.count - prefix.count))
        if prefix == Self.pointer { throw DownloadError.lfs(file.path) }
    }

    private func finish() throws {
        // A short transfer can still be resumed on retry. Preserve those bytes.
        guard count == file.bytes else { throw URLError(.networkConnectionLost) }
        guard ComponentVerifier.hexDigest(digest) == file.sha256 else { throw DownloadError.hash(file.path) }
        try handle.synchronize()
        try handle.close()
        progress(count, 0)
    }
}

/// Observable preparation state shared by onboarding, settings and the status menu.
/// Cancelling/replacing a request never starts a second worker before the first has exited.
@MainActor @Observable
public final class ModelPreparation {
    public typealias Operation = @Sendable ([ModelKind], @escaping @Sendable (ModelDownloader.Progress) -> Void) async throws -> Void

    public private(set) var progress: ModelDownloader.Progress?
    public private(set) var errors: [ModelKind: String] = [:]
    public private(set) var requested: [ModelKind] = []
    public var isBusy: Bool { worker != nil }

    private struct Request {
        let kinds: [ModelKind]
        let operation: Operation
    }

    private var worker: Task<Void, Never>?
    private var pending: Request?
    private var acceptsProgress = false

    public init() {}

    public func start(_ kinds: [ModelKind], operation: @escaping Operation) {
        guard !kinds.isEmpty else { return }
        pending = Request(kinds: kinds, operation: operation)
        requested = kinds
        for kind in kinds { errors[kind] = nil }
        progress = nil
        acceptsProgress = false
        worker?.cancel()
        startPending()
    }

    public func cancel() {
        requested = []
        progress = nil
        acceptsProgress = false
        pending = nil
        worker?.cancel()
    }

    public func clearError(_ kind: ModelKind) { errors[kind] = nil }

    private func startPending() {
        guard worker == nil, let next = pending else { return }
        pending = nil
        acceptsProgress = true
        worker = Task {
            // Drain progress in order before recording a terminal error for its component.
            let (updates, emitter) = AsyncStream.makeStream(of: ModelDownloader.Progress.self, bufferingPolicy: .bufferingNewest(1))
            let observer = Task {
                for await update in updates where acceptsProgress { progress = update }
            }
            var failure: (any Error)?
            do {
                try await next.operation(next.kinds) { emitter.yield($0) }
            } catch {
                failure = error
            }
            emitter.finish()
            await observer.value
            if acceptsProgress {
                if let failure, !(failure is CancellationError), let kind = progress?.kind ?? next.kinds.first {
                    errors[kind] = ModelDownloader.message(for: failure)
                }
                requested = []
                progress = nil
            }
            worker = nil
            startPending()
        }
    }
}
