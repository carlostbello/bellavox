import Foundation
import LVCore
import LVParakeet
import Testing

/// Scripted joint outputs; records every call. When the script runs out it returns blank, d=1.
final class ScriptedStepModel: TDTStepModel {
    private var script: [(Int, Float, Int)]
    private let blank: Int
    private(set) var jointFrames: [Int] = []
    private(set) var predictorTokens: [Int] = []
    private(set) var resets = 0

    init(_ script: [(Int, Float, Int)], blank: Int = 1024) {
        self.script = script
        self.blank = blank
    }

    func joint(frame: Int) throws -> (token: Int, prob: Float, durationBin: Int) {
        jointFrames.append(frame)
        if script.isEmpty { return (blank, 1, 1) }
        let next = script.removeFirst()
        return (next.0, next.1, next.2)
    }

    func advancePredictor(token: Int) throws { predictorTokens.append(token) }
    func resetPredictor() throws { resets += 1 }
}

final class CallCounter {
    var calls = 0
}

@Suite struct TDTGreedyDecoderTests {
    let decoder = TDTGreedyDecoder()

    @Test func blankAdvancesAtLeastOneFrameWithoutTouchingThePredictor() throws {
        let model = ScriptedStepModel([(1024, 0.9, 2), (1024, 0.9, 0), (5, 0.8, 1), (1024, 0.9, 4)])
        let out = try decoder.decode(model, validFrames: 8, window: 0) { false }
        #expect(model.jointFrames == [0, 2, 3, 4])
        #expect(out == [TDTEmission(token: 5, frame: 3, durationFrames: 1, probability: 0.8)])
        #expect(model.predictorTokens == [5])
        #expect(model.resets == 1)
    }

    @Test func zeroDurationAllowsSeveralSymbolsOnOneFrame() throws {
        let model = ScriptedStepModel([(1, 0.9, 0), (2, 0.9, 0), (3, 0.9, 1)])
        let out = try decoder.decode(model, validFrames: 1, window: 0) { false }
        #expect(out.map(\.token) == [1, 2, 3])
        #expect(out.map(\.frame) == [0, 0, 0])
        #expect(model.predictorTokens == [1, 2, 3])
        #expect(model.jointFrames == [0, 0, 0])
    }

    @Test func perFrameSymbolCapAdvancesAndResetsWithoutDiscardingTheWindow() throws {
        let burst = Array(repeating: (7, Float(0.9), 0), count: 10)
        let model = ScriptedStepModel(burst + burst + [(8, 0.9, 1)])
        let out = try decoder.decode(model, validFrames: 3, window: 3) { false }
        let frames = Array(repeating: 0, count: 10) + Array(repeating: 1, count: 10) + [2]
        #expect(model.jointFrames == frames)
        #expect(out.map(\.frame) == frames)
        #expect(out.last?.token == 8)
        #expect(model.predictorTokens.count == 21)
    }

    @Test func windowIterationBudgetCountsBlankDecisions() throws {
        let small = TDTGreedyDecoder(config: TDTDecoderConfig(maxTokensPerWindow: 3))
        let model = ScriptedStepModel([(7, 0.9, 1)])
        #expect(throws: InferenceError.decodeLimitExceeded(window: 9)) {
            try small.decode(model, validFrames: 10, window: 9) { false }
        }
        #expect(model.jointFrames == [0, 1, 2])
    }

    @Test func allBlankDecodesToNothing() throws {
        let model = ScriptedStepModel([])
        let out = try decoder.decode(model, validFrames: 5, window: 0) { false }
        #expect(out.isEmpty)
        #expect(model.predictorTokens.isEmpty)
        #expect(model.jointFrames == [0, 1, 2, 3, 4])
        #expect(model.resets == 1)
    }

    @Test func noFramesDoesNotTouchTheModel() throws {
        let model = ScriptedStepModel([])
        let out = try decoder.decode(model, validFrames: 0, window: 0) { false }
        #expect(out.isEmpty)
        #expect(model.resets == 0)
        #expect(model.jointFrames.isEmpty)
    }

    @Test func emissionFramesAreMonotonic() throws {
        var script: [(Int, Float, Int)] = []
        for i in 0..<200 {
            switch i % 5 {
            case 0: script.append((1024, 0.9, i % 3))
            case 1: script.append((10 + i % 7, 0.7, 0))
            case 2: script.append((20, 0.6, 2))
            case 3: script.append((1024, 0.9, 0))
            default: script.append((30, 0.5, 1))
            }
        }
        let model = ScriptedStepModel(script)
        let out = try decoder.decode(model, validFrames: 120, window: 0) { false }
        #expect(!out.isEmpty)
        #expect(zip(out, out.dropFirst()).allSatisfy { $0.frame <= $1.frame })
        #expect(out.allSatisfy { $0.frame >= 0 && $0.frame < 120 })
        #expect(zip(model.jointFrames, model.jointFrames.dropFirst()).allSatisfy { $0 <= $1 })
    }

    @Test func finalTokenWhoseDurationLeavesTheWindowIsKept() throws {
        let model = ScriptedStepModel([(1024, 0.9, 1), (9, 0.9, 4)])
        let out = try decoder.decode(model, validFrames: 2, window: 0) { false }
        #expect(out == [TDTEmission(token: 9, frame: 1, durationFrames: 4, probability: 0.9)])
    }

    @Test func invalidJointOutputsAreRejected() throws {
        #expect(throws: InferenceError.self) {
            try decoder.decode(ScriptedStepModel([(1025, 0.9, 1)]), validFrames: 3, window: 0) { false }
        }
        #expect(throws: InferenceError.self) {
            try decoder.decode(ScriptedStepModel([(-1, 0.9, 1)]), validFrames: 3, window: 0) { false }
        }
        #expect(throws: InferenceError.self) {
            try decoder.decode(ScriptedStepModel([(5, 0.9, 5)]), validFrames: 3, window: 0) { false }
        }
        #expect(throws: InferenceError.self) {
            try decoder.decode(ScriptedStepModel([(5, Float.nan, 1)]), validFrames: 3, window: 0) { false }
        }
        #expect(throws: InferenceError.self) {
            try decoder.decode(ScriptedStepModel([(5, 1.5, 1)]), validFrames: 3, window: 0) { false }
        }
    }

    @Test func cancellationIsPolledEveryStep() throws {
        let counter = CallCounter()
        let model = ScriptedStepModel([])
        #expect(throws: InferenceError.cancelled) {
            try decoder.decode(model, validFrames: 100, window: 0) {
                counter.calls += 1
                return counter.calls > 3
            }
        }
        #expect(model.jointFrames.count == 2)
    }
}
