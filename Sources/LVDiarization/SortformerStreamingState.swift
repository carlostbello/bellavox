import Foundation
import LVCore

/// Pure Swift Sortformer speaker-cache / FIFO state machine (no Core ML).
///
/// Behaviour follows Astra §"Sortformer preprocessing and state update" and the synchronous NeMo
/// `streaming_update` with *actual* lengths (Core ML packs `speaker_preds_out` as
/// `[cache(actual) | fifo(actual) | chunk(valid)]`, verified on the runner):
/// 1. Refresh FIFO predictions from the model output; take core chunk embeddings and predictions
///    `[lc, lc + core)` with `core = valid - lc - rc`.
/// 2. Append the core to the FIFO. If it overflows, pop
///    `min(fifo + core, max(updatePeriod, fifo + core - fifoLen))` oldest frames, fold popped frames with
///    summed activity `< silenceThreshold` into the running mean silence embedding, and append them to
///    the speaker cache. Before the first compression the cache predictions are refreshed from the
///    model output; afterwards the predictions retained by compression are kept.
/// 3. If the cache exceeds `spkcacheLen`, compress it (see `compress`).
///
/// All arrays are flat and row-major; embeddings `[frames * embeddingDim]`, predictions
/// `[frames * speakers]`.
public struct SortformerStreamingState: Sendable, Equatable {
    public let config: SortformerConfig
    public private(set) var speakerCache: [Float] = []
    public private(set) var speakerCachePreds: [Float] = []
    public private(set) var fifo: [Float] = []
    public private(set) var fifoPreds: [Float] = []
    public private(set) var meanSilenceEmbedding: [Float]
    public private(set) var silenceFrameCount: Int = 0
    public private(set) var isCacheCompressed = false
    public private(set) var compressionCount = 0
    /// Core frames committed so far (the global 80 ms frame index of the next committed frame).
    public private(set) var committedFrameCount = 0

    public init(config: SortformerConfig = .highV2) {
        self.config = config
        self.meanSilenceEmbedding = [Float](repeating: 0, count: config.embeddingDim)
    }

    public var speakerCacheCount: Int { speakerCache.count / config.embeddingDim }
    public var fifoCount: Int { fifo.count / config.embeddingDim }

    /// Cache embeddings zero-padded to `[spkcacheLen * embeddingDim]` for the `spkcache` input.
    public func paddedSpeakerCache() -> [Float] {
        Self.padded(speakerCache, to: config.spkcacheLen * config.embeddingDim)
    }

    /// FIFO embeddings zero-padded to `[fifoLen * embeddingDim]` for the `fifo` input.
    public func paddedFIFO() -> [Float] {
        Self.padded(fifo, to: config.fifoLen * config.embeddingDim)
    }

    /// Applies one model output for `plan` and returns the committed core probabilities `[core][speakers]`.
    public mutating func step(output: SortformerModelOutput, plan: SortformerChunkPlan) throws -> [[Float]] {
        try step(speakerPreds: output.speakerPreds, chunkEmbeddings: output.chunkEmbeddings,
                 validEmbeddingCount: output.embeddingLength, leftContext: plan.leftEmb, rightContext: plan.rightEmb)
    }

