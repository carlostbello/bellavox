import CoreML
import Foundation
import LVCore

/// The four loaded Core ML graphs plus preallocated, reused input tensors. Implements the TDT
/// step model over the encoder output of the current window. Confined to the scheduler thread.
final class ParakeetSession: TDTStepModel {
    enum File: String, CaseIterable {
        case preprocessor = "Preprocessor"
        case encoder = "Encoder"
        case decoder = "Decoder"
        case joint = "JointDecision"
    }

    let contract: ParakeetContract
    private let preprocessorModel: MLModel
    private let encoderModel: MLModel
    private let decoderModel: MLModel
    private let jointModel: MLModel

    // Reused inputs.
    private let audioSignal: MLMultiArray   // Float32 [1, windowSamples]
    private let audioLength: MLMultiArray   // Int32 [1]
    private let targets: MLMultiArray       // Int32 [1, 1]
    private let targetLength: MLMultiArray  // Int32 [1]
    private let hState: MLMultiArray        // Float32 [2, 1, 640], committed predictor h
    private let cState: MLMultiArray        // Float32 [2, 1, 640], committed predictor c
    private let encoderStep: MLMultiArray   // Float32 [1, 1024, 1]
    private let decoderStep: MLMultiArray   // Float32 [1, 640, 1], committed predictor output

    /// Encoder output of the current window, frame-major: `[frame * encoderHidden + channel]`.
    private var encoderFrames: [Float] = []
    private var encodedFrameCount = 0

    init(contract: ParakeetContract, preprocessor: MLModel, encoder: MLModel, decoder: MLModel, joint: MLModel) throws {
        self.contract = contract
        preprocessorModel = preprocessor
        encoderModel = encoder
        decoderModel = decoder
        jointModel = joint
        let id = contract.componentId
        let hidden = ParakeetContract.predictorHidden
        let layers = ParakeetContract.predictorLayers
        audioSignal = try MultiArrayIO.makeArray([1, contract.windowSamples], .float32, component: id, name: "audio_signal")
        audioLength = try MultiArrayIO.makeArray([1], .int32, component: id, name: "audio_length")
        targets = try MultiArrayIO.makeArray([1, 1], .int32, component: id, name: "targets")
        targetLength = try MultiArrayIO.makeArray([1], .int32, component: id, name: "target_length")
        hState = try MultiArrayIO.makeArray([layers, 1, hidden], .float32, component: id, name: "h_in")
        cState = try MultiArrayIO.makeArray([layers, 1, hidden], .float32, component: id, name: "c_in")
        encoderStep = try MultiArrayIO.makeArray([1, ParakeetContract.encoderHidden, 1], .float32, component: id, name: "encoder_step")
        decoderStep = try MultiArrayIO.makeArray([1, hidden, 1], .float32, component: id, name: "decoder_step")
        encoderFrames = [Float](repeating: 0, count: contract.encoderFrames * ParakeetContract.encoderHidden)
    }

    // MARK: - Window encoding

    /// Runs Preprocessor and Encoder on one window (at most `windowSamples` real samples,
    /// zero-padded to the fixed model input, true length passed as `audio_length`). Returns the
    /// number of valid encoder frames: `min(encoder_length, ceil(samples / frameSamples))`.
    func encode(_ samples: UnsafeBufferPointer<Float>, isCancelled: () -> Bool) throws -> Int {
        let count = samples.count
        guard count > 0, count <= contract.windowSamples else {
            throw InferenceError.invalidModelOutput("window sample count out of range")
        }
        try MultiArrayIO.writeFloats(audioSignal, name: "audio_signal") { i in
            i < count ? samples[i] : 0
        }
        try MultiArrayIO.writeScalarInt32(audioLength, name: "audio_length", Int32(count))

        let pre = try predict(preprocessorModel, .preprocessor, ["audio_signal": audioSignal, "audio_length": audioLength])
        let mel = try output(pre, "mel", .preprocessor)
        let melLength = try output(pre, "mel_length", .preprocessor)
        let melShape = MultiArrayIO.dims(mel)
        guard melShape == [1, ParakeetContract.melBins, contract.melFrames] else {
            throw InferenceError.invalidModelOutput("Preprocessor mel has shape \(melShape)")
        }
        let melCount = try MultiArrayIO.readScalarInt(melLength, name: "mel_length")
        guard melCount > 0, melCount <= contract.melFrames else {
            throw InferenceError.invalidModelOutput("Preprocessor mel_length out of range")
        }
        if isCancelled() { throw InferenceError.cancelled }

        let enc = try predict(encoderModel, .encoder, ["mel": mel, "mel_length": melLength])
        let encoded = try output(enc, "encoder", .encoder)
        let encodedLength = try output(enc, "encoder_length", .encoder)
        let hidden = ParakeetContract.encoderHidden
        let frames = contract.encoderFrames
        let encodedShape = MultiArrayIO.dims(encoded)
        guard encodedShape == [1, hidden, frames] else {
            throw InferenceError.invalidModelOutput("Encoder output has shape \(encodedShape)")
        }
        let length = try MultiArrayIO.readScalarInt(encodedLength, name: "encoder_length")
        guard length >= 0, length <= frames else {
            throw InferenceError.invalidModelOutput("Encoder encoder_length out of range")
        }

        // Channel-major [channel * frames + frame] -> frame-major [frame * hidden + channel].
        let channelMajor = try MultiArrayIO.readFloats(encoded, name: "encoder")
        guard channelMajor.allSatisfy(\.isFinite) else {
            throw InferenceError.invalidModelOutput("Encoder output is not finite")
        }
        encoderFrames.withUnsafeMutableBufferPointer { out in
            channelMajor.withUnsafeBufferPointer { src in
                for channel in 0..<hidden {
                    let row = channel * frames
                    for frame in 0..<frames {
                        out[frame * hidden + channel] = src[row + frame]
                    }
                }
            }
        }

        let audioFrames = (count + contract.frameSamples - 1) / contract.frameSamples
        encodedFrameCount = min(length, audioFrames, frames)
        return encodedFrameCount
    }

