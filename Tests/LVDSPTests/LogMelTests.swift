import Foundation
import Testing
@testable import LVDSP

@Suite("SortformerMelFrontend")
struct LogMelTests {
    let frontend = SortformerMelFrontend()

    private func tone(frequency: Double, seconds: Double, amplitude: Float = 0.5) -> [Float] {
        let n = Int(seconds * Double(SortformerMelFrontend.sampleRate))
        return (0..<n).map { i in
            amplitude * Float(sin(2 * Double.pi * frequency * Double(i) / Double(SortformerMelFrontend.sampleRate)))
        }
    }

    @Test func frameCountFormula() {
        #expect(SortformerMelFrontend.frameCount(sampleCount: 0) == 0)
        #expect(SortformerMelFrontend.frameCount(sampleCount: 1) == 1)
        #expect(SortformerMelFrontend.frameCount(sampleCount: 159) == 1)
        #expect(SortformerMelFrontend.frameCount(sampleCount: 160) == 2)
        #expect(SortformerMelFrontend.frameCount(sampleCount: 16_000) == 101)
        let mel = frontend.compute([Float](repeating: 0, count: 16_000))
        #expect(mel.count == 101)
        #expect(mel.allSatisfy { $0.count == 128 })
        #expect(frontend.compute([]).isEmpty)
    }

    @Test func silenceGivesLogFloor() {
        let logFloor = log(SortformerMelFrontend.logGuard)
        #expect(abs(logFloor - (-16.635532)) < 1e-4)
        let mel = frontend.compute([Float](repeating: 0, count: 8_000))
        for row in mel {
            for v in row { #expect(abs(v - logFloor) < 1e-4) }
        }
    }

    @Test func oneKilohertzTonePeaksAtExpectedMelBin() throws {
        let mel = frontend.compute(tone(frequency: 1_000, seconds: 1))
        let middle = mel[mel.count / 2]
        let peak = try #require(middle.indices.max { middle[$0] < middle[$1] })
        // 1000 Hz is exactly FFT bin 32 at 31.25 Hz/bin.
        let column = frontend.filterbank.map { $0[32] }
        let expected = try #require(column.indices.max { column[$0] < column[$1] })
        #expect(abs(peak - expected) <= 1)
        let centres = SortformerMelFrontend.filterCenterFrequencies()
        #expect(abs(centres[peak] - 1_000) < 60)
        // Clearly above the silence floor.
        #expect(middle[peak] > log(SortformerMelFrontend.logGuard) + 10)
    }

    @Test func filterbankIsNonNegativeAndAreaNormalised() {
        let fb = frontend.filterbank
        #expect(fb.count == 128)
        #expect(fb.allSatisfy { $0.count == 257 })
        #expect(fb.allSatisfy { row in row.allSatisfy { $0 >= 0 } })
        // Every filter has some support on the FFT grid.
        #expect(fb.allSatisfy { row in row.contains { $0 > 0 } })
        let binHz = Double(SortformerMelFrontend.sampleRate) / Double(SortformerMelFrontend.nFFT)
        let knots = SortformerMelFrontend.melKnotFrequencies(melCount: 128, minFrequency: 0, maxFrequency: 8_000)
        var checked = 0
        for i in 0..<128 {
            let width = knots[i + 2] - knots[i]
            // Peak weight is the Slaney normaliser 2 / width.
            let peak = Double(fb[i].max() ?? 0)
            #expect(peak <= 2 / width + 1e-6)
            // Sampled area approximates 1 once the triangle spans enough FFT bins.
            if width >= 8 * binHz {
                let area = fb[i].reduce(0.0) { $0 + Double($1) } * binHz
                #expect(abs(area - 1) < 0.1)
                checked += 1
            }
        }
        #expect(checked >= 15)
    }

    @Test func melScaleRoundTrip() {
        for hz in [0.0, 200, 999, 1_000, 1_001, 4_000, 8_000] {
            #expect(abs(SortformerMelFrontend.melToHz(SortformerMelFrontend.hzToMel(hz)) - hz) < 1e-6)
        }
        #expect(abs(SortformerMelFrontend.hzToMel(1_000) - 15) < 1e-12)
    }

    @Test func frameRangesMatchWholeSignal() {
        var samples = tone(frequency: 440, seconds: 0.5)
        samples += tone(frequency: 2_500, seconds: 0.3, amplitude: 0.2)
        let whole = frontend.compute(samples)
        let ranges = [0..<7, 7..<31, 31..<whole.count]
        var stitched: [Float] = []
        for r in ranges { stitched += frontend.computeFrames(samples, range: r) }
        #expect(stitched == whole.flatMap { $0 })
        // Out-of-range requests are clamped.
        #expect(frontend.computeFrames(samples, range: whole.count..<(whole.count + 10)).isEmpty)
    }

    @Test func windowIsSymmetricHann() {
        let w = frontend.window
        #expect(w.count == 400)
        #expect(w[0] == 0)
        #expect(abs(w[399]) < 1e-7)
        for i in 0..<200 { #expect(abs(w[i] - w[399 - i]) < 1e-6) }
    }
}