    /// Applies one model output. `speakerPreds` is `[predsFrames * speakers]`, `chunkEmbeddings` is
    /// `[chunkEmbFrames * embeddingDim]`, `validEmbeddingCount` is `chunk_pre_encoder_lengths_out`, and
    /// `leftContext`/`rightContext` are the embedding-frame contexts of this chunk.
    public mutating func step(speakerPreds: [Float], chunkEmbeddings: [Float], validEmbeddingCount: Int,
                              leftContext lc: Int, rightContext rc: Int) throws -> [[Float]] {
        let s = config.speakers
        let dim = config.embeddingDim
        guard speakerPreds.count == config.predsFrames * s else {
            throw InferenceError.invalidModelOutput("speaker_preds_out has \(speakerPreds.count) values, expected \(config.predsFrames * s)")
        }
        guard chunkEmbeddings.count == config.chunkEmbFrames * dim else {
            throw InferenceError.invalidModelOutput("chunk embeddings have \(chunkEmbeddings.count) values, expected \(config.chunkEmbFrames * dim)")
        }
        guard validEmbeddingCount >= 0, validEmbeddingCount <= config.chunkEmbFrames else {
            throw InferenceError.invalidModelOutput("chunk embedding length \(validEmbeddingCount) out of range")
        }
        guard lc >= 0, rc >= 0 else {
            throw InferenceError.invalidModelOutput("negative chunk context")
        }
        let core = validEmbeddingCount - lc - rc
        guard core >= 0, core <= config.chunkLen else {
            throw InferenceError.invalidModelOutput("core length \(core) out of range")
        }
        let cacheLen = speakerCacheCount
        let fifoLen = fifoCount
        guard cacheLen + fifoLen + validEmbeddingCount <= config.predsFrames else {
            throw InferenceError.invalidModelOutput("packed prediction length exceeds speaker_preds_out")
        }

        // Only the packed, valid region is meaningful; padding rows are ignored.
        let preds = try Self.validatedProbabilities(Array(speakerPreds[0..<((cacheLen + fifoLen + validEmbeddingCount) * s)]))
        let chunkStart = (cacheLen + fifoLen + lc) * s
        let chunkPreds = Array(preds[chunkStart..<(chunkStart + core * s)])
        let coreEmbeddings = Array(chunkEmbeddings[(lc * dim)..<((lc + core) * dim)])
        guard coreEmbeddings.allSatisfy({ $0.isFinite }) else {
            throw InferenceError.invalidModelOutput("non-finite chunk embedding")
        }
        let freshCachePreds = Array(preds[0..<(cacheLen * s)])

        // 1. Refresh FIFO predictions and append the core.
        fifoPreds = Array(preds[(cacheLen * s)..<((cacheLen + fifoLen) * s)])
        fifo += coreEmbeddings
        fifoPreds += chunkPreds

        // 2. Pop on overflow.
        let combined = fifoLen + core
        if combined > config.fifoLen {
            var pop = max(config.updatePeriod, combined - config.fifoLen)
            pop = min(pop, combined)
            let popEmbeddings = Array(fifo[0..<(pop * dim)])
            let popPreds = Array(fifoPreds[0..<(pop * s)])
            updateSilenceProfile(embeddings: popEmbeddings, preds: popPreds)
            fifo.removeFirst(pop * dim)
            fifoPreds.removeFirst(pop * s)

            speakerCache += popEmbeddings
            if isCacheCompressed {
                speakerCachePreds += popPreds
            } else {
                speakerCachePreds = freshCachePreds + popPreds
            }
            // 3. Compress on cache overflow.
            if speakerCacheCount > config.spkcacheLen {
                let result = Self.compress(embeddings: speakerCache, preds: speakerCachePreds,
                                           meanSilence: meanSilenceEmbedding, config: config)
                speakerCache = result.embeddings
                speakerCachePreds = result.preds
                isCacheCompressed = true
                compressionCount += 1
            }
        }

        committedFrameCount += core
        var rows: [[Float]] = []
        rows.reserveCapacity(core)
        for f in 0..<core {
            rows.append(Array(chunkPreds[(f * s)..<((f + 1) * s)]))
        }
        return rows
    }

    private mutating func updateSilenceProfile(embeddings: [Float], preds: [Float]) {
        let s = config.speakers
        let dim = config.embeddingDim
        let frames = preds.count / s
        var sum = [Float](repeating: 0, count: dim)
        var count = 0
        for f in 0..<frames {
            var activity: Float = 0
            for j in 0..<s { activity += preds[f * s + j] }
            if activity < config.silenceThreshold {
                count += 1
                for d in 0..<dim { sum[d] += embeddings[f * dim + d] }
            }
        }
        guard count > 0 else { return }
        let updated = silenceFrameCount + count
        for d in 0..<dim {
            let total = meanSilenceEmbedding[d] * Float(silenceFrameCount) + sum[d]
            meanSilenceEmbedding[d] = total / Float(updated)
        }
        silenceFrameCount = updated
    }

    // MARK: - Compression

    public struct CompressionResult: Sendable, Equatable {
        /// `[spkcacheLen * embeddingDim]`.
        public let embeddings: [Float]
        /// `[spkcacheLen * speakers]`.
        public let preds: [Float]
        /// Candidate frame kept in each slot; `nil` for silence/disabled slots (mean silence, zero activity).
        public let sourceFrames: [Int?]
    }

