import Accelerate
import Foundation

// Signal-level echo / speaker-bleed classifier (ported from Hex's meeting echo logic).
//
// When a meeting is recorded without headphones, the microphone picks up the far end from the
// speakers. Both tracks are then transcribed and the far end appears twice: once on the system
// track and once, slightly delayed and attenuated, on the microphone track. This classifier
// decides, from frame energies alone, whether a microphone segment is explained by the system
// track (pure bleed) or carries energy the system track cannot explain (local speech, including
// double-talk while the far end is speaking).
//
// Model, per 20 ms frame `t` (all levels in dBFS, floor -100 dB):
//   predicted_bleed[t] = reverb(sys)[t - lag] + gain
//   reverb(sys)[t]     = max over k in 0...tailFrames of sys[t - k] - k * decayDBPerFrame
// A microphone frame is *local* when it exceeds the predicted bleed by `localMarginDB` AND the
// microphone noise floor by `noiseMarginDB`. A segment with at least `minLocalFrames` local
// frames is `.localSpeech`; otherwise it is `.bleed`. Anything the model cannot vouch for
// (no system activity nearby, too few active frames, weak coupling) is `.localSpeech`: the
// classifier only ever suppresses what it can positively explain as bleed.
//
// Pure and deterministic; no content is logged.

/// One run of canonical samples placed on the shared meeting timeline.
public struct EchoAudioChunk: Sendable, Equatable {
    /// Seconds from the shared timeline origin to the first sample.
    public let start: Double
    public let samples: [Float]
    public init(start: Double, samples: [Float]) {
        self.start = start
        self.samples = samples
    }
}

/// Per-frame energies (dBFS) of one track on the shared timeline. Frame `i` covers
/// `[i * frameSeconds, (i + 1) * frameSeconds)`; frames with no samples sit at the floor.
public struct EchoFrameEnergies: Sendable, Equatable {
    public let frameSeconds: Double
    public let floorDB: Float
    public private(set) var decibels: [Float]

    public init(decibels: [Float], frameSeconds: Double = EchoBleedClassifier.Parameters.default.frameSeconds, floorDB: Float = EchoBleedClassifier.Parameters.default.floorDB) {
        self.frameSeconds = frameSeconds
        self.floorDB = floorDB
        self.decibels = decibels.map { $0.isFinite ? max(floorDB, $0) : floorDB }
    }

    public var count: Int { decibels.count }

    /// Frame energies for one contiguous track that starts at timeline time 0.
    public static func compute(samples: [Float], sampleRate: Double = 16_000, parameters: EchoBleedClassifier.Parameters = .default) -> EchoFrameEnergies {
        compute(chunks: [EchoAudioChunk(start: 0, samples: samples)], sampleRate: sampleRate, parameters: parameters)
    }

