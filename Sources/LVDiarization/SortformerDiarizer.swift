import CoreML
import Foundation
import LVCore
import LVDSP

/// Streaming Sortformer 4spk (high-context v2 export) behind the `Diarizer` protocol.
///
/// Not `Sendable`: created by an `EngineFactory` and confined to the scheduler thread.
/// Swift owns the mel frontend, chunking, speaker cache/FIFO and turn extraction; Core ML runs only
/// the pinned `SortformerNvidiaHigh_v2.mlmodelc` graph.
public final class SortformerDiarizer: Diarizer {
    public static let modelBundleName = "SortformerNvidiaHigh_v2.mlmodelc"

    public enum IO {
        public static let chunk = "chunk"
        public static let chunkLengths = "chunk_lengths"
        public static let spkcache = "spkcache"
        public static let spkcacheLengths = "spkcache_lengths"
        public static let fifo = "fifo"
        public static let fifoLengths = "fifo_lengths"
        public static let speakerPreds = "speaker_preds_out"
        public static let chunkEmbeddings = "chunk_pre_encoder_embs_out"
        public static let chunkEmbeddingLengths = "chunk_pre_encoder_lengths_out"
    }

    public let descriptor: ModelDescriptor
    public let maxSpeakers: Int = 4
    public var isLoaded: Bool { model != nil }

    private let component: VerifiedComponent
    private let frontend = SortformerMelFrontend()
    private var model: MLModel?
    private var config: SortformerConfig = .highV2

    public init(component: VerifiedComponent) {
        self.component = component
        self.descriptor = component.descriptor
    }

    private var componentID: String { component.component.id }

    public func load() throws {
        if model != nil { return }
        let cfg = try Self.config(from: component)
        let bundle = try Self.modelBundle(in: component)
        let url = component.directory.appendingPathComponent(bundle, isDirectory: true)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = try Self.computeUnits(for: component, bundle: bundle)
        let loaded: MLModel
        do {
            loaded = try MLModel(contentsOf: url, configuration: configuration)
        } catch {
            throw ModelError.loadFailed(component: componentID, reason: "Core ML could not load \(bundle)")
        }
        try Self.validate(loaded.modelDescription, config: cfg, componentID: componentID)
        config = cfg
        model = loaded
    }

    public func unload() {
        model = nil
    }

    public func diarize(_ audio: AudioSpan, options: DiarizationOptions, progress: (Double) -> Void,
                        isCancelled: () -> Bool) throws -> DiarizationResult {
        guard let model else {
            throw ModelError.unavailable(component: componentID, reason: "diarizer not loaded")
        }
        if isCancelled() { throw InferenceError.cancelled }
        let cfg = config
        guard !audio.samples.isEmpty else {
            progress(1)
            return SortformerPipeline.makeResult(probabilities: [], framePeriod: cfg.framePeriod, options: options,
                                                 maxSpeakers: maxSpeakers)
        }

        let chunkArray = try MLMultiArray(shape: Self.shape([1, cfg.chunkMelFrames, cfg.melBins]), dataType: .float32)
        let cacheArray = try MLMultiArray(shape: Self.shape([1, cfg.spkcacheLen, cfg.embeddingDim]), dataType: .float32)
        let fifoArray = try MLMultiArray(shape: Self.shape([1, cfg.fifoLen, cfg.embeddingDim]), dataType: .float32)
        let chunkLength = try MLMultiArray(shape: Self.shape([1]), dataType: .int32)
        let cacheLength = try MLMultiArray(shape: Self.shape([1]), dataType: .int32)
        let fifoLength = try MLMultiArray(shape: Self.shape([1]), dataType: .int32)

        let probabilities = try SortformerPipeline.run(
            samples: audio.samples, config: cfg, frontend: frontend, progress: progress, isCancelled: isCancelled
        ) { input in
            try Self.fill(chunkArray, rows: cfg.chunkMelFrames, columns: cfg.melBins, from: input.chunk)
            try Self.fill(cacheArray, rows: cfg.spkcacheLen, columns: cfg.embeddingDim, from: input.spkcache)
            try Self.fill(fifoArray, rows: cfg.fifoLen, columns: cfg.embeddingDim, from: input.fifo)
            chunkLength[0] = NSNumber(value: Int32(input.chunkLength))
            cacheLength[0] = NSNumber(value: Int32(input.spkcacheLength))
            fifoLength[0] = NSNumber(value: Int32(input.fifoLength))

            let features: [String: MLFeatureValue] = [
                IO.chunk: MLFeatureValue(multiArray: chunkArray),
                IO.chunkLengths: MLFeatureValue(multiArray: chunkLength),
                IO.spkcache: MLFeatureValue(multiArray: cacheArray),
                IO.spkcacheLengths: MLFeatureValue(multiArray: cacheLength),
                IO.fifo: MLFeatureValue(multiArray: fifoArray),
                IO.fifoLengths: MLFeatureValue(multiArray: fifoLength),
            ]
            let provider = try MLDictionaryFeatureProvider(dictionary: features)
            let result: any MLFeatureProvider
            do {
                result = try model.prediction(from: provider)
            } catch {
                throw InferenceError.invalidModelOutput("Sortformer prediction failed")
            }
            guard let preds = result.featureValue(for: IO.speakerPreds)?.multiArrayValue,
                  let embs = result.featureValue(for: IO.chunkEmbeddings)?.multiArrayValue,
                  let lengths = result.featureValue(for: IO.chunkEmbeddingLengths)?.multiArrayValue,
                  lengths.count >= 1 else {
                throw InferenceError.invalidModelOutput("Sortformer output missing")
            }
            return SortformerModelOutput(
                speakerPreds: try Self.read(preds, rows: cfg.predsFrames, columns: cfg.speakers, name: IO.speakerPreds),
                chunkEmbeddings: try Self.read(embs, rows: cfg.chunkEmbFrames, columns: cfg.embeddingDim, name: IO.chunkEmbeddings),
                embeddingLength: lengths[0].intValue)
        }

        return SortformerPipeline.makeResult(probabilities: probabilities, framePeriod: cfg.framePeriod,
                                             options: options, maxSpeakers: maxSpeakers)
    }