    /// Compresses `n > spkcacheLen` candidate frames to exactly `spkcacheLen`.
    ///
    /// For frame f and speaker s with probability p:
    /// `score = log(max(p, .25)) - log(max(1-p, .25)) + sum_j log(max(1-p_j, .25)) - log(0.5)`.
    /// Scores with `p <= 0.5` become -inf; if a speaker has at least `minPositiveScoresPerSpeaker`
    /// positive scores its non-positive speech scores become -inf. Frames at index `>= spkcacheLen`
    /// gain `scoresBoostLatest`. Each speaker's top `strongBoostPerSpeaker` scores gain `-2 log(0.5)`,
    /// then its top `weakBoostPerSpeaker` gain `-log(0.5)`. `silenceFramesPerSpeaker` rows of +inf are
    /// appended per speaker, scores are flattened speaker-major, the top `spkcacheLen` are taken, their
    /// flat indices sorted ascending (-inf picks last) and reduced modulo the padded frame count.
    ///
    /// Determinism: ties in every top-k are broken by the lower index (frame for per-speaker boosts,
    /// flat index for the final selection). torch.topk does not specify tie order; whether the
    /// reference resolves ties the same way is an open parity question for golden traces.
    public static func compress(embeddings: [Float], preds: [Float], meanSilence: [Float],
                                config: SortformerConfig) -> CompressionResult {
        let s = config.speakers
        let dim = config.embeddingDim
        let cap = config.spkcacheLen
        let sil = config.silenceFramesPerSpeaker
        let n = preds.count / s
        let threshold = config.predScoreThreshold
        let logHalfDouble: Double = log(0.5)
        let logHalf = Float(logHalfDouble)

        // Log-ratio scores, frame-major [f * s + j].
        var scores = [Float](repeating: 0, count: n * s)
        for f in 0..<n {
            var sumLogOneMinus: Float = 0
            for j in 0..<s {
                sumLogOneMinus += log(max(1 - preds[f * s + j], threshold))
            }
            for j in 0..<s {
                let p = preds[f * s + j]
                scores[f * s + j] = log(max(p, threshold)) - log(max(1 - p, threshold)) + sumLogOneMinus - logHalf
            }
        }

        // Disable non-speech, then non-positive speech for speakers with enough positive frames.
        let minPositive = config.minPositiveScoresPerSpeaker
        for f in 0..<n {
            for j in 0..<s where !(preds[f * s + j] > 0.5) {
                scores[f * s + j] = -.infinity
            }
        }
        for j in 0..<s {
            var positives = 0
            for f in 0..<n where scores[f * s + j] > 0 { positives += 1 }
            guard positives >= minPositive else { continue }
            for f in 0..<n where preds[f * s + j] > 0.5 && !(scores[f * s + j] > 0) {
                scores[f * s + j] = -.infinity
            }
        }

        // Boost frames beyond the previous cache capacity.
        if config.scoresBoostLatest > 0, n > cap {
            for f in cap..<n {
                for j in 0..<s { scores[f * s + j] += config.scoresBoostLatest }
            }
        }

        // Strong then weak per-speaker boosts (-inf stays -inf).
        let strongBoost = Float(-2 * logHalfDouble)
        let weakBoost = Float(-logHalfDouble)
        boostTopK(&scores, frames: n, speakers: s, k: config.strongBoostPerSpeaker, amount: strongBoost)
        boostTopK(&scores, frames: n, speakers: s, k: config.weakBoostPerSpeaker, amount: weakBoost)

        // Flatten speaker-major with `sil` +inf rows appended per speaker.
        let padded = n + sil
        var flat = [Float](repeating: 0, count: s * padded)
        for j in 0..<s {
            for f in 0..<padded {
                flat[j * padded + f] = f < n ? scores[f * s + j] : .infinity
            }
        }
        let take = min(cap, flat.count)
        let top = topIndices(flat, count: take)
        let disabledMarker = Int.max
        var selected = top.map { flat[$0] == -.infinity ? disabledMarker : $0 }
        selected.sort()

        var outEmbeddings = [Float](repeating: 0, count: cap * dim)
        var outPreds = [Float](repeating: 0, count: cap * s)
        var sources = [Int?](repeating: nil, count: cap)
        for slot in 0..<cap {
            var frame: Int? = nil
            if slot < selected.count, selected[slot] != disabledMarker {
                let f = selected[slot] % padded
                if f < n { frame = f }
            }
            if let f = frame {
                for d in 0..<dim { outEmbeddings[slot * dim + d] = embeddings[f * dim + d] }
                for j in 0..<s { outPreds[slot * s + j] = preds[f * s + j] }
                sources[slot] = f
            } else {
                for d in 0..<dim { outEmbeddings[slot * dim + d] = d < meanSilence.count ? meanSilence[d] : 0 }
            }
        }
        return CompressionResult(embeddings: outEmbeddings, preds: outPreds, sourceFrames: sources)
    }

    /// Adds `amount` to each speaker's `k` highest frame scores (ties: lower frame first).
    static func boostTopK(_ scores: inout [Float], frames n: Int, speakers s: Int, k: Int, amount: Float) {
        let count = min(k, n)
        guard count > 0 else { return }
        for j in 0..<s {
            var column = [Float](repeating: 0, count: n)
            for f in 0..<n { column[f] = scores[f * s + j] }
            for f in topIndices(column, count: count) {
                scores[f * s + j] += amount
            }
        }
    }

    /// Indices of the `count` largest values, ordered by value descending then index ascending.
    static func topIndices(_ values: [Float], count: Int) -> [Int] {
        let order = values.indices.sorted { a, b in
            if values[a] != values[b] { return values[a] > values[b] }
            return a < b
        }
        return Array(order.prefix(max(0, count)))
    }

    // MARK: - Helpers

    static func padded(_ values: [Float], to count: Int) -> [Float] {
        if values.count >= count { return Array(values.prefix(count)) }
        return values + [Float](repeating: 0, count: count - values.count)
    }

    /// Rejects NaN/inf and values clearly outside [0, 1]; clamps tiny excursions.
    static func validatedProbabilities(_ values: [Float]) throws -> [Float] {
        let tolerance: Float = 1e-3
        var out = values
        for i in out.indices {
            let v = out[i]
            guard v.isFinite, v >= -tolerance, v <= 1 + tolerance else {
                throw InferenceError.invalidModelOutput("speaker probability out of range")
            }
            out[i] = min(max(v, 0), 1)
        }
        return out
    }
}