    /// Frame energies for timestamped chunks. Chunks are laid out in start order; a chunk that
    /// starts within `reanchorToleranceSeconds` of where the previous one ended continues it
    /// contiguously (absorbs timestamp jitter), otherwise it is re-anchored at its own start.
    /// Overlapping samples accumulate into the same frames (energy is averaged per frame).
    public static func compute(chunks: [EchoAudioChunk], sampleRate: Double = 16_000, parameters: EchoBleedClassifier.Parameters = .default) -> EchoFrameEnergies {
        guard sampleRate.isFinite, sampleRate > 0 else {
            return EchoFrameEnergies(decibels: [], frameSeconds: parameters.frameSeconds, floorDB: parameters.floorDB)
        }
        let frameSamples = max(1, Int((parameters.frameSeconds * sampleRate).rounded()))
        let ordered = chunks.filter { !$0.samples.isEmpty && $0.start.isFinite }.sorted { $0.start < $1.start }

        // Place every chunk (in samples), re-anchoring on discontinuities.
        var placements: [(position: Int, chunk: EchoAudioChunk)] = []
        placements.reserveCapacity(ordered.count)
        var expectedNext: Int?
        let tolerance = parameters.reanchorToleranceSeconds * sampleRate
        for chunk in ordered {
            let anchored = Int((chunk.start * sampleRate).rounded())
            var position = anchored
            if let expected = expectedNext, abs(Double(anchored - expected)) <= tolerance {
                position = expected
            }
            position = max(0, position)
            placements.append((position, chunk))
            expectedNext = position + chunk.samples.count
        }
        let totalSamples = placements.map { $0.position + $0.chunk.samples.count }.max() ?? 0
        let frameCount = (totalSamples + frameSamples - 1) / frameSamples
        var sumSquares = [Double](repeating: 0, count: frameCount)
        var counts = [Int](repeating: 0, count: frameCount)

        for (position, chunk) in placements {
            chunk.samples.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    let global = position + offset
                    let frame = global / frameSamples
                    let frameEnd = (frame + 1) * frameSamples
                    let n = min(buffer.count - offset, frameEnd - global)
                    var energy: Float = 0
                    vDSP_svesq(base + offset, 1, &energy, vDSP_Length(n))
                    if energy.isFinite { sumSquares[frame] += Double(energy) }
                    counts[frame] += n
                    offset += n
                }
            }
        }

        var decibels = [Float](repeating: parameters.floorDB, count: frameCount)
        for i in 0..<frameCount where counts[i] > 0 {
            decibels[i] = decibelsFromMeanSquare(sumSquares[i] / Double(counts[i]), floor: parameters.floorDB)
        }
        return EchoFrameEnergies(decibels: decibels, frameSeconds: parameters.frameSeconds, floorDB: parameters.floorDB)
    }

    static func decibelsFromMeanSquare(_ meanSquare: Double, floor: Float) -> Float {
        guard meanSquare.isFinite, meanSquare > 0 else { return floor }
        return max(floor, Float(10 * log10(meanSquare)))
    }

    /// Level at frame `index`, or the floor outside the track.
    @inline(__always) public subscript(safe index: Int) -> Float {
        index >= 0 && index < decibels.count ? decibels[index] : floorDB
    }

    /// Extends the track with floor frames up to `count`.
    mutating func pad(to count: Int) {
        if decibels.count < count { decibels += [Float](repeating: floorDB, count: count - decibels.count) }
    }
}

public enum EchoBleedLabel: String, Sendable, Codable, Equatable {
    /// The segment is explained by the system track (speaker bleed / acoustic echo).
    case bleed
    /// The segment carries energy the system track cannot explain (keep it).
    case localSpeech
}

public enum EchoSpeechEvidence: Sendable, Equatable {
    case bleed
    case local
    case uncertain
}

public struct EchoBleedDecision: Sendable, Equatable {
    public enum Reason: String, Sendable, Codable, Equatable {
        /// Fewer than `minActiveSystemFrames` active system frames near the segment.
        case noSystemActivity
        /// Lag search found too little coupling between the tracks to trust a bleed model.
        case lowCoupling
        /// Enough frames exceed the predicted bleed and the noise floor.
        case localEnergy
        /// No microphone frame rises above the noise floor (nothing to keep).
        case belowNoiseFloor
        /// Every active frame is explained by the bleed model.
        case explainedBySystem
        /// The segment lies outside both tracks.
        case outOfRange
    }

    public let label: EchoBleedLabel
    public let reason: Reason
    /// Acoustic lag used (microphone frames behind the system track).
    public let lagFrames: Int
    /// Peak correlation of the lag search (0...1).
    public let coupling: Float
    /// Estimated bleed gain in dB (microphone minus system on active system frames).
    public let bleedGainDB: Float
    public let noiseFloorDB: Float
    /// Frames in the segment above `noiseFloor + noiseMarginDB`.
    public let activeFrames: Int
    /// Active frames that also exceed the predicted bleed by `localMarginDB`.
    public let localFrames: Int

    public var isBleed: Bool { label == .bleed }

    /// Group-level evidence. Individual sentences still benefit from the stricter local veto.
    public var speechEvidence: EchoSpeechEvidence {
        switch reason {
        case .noSystemActivity: return activeFrames > 0 ? .local : .uncertain
        case .outOfRange, .lowCoupling, .belowNoiseFloor: return .uncertain
        case .localEnergy, .explainedBySystem:
            guard activeFrames > 0 else { return .uncertain }
            let share = Double(localFrames) / Double(activeFrames)
            if share >= 0.5 || hasLocalBurst { return .local }
            return share <= 0.2 ? .bleed : .uncertain
        }
    }

    public let hasLocalBurst: Bool
}

/// A microphone segment to classify, in seconds on the shared timeline.
public struct EchoSegment: Sendable, Equatable, Hashable {
    public let start: Double
    public let end: Double
    public init(start: Double, end: Double) {
        self.start = start
        self.end = max(start, end)
    }
}

