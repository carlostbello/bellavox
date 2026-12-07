import CoreML
import Foundation
import LVCore
import LVParakeet
import LVTestSupport
import Testing

/// The repository manifest (Support/ModelManifest.json) and helpers shared by the engine tests.
enum RepoManifest {
    static var url: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // LVParakeetTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repository root
            .appendingPathComponent("Support/ModelManifest.json")
    }

    static func load() throws -> ModelManifest {
        try JSONDecoder().decode(ModelManifest.self, from: Data(contentsOf: url))
    }

    /// ASR component pointing at `directory`. Tests construct `VerifiedComponent` directly; this
    /// does not hash anything (production goes through `ModelAssetStore.verify`).
    static func asrComponent(directory: URL) throws -> VerifiedComponent {
        let manifest = try load()
        guard let component = manifest.component(.asr) else {
            throw ModelError.manifestInvalid("no asr component")
        }
        return VerifiedComponent(assetSetId: manifest.assetSetId, component: component, directory: directory)
    }
}

@Suite struct ParakeetEngineTests {
    @Test func contractMatchesThePinnedExport() throws {
        let component = try RepoManifest.asrComponent(directory: FileManager.default.temporaryDirectory)
        let contract = try ParakeetContract(component: component)
        #expect(contract.sampleRate == 16_000)
        #expect(contract.windowSamples == 240_000)
        #expect(contract.melFrames == 1_501)
        #expect(contract.encoderFrames == 188)
        #expect(contract.frameSamples == 1_280)
        #expect(contract.blankId == 1_024)
        #expect(contract.textTokenCount == 1_024)
        #expect(contract.durationBins == [0, 1, 2, 3, 4])
        #expect(contract.maxSymbolsPerFrame == 10)
        #expect(contract.maxTokensPerWindow == 2_048)
        #expect(WindowPlanner(maxWindowSamples: contract.windowSamples).maxWindowSamples <= contract.windowSamples)
    }

    @Test func computeUnitNamesMapToCoreML() {
        #expect(ParakeetEngine.computeUnits(named: "cpuOnly") == .cpuOnly)
        #expect(ParakeetEngine.computeUnits(named: "cpuAndGPU") == .cpuAndGPU)
        #expect(ParakeetEngine.computeUnits(named: "cpuAndNeuralEngine") == .cpuAndNeuralEngine)
        #expect(ParakeetEngine.computeUnits(named: "all") == .all)
        #expect(ParakeetEngine.computeUnits(named: "gpu") == nil)
    }

    @Test func manifestComputeUnitsAreAllKnown() throws {
        let component = try RepoManifest.asrComponent(directory: FileManager.default.temporaryDirectory)
        for file in ["Preprocessor", "Encoder", "Decoder", "JointDecision"] {
            let name = try #require(component.component.computeUnits[file])
            #expect(ParakeetEngine.computeUnits(named: name) != nil)
        }
    }

    @Test func silenceAndEmptyInputAreHandledBeforeAnyModelCall() throws {
        let engine = ParakeetEngine(component: try RepoManifest.asrComponent(directory: FileManager.default.temporaryDirectory))
        #expect(!engine.isLoaded)
        let silent = AudioSpan(samples: Signals.silence(seconds: 2), start: HostTime(nanos: 0))
        let silentResult = try engine.transcribe(silent, options: ASROptions(), isCancelled: { false })
        #expect(silentResult == ASRResult.silence)
        #expect(throws: InferenceError.audioTooShort) {
            try engine.transcribe(AudioSpan(samples: [], start: HostTime(nanos: 0)), options: ASROptions()) { false }
        }
        let speechLike = AudioSpan(samples: Signals.sine(frequency: 220, seconds: 1), start: HostTime(nanos: 0))
        #expect(throws: ModelError.self) {
            try engine.transcribe(speechLike, options: ASROptions()) { false }
        }
    }

    @Test func loadReportsAMissingVocabulary() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lv-parakeet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = ParakeetEngine(component: try RepoManifest.asrComponent(directory: directory))
        #expect(throws: ModelError.missingFile(component: "asr", path: ParakeetEngine.vocabularyFile)) {
            try engine.load()
        }
        #expect(!engine.isLoaded)
    }

    @Test func loadReportsUnloadableModels() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("lv-parakeet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var table: [String: String] = [:]
        for id in 0..<1_031 { table[String(id)] = "▁p\(id)" }
        try JSONEncoder().encode(table).write(to: directory.appendingPathComponent(ParakeetEngine.vocabularyFile))

        let engine = ParakeetEngine(component: try RepoManifest.asrComponent(directory: directory))
        do {
            try engine.load()
            Issue.record("load unexpectedly succeeded")
        } catch let error as ModelError {
            guard case .loadFailed(let component, _) = error else {
                Issue.record("unexpected model error \(error)")
                return
            }
            #expect(component == "asr")
        }
        #expect(!engine.isLoaded)
    }
}
