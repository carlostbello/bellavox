// Reference cases from anomalyco/hex at 7a69efd.
import Foundation
import LVDSP
import Testing

@Suite struct HexPauseSegmenterTests {
    private func noise(_ milliseconds: Int, _ level: Float, seed: inout UInt32) -> [Float] {
        let amplitude = powf(10, level / 20) * sqrtf(3)
        return (0..<(milliseconds * 16)).map { _ in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return amplitude * (Float(seed >> 8) / Float(1 << 24) * 2 - 1)
        }
    }

    private func utterance(_ parts: [(Int, Int)], floor: Float) -> [Float] {
        var seed: UInt32 = 7
        var audio: [Float] = []
        func room(_ milliseconds: Int) {
            if floor.isFinite {
                audio += noise(milliseconds, floor, seed: &seed)
            } else {
                audio += Array(repeating: 0, count: milliseconds * 16)
            }
        }
        for (speech, pause) in parts {
            var remaining = speech
            while remaining > 0 {
                let burst = remaining <= 360 ? remaining : 240
                audio += noise(burst, -20, seed: &seed)
                remaining -= burst
                if remaining > 0 {
                    room(60)
                    remaining -= 60
                }
            }
            room(pause)
        }
        return audio
    }

    private func cuts(_ audio: [Float], chunk: Int, using initialSegmenter: PauseSegmenter = .init()) -> [Int] {
        var segmenter = initialSegmenter
        return stride(from: 0, to: audio.count, by: chunk).compactMap { start in
            segmenter.push(audio[start..<min(start + chunk, audio.count)]).map { $0 / 16 }
        }
    }

    @Test func cutsInTheMiddleOfAPauseAfterALongEnoughPiece() {
        let audio = utterance([(4_000, 1_000), (2_000, 0)], floor: -70)
        #expect(cuts(audio, chunk: 147) == [4_300])
    }

    @Test func shortPiecesWaitForALaterPause() {
        let audio = utterance([(800, 650), (800, 650), (2_000, 800), (500, 0)], floor: -70)
        #expect(cuts(audio, chunk: 320) == [5_200])
    }

    @Test func shortPausesSplitOnlyLongPieces() {
        let audio = utterance([(5_000, 400), (4_000, 400), (1_000, 0)], floor: -70)
        #expect(cuts(audio, chunk: 480) == [9_550])
    }

    @Test func noiseFloorAdaptsToRoomNoise() {
        let audio = utterance([(4_000, 1_000), (4_000, 1_000), (500, 0)], floor: -40)
        #expect(cuts(audio, chunk: 320).count == 2)
        var seed: UInt32 = 3
        #expect(cuts(noise(20_000, -40, seed: &seed), chunk: 320).isEmpty)
    }

    @Test func digitalSilenceCountsAsAPauseAndSpeechStillRegistersAfterIt() {
        let audio = utterance([(4_000, 1_000), (4_000, 2_000), (4_000, 1_000), (500, 0)], floor: -.infinity)
        let found = cuts(audio, chunk: 512)
        #expect(found.count == 3)
        #expect(found.prefix(2).elementsEqual([4_300, 9_300]))
    }

    @Test func leadingSilenceAloneNeverCuts() {
        let audio = Array(repeating: Float.zero, count: 16_000 * 5) + utterance([(2_000, 0)], floor: -70)
        #expect(cuts(audio, chunk: 320).isEmpty)
    }

    @Test func dictationSegmenterKeepsShortDictationsWholeAndCutsLongOnes() {
        let short = utterance([(4_000, 800), (4_000, 0)], floor: -70)
        #expect(cuts(short, chunk: 320, using: .forDictation()).isEmpty)
        let long = utterance([(12_500, 800), (13_000, 800), (4_000, 0)], floor: -70)
        #expect(cuts(long, chunk: 320, using: .forDictation()) == [12_830, 26_630])
    }

    @Test func meetingSegmenterIgnoresBriefBreathsAndSyncsPieceStart() {
        let audio = utterance([(3_500, 600), (4_400, 360), (1_500, 500), (2_000, 0)], floor: -70)
        var segmenter = PauseSegmenter.forMeeting()
        var found: [Int] = []
        for start in stride(from: 0, to: audio.count, by: 320) {
            if let cut = segmenter.push(audio[start..<min(start + 320, audio.count)]) {
                if cut < 6 * 16_000 {
                    segmenter.setPieceStart(0)
                } else {
                    found.append(cut / 16)
                }
            }
        }
        #expect(found == [10_600])
    }

    @Test(arguments: [
        ([(10_500, 800), (1_000, 0)], []),
        ([(12_500, 600), (1_000, 0)], []),
        ([(12_500, 660), (1_000, 0)], [12_830]),
        ([(18_500, 460), (1_000, 0)], []),
        ([(18_500, 480), (1_000, 0)], [18_740]),
    ])
    func dictationWaitsForClausePausesAndRelaxesAfterEighteenSeconds(example: (parts: [(Int, Int)], expected: [Int])) {
        #expect(cuts(utterance(example.parts, floor: -70), chunk: 320, using: .forDictation()) == example.expected)
    }
}
