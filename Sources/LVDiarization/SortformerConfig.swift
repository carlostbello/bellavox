import Foundation
import LVCore

/// Streaming Sortformer parameters. `highV2` is the pinned high-context export
/// (`SortformerNvidiaHigh_v2.mlmodelc`); smaller configurations exist only for unit tests.
public struct SortformerConfig: Sendable, Equatable {
    /// Core chunk length C, in 80 ms embedding frames.
    public var chunkLen: Int
    /// Left context L, in embedding frames.
    public var leftContext: Int
    /// Right context R, in embedding frames.
    public var rightContext: Int
    /// Mel frames per embedding frame.
    public var subsampling: Int
    /// Speaker cache capacity, in embedding frames.
    public var spkcacheLen: Int
    /// FIFO capacity, in embedding frames.
    public var fifoLen: Int
    public var embeddingDim: Int
    public var speakers: Int
    public var melBins: Int
    /// Speaker-cache update period. 300 is the export metadata's value. An earlier plan used 340
    /// (a reference adapter clamps it to `chunkLen`), but with `updatePeriod == chunkLen` every
    /// chunk pops the whole FIFO, so the 40-frame recent-context FIFO is always empty (Neon
    /// review #7). 300 keeps the latest 40 frames in the FIFO. Confirm against NeMo traces.
    public var updatePeriod: Int
    public var silenceFramesPerSpeaker: Int
    public var predScoreThreshold: Float
    public var scoresBoostLatest: Float
    public var silenceThreshold: Float
    public var strongBoostRate: Double
    public var weakBoostRate: Double
    public var minPosScoresRate: Double
    /// Seconds per embedding frame.
    public var framePeriod: Double

    public init(chunkLen: Int = 340, leftContext: Int = 1, rightContext: Int = 40, subsampling: Int = 8,
                spkcacheLen: Int = 188, fifoLen: Int = 40, embeddingDim: Int = 512, speakers: Int = 4,
                melBins: Int = 128, updatePeriod: Int = 300, silenceFramesPerSpeaker: Int = 3,
                predScoreThreshold: Float = 0.25, scoresBoostLatest: Float = 0.05, silenceThreshold: Float = 0.2,
                strongBoostRate: Double = 0.75, weakBoostRate: Double = 1.5, minPosScoresRate: Double = 0.5,
                framePeriod: Double = 0.08) {
        self.chunkLen = chunkLen
        self.leftContext = leftContext
        self.rightContext = rightContext
        self.subsampling = subsampling
        self.spkcacheLen = spkcacheLen
        self.fifoLen = fifoLen
        self.embeddingDim = embeddingDim
        self.speakers = speakers
        self.melBins = melBins
        self.updatePeriod = updatePeriod
        self.silenceFramesPerSpeaker = silenceFramesPerSpeaker
        self.predScoreThreshold = predScoreThreshold
        self.scoresBoostLatest = scoresBoostLatest
        self.silenceThreshold = silenceThreshold
        self.strongBoostRate = strongBoostRate
        self.weakBoostRate = weakBoostRate
        self.minPosScoresRate = minPosScoresRate
        self.framePeriod = framePeriod
    }

    public static let highV2 = SortformerConfig()

    /// Embedding frames in one model input: L + C + R (381).
    public var chunkEmbFrames: Int { leftContext + chunkLen + rightContext }
    /// Mel frames in one model input (3048).
    public var chunkMelFrames: Int { chunkEmbFrames * subsampling }
    /// Rows of `speaker_preds_out` (609).
    public var predsFrames: Int { spkcacheLen + fifoLen + chunkEmbFrames }
    /// Speech slots per speaker in a compressed cache (44).
    public var cacheSpeechFramesPerSpeaker: Int { spkcacheLen / speakers - silenceFramesPerSpeaker }
    public var strongBoostPerSpeaker: Int { Int((Double(cacheSpeechFramesPerSpeaker) * strongBoostRate).rounded(.down)) }
    public var weakBoostPerSpeaker: Int { Int((Double(cacheSpeechFramesPerSpeaker) * weakBoostRate).rounded(.down)) }
    public var minPositiveScoresPerSpeaker: Int { Int((Double(cacheSpeechFramesPerSpeaker) * minPosScoresRate).rounded(.down)) }

    /// Embedding frames the encoder produces for `melLength` valid mel frames (three stride-2 stages).
    public func expectedEmbeddingCount(melLength: Int) -> Int {
        melLength <= 0 ? 0 : (melLength + subsampling - 1) / subsampling
    }

