import CoreML
import Foundation
import LVCore
import LVDSP
import LVTestSupport
import Testing
@testable import LVDiarization

private final class CallCounter {
    var value = 0
}

@Suite("SortformerPipeline (synthetic model)")
struct SortformerPipelineTests {
    let config = SortformerConfig.highV2

    /// Fake model: every valid chunk frame is speaker `call % 2` at 0.9; embeddings are zero.
    private func fakeOutput(_ input: SortformerModelInput, call: Int) -> SortformerModelOutput {
        let valid = config.expectedEmbeddingCount(melLength: input.chunkLength)
        var preds = [Float](repeating: 0, count: config.predsFrames * config.speakers)
        let offset = input.spkcacheLength + input.fifoLength
        for f in 0..<valid { preds[(offset + f) * config.speakers + call % 2] = 0.9 }
        return SortformerModelOutput(speakerPreds: preds,
                                     chunkEmbeddings: [Float](repeating: 0, count: config.chunkEmbFrames * config.embeddingDim),
                                     embeddingLength: valid)
    }

    @Test func assemblesFramesAcrossChunks() throws {
        let samples = [Float](repeating: 0, count: 40 * 16_000)  // 4001 mel frames -> 2 chunks
        var calls = 0
        var progress: [Double] = []
        var inputs: [(chunkLength: Int, cache: Int, fifo: Int)] = []
        let probabilities = try SortformerPipeline.run(
            samples: samples, config: config, frontend: SortformerMelFrontend(),
            progress: { progress.append($0) }, isCancelled: { false }
        ) { input in
            #expect(input.chunk.count == config.chunkMelFrames * config.melBins)
            #expect(input.spkcache.count == config.spkcacheLen * config.embeddingDim)
            #expect(input.fifo.count == config.fifoLen * config.embeddingDim)
            inputs.append((input.chunkLength, input.spkcacheLength, input.fifoLength))
            defer { calls += 1 }
            return fakeOutput(input, call: calls)
        }
        #expect(calls == 2)
        #expect(progress == [0.5, 1.0])
        // Chunk 0: 2720 core + 320 right; chunk 1: 8 left + 1281 core.
        #expect(inputs.map { $0.chunkLength } == [3_040, 1_289])
        // Chunk 0's 340 core frames overflowed the FIFO: 300 (update period) were popped and
        // compressed into a full cache; the newest 40 stay in the FIFO as recent context.
        #expect(inputs[1].cache == config.spkcacheLen)
        #expect(inputs[1].fifo == config.fifoLen)
        // 340 + 161 committed frames, truncated to ceil(640000 / 1280) = 500.
        #expect(probabilities.count == 500)
        #expect(probabilities[0] == [0.9, 0, 0, 0])
        #expect(probabilities[339] == [0.9, 0, 0, 0])
        #expect(probabilities[340] == [0, 0.9, 0, 0])

        let result = SortformerPipeline.makeResult(probabilities: probabilities, framePeriod: config.framePeriod,
                                                   options: DiarizationOptions(), maxSpeakers: 4)
        #expect(result.turns.count == 2)
        #expect(result.turns[0].speaker == 0 && abs(result.turns[0].end - 27.2) < 1e-9)
        #expect(result.turns[1].speaker == 1 && abs(result.turns[1].start - 27.2) < 1e-9 && abs(result.turns[1].end - 40.0) < 1e-9)
        #expect(result.speakerCount == 2)
        #expect(!result.saturated)
    }

    @Test func cancellationStopsBetweenChunks() {
        let samples = [Float](repeating: 0, count: 40 * 16_000)
        let calls = CallCounter()
        #expect(throws: InferenceError.cancelled) {
            _ = try SortformerPipeline.run(samples: samples, config: config, frontend: SortformerMelFrontend(),
                                           progress: { _ in }, isCancelled: { calls.value >= 1 }) { input in
                defer { calls.value += 1 }
                return fakeOutput(input, call: calls.value)
            }
        }
        #expect(calls.value == 1)
    }

    @Test func emptyAudioProducesNoFrames() throws {
        let probabilities = try SortformerPipeline.run(samples: [], config: config, frontend: SortformerMelFrontend(),
                                                       progress: { _ in }, isCancelled: { false }) { input in
            Issue.record("model must not be called")
            return fakeOutput(input, call: 0)
        }
        #expect(probabilities.isEmpty)
    }
}

