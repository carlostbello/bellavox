import Foundation
import Testing
import LVDSP

@Suite struct SilenceTests {
    private func sine(amplitude: Float, count: Int, frequency: Double = 440) -> [Float] {
        (0..<count).map { i in amplitude * Float(sin(2 * Double.pi * frequency * Double(i) / 16_000)) }
    }

    @Test func rmsOfConstantSignal() {
        let value = SilenceGate.rms([Float](repeating: 0.5, count: 1_000))
        #expect(abs(value - 0.5) < 1e-5)
    }

    @Test func rmsOfSine() {
        let value = SilenceGate.rms(sine(amplitude: 1, count: 16_000))
        #expect(abs(value - Float(1 / 2.0.squareRoot())) < 1e-3)
    }

    @Test func rmsOfEmptyIsZero() {
        let empty: [Float] = []
        #expect(SilenceGate.rms(empty) == 0)
        #expect(SilenceGate.rms(empty[...]) == 0)
    }

    @Test func silenceDetection() {
        #expect(SilenceGate.isSilent([], threshold: 0.003))
        #expect(SilenceGate.isSilent([Float](repeating: 0, count: 16_000), threshold: 0.003))
        #expect(SilenceGate.isSilent([Float](repeating: 0.001, count: 16_000), threshold: 0.003))
        #expect(!SilenceGate.isSilent(sine(amplitude: 0.1, count: 16_000), threshold: 0.003))
    }

    @Test func nonFiniteInputIsTreatedAsSilence() {
        var samples = [Float](repeating: 0.2, count: 100)
        samples[10] = .nan
        #expect(SilenceGate.isSilent(samples, threshold: 0.003))
    }

    @Test func quietestPointFindsTheGap() {
        // 1 s tone, 0.25 s silence starting at 1.0 s, 1 s tone.
        var samples = sine(amplitude: 0.5, count: 16_000)
        samples += [Float](repeating: 0, count: 4_000)
        samples += sine(amplitude: 0.5, count: 16_000)
        let index = PauseFinder.quietestPoint(in: samples, range: 0..<samples.count, windowSamples: 800)
        #expect(index >= 16_000 && index < 20_000)
    }

    @Test func quietestPointRespectsRange() {
        var samples = [Float](repeating: 0, count: 8_000)           // quiet, but outside the range
        samples += sine(amplitude: 0.5, count: 8_000)
        samples += sine(amplitude: 0.05, count: 4_000)               // quieter part inside the range
        samples += sine(amplitude: 0.5, count: 8_000)
        let range = 8_000..<samples.count
        let index = PauseFinder.quietestPoint(in: samples, range: range, windowSamples: 800)
        #expect(index >= 16_000 && index < 20_000)
    }

    @Test func quietestPointShortRangeReturnsMidpoint() {
        let samples = [Float](repeating: 0.3, count: 1_000)
        #expect(PauseFinder.quietestPoint(in: samples, range: 100..<300, windowSamples: 800) == 200)
        #expect(PauseFinder.quietestPoint(in: [], range: 0..<10, windowSamples: 800) == 0)
        // Range beyond the buffer is clamped.
        #expect(PauseFinder.quietestPoint(in: samples, range: 900..<5_000, windowSamples: 800) == 950)
    }
}

@Suite struct LevelGateTests {
    private func tone(_ db: Double, windows: Int, dc: Float = 0) -> [Float] {
        let amplitude = Float(pow(10, db / 20) * Double(2).squareRoot())
        return (0..<(windows * LevelGate.windowSamples)).map {
            dc + amplitude * Float(sin(Double($0) * 2 * .pi * 200 / 16_000))
        }
    }

    @Test func passesQuietSpeechAboveTheClipNoiseFloor() {
        let room = tone(-78, windows: 20)
        let speech = tone(-61, windows: 9)
        let samples = room + speech + room
        let gate = LevelGate(samples)
        #expect(SilenceGate.isSilent(samples, threshold: 0.003))
        #expect(gate.loudestDBFS < -50)
        #expect(gate.sustainedWindows == 9)
        #expect(gate.passes)
        #expect(!LevelGate(room + room).passes)
    }

    @Test func longPausesAndDCDoNotHideTheLoudestFrame() {
        let silence = Array(repeating: Float(0.25), count: 160_000)
        #expect(!LevelGate(silence).passes)
        let speech = tone(-48, windows: 2, dc: 0.25)
        #expect(LevelGate(silence + speech + silence).passes)
    }

    @Test func relativePathBridgesOneQuietFrameButNotTwo() {
        let room = tone(-80, windows: 8)
        let dip = tone(-80, windows: 1)
        let words = tone(-60, windows: 3)
        #expect(LevelGate(room + words + dip + words + room).sustainedWindows == 6)
        #expect(LevelGate(room + words + dip + words + room).passes)
        #expect(!LevelGate(room + words + dip + dip + words + room).passes)
    }
}
