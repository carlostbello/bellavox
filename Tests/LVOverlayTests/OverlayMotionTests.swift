import CoreGraphics
import Foundation
import Testing
@testable import LVOverlay

@Suite struct OverlaySpringTests {
    // Hex rune_hud/spring.rs.
    @Test func durationAndBounceMapToDampedOscillatorParameters() {
        #expect(abs(OverlaySpring(0.25).omega - 2 * .pi / 0.25) < 1e-4)
        #expect(OverlaySpring(0.25).damping == 1)
        #expect(abs(OverlayMotion.morph.damping - 0.85) < 1e-5)
        #expect(OverlaySpring(0.30, -0.2).damping > 1)
    }

    @Test(arguments: [OverlaySpring(0.25), OverlayMotion.morph, OverlaySpring(0.35, -0.25)])
    func splittingTimePreservesPositionAndVelocity(spring: OverlaySpring) {
        let direct = spring.sample(-2.5, velocity: 4, toward: 6, elapsed: 0.034)
        let first = spring.sample(-2.5, velocity: 4, toward: 6, elapsed: 0.013)
        let split = spring.sample(first.position, velocity: first.velocity, toward: 6, elapsed: 0.021)
        #expect(abs(direct.position - split.position) < 2e-4)
        #expect(abs(direct.velocity - split.velocity) < 2e-4)
    }

    @Test(arguments: [OverlaySpring(0.25), OverlayMotion.morph, OverlaySpring(0.35, -0.25)])
    func trajectoryMatchesAt60And240FramesPerSecond(spring: OverlaySpring) {
        func simulate(at hz: Int) -> (position: Double, velocity: Double) {
            var state = (position: 0.0, velocity: 0.0)
            for _ in 0..<(hz / 2) {
                state = spring.sample(state.position, velocity: state.velocity, toward: 1, elapsed: 1.0 / Double(hz))
            }
            return state
        }
        let slow = simulate(at: 60)
        let fast = simulate(at: 240)
        #expect(abs(slow.position - fast.position) < 1e-4)
        #expect(abs(slow.velocity - fast.velocity) < 1e-3)
    }

    @Test func retargetingCarriesMomentumAndZeroElapsedChangesNothing() {
        let spring = OverlaySpring(0.3)
        let before = spring.sample(0, velocity: 0, toward: 1, elapsed: 0.08)
        #expect(before.position > 0.1 && before.position < 0.9)
        #expect(before.velocity > 0.5)
        let retargeted = spring.sample(before.position, velocity: before.velocity, toward: 0, elapsed: 0.001)
        #expect(retargeted.position > before.position)
        let unchanged = spring.sample(before.position, velocity: before.velocity, toward: 0, elapsed: 0)
        #expect(unchanged.position == before.position && unchanged.velocity == before.velocity)
    }

    // Hex capture_capsule/mod.rs and dictation/indicator.rs.
    @Test func dotBreathesAndTheRingExpandsBeforeTheNextBeat() {
        let start = OverlayMotion.recordingDot(at: 0, reduced: false)
        let midpoint = OverlayMotion.recordingDot(at: 0.8, reduced: false)
        let restart = OverlayMotion.recordingDot(at: 1.6, reduced: false)
        let reduced = OverlayMotion.recordingDot(at: 0.8, reduced: true)
        #expect(start.scale > midpoint.scale && start.scale == restart.scale)
        #expect(midpoint.ringScale > start.ringScale && midpoint.ringOpacity < start.ringOpacity)
        #expect(reduced.scale == 1 && reduced.ringOpacity == 0)
        #expect(OverlayMotion.spinnerOpacity(dot: 0, elapsed: 0) == 1)
        #expect(OverlayMotion.spinnerOpacity(dot: 1, elapsed: 1.0 / 8) == 1)
    }

    @Test func doneCollapseBeginsWhileTheWipeIsInProgress() {
        #expect(OverlayMotion.wipeFraction(at: 0) == 0)
        let atExit = OverlayMotion.wipeFraction(at: OverlayMotion.doneHold)
        #expect(atExit > 0 && atExit < 0.5)
        #expect(OverlayMotion.wipeFraction(at: OverlayMotion.doneWipe) == 1)
        #expect(OverlayMotion.doneHold + OverlayMotion.hudOut.duration >= OverlayMotion.doneWipe)
    }
}

@Suite struct HUDPlacementTests {
    @Test func usesPointerDisplayAndRespectsFullscreenNotch() {
        let left = CGRect(x: -1440, y: 90, width: 1440, height: 900)
        let right = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let pointer = CGPoint(x: -40, y: 400)
        #expect(HUDPlacement.screenIndex(pointer: pointer, screens: [left, right], fallback: 1) == 0)
        #expect(HUDPlacement.screenIndex(pointer: CGPoint(x: -2000, y: 0), screens: [left, right], fallback: 1) == 1)
        let origin = HUDPlacement.origin(screen: right, visible: right, safeTop: 32)
        #expect(origin.x + HUDPlacement.canvas.width / 2 == right.midX)
        #expect(origin.y + (HUDPlacement.canvas.height + HUDPlacement.plateHeight) / 2 == right.maxY - 32 - 6)
    }

    // Hex rune_hud/rehome.rs: repairs wait for the window server and reset once observed active.
    @Test func repairsWaitAndOnlySpendEightAttemptsPerStranding() {
        var rehome = HUDRehome()
        func repair(_ now: Double, visible: Bool = true, onActiveSpace: Bool = false) -> Bool {
            rehome.shouldRehome(at: now, visible: visible, onActiveSpace: onActiveSpace)
        }
        #expect(repair(0))
        #expect(!repair(0.149))
        #expect(!repair(0.2, visible: false))
        #expect(repair(0.2))
        #expect(!repair(0.4))
        for step in 1...6 {
            #expect(repair(Double(step * 4)))
        }
        #expect(!repair(28))
        #expect(!repair(35))
        #expect(!repair(36, onActiveSpace: true))
        #expect(repair(37))
    }
}
