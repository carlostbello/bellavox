// Reference cases from anomalyco/hex at 7a69efd.
import Foundation
import LVDSP
import Testing

@Suite struct HexLevelGateTests {
    private let window = LevelGate.windowSamples

    private func tone(_ amplitude: Float, _ samples: Int) -> [Float] {
        (0..<samples).map { amplitude * sinf(2 * Float.pi * 220 * Float($0) / 16_000) }
    }

    private func noise(_ dbfs: Float, _ samples: Int) -> [Float] {
        let amplitude = powf(10, dbfs / 20)
        return (0..<samples).map { $0.isMultiple(of: 2) ? amplitude : -amplitude }
    }

    private func speech(_ dbfs: Float, _ samples: Int) -> [Float] {
        tone(sqrtf(2) * powf(10, dbfs / 20), samples)
    }

    @Test func silenceGateDiscardsOnlyNearSilentCaptures() {
        #expect(!LevelGate(Array(repeating: 0, count: 16_000)).passes)
        #expect(!LevelGate([]).passes)
        #expect(!LevelGate(tone(0.000_7, 16_000)).passes)
        #expect(!LevelGate(Array(repeating: 0.2, count: 16_000)).passes)

        let quietSpeech = Array(repeating: Float.zero, count: 8_000) + tone(0.01, 1_600)
            + Array(repeating: Float.zero, count: 6_400)
        let gate = LevelGate(quietSpeech)
        #expect(gate.passes)
        #expect(abs(gate.loudestDBFS - -43) < 0.5)
        #expect(LevelGate(tone(0.1, 16_000)).passes)
    }

    @Test func relativeLevelGateKeepsQuietSpeechAboveTheNoiseFloor() {
        let gate = LevelGate(noise(-72, 16_000) + speech(-54, 16_000))
        #expect(gate.passes)
        #expect(gate.sustainedWindows * 30 >= 180)
        #expect(gate.loudestDBFS < -50)
        #expect(abs(gate.loudestDBFS - -54) < 1)
    }

    @Test func relativeLevelGateDiscardsClicksAndConstantFloors() {
        #expect(!LevelGate(noise(-72, 16_320) + speech(-54, window)).passes)
        #expect(!LevelGate(noise(-60, 32_000)).passes)
    }

    @Test func relativeLevelGateIgnoresScatteredClicks() {
        var samples = noise(-72, 3 * 16_000)
        for position in [10, 25, 40, 55, 70, 85] {
            let start = position * window
            samples.replaceSubrange(start..<(start + 160), with: speech(-52, 160))
        }
        let gate = LevelGate(samples)
        #expect(gate.sustainedWindows < 6)
        #expect(!gate.passes)
    }

    @Test func relativeLevelGateIgnoresAZeroLeadBeforeRoomNoise() {
        let gate = LevelGate(Array(repeating: 0, count: 6_400) + noise(-62, 32_000))
        #expect(!gate.passes)
        #expect(gate.noiseFloorDBFS.map { $0 > -70 } == true)
    }

    @Test func relativeLevelGateClampsItsThresholdAtMinus66Dbfs() {
        #expect(!LevelGate(noise(-82, 16_000) + speech(-70, 16_000)).passes)
        #expect(LevelGate(noise(-82, 16_000) + speech(-62, 16_000)).passes)
    }

    @Test(arguments: [(5, false), (6, true)])
    func relativeLevelGateRequiresSixContiguousWindows(example: (windows: Int, passes: Bool)) {
        let audio = noise(-72, 40 * window) + speech(-54, example.windows * window)
        #expect(LevelGate(audio).passes == example.passes)
    }

    @Test(arguments: [40, 41])
    func relativeLevelGateBridgesOneQuietWindowPerGap(lead: Int) {
        let opening = noise(-72, lead * window) + speech(-54, 3 * window)
        let quiet = noise(-72, window)
        let closing = speech(-54, 3 * window)
        #expect(LevelGate(opening + quiet + closing).passes)
        #expect(!LevelGate(opening + quiet + quiet + closing).passes)
        #expect(LevelGate(opening + quiet + speech(-54, 2 * window) + quiet + closing).passes)
    }
    @Test(arguments: [
        ([-80, -80, -80, -40, -40], 2),
        ([-80, -80, -80, -40, -80, -40], 2),
        ([-80, -80, -80, -80, -40, -80, -40], 2),
        ([-40, -40, -80, -40, -80, -40, -40, -40], 6),
        ([-40, -40, -80, -80, -40, -40, -40], 3),
    ])
    func longestRunBridgesOneQuietWindowPerGap(example: (levels: [Float], expected: Int)) {
        let samples = example.levels.flatMap { noise($0, window) }
        #expect(LevelGate(samples).sustainedWindows == example.expected)
    }

}
