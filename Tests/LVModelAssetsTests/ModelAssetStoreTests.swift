import Foundation
import LVCore
@testable import LVModelAssets
import Testing

@Suite("Manifest validation")
struct ManifestValidationTests {
    @Test func validManifestDecodes() throws {
        let m = try SyntheticPack.manifest()
        #expect(m.components.count == 1)
        #expect(m.component(.asr)?.files.count == SyntheticPack.files.count)
    }

    @Test func wrongSchemaVersionRejected() {
        let err = thrownModelError { _ = try ModelAssetStore.decodeManifest(SyntheticPack.manifestJSON(schemaVersion: 2)) }
        guard case .manifestInvalid? = err else { Issue.record("expected manifestInvalid, got \(String(describing: err))"); return }
    }

    @Test func wrongArchitectureRejected() {
        let err = thrownModelError { _ = try ModelAssetStore.decodeManifest(SyntheticPack.manifestJSON(architecture: "x86_64")) }
        guard case .manifestInvalid? = err else { Issue.record("expected manifestInvalid"); return }
    }

    @Test(arguments: ["../escape.bin", "/abs/path.bin", "a/../b.bin", "a//b.bin", "./a.bin", "a/", ".hidden", ""])
    func unsafePathsRejected(path: String) {
        let entries: [[String: Any]] = [["path": path, "bytes": 1, "sha256": String(repeating: "a", count: 64)]]
        let err = thrownModelError { _ = try ModelAssetStore.decodeManifest(SyntheticPack.manifestJSON(fileEntries: entries)) }
        #expect(err == ModelError.unsafePath(component: "asr", path: path))
    }

    @Test func unsafeDirectoryRejected() {
        let err = thrownModelError { _ = try ModelAssetStore.decodeManifest(SyntheticPack.manifestJSON(directory: "..")) }
        #expect(err == ModelError.unsafePath(component: "asr", path: ".."))
    }

    @Test func duplicatePathsRejectedCaseInsensitively() {
        let hash = String(repeating: "b", count: 64)
        let entries: [[String: Any]] = [
            ["path": "Model/a.bin", "bytes": 1, "sha256": hash],
            ["path": "model/A.bin", "bytes": 1, "sha256": hash],
        ]
        let err = thrownModelError { _ = try ModelAssetStore.decodeManifest(SyntheticPack.manifestJSON(fileEntries: entries)) }
        guard case .manifestInvalid? = err else { Issue.record("expected manifestInvalid"); return }
    }

    @Test(arguments: ["ABCDEF" + String(repeating: "0", count: 58), String(repeating: "a", count: 63), String(repeating: "g", count: 64)])
    func badHashesRejected(hash: String) {
        let entries: [[String: Any]] = [["path": "a.bin", "bytes": 1, "sha256": hash]]
        let err = thrownModelError { _ = try ModelAssetStore.decodeManifest(SyntheticPack.manifestJSON(fileEntries: entries)) }
        guard case .manifestInvalid? = err else { Issue.record("expected manifestInvalid"); return }
    }

    @Test func fileThatIsAlsoDirectoryRejected() {
        let hash = String(repeating: "c", count: 64)
        let entries: [[String: Any]] = [
            ["path": "a", "bytes": 1, "sha256": hash],
            ["path": "a/b.bin", "bytes": 1, "sha256": hash],
        ]
        let err = thrownModelError { _ = try ModelAssetStore.decodeManifest(SyntheticPack.manifestJSON(fileEntries: entries)) }
        guard case .manifestInvalid? = err else { Issue.record("expected manifestInvalid"); return }
    }

    @Test func undecodableManifestRejected() {
        let err = thrownModelError { _ = try ModelAssetStore.decodeManifest(Data("{".utf8)) }
        guard case .manifestInvalid? = err else { Issue.record("expected manifestInvalid"); return }
    }
}

