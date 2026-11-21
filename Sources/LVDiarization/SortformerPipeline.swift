import Foundation
import LVCore
import LVDSP

/// Model-agnostic Sortformer driver: mel frontend, chunk planning, state updates and frame assembly.
/// `SortformerDiarizer` supplies a Core ML `model` closure; tests supply a synthetic one.
public enum SortformerPipeline {
    /// Returns committed per-frame probabilities `[frame][speaker]` at `config.framePeriod`,
    /// truncated to the true audio extent `ceil(samples / (hop * subsampling))`.
    public static func run(samples: [Float], config: SortformerConfig, frontend: SortformerMelFrontend,
                           progress: (Double) -> Void, isCancelled: () -> Bool,
                           model: (SortformerModelInput) throws -> SortformerModelOutput) throws -> [[Float]] {
        guard config.isValid, config.melBins == SortformerMelFrontend.melBins else {
            throw InferenceError.invalidModelOutput("unsupported Sortformer configuration")
        }
        let totalMel = SortformerMelFrontend.frameCount(sampleCount: samples.count)
        let plans = SortformerChunkPlan.plan(totalMelFrames: totalMel, config: config)
        var state = SortformerStreamingState(config: config)
        var frames: [[Float]] = []
        frames.reserveCapacity(totalMel / max(config.subsampling, 1) + 1)
        let chunkCapacity = config.chunkMelFrames * config.melBins

        for plan in plans {
            if isCancelled() { throw InferenceError.cancelled }
            let features = frontend.computeFrames(
                samples, range: plan.inputStartMel..<(plan.inputStartMel + plan.inputLength))
            guard features.count <= chunkCapacity else {
                throw InferenceError.invalidModelOutput("chunk exceeds model input")
            }
            var chunk = [Float](repeating: 0, count: chunkCapacity)
            chunk.replaceSubrange(0..<features.count, with: features)
            let input = SortformerModelInput(
                chunk: chunk, chunkLength: plan.inputLength,
                spkcache: state.paddedSpeakerCache(), spkcacheLength: state.speakerCacheCount,
                fifo: state.paddedFIFO(), fifoLength: state.fifoCount)
            let output = try model(input)
            let committed = try state.step(output: output, plan: plan)
            frames.append(contentsOf: committed)
            progress(Double(plan.index + 1) / Double(plans.count))
        }

        let samplesPerFrame = SortformerMelFrontend.hopLength * config.subsampling
        let expected = (samples.count + samplesPerFrame - 1) / samplesPerFrame
        if frames.count > expected { frames.removeLast(frames.count - expected) }
        return frames
    }

    /// Builds the contract result from frame probabilities. `speakerCount` counts slots with at least
    /// one turn; `saturated` is true when every model slot produced a turn.
    public static func makeResult(probabilities: [[Float]], framePeriod: Double, options: DiarizationOptions,
                                  maxSpeakers: Int) -> DiarizationResult {
        let turns = TurnBuilder.build(probabilities: probabilities, framePeriod: framePeriod, options: options)
        let used = Set(turns.map(\.speaker)).count
        return DiarizationResult(turns: turns, frameProbabilities: probabilities, framePeriod: framePeriod,
                                 speakerCount: used, saturated: maxSpeakers > 0 && used >= maxSpeakers)
    }
}
