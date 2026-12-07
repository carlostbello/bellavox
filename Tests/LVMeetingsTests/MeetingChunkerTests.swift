import Foundation
import LVCore
import Testing
@testable import LVMeetings

/// Hex src/meeting/transcript.rs chunker tests.
@Suite struct MeetingChunkerTests {
    private let rate = CanonicalAudio.sampleRateInt

    private func noise(_ milliseconds: Int, _ db: Float, _ seed: inout UInt32) -> [Float] {
        let amplitude = pow(10, db / 20) * sqrt(Float(3))
        return (0..<(milliseconds * rate / 1_000)).map { _ in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return amplitude * (Float(seed >> 8) / Float(1 << 24) * 2 - 1)
        }
    }

    private func utterance(_ parts: [(Int, Int)]) -> [Float] {
        var seed: UInt32 = 7
        var audio: [Float] = []
        for (spoken, pause) in parts {
            var remaining = spoken
            while remaining > 0 {
                let burst = remaining <= 360 ? remaining : 240
                audio += noise(burst, -20, &seed)
                remaining -= burst
                if remaining > 0 {
                    audio += noise(60, -70, &seed)
                    remaining -= 60
                }
            }
            audio += noise(pause, -70, &seed)
        }
        return audio
    }

    private func chunks(_ audio: [Float], block: Int, using chunker: inout MeetingChunker) -> [MeetingChunk] {
        var result = stride(from: 0, to: audio.count, by: block).flatMap {
            chunker.push(Array(audio[$0..<min(audio.count, $0 + block)]))
        }
        if let tail = chunker.finish() { result.append(tail) }
        return result
    }

    @Test(arguments: [1_024, 4_410, 16_000])
    func continuousSpeechUsesOverlappedHardCuts(block: Int) {
        var seed: UInt32 = 7
        let audio = noise(33_000, -20, &seed)
        var chunker = MeetingChunker(source: .systemAudio)
        let result = chunks(audio, block: block, using: &chunker)
        #expect(result.map { $0.start / rate } == [0, 12, 26])
        #expect(result.map { $0.overlap / rate } == [0, 2, 2])
        #expect(result.map { $0.tail / rate } == [2, 2, 0])
        #expect(result.map { $0.samples.count / rate } == [14, 16, 7])
        for chunk in result {
            #expect(chunk.samples.elementsEqual(audio[chunk.start..<chunk.end]))
        }
    }

    @Test func cutsAtFirstPauseAfterTarget() {
        let audio = utterance([(4_000, 800), (3_000, 800), (5_000, 800), (2_000, 0)])
        var chunker = MeetingChunker(source: .systemAudio)
        let result = chunks(audio, block: 1_024, using: &chunker)
        #expect(result.map(\.start) == [0, 8_040 * rate / 1_000])
        #expect(result.allSatisfy { $0.overlap == 0 && $0.tail == 0 })
    }

    @Test func choosesQuietestBreathAndKeepsPauseThresholdSynced() {
        var seed: UInt32 = 19
        let audio = utterance([(8_000, 0)]) + noise(260, -36, &seed) + utterance([(2_940, 0)])
            + noise(280, -58, &seed) + utterance([(3_520, 0)])
        var chunker = MeetingChunker(source: .systemAudio)
        let result = chunks(audio, block: 1_024, using: &chunker)
        #expect(result.count == 2)
        #expect(result.allSatisfy { $0.tail == 0 && $0.overlap == 0 })
        #expect((11_200...11_480).contains((result.last?.start ?? 0) * 1_000 / rate))
        let afterEarlyPause = chunks(utterance([(3_500, 650), (4_600, 500), (3_000, 0)]), block: 1_024, using: &chunker)
        #expect(afterEarlyPause.count == 2)
        #expect((8_750...9_250).contains((afterEarlyPause.last?.start ?? 0) * 1_000 / rate))
        #expect(afterEarlyPause.first?.tail == 0)
    }

    @Test func shortTrackFinishesInOneClipAndDropsSubminimumTail() {
        var chunker = MeetingChunker(source: .systemAudio)
        #expect(chunker.push([Float](repeating: 0, count: rate / 10)).isEmpty)
        #expect(chunker.finish() == nil)
        let audio = utterance([(5_000, 0)])
        let result = chunks(audio, block: 1_000, using: &chunker)
        #expect(result.map(\.start) == [0])
        #expect(result.first?.samples == audio)
    }

    @Test func onlySystemHandoffsCutAndFlickerIsIgnored() {
        var seed: UInt32 = 7
        let audio = noise(3_500, -20, &seed) + noise(120, -70, &seed) + noise(5_000, -20, &seed)
        let handoff = 3_950 * rate / 1_000
        var system = MeetingChunker(source: .systemAudio)
        system.noteFloorHandoff(at: handoff)
        let result = chunks(audio, block: 1_024, using: &system)
        #expect(result.count == 2)
        #expect(result.first?.end == 3_560 * rate / 1_000)
        #expect(result.first?.tail == 0)
        #expect(result.last?.overlap == 0)

        system.noteFloorHandoff(at: handoff)
        system.noteFloorHandoff(at: handoff + rate / 2)
        #expect(chunks(audio, block: 1_024, using: &system).count == 1)

        var mic = MeetingChunker(source: .microphone)
        mic.noteFloorHandoff(at: handoff)
        #expect(chunks(audio, block: 1_024, using: &mic).count == 1)
    }
}