@Suite("Asset verification")
struct ModelAssetStoreTests {
    @Test func happyPath() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let dir = try pack.install()
        let store = try pack.store()
        let verified = try store.verify(.asr)
        #expect(verified.directory.standardizedFileURL == dir.standardizedFileURL)
        #expect(verified.assetSetId == "test-set")
        #expect(store.quickStatus(.asr) == ModelAssetStatus.ready)
    }

    @Test func notProvisioned() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let store = try pack.store()
        #expect(thrownModelError { _ = try store.verify(.asr) } == ModelError.notProvisioned(component: "asr"))
        #expect(store.quickStatus(.asr) == ModelAssetStatus.notProvisioned)
    }

    @Test func missingKindInManifest() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let store = try pack.store()
        guard case .manifestInvalid? = thrownModelError({ _ = try store.verify(.diarizer) }) else {
            Issue.record("expected manifestInvalid"); return
        }
    }

    @Test func missingFile() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let dir = try pack.install()
        try FileManager.default.removeItem(at: dir.appendingPathComponent("vocab.json"))
        let store = try pack.store()
        #expect(thrownModelError { _ = try store.verify(.asr) } == ModelError.missingFile(component: "asr", path: "vocab.json"))
        #expect(store.quickStatus(.asr) == ModelAssetStatus.invalid(ModelError.missingFile(component: "asr", path: "vocab.json")))
    }

    @Test func wrongSize() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let dir = try pack.install()
        try Data("{\"0\":\"ab\"}".utf8).write(to: dir.appendingPathComponent("vocab.json"))
        let store = try pack.store()
        let expected = Int64(SyntheticPack.files[2].content.count)
        #expect(thrownModelError { _ = try store.verify(.asr) } == ModelError.sizeMismatch(component: "asr", path: "vocab.json", expected: expected, actual: expected + 1))
    }

    @Test func wrongHashSameSize() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let dir = try pack.install()
        var bytes = SyntheticPack.files[1].content
        bytes[100] ^= 0xFF
        try bytes.write(to: dir.appendingPathComponent("Model.mlmodelc/weights/weight.bin"))
        let store = try pack.store()
        #expect(thrownModelError { _ = try store.verify(.asr) } == ModelError.hashMismatch(component: "asr", path: "Model.mlmodelc/weights/weight.bin"))
        // Sizes still match, so the cheap status cannot see it: that is why verify() exists.
        #expect(store.quickStatus(.asr) == ModelAssetStatus.ready)
    }

    @Test func unexpectedFileRejected() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let dir = try pack.install()
        try Data("x".utf8).write(to: dir.appendingPathComponent("Model.mlmodelc/extra.bin"))
        let store = try pack.store()
        #expect(thrownModelError { _ = try store.verify(.asr) } == ModelError.unexpectedFile(component: "asr", path: "Model.mlmodelc/extra.bin"))
    }

    @Test func dsStoreIsRejectedToo() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let dir = try pack.install()
        try Data().write(to: dir.appendingPathComponent(".DS_Store"))
        let store = try pack.store()
        #expect(thrownModelError { _ = try store.verify(.asr) } == ModelError.unexpectedFile(component: "asr", path: ".DS_Store"))
    }

    @Test func unexpectedEmptyDirectoryRejected() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let dir = try pack.install()
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("junk"), withIntermediateDirectories: true)
        let store = try pack.store()
        #expect(thrownModelError { _ = try store.verify(.asr) } == ModelError.unexpectedFile(component: "asr", path: "junk"))
    }

    @Test func symlinkedFileRejected() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let dir = try pack.install()
        let target = pack.root.appendingPathComponent("outside-vocab.json")
        try SyntheticPack.files[2].content.write(to: target)
        let link = dir.appendingPathComponent("vocab.json")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let store = try pack.store()
        #expect(thrownModelError { _ = try store.verify(.asr) } == ModelError.unsafePath(component: "asr", path: "vocab.json"))
    }

    @Test func symlinkedComponentDirectoryRejected() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let elsewhere = pack.root.appendingPathComponent("elsewhere", isDirectory: true)
        try pack.install(in: elsewhere)
        try FileManager.default.createSymbolicLink(at: pack.root.appendingPathComponent(SyntheticPack.directory),
                                                   withDestinationURL: elsewhere.appendingPathComponent(SyntheticPack.directory))
        let store = try pack.store()
        #expect(thrownModelError { _ = try store.verify(.asr) } == ModelError.unsafePath(component: "asr", path: SyntheticPack.directory))
    }

    @Test func firstRootWithComponentIsAuthoritative() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let good = pack.root.appendingPathComponent("good", isDirectory: true)
        let bad = pack.root.appendingPathComponent("bad", isDirectory: true)
        try pack.install(in: good)
        let badDir = try pack.install(in: bad)
        try FileManager.default.removeItem(at: badDir.appendingPathComponent("vocab.json"))
        let store = ModelAssetStore(manifest: try SyntheticPack.manifest(), searchRoots: [bad, good], allowCandidate: true)
        #expect(thrownModelError { _ = try store.verify(.asr) } == ModelError.missingFile(component: "asr", path: "vocab.json"))
        let missingFirst = ModelAssetStore(manifest: try SyntheticPack.manifest(), searchRoots: [pack.root.appendingPathComponent("none"), good], allowCandidate: true)
        #expect(try missingFirst.verify(.asr).directory.lastPathComponent == SyntheticPack.directory)
    }

    @Test func candidateRefusedWhenNotAllowed() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        try pack.install()
        let store = try pack.store(approval: "candidate", allowCandidate: false)
        guard case .unavailable? = thrownModelError({ _ = try store.verify(.asr) }) else {
            Issue.record("candidate assets must be refused"); return
        }
        guard case .invalid = store.quickStatus(.asr) else { Issue.record("expected invalid status"); return }
        let approved = try pack.store(approval: "approved", allowCandidate: false)
        _ = try approved.verify(.asr)
    }

    @Test func unknownApprovalStatusNeverLoads() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        try pack.install()
        let store = try pack.store(approval: "rejected", allowCandidate: true)
        guard case .manifestInvalid? = thrownModelError({ _ = try store.verify(.asr) }) else {
            Issue.record("expected manifestInvalid"); return
        }
    }

    @Test func streamingHashMatchesOneShot() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        // Larger than one 4 MiB chunk to exercise the streaming loop.
        let big = Data((0..<(ComponentVerifier.chunkSize + 12_345)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let url = pack.root.appendingPathComponent("big.bin")
        try big.write(to: url)
        let result = try ComponentVerifier.sha256Hex(of: url)
        #expect(result.bytes == Int64(big.count))
        #expect(result.hex == SyntheticPack.sha256(big))
    }
}

