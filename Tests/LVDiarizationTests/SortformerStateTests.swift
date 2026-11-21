import Foundation
import LVCore
import Testing
@testable import LVDiarization

/// Tiny configuration so state arithmetic is hand-checkable:
/// C=3, L=1, R=1, sub=1, cache 10, FIFO 4, dim 2, 2 speakers, period 3, 1 silence slot per speaker.
/// chunkEmbFrames = 5, predsFrames = 19, speech slots per speaker = 4 (strong 3, weak 6, minPos 2).
private let small = SortformerConfig(chunkLen: 3, leftContext: 1, rightContext: 1, subsampling: 1, spkcacheLen: 10,
                                     fifoLen: 4, embeddingDim: 2, speakers: 2, melBins: 128, updatePeriod: 3,
                                     silenceFramesPerSpeaker: 1)

/// Embedding for global frame g.
private func embedding(_ g: Int) -> [Float] { [Float(g + 1), -Float(g + 1)] }

/// Synthesises one model output for `state`: chunk frames `[firstGlobal - lc, ...)` with embeddings
/// `embedding(g)`, chunk predictions from `chunkPred(g)`, and cache/FIFO predictions `stateFramePred`.
private func makeOutput(state: SortformerStreamingState, firstGlobal: Int, lc: Int, core: Int, rc: Int,
                        chunkPred: (Int) -> [Float], stateFramePred: [Float] = [0.05, 0.05]) -> SortformerModelOutput {
    let c = state.config
    let valid = lc + core + rc
    var embs = [Float](repeating: 0, count: c.chunkEmbFrames * c.embeddingDim)
    var preds = [Float](repeating: 0, count: c.predsFrames * c.speakers)
    let packed = state.speakerCacheCount + state.fifoCount
    for f in 0..<packed {
        for j in 0..<c.speakers { preds[f * c.speakers + j] = stateFramePred[j] }
    }
    for f in 0..<valid {
        let g = firstGlobal - lc + f
        let e = embedding(g)
        for d in 0..<c.embeddingDim { embs[f * c.embeddingDim + d] = e[d] }
        let p = chunkPred(g)
        for j in 0..<c.speakers { preds[(packed + f) * c.speakers + j] = p[j] }
    }
    return SortformerModelOutput(speakerPreds: preds, chunkEmbeddings: embs, embeddingLength: valid)
}

private func alternating(_ g: Int) -> [Float] { (g / 3) % 2 == 0 ? [0.9, 0.05] : [0.05, 0.9] }

@Suite("SortformerStreamingState")
struct SortformerStateTests {
    @Test func smallConfigDerivedSizes() {
        #expect(small.isValid)
        #expect(small.chunkEmbFrames == 5)
        #expect(small.predsFrames == 19)
        #expect(small.cacheSpeechFramesPerSpeaker == 4)
        #expect(small.strongBoostPerSpeaker == 3)
        #expect(small.weakBoostPerSpeaker == 6)
        #expect(small.minPositiveScoresPerSpeaker == 2)
        let high = SortformerConfig.highV2
        #expect(high.chunkMelFrames == 3048)
        #expect(high.chunkEmbFrames == 381)
        #expect(high.predsFrames == 609)
        #expect(high.cacheSpeechFramesPerSpeaker == 44)
        #expect(high.strongBoostPerSpeaker == 33)
        #expect(high.weakBoostPerSpeaker == 66)
        #expect(high.minPositiveScoresPerSpeaker == 22)
    }

    @Test func fifoOverflowMovesOldestFramesToCache() throws {
        var state = SortformerStreamingState(config: small)
        let output1 = makeOutput(state: state, firstGlobal: 0, lc: 0, core: 3, rc: 1, chunkPred: alternating)
        let plan1 = SortformerChunkPlan(index: 0, coreStartMel: 0, coreEndMel: 3, leftMel: 0, rightMel: 1, leftEmb: 0, rightEmb: 1)
        let first = try state.step(output: output1, plan: plan1)
        #expect(first == [[0.9, 0.05], [0.9, 0.05], [0.9, 0.05]])
        #expect(state.fifoCount == 3)
        #expect(state.speakerCacheCount == 0)
        #expect(state.fifo == (0..<3).flatMap(embedding))

        // FIFO 3 + core 3 = 6 > 4: pop max(period 3, 6 - 4) = 3 oldest frames into the cache.
        let output2 = makeOutput(state: state, firstGlobal: 3, lc: 1, core: 3, rc: 1, chunkPred: alternating)
        let second = try state.step(speakerPreds: output2.speakerPreds, chunkEmbeddings: output2.chunkEmbeddings,
                                    validEmbeddingCount: 5, leftContext: 1, rightContext: 1)
        #expect(second == [[0.05, 0.9], [0.05, 0.9], [0.05, 0.9]])
        #expect(state.speakerCacheCount == 3)
        #expect(state.speakerCache == (0..<3).flatMap(embedding))
        #expect(state.fifo == (3..<6).flatMap(embedding))
        #expect(state.committedFrameCount == 6)
        // Popped frames carried the refreshed FIFO predictions (0.05 + 0.05 < 0.2): all silence.
        #expect(state.silenceFrameCount == 3)
        #expect(state.meanSilenceEmbedding == [2, -2])
        // Before the first compression, cache predictions are the refreshed ones.
        #expect(state.speakerCachePreds == [Float](repeating: 0.05, count: 6))
        #expect(!state.isCacheCompressed)
        // Padded model inputs.
        #expect(state.paddedSpeakerCache().count == 20)
        #expect(state.paddedFIFO().count == 8)
        #expect(Array(state.paddedSpeakerCache().suffix(14)) == [Float](repeating: 0, count: 14))
    }