    // MARK: - Asset resolution

    /// Builds the configuration from the manifest contract and rejects anything this adapter does not
    /// implement (the Swift frontend is fixed at 16 kHz / 128 mel bins).
    static func config(from component: VerifiedComponent) throws -> SortformerConfig {
        let id = component.component.id
        let cfg = SortformerConfig(
            chunkLen: try component.contractInt("chunkLen"),
            leftContext: try component.contractInt("leftContext"),
            rightContext: try component.contractInt("rightContext"),
            subsampling: try component.contractInt("subsampling"),
            spkcacheLen: try component.contractInt("spkcacheLen"),
            fifoLen: try component.contractInt("fifoLen"),
            embeddingDim: try component.contractInt("embeddingDim"),
            speakers: try component.contractInt("speakers"),
            melBins: try component.contractInt("melBins"),
            updatePeriod: try component.contractInt("effectiveUpdatePeriod"))
        guard cfg.isValid else {
            throw ModelError.contractViolation(component: id, reason: "invalid Sortformer contract")
        }
        guard try component.contractInt("sampleRate") == SortformerMelFrontend.sampleRate,
              cfg.melBins == SortformerMelFrontend.melBins else {
            throw ModelError.contractViolation(component: id, reason: "frontend must be 16 kHz with 128 mel bins")
        }
        guard try component.contractInt("chunkMelFrames") == cfg.chunkMelFrames,
              try component.contractInt("predsFrames") == cfg.predsFrames else {
            throw ModelError.contractViolation(component: id, reason: "chunk/prediction extents disagree with chunking")
        }
        guard cfg.speakers == 4 else {
            throw ModelError.contractViolation(component: id, reason: "adapter supports exactly 4 speakers")
        }
        return cfg
    }

    /// The single compiled model bundle named by the manifest file list.
    static func modelBundle(in component: VerifiedComponent) throws -> String {
        var bundles: [String] = []
        for file in component.component.files {
            guard let first = file.path.split(separator: "/").first.map(String.init),
                  first.hasSuffix(".mlmodelc"), !bundles.contains(first) else { continue }
            bundles.append(first)
        }
        if bundles.contains(modelBundleName) { return modelBundleName }
        guard bundles.count == 1, let only = bundles.first else {
            throw ModelError.contractViolation(component: component.component.id,
                                               reason: "expected one .mlmodelc bundle, found \(bundles.count)")
        }
        return only
    }

    static func computeUnits(for component: VerifiedComponent, bundle: String) throws -> MLComputeUnits {
        let stem = bundle.hasSuffix(".mlmodelc") ? String(bundle.dropLast(".mlmodelc".count)) : bundle
        guard let value = component.component.computeUnits[stem] else { return .cpuAndNeuralEngine }
        switch value {
        case "cpuOnly": return .cpuOnly
        case "cpuAndGPU": return .cpuAndGPU
        case "cpuAndNeuralEngine": return .cpuAndNeuralEngine
        case "all": return .all
        default:
            throw ModelError.contractViolation(component: component.component.id, reason: "unknown compute units \(value)")
        }
    }

