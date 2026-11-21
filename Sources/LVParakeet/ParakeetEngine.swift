import CoreML
import Foundation
import LVCore
import LVDSP
import os

/// Parakeet TDT 0.6B v2 over the pinned Core ML export: Preprocessor → Encoder per window, Swift
/// TDT greedy decode over Decoder + JointDecision, vocabulary detokenization, window seam merge.
///
/// Not `Sendable`: created by an `EngineFactory` and used only on the scheduler's thread.
public final class ParakeetEngine: ASREngine {
    public static let vocabularyFile = "parakeet_vocab.json"

    public let descriptor: ModelDescriptor
    public let component: VerifiedComponent
    public private(set) var isLoaded = false

    private var session: ParakeetSession?
    private var vocabulary: ParakeetVocabulary?

    public init(component: VerifiedComponent) {
        self.component = component
        descriptor = component.descriptor
    }

    // MARK: - Loading

    public func load() throws {
        if isLoaded { return }
        let contract = try ParakeetContract(component: component)
        let id = contract.componentId
        let planner = WindowPlanner(frameSamples: contract.frameSamples)
        guard planner.maxWindowSamples <= contract.windowSamples else {
            throw ModelError.contractViolation(component: id, reason: "window plan exceeds windowSamples")
        }

        let vocabulary = try ParakeetVocabulary(
            contentsOf: component.directory.appendingPathComponent(Self.vocabularyFile, isDirectory: false),
            textTokenCount: contract.textTokenCount,
            blankId: contract.blankId,
            componentId: id
        )

        let hidden = ParakeetContract.encoderHidden
        let predictor = ParakeetContract.predictorHidden
        let layers = ParakeetContract.predictorLayers

        let preprocessor = try loadModel(.preprocessor, contract: contract)
        try Self.validate(preprocessor, .preprocessor, component: id,
                          inputs: [TensorSpec("audio_signal", .float32, nil), TensorSpec("audio_length", .int32, [1])],
                          outputs: [TensorSpec("mel", .float32, nil), TensorSpec("mel_length", .int32, [1])])

        let encoder = try loadModel(.encoder, contract: contract)
        try Self.validate(encoder, .encoder, component: id,
                          inputs: [TensorSpec("mel", .float32, [1, ParakeetContract.melBins, contract.melFrames]), TensorSpec("mel_length", .int32, [1])],
                          outputs: [TensorSpec("encoder", .float32, [1, hidden, contract.encoderFrames]), TensorSpec("encoder_length", .int32, [1])])

        let decoder = try loadModel(.decoder, contract: contract)
        try Self.validate(decoder, .decoder, component: id,
                          inputs: [TensorSpec("targets", .int32, [1, 1]), TensorSpec("target_length", .int32, [1]),
                                   TensorSpec("h_in", .float32, [layers, 1, predictor]), TensorSpec("c_in", .float32, [layers, 1, predictor])],
                          outputs: [TensorSpec("decoder", .float32, [1, predictor, 1]),
                                    TensorSpec("h_out", .float32, [layers, 1, predictor]), TensorSpec("c_out", .float32, [layers, 1, predictor])])

        let joint = try loadModel(.joint, contract: contract)
        try Self.validate(joint, .joint, component: id,
                          inputs: [TensorSpec("encoder_step", .float32, [1, hidden, 1]), TensorSpec("decoder_step", .float32, [1, predictor, 1])],
                          outputs: [TensorSpec("token_id", .int32, [1, 1, 1]), TensorSpec("token_prob", .float32, [1, 1, 1]),
                                    TensorSpec("duration", .int32, [1, 1, 1])])

        session = try ParakeetSession(contract: contract, preprocessor: preprocessor, encoder: encoder, decoder: decoder, joint: joint)
        self.vocabulary = vocabulary
        isLoaded = true
        LVLog.inference.info("parakeet loaded")
    }

    public func unload() {
        session = nil
        vocabulary = nil
        isLoaded = false
    }

    /// Maps a manifest `computeUnits` value to Core ML.
    public static func computeUnits(named name: String) -> MLComputeUnits? {
        switch name {
        case "cpuOnly": return .cpuOnly
        case "cpuAndGPU": return .cpuAndGPU
        case "cpuAndNeuralEngine": return .cpuAndNeuralEngine
        case "all": return .all
        default: return nil
        }
    }