/// Signal rules from Hex src/meeting/echo.rs.
public enum EchoBleedClassifier {
    public struct Parameters: Sendable, Equatable {
        public var frameSeconds: Double = 0.020
        public var floorDB: Float = -100
        /// Chunks closer than this to their expected continuation are laid out contiguously.
        public var reanchorToleranceSeconds: Double = 0.040
        /// Lag search range in frames; positive means the microphone lags the system track.
        public var minLagFrames: Int = -60
        public var maxLagFrames: Int = 60
        /// Lag/coupling estimation window (60 s) and the spacing of window centres.
        public var blockFrames: Int = 3_000
        public var blockCenterSpacingFrames: Int = 500
        /// A system frame above this level counts as active (far end is playing).
        public var activeSystemDB: Float = -55
        public var minActiveSystemFrames: Int = 25
        /// Minimum standard deviation (dB) of the active system frames for a lag estimate: a
        /// steady tone or noise has no envelope to align, so coupling would be meaningless.
        public var minSystemSpreadDB: Float = 1.0
        /// Local context around each segment for noise floor and bleed gain (±5 s).
        public var contextSeconds: Double = 5
        /// Percentile of `mic_dB - sys_dB` on active system frames used as the bleed gain.
        public var bleedGainPercentile: Double = 0.35
        public var minGainFrames: Int = 10
        /// Percentile of microphone frames used as the noise floor.
        public var noiseFloorPercentile: Double = 0.10
        public var maxNoiseFloorDB: Float = -50
        /// Reverberation model: tail length in frames and decay per frame.
        public var reverbTailFrames: Int = 8
        public var reverbDecayDBPerFrame: Float = 1.5
        /// A frame is local when it beats the predicted bleed by this margin...
        public var localMarginDB: Float = 9.0
        /// ...and the microphone noise floor by this margin.
        public var noiseMarginDB: Float = 6.0
        /// Local frames needed for a segment to be `.localSpeech` (5 frames = 100 ms).
        public var minLocalFrames: Int = 5
        /// Below this lag-search correlation the bleed model is not trusted.
        public var minCoupling: Float = 0.2
        public var suppressPostMuteCopies = false
        /// Opt-in grouped transcript reconciliation. The legacy binary classifier is unchanged.
        public var reconcileTranscriptEcho = false
        public var reduceReference = false

        public init() {}

        public static let `default` = Parameters()
    }

    /// Lag and coupling for one estimation window.
    public struct LagEstimate: Sendable, Equatable {
        public let lagFrames: Int
        public let coupling: Float
        /// Active system frames that took part at the chosen lag.
        public let activeFrames: Int
        public init(lagFrames: Int, coupling: Float, activeFrames: Int) {
            self.lagFrames = lagFrames
            self.coupling = coupling
            self.activeFrames = activeFrames
        }
        public static let unknown = LagEstimate(lagFrames: 0, coupling: 0, activeFrames: 0)
    }

    /// Convenience: classifies microphone segments of two contiguous tracks that share t = 0.
    public static func classify(microphone: [Float], system: [Float], segments: [EchoSegment], sampleRate: Double = 16_000, parameters: Parameters = .default) -> [EchoBleedDecision] {
        let analysis = EchoBleedAnalysis(
            microphone: .compute(samples: microphone, sampleRate: sampleRate, parameters: parameters),
            system: .compute(samples: system, sampleRate: sampleRate, parameters: parameters),
            parameters: parameters
        )
        return segments.map { analysis.classify($0) }
    }

    /// Best lag in `parameters.minLagFrames...maxLagFrames` maximising the Pearson correlation of
    /// `mic[t]` against `sys[t - lag]` over frames `window` where `sys[t - lag]` is active.
    /// Ties prefer the smaller |lag|. Returns `.unknown` with fewer than
    /// `minActiveSystemFrames` active frames or a system envelope flatter than
    /// `minSystemSpreadDB`.
    public static func estimateLag(microphone mic: [Float], system sys: [Float], window: Range<Int>, parameters: Parameters = .default) -> LagEstimate {
        let n = min(mic.count, sys.count)
        let lower = max(0, window.lowerBound)
        let upper = min(n, window.upperBound)
        guard upper > lower else { return .unknown }
        var best = LagEstimate.unknown
        var bestScore = -Float.infinity
        let lags = Array(parameters.minLagFrames...max(parameters.minLagFrames, parameters.maxLagFrames))
            .sorted { abs($0) != abs($1) ? abs($0) < abs($1) : $0 > $1 }
        for lag in lags {
            var count = 0
            var sx: Double = 0, sy: Double = 0, sxx: Double = 0, syy: Double = 0, sxy: Double = 0
            for t in lower..<upper {
                let s = t - lag
                guard s >= 0, s < n else { continue }
                let x = sys[s]
                guard x > parameters.activeSystemDB else { continue }
                let y = mic[t]
                count += 1
                let dx = Double(x), dy = Double(y)
                sx += dx; sy += dy; sxx += dx * dx; syy += dy * dy; sxy += dx * dy
            }
            guard count >= parameters.minActiveSystemFrames else { continue }
            let c = Double(count)
            let cov = sxy - sx * sy / c
            let vx = sxx - sx * sx / c
            let vy = syy - sy * sy / c
            guard vx > 1e-9, vy > 1e-9, Float((vx / c).squareRoot()) >= parameters.minSystemSpreadDB else { continue }
            let r = Float(cov / (vx * vy).squareRoot())
            if r > bestScore + 1e-6 {
                bestScore = r
                best = LagEstimate(lagFrames: lag, coupling: max(0, min(1, r)), activeFrames: count)
            }
        }
        return best
    }

