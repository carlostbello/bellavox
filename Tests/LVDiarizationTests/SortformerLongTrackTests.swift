import CoreML
import Foundation
import LVCore
import LVDSP
import LVTestSupport
import Testing
@testable import LVDiarization

/// Real Core ML Sortformer on long, fully synthetic meeting tracks (the shape of a ~29-minute
/// post-call finalize: one `diarize` call over the whole track). Skips unless `LV_MODELS_DIR`
/// points at provisioned assets. No real recordings are used.
@Suite("SortformerDiarizer long synthetic tracks", .serialized)
struct SortformerLongTrackTests {
    static var modelsDir: String? { ProcessInfo.processInfo.environment["LV_MODELS_DIR"].flatMap { $0.isEmpty ? nil : $0 } }

    static func loadedDiarizer() throws -> SortformerDiarizer {
        let root = URL(fileURLWithPath: try #require(modelsDir), isDirectory: true)
        let diarizer = SortformerDiarizer(component: try SortformerContractTests.diarizerComponent(directory: root))
        try diarizer.load()
        return diarizer
    }

    static func diarize(_ diarizer: SortformerDiarizer, _ samples: [Float]) throws -> DiarizationResult {
        var progress = 0.0
        let result = try diarizer.diarize(AudioSpan(samples: samples, start: HostTime(nanos: 0)), options: DiarizationOptions(),
                                          progress: { progress = $0 }, isCancelled: { false })
        #expect(progress == 1)
        #expect(result.frameProbabilities.count == (samples.count + 1_279) / 1_280)
        #expect(result.frameProbabilities.allSatisfy { row in row.count == 4 && row.allSatisfy { $0 >= 0 && $0 <= 1 } })
        return result
    }

    /// 28 min 42 s, two synthetic far-end talkers with turn-taking, plus a 3-minute stretch of
    /// digital silence (system audio is exactly zero while nobody talks).
    @Test(.enabled(if: SortformerLongTrackTests.modelsDir != nil, "requires LV_MODELS_DIR"))
    func diarizesA28Minute42SecondConversationTrack() throws {
        let diarizer = try Self.loadedDiarizer()
        let seconds = 28 * 60 + 42.0
        var track = SyntheticSpeech.conversation([.low, .high], seconds: seconds, seed: 11).mix
        let silenceStart = Int(600 * CanonicalAudio.sampleRate)
        for i in silenceStart..<(silenceStart + Int(180 * CanonicalAudio.sampleRate)) { track[i] = 0 }
        let clock = ContinuousClock()
        let started = clock.now
        let result = try Self.diarize(diarizer, track)
        print("sortformer 28m42s: \(clock.now - started), speakers=\(result.speakerCount), turns=\(result.turns.count)")
    }

    /// Whole-track digital silence and near-silence (a system track nobody spoke on).
    @Test(.enabled(if: SortformerLongTrackTests.modelsDir != nil, "requires LV_MODELS_DIR"))
    func diarizesLongDigitalSilenceAndNearSilence() throws {
        let diarizer = try Self.loadedDiarizer()
        _ = try Self.diarize(diarizer, [Float](repeating: 0, count: Int(300 * CanonicalAudio.sampleRate)))
        var hiss = [Float](repeating: 0, count: Int(120 * CanonicalAudio.sampleRate))
        SyntheticSpeech.addNoise(&hiss, amplitude: 1.0 / 32_768, seed: 3) // one LSB of Int16
        _ = try Self.diarize(diarizer, hiss)
    }

    /// Track lengths that put the final Sortformer chunk at its edge cases: a 1-mel-frame core,
    /// a right context shorter than one embedding frame, an exact chunk multiple, and 1 sample
    /// past it.
    @Test(.enabled(if: SortformerLongTrackTests.modelsDir != nil, "requires LV_MODELS_DIR"))
    func diarizesEveryFinalChunkEdgeLength() throws {
        let diarizer = try Self.loadedDiarizer()
        let config = SortformerConfig.highV2
        let coreSamples = config.chunkLen * config.subsampling * SortformerMelFrontend.hopLength // 27.2 s
        let base = SyntheticSpeech.conversation([.mid, .low], seconds: 85, seed: 5).mix
        var lengths: [Int] = []
        for chunks in [1, 2, 3] {
            let edge = chunks * coreSamples
            lengths += [edge - 160, edge - 1, edge, edge + 1, edge + 159, edge + 160, edge + 161, edge + 1_280, edge + 8 * 160 + 1]
        }
        lengths += [1, 159, 160, 161, 1_279, 1_280, 1_281, 16_000]
        for length in lengths where length <= base.count {
            _ = try Self.diarize(diarizer, Array(base[0..<length]))
        }
    }
}
