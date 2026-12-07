import Foundation
import Testing
@testable import LVOverlay

@Suite struct LevelFollowerTests {
    // Hex rune_hud/dot_scope.rs.
    @Test func rmsConvertsToDecibelsWithAFiniteSilenceFloor() {
        #expect(LevelFollower.loudness(0) == -120)
        #expect(abs(LevelFollower.loudness(0.01) - -40) < 0.001)
        #expect(abs(LevelFollower.loudness(0.1) - -20) < 0.001)
        #expect(LevelFollower.loudness(.nan) == -120)
    }

    @Test func autoLevelMovesQuietAndLoudMicrophonesAlike() {
        func speech(peak: Double, room: Double) -> Double {
            var automatic = AutoLevel()
            var levels: [Double] = []
            for index in 0..<(6 * 240) {
                let syllable = max(0, sin(2 * .pi * 4 * Double(index) / 240))
                let db = room + (peak - room) * sqrt(syllable)
                let level = automatic.advance(db, elapsed: LevelFollower.step)
                if index >= 4 * 240 { levels.append(level) }
            }
            return levels.sorted()[levels.count * 9 / 10]
        }
        #expect(speech(peak: -36, room: -58) > 0.8)
        #expect(speech(peak: -14, room: -50) > 0.8)
    }

    @Test func fanNoiseAndSilenceNeverBecomeSpeech() {
        var automatic = AutoLevel()
        var quiet = AutoLevel()
        var last = 1.0
        var floor = 1.0
        for _ in 0..<(20 * 240) {
            last = automatic.advance(-48, elapsed: LevelFollower.step)
            floor = quiet.advance(-90, elapsed: LevelFollower.step)
        }
        #expect(last < 0.05)
        #expect(automatic.peak >= automatic.room + 16 - 0.01)
        #expect(floor == 0)
        #expect(quiet.peak >= -44 - 0.01)
    }

    // Hex dot_scope/scope.rs: once the fixed steps are applied, the voice is
    // the same across display rates even when the input switches within a second.
    @Test func voiceFollowsFixedStepsAtDifferentDisplayRates() {
        func envelope(hz: Int) -> (loud: Double, settled: Double) {
            var follower = LevelFollower()
            for _ in 0..<(hz / 4) { follower.advance(rms: 0.04, elapsed: 1 / Double(hz)) }
            let loud = follower.level
            for _ in 0..<(hz / 4) { follower.advance(rms: 0, elapsed: 1 / Double(hz)) }
            return (loud, follower.level)
        }
        let slow = envelope(hz: 60)
        let fast = envelope(hz: 120)
        #expect(slow.loud > 0.95)
        #expect(slow.settled < 0.1)
        #expect(abs(slow.loud - fast.loud) < 1e-8)
        #expect(abs(slow.settled - fast.settled) < 1e-8)
    }

    // Hex capture_capsule/mod.rs.
    @Test func capsuleBarsRiseInstantlyAndDropAtThreePerSecond() {
        var bars = CapsuleBarFollower()
        bars.advance(peak: 1, elapsed: 1.0 / 60)
        #expect(bars.level == 1)
        #expect(bars.height(for: 1) == 14)
        bars.advance(peak: 0, elapsed: 0.1)
        #expect(abs(bars.level - 0.7) < 1e-8)
        for _ in 0..<3 { bars.advance(peak: 0, elapsed: 0.1) }
        #expect(bars.level == 0)
        #expect(bars.opacity == 0.4)
        #expect(bars.height(for: 0) < bars.height(for: 1))
    }
}