    private func loadModel(_ file: ParakeetSession.File, contract: ParakeetContract) throws -> MLModel {
        let id = contract.componentId
        guard let unitsName = component.component.computeUnits[file.rawValue] else {
            throw ModelError.contractViolation(component: id, reason: "no computeUnits entry for \(file.rawValue)")
        }
        guard let units = Self.computeUnits(named: unitsName) else {
            throw ModelError.contractViolation(component: id, reason: "unknown computeUnits \(unitsName) for \(file.rawValue)")
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        let url = component.directory.appendingPathComponent("\(file.rawValue).mlmodelc", isDirectory: true)
        do {
            return try MLModel(contentsOf: url, configuration: configuration)
        } catch {
            throw ModelError.loadFailed(component: id, reason: "\(file.rawValue).mlmodelc failed to load (code \((error as NSError).code))")
        }
    }

    struct TensorSpec {
        let name: String
        let dataType: MLMultiArrayDataType
        /// nil: flexible or unspecified in the pinned metadata; checked after prediction instead.
        let shape: [Int]?
        init(_ name: String, _ dataType: MLMultiArrayDataType, _ shape: [Int]?) {
            self.name = name
            self.dataType = dataType
            self.shape = shape
        }
    }

    static func validate(_ model: MLModel, _ file: ParakeetSession.File, component: String, inputs: [TensorSpec], outputs: [TensorSpec]) throws {
        let description = model.modelDescription
        for spec in inputs {
            try check(description.inputDescriptionsByName[spec.name], spec, role: "input", file: file, component: component)
        }
        for spec in outputs {
            try check(description.outputDescriptionsByName[spec.name], spec, role: "output", file: file, component: component)
        }
    }

    private static func check(_ feature: MLFeatureDescription?, _ spec: TensorSpec, role: String, file: ParakeetSession.File, component: String) throws {
        let label = "\(file.rawValue).mlmodelc \(role) \(spec.name)"
        guard let feature else {
            throw ModelError.contractViolation(component: component, reason: "\(label) missing")
        }
        guard feature.type == .multiArray, let constraint = feature.multiArrayConstraint else {
            throw ModelError.contractViolation(component: component, reason: "\(label) is not a multi-array")
        }
        guard constraint.dataType == spec.dataType else {
            throw ModelError.contractViolation(component: component, reason: "\(label) has an unexpected data type")
        }
        if let expected = spec.shape {
            let actual = constraint.shape.map(\.intValue)
            guard actual == expected else {
                throw ModelError.contractViolation(component: component, reason: "\(label) has shape \(actual), expected \(expected)")
            }
        }
    }

    // MARK: - Transcription

    public func transcribe(_ audio: AudioSpan, options: ASROptions, isCancelled: () -> Bool) throws -> ASRResult {
        let samples = audio.samples
        if samples.isEmpty { throw InferenceError.audioTooShort }
        if SilenceGate.isSilent(samples, threshold: options.silenceRMSThreshold) { return .silence }
        guard isLoaded, let session, let vocabulary else {
            throw ModelError.unavailable(component: component.component.id, reason: "engine not loaded")
        }
        let contract = session.contract
        if samples.count < contract.frameSamples { return .silence }

        let planner = WindowPlanner(frameSamples: contract.frameSamples)
        var windows = planner.plan(sampleCount: samples.count)
        if !options.allowLongForm && windows.count > 1 {
            // Long-form disabled: decode only the first model window.
            let end = min(samples.count, contract.windowSamples)
            windows = [ASRWindow(index: 0, start: 0, end: end, ownStart: 0, ownEnd: end)]
            LVLog.inference.notice("long-form disabled; audio truncated to one window")
        }

        let decoder = TDTGreedyDecoder(config: contract.decoderConfig)
        let sampleRate = Double(contract.sampleRate)
        let frameSeconds = Double(contract.frameSamples) / sampleRate
        var seamWindows: [SeamWindow] = []
        var windowTokens: [[TimedToken]] = []
        seamWindows.reserveCapacity(windows.count)
        windowTokens.reserveCapacity(windows.count)

        for window in windows {
            if isCancelled() { throw InferenceError.cancelled }
            let validFrames = try samples.withUnsafeBufferPointer { all in
                try session.encode(UnsafeBufferPointer(rebasing: all[window.start..<window.end]), isCancelled: isCancelled)
            }
            let emissions = try decoder.decode(session, validFrames: validFrames, window: window.index, isCancelled: isCancelled)

            let origin = Double(window.start) / sampleRate
            let realEnd = Double(window.end) / sampleRate
            var tokens: [TimedToken] = []
            tokens.reserveCapacity(emissions.count)
            for emission in emissions {
                let start = min(realEnd, origin + Double(emission.frame) * frameSeconds)
                let end = min(realEnd, start + Double(max(emission.durationFrames, 1)) * frameSeconds)
                tokens.append(TimedToken(id: emission.token, piece: vocabulary.piece(emission.token) ?? "",
                                         start: start, end: max(start, end), probability: emission.probability))
            }
            windowTokens.append(tokens)
            seamWindows.append(SeamWindow(ownStart: Double(window.ownStart) / sampleRate,
                                          ownEnd: Double(window.ownEnd) / sampleRate,
                                          words: ParakeetVocabulary.words(from: tokens)))
        }
        if isCancelled() { throw InferenceError.cancelled }

        var words: [DecodedWord] = []
        var tokens: [TimedToken] = []
        for ref in SeamMerger().merge(seamWindows) {
            var word = seamWindows[ref.window].words[ref.word]
            let base = tokens.count
            tokens.append(contentsOf: windowTokens[ref.window][word.tokenRange])
            word.tokenRange = base..<tokens.count
            words.append(word)
        }
        ParakeetVocabulary.normalizeEnds(&words)

        let text = words.map(\.text).joined(separator: " ")
        if text.isEmpty { return .silence }
        let meanConfidence = tokens.isEmpty ? 0 : tokens.reduce(Float(0)) { $0 + $1.probability } / Float(tokens.count)
        LVLog.inference.debug("parakeet decoded \(windows.count, privacy: .public) windows, \(tokens.count, privacy: .public) tokens")
        return ASRResult(text: text, words: words.map(\.timedWord), tokens: tokens, meanConfidence: meanConfidence)
    }
}
