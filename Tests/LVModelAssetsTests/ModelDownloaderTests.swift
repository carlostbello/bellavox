import Darwin
import Foundation
import LVCore
@testable import LVModelAssets
import Synchronization
import Testing

@Suite("Pinned model downloads")
struct ModelDownloaderTests {
    @Test func buildsOnlyPinnedResolveURLs() throws {
        let manifest = try SyntheticPack.manifest()
        let component = try #require(manifest.component(.asr))
        let file = component.files[1]
        let artifact = try ModelEndpoint(mirror: nil).artifact(component.source, path: file.path)
        #expect(artifact.url.absoluteString == "https://huggingface.co/example/tiny/resolve/\(component.source.revision)/\(file.path)")
        let mirror = try ModelEndpoint(mirror: " https://mirror.test:8443/hf/ ").artifact(component.source, path: file.path)
        #expect(mirror.url.absoluteString == "https://mirror.test:8443/hf/example/tiny/resolve/\(component.source.revision)/\(file.path)")
        for invalid in ["http://mirror.test", "https://user@mirror.test", "https://mirror.test/?q=1", "https://mirror.test/%2e%2e"] {
            #expect(try ModelEndpoint(mirror: invalid).artifact(component.source, path: file.path).url == artifact.url)
        }
    }

    @Test func rejectsBranchRevisionsAndTraversalBeforeRequests() throws {
        let source = try #require(SyntheticPack.manifest().component(.asr)).source
        let endpoint = ModelEndpoint(mirror: nil)
        for path in ["../weight.bin", "model/../weight.bin", "model/%2E%2E/weight.bin", "//other.test/weight.bin", "file..bin"] {
            #expect(throws: ModelError.self) { try endpoint.artifact(source, path: path) }
        }
        let branch = try JSONDecoder().decode(ModelManifest.Source.self, from: Data(#"{"repo":"example/tiny","revision":"main"}"#.utf8))
        let badRepo = try JSONDecoder().decode(ModelManifest.Source.self, from:
            Data(#"{"repo":"https://other.test/example/tiny","revision":"0123456789abcdef0123456789abcdef01234567"}"#.utf8))
        #expect(throws: ModelError.self) { try endpoint.artifact(branch, path: "weight.bin") }
        #expect(throws: ModelError.self) { try endpoint.artifact(badRepo, path: "weight.bin") }
    }

    @Test func redirectsStayOnApprovedHTTPSHostsAndStopAtFiveHops() throws {
        let source = try #require(SyntheticPack.manifest().component(.asr)).source
        let hf = try ModelEndpoint(mirror: nil).artifact(source, path: "weight.bin")
        let mirror = try ModelEndpoint(mirror: "https://mirror.test").artifact(source, path: "weight.bin")
        #expect(hf.allowsRedirect(to: URL(string: "https://huggingface.co/api/resolve-cache")!, hops: 0))
        #expect(hf.allowsRedirect(to: URL(string: "https://hf.co/blob")!, hops: 0))
        #expect(hf.allowsRedirect(to: URL(string: "https://us.aws.cdn.hf.co/xet-bridge-us/a/b?Signature=test")!, hops: 4))
        #expect(!hf.allowsRedirect(to: URL(string: "https://us.aws.cdn.hf.co/blob")!, hops: 5))
        #expect(!hf.allowsRedirect(to: URL(string: "http://us.aws.cdn.hf.co/blob")!, hops: 0))
        #expect(!hf.allowsRedirect(to: URL(string: "https://hf.co.other.test/blob")!, hops: 0))
        #expect(!hf.allowsRedirect(to: URL(string: "https://fakehf.co/blob")!, hops: 0))
        #expect(!hf.allowsRedirect(to: URL(string: "https://huggingface.co/%2e%2e/blob")!, hops: 0))
        #expect(mirror.allowsRedirect(to: URL(string: "https://mirror.test/cache/blob")!, hops: 0))
        #expect(!mirror.allowsRedirect(to: URL(string: "https://us.aws.cdn.hf.co/blob")!, hops: 0))
        #expect(!mirror.allowsRedirect(to: URL(string: "https://huggingface.co/blob")!, hops: 0))
    }

    @Test func resumesAndRehashesPrefix() async throws {
        let fixture = try DownloadFixture()
        defer { fixture.cleanup() }
        let bytes = SyntheticPack.files[1].content
        try fixture.seedPartial(Data(bytes.prefix(2000)), file: 1)
        let ranges = Mutex<[String]>([])
        let resumed = Mutex<[Int64]>([])
        fixture.respond { request, bytes in
            if let range = request.value(forHTTPHeaderField: "Range") { ranges.withLock { $0.append(range) } }
            return .matching(request, bytes: bytes)
        }
        try await fixture.downloader.download([.asr]) { progress in
            if progress.resumedBytes > 0 { resumed.withLock { $0.append(progress.resumedBytes) } }
        }
        #expect(ranges.withLock { $0 } == ["bytes=2000-"])
        #expect(resumed.withLock { $0 } == [2000])
        _ = try fixture.store.verify(.asr, useReceipt: false)
        #expect(!FileManager.default.fileExists(atPath: fixture.work.path))
    }

    @Test func corruptResumeRetriesFromZero() async throws {
        let fixture = try DownloadFixture()
        defer { fixture.cleanup() }
        try fixture.seedPartial(Data(repeating: 0xff, count: 1000), file: 1)
        let ranges = Mutex<[String?]>([])
        fixture.respond { request, bytes in
            if request.url?.lastPathComponent == "weight.bin" {
                ranges.withLock { $0.append(request.value(forHTTPHeaderField: "Range")) }
            }
            return .matching(request, bytes: bytes)
        }
        try await fixture.downloader.download([.asr])
        #expect(ranges.withLock { $0 } == ["bytes=1000-", nil])
        _ = try fixture.store.verify(.asr, useReceipt: false)
    }

    @Test func ignoredRangeRestartsRatherThanAppends() async throws {
        let fixture = try DownloadFixture()
        defer { fixture.cleanup() }
        try fixture.seedPartial(Data(repeating: 0xff, count: 1000), file: 1)
        fixture.respond { _, bytes in FakeModelProtocol.Reply(body: bytes) }
        try await fixture.downloader.download([.asr])
        _ = try fixture.store.verify(.asr, useReceipt: false)
    }

    @Test func malformedRangeDiscardsPartialAndRetries() async throws {
        let fixture = try DownloadFixture()
        defer { fixture.cleanup() }
        try fixture.seedPartial(Data(SyntheticPack.files[1].content.prefix(50)), file: 1)
        let sentRange = Mutex(false)
        fixture.respond { request, bytes in
            if request.value(forHTTPHeaderField: "Range") != nil {
                sentRange.withLock { $0 = true }
                return .init(status: 206, headers: ["Content-Range": "bytes 0-4095/4096"], body: bytes)
            }
            return .init(body: bytes)
        }
        try await fixture.downloader.download([.asr])
        #expect(sentRange.withLock { $0 })
        _ = try fixture.store.verify(.asr, useReceipt: false)
    }

    @Test func mismatchRetriesOnceAndPreservesOldComponent() async throws {
        let fixture = try DownloadFixture()
        defer { fixture.cleanup() }
        let destination = try fixture.pack.install()
        let oldFile = destination.appendingPathComponent("vocab.json")
        let oldBytes = Data(repeating: 0x11, count: SyntheticPack.files[2].content.count)
        try oldBytes.write(to: oldFile)
        let attempts = Mutex(0)
        fixture.respond { request, bytes in
            if request.url?.lastPathComponent == "vocab.json" {
                // Even after other files are verified, the old directory remains visible.
                #expect((try? Data(contentsOf: oldFile)) == oldBytes)
                attempts.withLock { $0 += 1 }
                return .init(body: Data(repeating: 0x22, count: bytes.count))
            }
            return .init(body: bytes)
        }
        do {
            try await fixture.downloader.download([.asr])
            Issue.record("Expected both corrupt downloads to fail")
        } catch {
            #expect(ModelDownloader.message(for: error).contains("SHA-256"))
        }
        #expect(attempts.withLock { $0 } == 2)
        #expect(try Data(contentsOf: oldFile) == oldBytes)
        #expect(!FileManager.default.fileExists(atPath: try fixture.partial(file: 2).path))

        fixture.respond { _, bytes in .init(body: bytes) }
        try await fixture.downloader.download([.asr])
        #expect(try Data(contentsOf: oldFile) == SyntheticPack.files[2].content)
        #expect(!FileManager.default.fileExists(atPath: fixture.work.path))
    }

    @Test func failedAtomicExchangeLeavesOldCopy() throws {
        let fixture = try DownloadFixture()
        defer { fixture.cleanup() }
        let existing = try fixture.pack.install()
        #expect(throws: POSIXError.self) {
            try ModelImporter.publish(fixture.work, to: existing)
        }
        _ = try fixture.store.verify(.asr, useReceipt: false)
    }

    @Test func rejectsLFSPointersEvenWithAMatchingManifest() async throws {
        let fixture = try DownloadFixture()
        defer { fixture.cleanup() }
        let stub = Data("version https://git-lfs.github.com/spec/v1\noid sha256:1234\nsize 4096\n".utf8)
        fixture.respond { _, _ in .init(body: stub) }
        let manifest = try ModelAssetStore.decodeManifest(SyntheticPack.manifestJSON(fileEntries: [
            ["path": SyntheticPack.files[0].path, "bytes": stub.count, "sha256": SyntheticPack.sha256(stub)]
        ]))
        let downloader = ModelDownloader(store: ModelAssetStore(manifest: manifest, searchRoots: [fixture.pack.root], allowCandidate: true),
                                         mirror: fixture.mirror, protocolClasses: [FakeModelProtocol.self])
        do {
            try await downloader.download([.asr])
            Issue.record("The LFS pointer was accepted")
        } catch {
            #expect(ModelDownloader.message(for: error).contains("Git LFS pointer"))
        }
        #expect(fixture.store.quickStatus(.asr) == .notProvisioned)
    }

    @Test func cancellationPreservesPartialAndReleasesExclusiveLock() async throws {
        let fixture = try DownloadFixture()
        defer { fixture.cleanup() }
        try fixture.seedPartial(Data(SyntheticPack.files[0].content.prefix(4)), file: 0)
        let requested = Mutex(false)
        fixture.respond { request, bytes in
            requested.withLock { $0 = request.value(forHTTPHeaderField: "Range") == "bytes=4-" }
            return .init(status: 206, headers: ["Content-Range": "bytes 4-\(bytes.count - 1)/\(bytes.count)"],
                         body: Data(), finishes: false)
        }
        let task = Task { try await fixture.downloader.download([.asr]) }
        let partial = try fixture.partial(file: 0)
        let started = await eventually { requested.withLock { $0 } }
        #expect(started)
        await #expect(throws: ModelError.self) { try await fixture.downloader.download([.asr]) }
        #expect(throws: ModelError.self) { try ModelDownloader.remove(.asr, from: fixture.store) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try Data(contentsOf: partial).count == 4)
        #expect(fixture.store.quickStatus(.asr) == .notProvisioned)
        fixture.respond { .matching($0, bytes: $1) }
        try await fixture.downloader.download([.asr])
        try ModelDownloader.remove(.asr, from: fixture.store)
        #expect(fixture.store.quickStatus(.asr) == .notProvisioned)
    }

    @Test func receiptSurvivesPublishAndInvalidatesWhenFilesChange() async throws {
        let fixture = try DownloadFixture()
        defer { fixture.cleanup() }
        try await fixture.downloader.download([.asr])
        let component = try fixture.store.component(.asr)
        let directory = try #require(fixture.store.locate(component))
        let probe = Mutex(0)
        try ComponentVerifier.verify(directory, component: component, useReceipt: true) { probe.withLock { $0 += 1 } }
        #expect(probe.withLock { $0 } == 0)
        try ComponentVerifier.verify(directory, component: component, useReceipt: false) { probe.withLock { $0 += 1 } }
        #expect(probe.withLock { $0 } > 0)

        let url = directory.appendingPathComponent(component.files[0].path)
        let fm = FileManager.default
        let mtime = try #require(fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        try Data(repeating: 0xb0, count: Int(component.files[0].bytes)).write(to: url)
        try fm.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        #expect(thrownModelError { _ = try fixture.store.verify(.asr) }
            == .hashMismatch(component: component.id, path: component.files[0].path))
    }
}

private struct DownloadFixture {
    let pack: SyntheticPack
    let store: ModelAssetStore
    let host = "\(UUID().uuidString.lowercased()).test"
    var mirror: String { "https://\(host)" }
    var downloader: ModelDownloader { ModelDownloader(store: store, mirror: mirror, protocolClasses: [FakeModelProtocol.self]) }
    var work: URL { pack.root.appendingPathComponent(".\(SyntheticPack.directory).download") }

    init() throws {
        let pack = try SyntheticPack()
        self.pack = pack
        store = try pack.store()
        respond { .matching($0, bytes: $1) }
    }

    func cleanup() {
        FakeModelProtocol.handlers.withLock { $0[host] = nil }
        pack.cleanup()
    }

    func respond(_ handler: @escaping FakeModelProtocol.Handler) {
        FakeModelProtocol.handlers.withLock { $0[host] = handler }
    }

    func partial(file index: Int) throws -> URL {
        work.appendingPathComponent(try store.component(.asr).source.revision).appendingPathComponent("\(index).partial")
    }

    func seedPartial(_ bytes: Data, file index: Int) throws {
        let path = try partial(file: index)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: path)
    }
}

private final class FakeModelProtocol: URLProtocol, @unchecked Sendable {
    struct Reply {
        var status = 200
        var headers: [String: String] = [:]
        let body: Data
        var finishes = true