@Suite("SortformerDiarizer contract (headless)")
struct SortformerContractTests {
    static func manifestURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Support/ModelManifest.json")
    }

    static func diarizerComponent(directory: URL) throws -> VerifiedComponent {
        let manifest = try JSONDecoder().decode(ModelManifest.self, from: Data(contentsOf: manifestURL()))
        let component = try #require(manifest.component(.diarizer))
        return VerifiedComponent(assetSetId: manifest.assetSetId, component: component,
                                 directory: directory.appendingPathComponent(component.directory, isDirectory: true))
    }

    @Test func manifestContractMatchesAdapter() throws {
        let verified = try Self.diarizerComponent(directory: URL(fileURLWithPath: "/nonexistent"))
        #expect(try SortformerDiarizer.config(from: verified) == .highV2)
        #expect(try SortformerDiarizer.modelBundle(in: verified) == SortformerDiarizer.modelBundleName)
        #expect(try SortformerDiarizer.computeUnits(for: verified, bundle: SortformerDiarizer.modelBundleName) == .cpuAndNeuralEngine)
        let diarizer = SortformerDiarizer(component: verified)
        #expect(!diarizer.isLoaded)
        #expect(diarizer.maxSpeakers == 4)
        #expect(diarizer.descriptor.kind == .diarizer)
        // Not loaded: diarize is a typed error, never a crash.
        #expect(throws: ModelError.self) {
            _ = try diarizer.diarize(AudioSpan(samples: [0, 0], start: HostTime(nanos: 0)), options: DiarizationOptions(),
                                     progress: { _ in }, isCancelled: { false })
        }
    }
}

/// Real Core ML run. Skips unless `LV_MODELS_DIR` points at provisioned assets. Hash verification is
/// `LVModelAssets`' job and is not repeated here.
@Suite("SortformerDiarizer integration")
struct SortformerIntegrationTests {
    static var modelsDir: String? { ProcessInfo.processInfo.environment["LV_MODELS_DIR"] }

    @Test(.enabled(if: SortformerIntegrationTests.modelsDir != nil, "requires LV_MODELS_DIR"))
    func loadsValidatesAndDiarizes() throws {
        let root = URL(fileURLWithPath: try #require(Self.modelsDir), isDirectory: true)
        let verified = try SortformerContractTests.diarizerComponent(directory: root)
        let diarizer = SortformerDiarizer(component: verified)
        try diarizer.load()
        #expect(diarizer.isLoaded)

        // 35 s exercises two chunks, the first FIFO overflow and a compression.
        let samples = Signals.noise(seconds: 35, amplitude: 0.05)
        var lastProgress = 0.0
        let result = try diarizer.diarize(AudioSpan(samples: samples, start: HostTime(nanos: 0)),
                                          options: DiarizationOptions(), progress: { lastProgress = $0 },
                                          isCancelled: { false })
        #expect(lastProgress == 1)
        #expect(result.framePeriod == 0.08)
        #expect(result.frameProbabilities.count == (samples.count + 1_279) / 1_280)
        #expect(result.frameProbabilities.allSatisfy { row in row.count == 4 && row.allSatisfy { $0 >= 0 && $0 <= 1 } })
        #expect(result.speakerCount <= 4)

        #expect(throws: InferenceError.cancelled) {
            _ = try diarizer.diarize(AudioSpan(samples: samples, start: HostTime(nanos: 0)), options: DiarizationOptions(),
                                     progress: { _ in }, isCancelled: { true })
        }
        diarizer.unload()
        #expect(!diarizer.isLoaded)
    }
}