    public var isValid: Bool {
        chunkLen > 0 && leftContext >= 0 && rightContext >= 0 && subsampling > 0 && spkcacheLen > 0
            && fifoLen >= 0 && embeddingDim > 0 && speakers > 0 && melBins > 0 && updatePeriod > 0
            && silenceFramesPerSpeaker >= 0 && cacheSpeechFramesPerSpeaker > 0 && framePeriod > 0
    }
}

/// One model call over the mel sequence. All `*Mel` values are mel frames; `leftEmb`/`rightEmb` are
/// the embedding-frame contexts to exclude from the committed core.
public struct SortformerChunkPlan: Sendable, Equatable {
    public let index: Int
    public let coreStartMel: Int
    public let coreEndMel: Int
    /// `min(L * subsampling, coreStartMel)`.
    public let leftMel: Int
    /// `min(R * subsampling, totalMel - coreEndMel)`.
    public let rightMel: Int
    /// `(leftMel + subsampling/2) / subsampling`.
    public let leftEmb: Int
    /// `(rightMel + subsampling - 1) / subsampling`.
    public let rightEmb: Int

    public init(index: Int, coreStartMel: Int, coreEndMel: Int, leftMel: Int, rightMel: Int, leftEmb: Int, rightEmb: Int) {
        self.index = index
        self.coreStartMel = coreStartMel
        self.coreEndMel = coreEndMel
        self.leftMel = leftMel
        self.rightMel = rightMel
        self.leftEmb = leftEmb
        self.rightEmb = rightEmb
    }

    /// First mel frame copied into the model input.
    public var inputStartMel: Int { coreStartMel - leftMel }
    /// Valid mel frames in the model input (`chunk_lengths`).
    public var inputLength: Int { leftMel + (coreEndMel - coreStartMel) + rightMel }

    /// Chunks covering `totalMelFrames` with actual (never fabricated) context at both ends.
    public static func plan(totalMelFrames: Int, config: SortformerConfig) -> [SortformerChunkPlan] {
        guard totalMelFrames > 0 else { return [] }
        let coreMel = config.chunkLen * config.subsampling
        let maxLeft = config.leftContext * config.subsampling
        let maxRight = config.rightContext * config.subsampling
        let sub = config.subsampling
        var plans: [SortformerChunkPlan] = []
        var start = 0
        var index = 0
        while start < totalMelFrames {
            let end = min(start + coreMel, totalMelFrames)
            let lcMel = min(maxLeft, start)
            let rcMel = min(maxRight, totalMelFrames - end)
            plans.append(SortformerChunkPlan(
                index: index, coreStartMel: start, coreEndMel: end, leftMel: lcMel, rightMel: rcMel,
                leftEmb: (lcMel + sub / 2) / sub, rightEmb: (rcMel + sub - 1) / sub))
            start = end
            index += 1
        }
        return plans
    }
}

/// Flat model input. Arrays are zero-padded to the fixed tensor extents.
public struct SortformerModelInput: Sendable {
    /// `[chunkMelFrames * melBins]`, time-major.
    public var chunk: [Float]
    public var chunkLength: Int
    /// `[spkcacheLen * embeddingDim]`.
    public var spkcache: [Float]
    public var spkcacheLength: Int
    /// `[fifoLen * embeddingDim]`.
    public var fifo: [Float]
    public var fifoLength: Int

    public init(chunk: [Float], chunkLength: Int, spkcache: [Float], spkcacheLength: Int, fifo: [Float], fifoLength: Int) {
        self.chunk = chunk
        self.chunkLength = chunkLength
        self.spkcache = spkcache
        self.spkcacheLength = spkcacheLength
        self.fifo = fifo
        self.fifoLength = fifoLength
    }
}

/// Flat model output copied out of Core ML.
public struct SortformerModelOutput: Sendable {
    /// `speaker_preds_out` as `[predsFrames * speakers]`.
    public var speakerPreds: [Float]
    /// `chunk_pre_encoder_embs_out` as `[chunkEmbFrames * embeddingDim]`.
    public var chunkEmbeddings: [Float]
    /// `chunk_pre_encoder_lengths_out`.
    public var embeddingLength: Int

    public init(speakerPreds: [Float], chunkEmbeddings: [Float], embeddingLength: Int) {
        self.speakerPreds = speakerPreds
        self.chunkEmbeddings = chunkEmbeddings
        self.embeddingLength = embeddingLength
    }
}
