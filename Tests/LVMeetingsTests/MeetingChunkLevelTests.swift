import Foundation
import Testing
@testable import LVMeetings

@Suite struct MeetingChunkLevelTests {
    private func level(_ db: Float, frames: Int) -> [Float] {
        Array(repeating: pow(10, db / 20), count: frames * MeetingChunkLevel.frameSamples)
    }

    @Test func aSingleAudibleFrameKeepsAnOtherwiseSilentChunk() {
        let quiet = level(-61, frames: 500)
        #expect(MeetingChunkLevel.isSilent(quiet[...]))
        let voiced = quiet + level(-59, frames: 1)
        #expect(!MeetingChunkLevel.isSilent(voiced[...]))
        #expect(MeetingChunkLevel.isSilent([]))
    }

    @Test func aClickDoesNotCancelTheQuietMicBoostButNormalSpeechDoesForAMinute() {
        var track = MeetingChunkLevel.TrackLevel()
        track.hear(level(-10, frames: 1)[...])
        #expect(track.gain == 1)
        track.hear(level(-50, frames: 49)[...])
        #expect(abs(20 * log10(track.gain) - 30) < 0.01)
        track.hear(level(-31, frames: 2)[...])
        track.hear(level(-45, frames: 48)[...])
        #expect(track.gain == 1)
        track.hear(level(-45, frames: 59 * 50)[...])
        #expect(track.gain == 1)
        track.hear(level(-45, frames: 50)[...])
        #expect(abs(20 * log10(track.gain) - 25) < 0.01)
    }

    @Test func theNoiseFloorAndPeakLimitBoundGain() {
        var track = MeetingChunkLevel.TrackLevel()
        track.hear(level(-80, frames: 100)[...])
        #expect(track.gain == 1)
        var samples: [Float] = [0.02, -0.2]
        MeetingChunkLevel.raise(&samples, gain: 30)
        #expect(abs(samples[1] + 0.891) < 0.0001)
        var loud: [Float] = [0.02, -0.95]
        MeetingChunkLevel.raise(&loud, gain: 30)
        #expect(loud == [0.02, -0.95])
    }
}