@Suite("Committed manifest")
struct CommittedManifestTests {
    static var manifestURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Support/ModelManifest.json")
    }

    @Test func supportManifestIsValid() throws {
        let m = try ModelAssetStore.loadManifest(from: Self.manifestURL)
        #expect(m.component(.asr) != nil)
        #expect(m.component(.diarizer) != nil)
        let asrBytes = m.component(.asr)?.files.reduce(Int64(0)) { $0 + $1.bytes }
        #expect(asrBytes == 464_413_247)
    }
}

@Suite("Tool manifest resolution")
struct ToolManifestResolutionTests {
    let app = URL(fileURLWithPath: "/Applications/LocalVoice.app/Contents/MacOS/lvtool")
    let bundled = URL(fileURLWithPath: "/Applications/LocalVoice.app/Contents/Resources/ModelManifest.json")
    let cwd = URL(fileURLWithPath: "/src/local-voice", isDirectory: true)

    @Test func explicitThenEnvironmentWin() {
        let explicit = ModelAssetStore.toolManifestURL(explicitPath: "/tmp/m.json", environment: ["LV_MANIFEST": "/env/m.json"],
                                                       executableURL: app, currentDirectory: cwd, fileExists: { _ in true })
        #expect(explicit.path == "/tmp/m.json")
        let env = ModelAssetStore.toolManifestURL(explicitPath: nil, environment: ["LV_MANIFEST": "/env/m.json"],
                                                  executableURL: app, currentDirectory: cwd, fileExists: { _ in true })
        #expect(env.path == "/env/m.json")
    }

    @Test func bundledManifestNextToTheExecutable() {
        let url = ModelAssetStore.toolManifestURL(explicitPath: nil, environment: ["LV_MANIFEST": ""],
                                                  executableURL: app, currentDirectory: cwd, fileExists: { $0 == bundled })
        #expect(url.path == bundled.path)
    }

    @Test func fallsBackToSupportInTheCurrentDirectory() {
        let url = ModelAssetStore.toolManifestURL(explicitPath: nil, environment: [:],
                                                  executableURL: URL(fileURLWithPath: "/src/local-voice/.build/debug/lvtool"),
                                                  currentDirectory: cwd, fileExists: { _ in false })
        #expect(url.path == "/src/local-voice/Support/ModelManifest.json")
        let noExecutable = ModelAssetStore.toolManifestURL(explicitPath: nil, environment: [:], executableURL: nil,
                                                           currentDirectory: cwd, fileExists: { _ in true })
        #expect(noExecutable.path == "/src/local-voice/Support/ModelManifest.json")
    }
}
