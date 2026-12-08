import Foundation
import LVCore
@testable import LVModelAssets
import Testing

@Suite("Model import")
struct ModelImporterTests {
    @Test func importsAndVerifies() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let source = pack.root.appendingPathComponent("source", isDirectory: true)
        try pack.install(in: source)
        let dest = pack.root.appendingPathComponent("models", isDirectory: true)
        let store = ModelAssetStore(manifest: try SyntheticPack.manifest(), searchRoots: [dest], allowCandidate: true)

        let verified = try ModelImporter.importFolder(source, component: .asr, into: store)
        #expect(verified.directory.lastPathComponent == SyntheticPack.directory)
        _ = try store.verify(.asr)
        // No staging or previous directories left behind.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dest.path).filter { $0.hasPrefix(".") }
        #expect(leftovers == [".download.lock"])
    }

    @Test func acceptsComponentDirectoryItself() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let componentDir = try pack.install(in: pack.root.appendingPathComponent("source", isDirectory: true))
        let dest = pack.root.appendingPathComponent("models", isDirectory: true)
        let component = try #require(try SyntheticPack.manifest().component(.asr))
        _ = try ModelImporter.importFolder(componentDir, component: component, into: dest, assetSetId: "test-set")
        let store = ModelAssetStore(manifest: try SyntheticPack.manifest(), searchRoots: [dest], allowCandidate: true)
        _ = try store.verify(.asr)
    }

    @Test func badSourceKeepsPreviousValidCopy() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let dest = pack.root.appendingPathComponent("models", isDirectory: true)
        let store = ModelAssetStore(manifest: try SyntheticPack.manifest(), searchRoots: [dest], allowCandidate: true)
        // Install a valid copy first.
        let good = pack.root.appendingPathComponent("good", isDirectory: true)
        try pack.install(in: good)
        try ModelImporter.importFolder(good, component: .asr, into: store)

        // A corrupted source (same size, wrong bytes) must fail and leave the installed copy valid.
        let bad = pack.root.appendingPathComponent("bad", isDirectory: true)
        let badDir = try pack.install(in: bad)
        var bytes = SyntheticPack.files[1].content
        bytes[0] ^= 0x01
        try bytes.write(to: badDir.appendingPathComponent("Model.mlmodelc/weights/weight.bin"))
        let err = thrownModelError { _ = try ModelImporter.importFolder(bad, component: .asr, into: store) }
        #expect(err == ModelError.hashMismatch(component: "asr", path: "Model.mlmodelc/weights/weight.bin"))
        _ = try store.verify(.asr)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dest.path).filter { $0.hasPrefix(".") }
        #expect(leftovers == [".download.lock"])
    }

    @Test func sourceWithUnexpectedFileRejectedBeforeCopy() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let source = pack.root.appendingPathComponent("source", isDirectory: true)
        let dir = try pack.install(in: source)
        try Data("x".utf8).write(to: dir.appendingPathComponent("payload.sh"))
        let dest = pack.root.appendingPathComponent("models", isDirectory: true)
        let store = ModelAssetStore(manifest: try SyntheticPack.manifest(), searchRoots: [dest], allowCandidate: true)
        let err = thrownModelError { _ = try ModelImporter.importFolder(source, component: .asr, into: store) }
        #expect(err == ModelError.unexpectedFile(component: "asr", path: "payload.sh"))
        #expect(!FileManager.default.fileExists(atPath: dest.appendingPathComponent(SyntheticPack.directory).path))
    }

    @Test func replacesPreviousCopyOnSuccess() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let dest = pack.root.appendingPathComponent("models", isDirectory: true)
        let store = ModelAssetStore(manifest: try SyntheticPack.manifest(), searchRoots: [dest], allowCandidate: true)
        let source = pack.root.appendingPathComponent("source", isDirectory: true)
        try pack.install(in: source)
        try ModelImporter.importFolder(source, component: .asr, into: store)
        try ModelImporter.importFolder(source, component: .asr, into: store)
        _ = try store.verify(.asr)
    }

    @Test func candidatePolicyEnforcedOnImport() throws {
        let pack = try SyntheticPack()
        defer { pack.cleanup() }
        let source = pack.root.appendingPathComponent("source", isDirectory: true)
        try pack.install(in: source)
        let dest = pack.root.appendingPathComponent("models", isDirectory: true)
        let store = ModelAssetStore(manifest: try SyntheticPack.manifest(), searchRoots: [dest], allowCandidate: false)
        guard case .unavailable? = thrownModelError({ _ = try ModelImporter.importFolder(source, component: .asr, into: store) }) else {
            Issue.record("candidate import must be refused"); return
        }
    }
}

/// Real-asset verification. Runs only when LV_MODELS_DIR points at provisioned weights
/// (tier 1, docs/test-plan.md). Hashes ~700 MB.
@Suite("Integration: provisioned assets", .enabled(if: ProcessInfo.processInfo.environment["LV_MODELS_DIR"] != nil))
struct AssetIntegrationTests {
    @Test(arguments: ModelKind.allCases)
    func provisionedComponentVerifies(kind: ModelKind) throws {
        let manifestURL = ModelAssetStore.bundledManifestURL() ?? CommittedManifestTests.manifestURL
        let manifest = try ModelAssetStore.loadManifest(from: manifestURL)
        let store = ModelAssetStore(manifest: manifest, searchRoots: ModelAssetStore.defaultSearchRoots(), allowCandidate: true)
        let verified = try store.verify(kind)
        #expect(verified.component.kind == kind)
    }
}
