import CryptoKit
import Foundation
import LVCore
@testable import LVModelAssets

/// Builds a tiny synthetic manifest + matching files in a temporary directory.
struct SyntheticPack {
    static let directory = "tiny-asr"
    static let files: [(path: String, content: Data)] = [
        ("Model.mlmodelc/coremldata.bin", Data("core-ml-data".utf8)),
        ("Model.mlmodelc/weights/weight.bin", Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31) })),
        ("vocab.json", Data("{\"0\":\"a\"}".utf8)),
    ]

    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lv-assets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Manifest JSON with overridable pieces for negative tests.
    static func manifestJSON(approval: String = "candidate",
                             schemaVersion: Int = 1,
                             architecture: String = "arm64",
                             directory: String = SyntheticPack.directory,
                             fileEntries: [[String: Any]]? = nil) -> Data {
        let entries = fileEntries ?? files.map { ["path": $0.path, "bytes": $0.content.count, "sha256": sha256($0.content)] as [String: Any] }
        let json: [String: Any] = [
            "schemaVersion": schemaVersion,
            "assetSetId": "test-set",
            "approvalStatus": approval,
            "platform": ["architecture": architecture, "minimumMacOS": "26.0"],
            "adapterContract": "local-voice-coreml-v1",
            "components": [[
                "id": "asr",
                "kind": "asr",
                "directory": directory,
                "source": ["repo": "example/tiny", "revision": "0123456789abcdef0123456789abcdef01234567"],
                "license": "CC-BY-4.0",
                "contract": ["sampleRate": 16000],
                "computeUnits": ["Model": "cpuOnly"],
                "files": entries,
            ]],
        ]
        return try! JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    }

    static func manifest(approval: String = "candidate") throws -> ModelManifest {
        try ModelAssetStore.decodeManifest(manifestJSON(approval: approval))
    }

    /// Writes every file under `<base>/<directory>/`.
    @discardableResult
    func install(in base: URL? = nil) throws -> URL {
        let dir = (base ?? root).appendingPathComponent(Self.directory, isDirectory: true)
        for file in Self.files {
            let url = dir.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try file.content.write(to: url)
        }
        return dir
    }

    func store(approval: String = "candidate", allowCandidate: Bool = true) throws -> ModelAssetStore {
        ModelAssetStore(manifest: try Self.manifest(approval: approval), searchRoots: [root], allowCandidate: allowCandidate)
    }
}

/// Runs `body` and returns the `ModelError` it threw, or nil.
func thrownModelError(_ body: () throws -> Void) -> ModelError? {
    do {
        try body()
        return nil
    } catch let error as ModelError {
        return error
    } catch {
        return .unavailable(component: "test", reason: "non-model error \(error)")
    }
}