    // MARK: - TDTStepModel

    func joint(frame: Int) throws -> (token: Int, prob: Float, durationBin: Int) {
        guard frame >= 0, frame < encodedFrameCount else {
            throw InferenceError.invalidModelOutput("joint frame out of range")
        }
        let hidden = ParakeetContract.encoderHidden
        try encoderFrames.withUnsafeBufferPointer { all in
            let slice = UnsafeBufferPointer(rebasing: all[(frame * hidden)..<((frame + 1) * hidden)])
            try MultiArrayIO.writeFloats(encoderStep, name: "encoder_step", from: slice)
        }
        let out = try predict(jointModel, .joint, ["encoder_step": encoderStep, "decoder_step": decoderStep])
        let token = try MultiArrayIO.readScalarInt(output(out, "token_id", .joint), name: "token_id")
        let prob = try MultiArrayIO.readScalarFloat(output(out, "token_prob", .joint), name: "token_prob")
        let bin = try MultiArrayIO.readScalarInt(output(out, "duration", .joint), name: "duration")
        return (token, prob, bin)
    }

    func advancePredictor(token: Int) throws {
        try runPredictor(token: token)
    }

    func resetPredictor() throws {
        try MultiArrayIO.fill(hState, name: "h_in", with: 0)
        try MultiArrayIO.fill(cState, name: "c_in", with: 0)
        try runPredictor(token: contract.blankId)
    }

    /// One Decoder call from the committed state; commits projection, h and c together.
    private func runPredictor(token: Int) throws {
        guard let value = Int32(exactly: token) else {
            throw InferenceError.invalidModelOutput("predictor token out of range")
        }
        try MultiArrayIO.writeScalarInt32(targets, name: "targets", value)
        try MultiArrayIO.writeScalarInt32(targetLength, name: "target_length", 1)
        let out = try predict(decoderModel, .decoder, ["targets": targets, "target_length": targetLength, "h_in": hState, "c_in": cState])
        let projection = try MultiArrayIO.readFloats(output(out, "decoder", .decoder), name: "decoder")
        let h = try MultiArrayIO.readFloats(output(out, "h_out", .decoder), name: "h_out")
        let c = try MultiArrayIO.readFloats(output(out, "c_out", .decoder), name: "c_out")
        guard projection.allSatisfy(\.isFinite), h.allSatisfy(\.isFinite), c.allSatisfy(\.isFinite) else {
            throw InferenceError.invalidModelOutput("Decoder state is not finite")
        }
        // Element counts are checked by writeFloats; the shapes were validated at load.
        try projection.withUnsafeBufferPointer { try MultiArrayIO.writeFloats(decoderStep, name: "decoder", from: $0) }
        try h.withUnsafeBufferPointer { try MultiArrayIO.writeFloats(hState, name: "h_out", from: $0) }
        try c.withUnsafeBufferPointer { try MultiArrayIO.writeFloats(cState, name: "c_out", from: $0) }
    }

    // MARK: - Core ML helpers

    private func predict(_ model: MLModel, _ file: File, _ inputs: [String: MLMultiArray]) throws -> any MLFeatureProvider {
        var features: [String: Any] = [:]
        for (name, array) in inputs { features[name] = MLFeatureValue(multiArray: array) }
        let provider: MLDictionaryFeatureProvider
        do {
            provider = try MLDictionaryFeatureProvider(dictionary: features)
        } catch {
            throw InferenceError.invalidModelOutput("\(file.rawValue) inputs rejected")
        }
        do {
            return try model.prediction(from: provider)
        } catch {
            throw InferenceError.invalidModelOutput("\(file.rawValue) prediction failed (code \((error as NSError).code))")
        }
    }

    private func output(_ provider: any MLFeatureProvider, _ name: String, _ file: File) throws -> MLMultiArray {
        guard let array = provider.featureValue(for: name)?.multiArrayValue else {
            throw InferenceError.invalidModelOutput("\(file.rawValue) output \(name) missing")
        }
        return array
    }
}