    private func runChunks(_ count: Int) throws -> SortformerStreamingState {
        var state = SortformerStreamingState(config: small)
        var g = 0
        for i in 0..<count {
            let lc = i == 0 ? 0 : 1
            let out = makeOutput(state: state, firstGlobal: g, lc: lc, core: 3, rc: 1, chunkPred: alternating,
                                 stateFramePred: [0.8, 0.1])
            _ = try state.step(speakerPreds: out.speakerPreds, chunkEmbeddings: out.chunkEmbeddings,
                               validEmbeddingCount: lc + 4, leftContext: lc, rightContext: 1)
            g += 3
        }
        return state
    }

    @Test func compressionKeepsCapacityAndIsDeterministic() throws {
        // Cache grows 0, 3, 6, 9, 12 -> compressed to 10 at chunk 5; 13 -> 10 at chunk 6.
        let four = try runChunks(4)
        #expect(four.speakerCacheCount == 9)
        #expect(!four.isCacheCompressed)
        let five = try runChunks(5)
        #expect(five.speakerCacheCount == small.spkcacheLen)
        #expect(five.speakerCachePreds.count == small.spkcacheLen * small.speakers)
        #expect(five.isCacheCompressed)
        #expect(five.compressionCount == 1)
        let six = try runChunks(6)
        #expect(six.speakerCacheCount == small.spkcacheLen)
        #expect(six.compressionCount == 2)
        #expect(six.fifoCount == 3)
        // Identical inputs give identical state.
        #expect(try runChunks(6) == six)
    }

    @Test func compressionSelectsExpectedFrames() {
        // 12 candidates: frames 0-5 speaker A, 6-11 speaker B.
        var preds: [Float] = []
        var embs: [Float] = []
        for f in 0..<12 {
            preds += f < 6 ? [0.9, 0.05] : [0.05, 0.9]
            embs += embedding(f)
        }
        let silence: [Float] = [7, 7]
        let result = SortformerStreamingState.compress(embeddings: embs, preds: preds, meanSilence: silence, config: small)
        // Scores: s = log .9 - log .25 + log .25 + log .95 - log .5 for each speech frame; frames 10, 11
        // get +0.05 (beyond capacity 10). Strong top-3: A{0,1,2}, B{10,11,6}; weak top-6: all speech.
        // Final top-10 of the speaker-major flat list (13 rows per speaker incl. one +inf silence row):
        // 2 silence, B10, B11, then ties A0, A1, A2, B6, then ties A3, A4 (lower flat index first).
        #expect(result.sourceFrames == [0, 1, 2, 3, 4, nil, 6, 10, 11, nil])
        #expect(result.embeddings.count == 20)
        #expect(Array(result.embeddings[0..<2]) == embedding(0))
        #expect(Array(result.embeddings[10..<12]) == silence)
        #expect(Array(result.embeddings[18..<20]) == silence)
        #expect(Array(result.preds[0..<2]) == [0.9, 0.05])
        #expect(Array(result.preds[10..<12]) == [0, 0])
        #expect(Array(result.preds[12..<14]) == [0.05, 0.9])
        let again = SortformerStreamingState.compress(embeddings: embs, preds: preds, meanSilence: silence, config: small)
        #expect(again == result)
    }

    @Test func compressionOfSilenceUsesMeanSilenceEverywhere() {
        let preds = [Float](repeating: 0.1, count: 12 * 2)
        let embs = (0..<12).flatMap(embedding)
        let result = SortformerStreamingState.compress(embeddings: embs, preds: preds, meanSilence: [3, 4], config: small)
        #expect(result.sourceFrames == [Int?](repeating: nil, count: 10))
        #expect(result.embeddings == (0..<10).flatMap { _ in [Float(3), 4] })
        #expect(result.preds == [Float](repeating: 0, count: 20))
    }