    /// Reverberant system envelope with a decayed tail and one frame of lookahead.
    public static func reverberantEnvelope(_ sys: [Float], tailFrames: Int, decayDBPerFrame: Float, floor: Float) -> [Float] {
        guard !sys.isEmpty else { return [] }
        let tail = max(0, tailFrames)
        var out = sys
        for t in 0..<sys.count {
            var value = sys[t]
            var k = 1
            while k <= tail, t - k >= 0 {
                value = max(value, sys[t - k] - Float(k) * decayDBPerFrame)
                k += 1
            }
            let next = t + 1 < sys.count ? sys[t + 1] - decayDBPerFrame : floor
            out[t] = max(floor, value, next)
        }
        return out
    }

    /// Percentile (0...1) by nearest rank on a copy. Returns nil for an empty input.
    public static func percentile(_ values: [Float], _ p: Double) -> Float? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let clamped = min(max(p, 0), 1)
        let index = Int((clamped * Double(sorted.count - 1)).rounded())
        return sorted[index]
    }
}

/// Precomputed analysis of a microphone/system track pair. Build once per meeting (cheap to keep:
/// one Float per 20 ms per track), then classify any number of microphone segments.
public struct EchoBleedAnalysis: Sendable {
    public let parameters: EchoBleedClassifier.Parameters
    public let microphone: EchoFrameEnergies
    public let system: EchoFrameEnergies
    /// Reverberant system envelope (`EchoBleedClassifier.reverberantEnvelope`).
    public let systemEnvelope: [Float]
    /// One estimate per window centre (`index * blockCenterSpacingFrames`).
    public let lagEstimates: [EchoBleedClassifier.LagEstimate]

    public init(microphone: EchoFrameEnergies, system: EchoFrameEnergies, parameters: EchoBleedClassifier.Parameters = .default) {
        var mic = microphone
        var sys = system
        let count = max(mic.count, sys.count)
        mic.pad(to: count)
        sys.pad(to: count)
        self.parameters = parameters
        self.microphone = mic
        self.system = sys
        self.systemEnvelope = EchoBleedClassifier.reverberantEnvelope(
            sys.decibels, tailFrames: parameters.reverbTailFrames,
            decayDBPerFrame: parameters.reverbDecayDBPerFrame, floor: parameters.floorDB
        )
        let spacing = max(1, parameters.blockCenterSpacingFrames)
        let half = max(1, parameters.blockFrames / 2)
        var estimates: [EchoBleedClassifier.LagEstimate] = []
        if count > 0 {
            var center = 0
            while center < count + spacing - 1 {
                estimates.append(EchoBleedClassifier.estimateLag(
                    microphone: mic.decibels, system: sys.decibels,
                    window: (center - half)..<(center + half), parameters: parameters
                ))
                center += spacing
            }
        }
        self.lagEstimates = estimates
    }

    /// The estimate whose window centre is nearest to `frame`.
    public func lagEstimate(near frame: Int) -> EchoBleedClassifier.LagEstimate {
        guard !lagEstimates.isEmpty else { return .unknown }
        let spacing = max(1, parameters.blockCenterSpacingFrames)
        let index = Int((Double(max(0, frame)) / Double(spacing)).rounded())
        return lagEstimates[min(index, lagEstimates.count - 1)]
    }

    public func classify(start: Double, end: Double) -> EchoBleedDecision {
        classify(EchoSegment(start: start, end: end))
    }