    /// Checks names, element types and shapes against the frozen I/O contract.
    static func validate(_ description: MLModelDescription, config c: SortformerConfig, componentID: String) throws {
        let inputs: [(String, [Int], MLMultiArrayDataType)] = [
            (IO.chunk, [1, c.chunkMelFrames, c.melBins], .float32),
            (IO.chunkLengths, [1], .int32),
            (IO.spkcache, [1, c.spkcacheLen, c.embeddingDim], .float32),
            (IO.spkcacheLengths, [1], .int32),
            (IO.fifo, [1, c.fifoLen, c.embeddingDim], .float32),
            (IO.fifoLengths, [1], .int32),
        ]
        let outputs: [(String, [Int], MLMultiArrayDataType)] = [
            (IO.speakerPreds, [1, c.predsFrames, c.speakers], .float32),
            (IO.chunkEmbeddings, [1, c.chunkEmbFrames, c.embeddingDim], .float32),
            (IO.chunkEmbeddingLengths, [1], .int32),
        ]
        for (name, shape, type) in inputs {
            try check(description.inputDescriptionsByName[name], name: name, shape: shape, type: type, componentID: componentID)
        }
        for (name, shape, type) in outputs {
            try check(description.outputDescriptionsByName[name], name: name, shape: shape, type: type, componentID: componentID)
        }
    }

    private static func check(_ feature: MLFeatureDescription?, name: String, shape: [Int], type: MLMultiArrayDataType,
                              componentID: String) throws {
        guard let feature, feature.type == .multiArray, let constraint = feature.multiArrayConstraint else {
            throw ModelError.contractViolation(component: componentID, reason: "missing multiarray feature \(name)")
        }
        let actual = constraint.shape.map(\.intValue)
        guard actual == shape else {
            throw ModelError.contractViolation(component: componentID, reason: "\(name) shape \(actual), expected \(shape)")
        }
        guard constraint.dataType == type else {
            throw ModelError.contractViolation(component: componentID, reason: "\(name) has unexpected element type")
        }
    }

    // MARK: - MLMultiArray copies (stride-aware)

    static func shape(_ dims: [Int]) -> [NSNumber] {
        dims.map { NSNumber(value: $0) }
    }

    /// Copies row-major `[rows * columns]` into a `[1, rows, columns]` Float32 array, honouring strides.
    static func fill(_ array: MLMultiArray, rows: Int, columns: Int, from values: [Float]) throws {
        guard values.count == rows * columns, array.dataType == .float32,
              array.shape.map(\.intValue) == [1, rows, columns] else {
            throw InferenceError.invalidModelOutput("input tensor mismatch")
        }
        try array.withUnsafeMutableBufferPointer(ofType: Float.self) { pointer, strides in
            guard strides.count == 3 else { throw InferenceError.invalidModelOutput("input tensor rank") }
            let rowStride = strides[1]
            let columnStride = strides[2]
            guard rowStride >= 0, columnStride >= 0 else { throw InferenceError.invalidModelOutput("input tensor strides") }
            let lastIndex = (rows - 1) * rowStride + (columns - 1) * columnStride
            guard rows == 0 || columns == 0 || lastIndex < pointer.count else {
                throw InferenceError.invalidModelOutput("input tensor too small")
            }
            for r in 0..<rows {
                let source = r * columns
                let target = r * rowStride
                for col in 0..<columns {
                    pointer[target + col * columnStride] = values[source + col]
                }
            }
        }
    }

    /// Copies a `[1, rows, columns]` array to row-major `[rows * columns]`, honouring strides.
    static func read(_ array: MLMultiArray, rows: Int, columns: Int, name: String) throws -> [Float] {
        let shape = array.shape.map(\.intValue)
        guard shape == [1, rows, columns] else {
            throw InferenceError.invalidModelOutput("\(name) shape \(shape)")
        }
        let strides = array.strides.map(\.intValue)
        guard strides.count == 3, strides.allSatisfy({ $0 >= 0 }) else { throw InferenceError.invalidModelOutput("\(name) rank or strides") }
        var out = [Float](repeating: 0, count: rows * columns)
        if array.dataType == .float32 {
            try array.withUnsafeBufferPointer(ofType: Float.self) { pointer in
                let lastIndex = (rows - 1) * strides[1] + (columns - 1) * strides[2]
                guard rows == 0 || columns == 0 || lastIndex < pointer.count else {
                    throw InferenceError.invalidModelOutput("\(name) buffer too small")
                }
                for r in 0..<rows {
                    for col in 0..<columns {
                        out[r * columns + col] = pointer[r * strides[1] + col * strides[2]]
                    }
                }
            }
        } else {
            // Slow but type-agnostic path (e.g. a Float16-backed output).
            for r in 0..<rows {
                for col in 0..<columns {
                    let key = [NSNumber(value: 0), NSNumber(value: r), NSNumber(value: col)]
                    out[r * columns + col] = array[key].floatValue
                }
            }
        }
        return out
    }
}
