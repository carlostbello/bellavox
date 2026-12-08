import Foundation

/// One decoded subword token. Times are seconds relative to the start of the `AudioSpan`
/// that was transcribed (post-excision for dictation).
public struct TimedToken: Sendable, Codable, Hashable {
    public let id: Int
    public let piece: String
    public let start: Double
    public let end: Double
    public let probability: Float
    public init(id: Int, piece: String, start: Double, end: Double, probability: Float) {
        self.id = id
        self.piece = piece
        self.start = start
        self.end = end
        self.probability = probability
    }
}

/// A word assembled from tokens. Times are TDT emission estimates (80 ms grid), not forced alignment.
public struct TimedWord: Sendable, Codable, Hashable {
    public var text: String
    public var start: Double
    public var end: Double
    public var confidence: Float
    public init(text: String, start: Double, end: Double, confidence: Float) {
        self.text = text
        self.start = start
        self.end = end
        self.confidence = confidence
    }
}

public struct ASROptions: Sendable, Equatable {
    /// Allow multi-window decoding for audio longer than one model window.
    public var allowLongForm: Bool
    /// RMS (linear) below which the whole span is treated as silence and not sent to the model.
    public var silenceRMSThreshold: Float
    /// Active vocabulary terms whose casing is protected at pause boundaries.
    public var seamTerms: [String]
    /// Ephemeral, screen-corroborated vocabulary for this decode only.
    public var screenTerms: [String]
    public init(allowLongForm: Bool = true, silenceRMSThreshold: Float = 0.003, seamTerms: [String] = [], screenTerms: [String] = []) {
        self.allowLongForm = allowLongForm
        self.silenceRMSThreshold = silenceRMSThreshold
        self.seamTerms = seamTerms
        self.screenTerms = screenTerms
    }
}

public struct ASRResult: Sendable, Equatable {
    public let text: String
    public let words: [TimedWord]
    public let tokens: [TimedToken]
    public let meanConfidence: Float
    /// True when the input was rejected as silence before or after decoding.
    public let rejectedAsSilence: Bool

    public init(text: String, words: [TimedWord], tokens: [TimedToken] = [], meanConfidence: Float, rejectedAsSilence: Bool = false) {
        self.text = text
        self.words = words
        self.tokens = tokens
        self.meanConfidence = meanConfidence
        self.rejectedAsSilence = rejectedAsSilence
    }

    public static let silence = ASRResult(text: "", words: [], tokens: [], meanConfidence: 0, rejectedAsSilence: true)
}

public struct DiarizationOptions: Sendable, Equatable {
    public var onsetThreshold: Float
    public var offsetThreshold: Float
    public var minGapSeconds: Double
    public var minTurnSeconds: Double
    public init(onsetThreshold: Float = 0.60, offsetThreshold: Float = 0.40, minGapSeconds: Double = 0.16, minTurnSeconds: Double = 0.16) {
        self.onsetThreshold = onsetThreshold
        self.offsetThreshold = offsetThreshold
        self.minGapSeconds = minGapSeconds
        self.minTurnSeconds = minTurnSeconds
    }
}

/// One active range for a model speaker slot, in seconds relative to the diarized span.
public struct SpeakerTurn: Sendable, Codable, Hashable {
    public let speaker: Int
    public let start: Double
    public let end: Double
    public let meanProbability: Float
    public init(speaker: Int, start: Double, end: Double, meanProbability: Float) {
        self.speaker = speaker
        self.start = start
        self.end = end
        self.meanProbability = meanProbability
    }
}

public struct DiarizationResult: Sendable, Equatable {
    public let turns: [SpeakerTurn]
    /// Per-frame independent speaker probabilities, `[frame][speaker]`.
    public let frameProbabilities: [[Float]]
    public let framePeriod: Double
    public let speakerCount: Int
    /// True when every model slot was used: more people may be present than can be separated.
    public let saturated: Bool

    public init(turns: [SpeakerTurn], frameProbabilities: [[Float]], framePeriod: Double, speakerCount: Int, saturated: Bool) {
        self.turns = turns
        self.frameProbabilities = frameProbabilities
        self.framePeriod = framePeriod
        self.speakerCount = speakerCount
        self.saturated = saturated
    }
}

public enum ModelKind: String, Sendable, Codable, Hashable, CaseIterable {
    case asr
    case diarizer
}

public struct ModelDescriptor: Sendable, Equatable, Codable {
    public let kind: ModelKind
    public let assetSetId: String
    public let componentId: String
    public let revision: String
    public init(kind: ModelKind, assetSetId: String, componentId: String, revision: String) {
        self.kind = kind
        self.assetSetId = assetSetId
        self.componentId = componentId
        self.revision = revision
    }
}