    public func copyLagAfterSilence(start: Double, end: Double) -> Double? {
        let step = microphone.frameSeconds
        guard step.isFinite, step > 0, start >= 0, end > start, end <= Double(microphone.count) * step,
              parameters.contextSeconds.isFinite, parameters.contextSeconds > 0 else { return nil }
        let first = Int((start / step).rounded(.down))
        let last = min(microphone.count, Int((end / step).rounded(.up)))
        let history = first - Int(min(Double(first), parameters.contextSeconds / step))..<first
        let missing = history.count {
            microphone.decibels[$0] == parameters.floorDB && system.decibels[$0] > parameters.activeSystemDB
        }
        guard Double(missing) * step >= 1 else { return nil }
        let samples = microphone.decibels[first..<last]
        guard let begin = samples.firstIndex(where: { $0 > parameters.floorDB }),
              let finish = samples.lastIndex(where: { $0 > parameters.floorDB }) else { return nil }
        let span = begin..<(finish + 1)
        let lag = EchoBleedClassifier.estimateLag(microphone: microphone.decibels, system: system.decibels,
                                                 window: span, parameters: parameters)
        guard lag.coupling >= 0.98, Double(lag.activeFrames) * step >= 1 else { return nil }
        let differences = span.compactMap { frame -> Float? in
            let reference = system[safe: frame - lag.lagFrames]
            return reference > parameters.activeSystemDB ? microphone.decibels[frame] - reference : nil
        }
        guard let gain = EchoBleedClassifier.percentile(differences, 0.5), gain <= -6 else { return nil }
        for frame in span where microphone.decibels[frame] > parameters.maxNoiseFloorDB {
            let index = frame - lag.lagFrames
            guard systemEnvelope.indices.contains(index), microphone.decibels[frame] <= systemEnvelope[index] + gain + 6 else { return nil }
        }
        return Double(lag.lagFrames) * step
    }

    public func classify(_ segment: EchoSegment) -> EchoBleedDecision {
        let p = parameters
        let frameSeconds = microphone.frameSeconds
        let count = microphone.count
        let maxSeconds = Double(count) * frameSeconds
        guard segment.start.isFinite, segment.end.isFinite, frameSeconds > 0,
              segment.end > 0, segment.start < maxSeconds
        else {
            return decision(.localSpeech, .outOfRange, lag: .unknown, gain: p.floorDB, floor: p.floorDB, active: 0, local: 0)
        }
        let first = max(0, Int((max(0, segment.start) / frameSeconds).rounded(.down)))
        let last = min(count, Int((min(maxSeconds, segment.end) / frameSeconds).rounded(.up)))
        guard last > first else {
            return decision(.localSpeech, .outOfRange, lag: .unknown, gain: p.floorDB, floor: p.floorDB, active: 0, local: 0)
        }
        let contextFrames = Int((p.contextSeconds / frameSeconds).rounded())
        let ctxLower = max(0, first - contextFrames)
        let ctxUpper = min(count, last + contextFrames)

        let mic = microphone.decibels
        let sys = system.decibels
        // Lag: prefer the block estimate; fall back to a local search when the block is unknown.
        var lag = lagEstimate(near: (first + last) / 2)
        if lag.activeFrames == 0 {
            lag = EchoBleedClassifier.estimateLag(microphone: mic, system: sys, window: ctxLower..<ctxUpper, parameters: p)
        }

        // Hex #3448 caps the floor so a persistently loud mic cannot mask local speech.
        let noiseFloor = min(EchoBleedClassifier.percentile(Array(mic[ctxLower..<ctxUpper]), p.noiseFloorPercentile) ?? p.floorDB,
                             p.maxNoiseFloorDB)
        let activeThreshold = noiseFloor + p.noiseMarginDB
        let activeFrames = (first..<last).count { mic[$0] >= activeThreshold }
        func remote(_ frame: Int) -> Float {
            let source = frame - lag.lagFrames
            return source >= 0 && source < count ? systemEnvelope[source] : p.floorDB
        }

        func spanGain(_ span: Range<Int>, minFrames: Int) -> Float? {
            let loud = span.map { system[safe: $0 - lag.lagFrames] }.filter { $0 > p.activeSystemDB }
            guard loud.count >= minFrames, let median = EchoBleedClassifier.percentile(loud, 0.5) else { return nil }
            let differences = span.filter { system[safe: $0 - lag.lagFrames] >= median }.map { mic[$0] - remote($0) }
            return EchoBleedClassifier.percentile(differences, p.bleedGainPercentile)
        }

        // Use the quieter reference gain of the two sides. Prefer the sides to the sentence
        // itself, so double-talk in that sentence does not inflate its own bleed estimate.
        let gains = [spanGain(ctxLower..<first, minFrames: p.minGainFrames),
                     spanGain(last..<ctxUpper, minFrames: p.minGainFrames)].compactMap { $0 }
        guard let gain = gains.min() ?? spanGain(ctxLower..<ctxUpper, minFrames: 1) else {
            return decision(.localSpeech, .noSystemActivity, lag: lag, gain: p.floorDB, floor: noiseFloor, active: activeFrames, local: activeFrames)
        }
        guard lag.coupling >= p.minCoupling else {
            return decision(.localSpeech, .lowCoupling, lag: lag, gain: gain, floor: noiseFloor, active: activeFrames, local: activeFrames)
        }

        var localFrames = 0
        var recentLocal: [Int] = []
        var hasLocalBurst = false
        let burstWindow = max(1, Int((1 / frameSeconds).rounded()))
        let burstMinimum = max(1, Int((0.5 / frameSeconds).rounded()))
        for t in first..<last where mic[t] >= activeThreshold {
            guard mic[t] > max(noiseFloor, remote(t) + gain) + p.localMarginDB else { continue }
            localFrames += 1
            if !hasLocalBurst {
                recentLocal.removeAll { $0 <= t - burstWindow }
                recentLocal.append(t)
                hasLocalBurst = recentLocal.count >= burstMinimum
            }
        }

        if localFrames >= p.minLocalFrames {
            return decision(.localSpeech, .localEnergy, lag: lag, gain: gain, floor: noiseFloor, active: activeFrames, local: localFrames, burst: hasLocalBurst)
        }
        let reason: EchoBleedDecision.Reason = activeFrames == 0 ? .belowNoiseFloor : .explainedBySystem
        return decision(.bleed, reason, lag: lag, gain: gain, floor: noiseFloor, active: activeFrames, local: localFrames, burst: hasLocalBurst)
    }