    @Test func rejectsMalformedOutputs() {
        var state = SortformerStreamingState(config: small)
        let good = makeOutput(state: state, firstGlobal: 0, lc: 0, core: 3, rc: 1, chunkPred: alternating)
        #expect(throws: InferenceError.self) {
            try state.step(speakerPreds: Array(good.speakerPreds.dropLast()), chunkEmbeddings: good.chunkEmbeddings,
                           validEmbeddingCount: 4, leftContext: 0, rightContext: 1)
        }
        var nan = good.speakerPreds
        nan[0] = .nan
        #expect(throws: InferenceError.self) {
            try state.step(speakerPreds: nan, chunkEmbeddings: good.chunkEmbeddings,
                           validEmbeddingCount: 4, leftContext: 0, rightContext: 1)
        }
        // Core would be negative.
        #expect(throws: InferenceError.self) {
            try state.step(speakerPreds: good.speakerPreds, chunkEmbeddings: good.chunkEmbeddings,
                           validEmbeddingCount: 1, leftContext: 1, rightContext: 1)
        }
        // Core longer than C.
        #expect(throws: InferenceError.self) {
            try state.step(speakerPreds: good.speakerPreds, chunkEmbeddings: good.chunkEmbeddings,
                           validEmbeddingCount: 5, leftContext: 0, rightContext: 0)
        }
        #expect(state.fifoCount == 0)
    }
}

@Suite("SortformerChunkPlan")
struct SortformerChunkPlanTests {
    let config = SortformerConfig.highV2

    @Test func startMiddleAndEndContexts() {
        let plans = SortformerChunkPlan.plan(totalMelFrames: 6_000, config: config)
        #expect(plans.count == 3)
        // Start: no left context, full right context.
        #expect(plans[0] == SortformerChunkPlan(index: 0, coreStartMel: 0, coreEndMel: 2_720, leftMel: 0, rightMel: 320, leftEmb: 0, rightEmb: 40))
        #expect(plans[0].inputLength == 3_040)
        #expect(config.expectedEmbeddingCount(melLength: plans[0].inputLength) - plans[0].leftEmb - plans[0].rightEmb == 340)
        // Middle: full input.
        #expect(plans[1] == SortformerChunkPlan(index: 1, coreStartMel: 2_720, coreEndMel: 5_440, leftMel: 8, rightMel: 320, leftEmb: 1, rightEmb: 40))
        #expect(plans[1].inputStartMel == 2_712)
        #expect(plans[1].inputLength == config.chunkMelFrames)
        #expect(config.expectedEmbeddingCount(melLength: plans[1].inputLength) == config.chunkEmbFrames)
        // End: partial core, no right context.
        #expect(plans[2] == SortformerChunkPlan(index: 2, coreStartMel: 5_440, coreEndMel: 6_000, leftMel: 8, rightMel: 0, leftEmb: 1, rightEmb: 0))
        #expect(config.expectedEmbeddingCount(melLength: plans[2].inputLength) - 1 == 70)
    }

    @Test func shortAndBoundaryInputs() {
        #expect(SortformerChunkPlan.plan(totalMelFrames: 0, config: config).isEmpty)
        let short = SortformerChunkPlan.plan(totalMelFrames: 100, config: config)
        #expect(short == [SortformerChunkPlan(index: 0, coreStartMel: 0, coreEndMel: 100, leftMel: 0, rightMel: 0, leftEmb: 0, rightEmb: 0)])
        let exact = SortformerChunkPlan.plan(totalMelFrames: 2_720, config: config)
        #expect(exact.count == 1)
        #expect(exact[0].rightMel == 0)
        // A short tail of right context rounds up: 3 mel frames -> 1 embedding frame.
        let tail = SortformerChunkPlan.plan(totalMelFrames: 2_723, config: config)
        #expect(tail.count == 2)
        #expect(tail[0].rightMel == 3)
        #expect(tail[0].rightEmb == 1)
        #expect(tail[1].leftMel == 8)
        #expect(tail[1].leftEmb == 1)
        // Every mel frame belongs to exactly one core.
        let plans = SortformerChunkPlan.plan(totalMelFrames: 10_001, config: config)
        #expect(plans.first?.coreStartMel == 0)
        #expect(plans.last?.coreEndMel == 10_001)
        for (a, b) in zip(plans, plans.dropFirst()) { #expect(a.coreEndMel == b.coreStartMel) }
        #expect(plans.allSatisfy { $0.inputLength <= config.chunkMelFrames })
    }
}