        static func matching(_ request: URLRequest, bytes: Data) -> Self {
            if let range = request.value(forHTTPHeaderField: "Range"),
               let count = Int(range.dropFirst(6).dropLast()), count < bytes.count {
                return Self(status: 206, headers: ["Content-Range": "bytes \(count)-\(bytes.count - 1)/\(bytes.count)"],
                            body: Data(bytes.dropFirst(count)))
            }
            return Self(body: bytes)
        }
    }

    typealias Handler = @Sendable (URLRequest, Data) -> Reply
    static let handlers = Mutex<[String: Handler]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let handler = Self.handlers.withLock({ $0[host] }),
              let file = SyntheticPack.files.first(where: { url.path.hasSuffix("/" + $0.path) }) else {
            Issue.record("Unexpected model request \(request)")
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let reply = handler(request, file.content)
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        if reply.finishes { client?.urlProtocolDidFinishLoading(self) }
    }

    override func stopLoading() {}
}

private func eventually(isolation: isolated (any Actor)? = #isolation, _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@MainActor
@Suite("Model preparation worker")
struct ModelPreparationTests {
    @Test func replacesPendingRequestAndWaitsForActiveWorker() async {
        let preparation = ModelPreparation()
        let starts = Mutex<[[ModelKind]]>([])
        let canceled = Mutex(false)
        let (holds, release) = AsyncStream.makeStream(of: Void.self)
        preparation.start([.asr]) { kinds, publish in
            starts.withLock { $0.append(kinds) }
            publish(.init(kind: .asr, stage: .downloading, bytes: 50, total: 100, overallBytes: 50, overallTotal: 100))
            // Detached test gate ignores worker cancellation until released.
            await Task.detached { for await _ in holds { break } }.value
            canceled.withLock { $0 = Task.isCancelled }
            throw CancellationError()
        }
        let sawProgress = await eventually { preparation.progress?.percent == 50 }
        #expect(sawProgress)
        preparation.start([.diarizer]) { kinds, _ in starts.withLock { $0.append(kinds) } }
        preparation.start([.asr, .diarizer]) { kinds, publish in
            starts.withLock { $0.append(kinds) }
            publish(.init(kind: .diarizer, stage: .verifying, bytes: 100, total: 100, overallBytes: 200, overallTotal: 200))
            throw URLError(.notConnectedToInternet)
        }
        #expect(preparation.requested == [.asr, .diarizer])
        #expect(starts.withLock { $0 } == [[.asr]])
        release.yield(())
        release.finish()
        let settled = await eventually { !preparation.isBusy }
        #expect(settled)
        #expect(canceled.withLock { $0 })
        #expect(starts.withLock { $0 } == [[.asr], [.asr, .diarizer]])
        #expect(preparation.errors[.asr] == nil)
        #expect(preparation.errors[.diarizer]?.contains("Check your connection") == true)

        preparation.start([.diarizer]) { _, _ in }
        let retried = await eventually { !preparation.isBusy }
        #expect(retried)
        #expect(preparation.errors.isEmpty)
    }

    @Test func cancelDropsPendingAndLateProgress() async {
        let preparation = ModelPreparation()
        let (holds, release) = AsyncStream.makeStream(of: Void.self)
        let started = Mutex(false)
        preparation.start([.asr]) { _, publish in
            started.withLock { $0 = true }
            await Task.detached { for await _ in holds { break } }.value
            publish(.init(kind: .asr, stage: .verifying, bytes: 1, total: 1, overallBytes: 1, overallTotal: 1))
            throw URLError(.notConnectedToInternet)
        }
        let sawStart = await eventually { started.withLock { $0 } }
        #expect(sawStart)
        preparation.start([.diarizer]) { _, _ in Issue.record("Canceled pending download started") }
        preparation.cancel()
        release.yield(())
        release.finish()
        let settled = await eventually { !preparation.isBusy }
        #expect(settled)
        #expect(preparation.requested.isEmpty)
        #expect(preparation.progress == nil)
        #expect(preparation.errors.isEmpty)
    }
}