    private func decision(_ label: EchoBleedLabel, _ reason: EchoBleedDecision.Reason, lag: EchoBleedClassifier.LagEstimate, gain: Float, floor: Float, active: Int, local: Int, burst: Bool = false) -> EchoBleedDecision {
        EchoBleedDecision(label: label, reason: reason, lagFrames: lag.lagFrames, coupling: lag.coupling, bleedGainDB: gain, noiseFloorDB: floor, activeFrames: active, localFrames: local, hasLocalBurst: burst)
    }
}

extension EchoBleedAnalysis {
    /// Confirm the block lag within the sentence itself. Loud playback can exceed the
    /// normal gain ceiling, but it should still follow the system dynamics. Require
    /// a stable ratio and veto an independent burst anywhere in the interval.
    public func tracksPlayback(start: Double, end: Double, lag: Int, fragment: Bool) -> Bool {
        let step = microphone.frameSeconds
        guard step > 0, step.isFinite, start >= 0, end > start,
              end <= Double(microphone.count) * step, lag >= -system.count, lag <= system.count else { return false }
        let span = Int((start / step).rounded(.down))..<min(microphone.count, Int((end / step).rounded(.up)))
        var gains: [Float] = []
        var x = 0.0, y = 0.0, xx = 0.0, xy = 0.0, yy = 0.0
        for frame in span {
            let source = frame - lag
            guard system.decibels.indices.contains(source) else { return false }
            let level = system.decibels[source]
            guard level > parameters.activeSystemDB else { continue }
            let a = Double(level), b = Double(microphone.decibels[frame])
            gains.append(microphone.decibels[frame] - level)
            x += a
            y += b
            xx += a * a
            xy += a * b
            yy += b * b
        }
        let n = Double(gains.count)
        guard n * step >= (fragment ? 0.16 : 0.6) else { return false }
        let vx = xx - x * x / n, vy = yy - y * y / n
        guard vx >= n, vy >= n, xy - x * y / n >= 0.93 * (vx * vy).squareRoot(),
              let gain = EchoBleedClassifier.percentile(gains, 0.5), gain <= -1,
              gains.count(where: { abs($0 - gain) <= 3 }) * 10 >= gains.count * 9 else { return false }
        for frame in span where microphone.decibels[frame] > parameters.maxNoiseFloorDB {
            if microphone.decibels[frame] > systemEnvelope[frame - lag] + gain + 6 { return false }
        }
        return true
    }
}
