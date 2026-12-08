import Foundation
import LVCore

/// The three model operations the TDT greedy loop needs. The Core ML session implements it for
/// real; tests implement it with scripted outputs. Implementations are used from one thread.
public protocol TDTStepModel: AnyObject {
    /// Joint decision for encoder frame `frame` against the committed predictor output.
    func joint(frame: Int) throws -> (token: Int, prob: Float, durationBin: Int)
    /// Runs the predictor once on `token` from the committed state and commits the new state.
    func advancePredictor(token: Int) throws
    /// Zero LSTM state, run the predictor on blank (the start symbol) and commit.
    func resetPredictor() throws
}

/// Decode-loop parameters, from the manifest contract.
public struct TDTDecoderConfig: Sendable, Equatable {
    public var blankId: Int
    public var textTokenCount: Int
    public var durationBins: [Int]
    public var maxSymbolsPerFrame: Int
    public var maxTokensPerWindow: Int

    public init(blankId: Int = 1024, textTokenCount: Int = 1024, durationBins: [Int] = [0, 1, 2, 3, 4], maxSymbolsPerFrame: Int = 10, maxTokensPerWindow: Int = 2048) {
        self.blankId = blankId
        self.textTokenCount = textTokenCount
        self.durationBins = durationBins
        self.maxSymbolsPerFrame = maxSymbolsPerFrame
        self.maxTokensPerWindow = maxTokensPerWindow
    }
}

/// One non-blank emission. `frame` is the encoder frame (80 ms) relative to the window start.
public struct TDTEmission: Sendable, Equatable {
    public let token: Int
    public let frame: Int
    public let durationFrames: Int
    public let probability: Float
    public init(token: Int, frame: Int, durationFrames: Int, probability: Float) {
        self.token = token
        self.frame = frame
        self.durationFrames = durationFrames
        self.probability = probability
    }
}

/// Plain TDT greedy decoding (Astra §Parakeet pipeline), without reference-implementation
/// heuristics:
/// - blank: advance `max(1, d)` frames, predictor state untouched;
/// - non-blank: emit at frame `t`, run the predictor once, advance `d` (0 allows another symbol
///   on the same frame); the emission happens before checking whether `t + d` leaves the window;
/// - frame guard (transcribe.cpp decoder.cpp): advance after a run of zero-duration symbols;
/// - total joint-iteration budget → `InferenceError.decodeLimitExceeded(window:)`;
/// - invalid token id, duration bin or probability → `InferenceError.invalidModelOutput`;
/// - cancellation polled before every joint and predictor call → `InferenceError.cancelled`.
public struct TDTGreedyDecoder: Sendable {
    /// Allowed excursion of a probability outside [0, 1] before it is treated as invalid.
    public static let probabilityTolerance: Float = 1e-3

    public let config: TDTDecoderConfig

    public init(config: TDTDecoderConfig = TDTDecoderConfig()) {
        self.config = config
    }

    public func decode<Model: TDTStepModel>(_ model: Model, validFrames: Int, window: Int, isCancelled: () -> Bool) throws -> [TDTEmission] {
        var emissions: [TDTEmission] = []
        guard validFrames > 0 else { return emissions }
        if isCancelled() { throw InferenceError.cancelled }
        try model.resetPredictor()

        var t = 0
        var emittedAtFrame = 0
        var iterations = 0
        while t < validFrames {
            if isCancelled() { throw InferenceError.cancelled }
            guard iterations < config.maxTokensPerWindow else {
                throw InferenceError.decodeLimitExceeded(window: window)
            }
            iterations += 1
            let decision = try model.joint(frame: t)
            let token = decision.token
            guard token == config.blankId || (token >= 0 && token < config.textTokenCount) else {
                throw InferenceError.invalidModelOutput("joint token id out of range")
            }
            guard config.durationBins.indices.contains(decision.durationBin) else {
                throw InferenceError.invalidModelOutput("joint duration bin out of range")
            }
            let probability = try Self.validated(decision.prob)
            let duration = config.durationBins[decision.durationBin]

            if token == config.blankId {
                t += max(1, duration)
                emittedAtFrame = 0
                continue
            }

            emissions.append(TDTEmission(token: token, frame: t, durationFrames: duration, probability: probability))
            if isCancelled() { throw InferenceError.cancelled }
            try model.advancePredictor(token: token)
            emittedAtFrame += 1
            t += duration
            if duration == 0, emittedAtFrame >= config.maxSymbolsPerFrame { t += 1 }
            if duration > 0 || emittedAtFrame >= config.maxSymbolsPerFrame { emittedAtFrame = 0 }
        }
        return emissions
    }

    static func validated(_ probability: Float) throws -> Float {
        guard probability.isFinite,
              probability >= -probabilityTolerance,
              probability <= 1 + probabilityTolerance
        else {
            throw InferenceError.invalidModelOutput("joint probability not in [0, 1]")
        }
        return min(1, max(0, probability))
    }
}
