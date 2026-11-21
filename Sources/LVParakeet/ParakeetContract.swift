import Foundation
import LVCore

/// The ASR adapter contract (`local-voice-coreml-v1`) read from the manifest component, plus the
/// fixed tensor geometry of the pinned Parakeet TDT 0.6B v2 Core ML export.
public struct ParakeetContract: Sendable, Equatable {
    // Fixed by the pinned export (verified against each bundle's metadata.json).
    public static let melBins = 128
    public static let encoderHidden = 1024
    public static let predictorHidden = 640
    public static let predictorLayers = 2
    public static let melHopSamples = 160
    public static let secondsPerFrame = 0.08

    public let componentId: String
    public let sampleRate: Int
    public let windowSamples: Int
    public let encoderFrames: Int
    public let frameSamples: Int
    public let blankId: Int
    public let textTokenCount: Int
    public let durationBins: [Int]
    public let maxSymbolsPerFrame: Int
    public let maxTokensPerWindow: Int

    /// Mel columns the preprocessor produces for a full `windowSamples` buffer (1,501).
    public var melFrames: Int { windowSamples / Self.melHopSamples + 1 }

    public var decoderConfig: TDTDecoderConfig {
        TDTDecoderConfig(blankId: blankId, textTokenCount: textTokenCount, durationBins: durationBins,
                         maxSymbolsPerFrame: maxSymbolsPerFrame, maxTokensPerWindow: maxTokensPerWindow)
    }

    public init(component: VerifiedComponent) throws {
        let id = component.component.id
        componentId = id
        sampleRate = try component.contractInt("sampleRate")
        windowSamples = try component.contractInt("windowSamples")
        encoderFrames = try component.contractInt("encoderFrames")
        frameSamples = try component.contractInt("frameSamples")
        blankId = try component.contractInt("blankId")
        textTokenCount = try component.contractInt("textTokenCount")
        maxSymbolsPerFrame = try component.contractInt("maxSymbolsPerFrame")
        maxTokensPerWindow = try component.contractInt("maxTokensPerWindow")
        guard let bins = component.component.contract["durationBins"]?.intArray, !bins.isEmpty else {
            throw ModelError.contractViolation(component: id, reason: "missing integer array contract key durationBins")
        }
        durationBins = bins

        func require(_ condition: Bool, _ reason: String) throws {
            if !condition { throw ModelError.contractViolation(component: id, reason: reason) }
        }
        try require(sampleRate == CanonicalAudio.sampleRateInt, "sampleRate must be 16000")
        try require(frameSamples > 0 && windowSamples > 0 && encoderFrames > 0, "window geometry must be positive")
        try require(windowSamples % Self.melHopSamples == 0, "windowSamples must be a multiple of the mel hop")
        try require(encoderFrames * frameSamples >= windowSamples, "encoderFrames do not cover windowSamples")
        try require(textTokenCount > 0 && blankId >= textTokenCount, "blankId must follow the text tokens")
        try require(bins.allSatisfy { $0 >= 0 }, "durationBins must be non-negative")
        try require(maxSymbolsPerFrame > 0 && maxTokensPerWindow > 0, "decode budgets must be positive")
    }
}
