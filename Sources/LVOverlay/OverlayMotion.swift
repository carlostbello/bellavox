import Foundation

/// Hex rune_hud/spring.rs. Duration and bounce use SwiftUI's spring parameters.
public struct OverlaySpring: Equatable, Sendable {
    public let duration: Double
    public let bounce: Double

    public init(_ duration: Double, _ bounce: Double = 0) {
        self.duration = duration
        self.bounce = bounce
    }

    public var omega: Double { 2 * .pi / max(duration, 0.01) }

    public var damping: Double {
        bounce >= 0 ? max(1 - bounce, 0) : 1 / max(1 + bounce, 0.01)
    }

    public var withoutBounce: Self { Self(duration) }

    /// State propagation for all three damping regimes, with continuous velocity across retargets.
    public func sample(_ position: Double, velocity: Double, toward target: Double, elapsed dt: Double) -> (position: Double, velocity: Double) {
        guard dt.isFinite, dt > 0 else { return (position, velocity) }
        let w = omega
        let z = damping
        let x = position - target
        let v = velocity
        let tolerance = 1e-4
        if z < 1 - tolerance {
            let decay = z * w
            let damped = w * sqrt(1 - z * z)
            let envelope = exp(-decay * dt)
            let cosine = cos(damped * dt)
            let sineOverFrequency = sin(damped * dt) / damped
            return (
                target + envelope * (x * (cosine + decay * sineOverFrequency) + v * sineOverFrequency),
                envelope * (-x * w * w * sineOverFrequency + v * (cosine - decay * sineOverFrequency))
            )
        }
        if z > 1 + tolerance {
            let sum = z + sqrt(z * z - 1)
            let slow = -w / sum
            let fast = -w * sum
            let denominator = slow - fast
            let a = exp(slow * dt)
            let b = exp(fast * dt)
            let p00 = (-fast * a + slow * b) / denominator
            let p01 = (a - b) / denominator
            let p10 = slow * fast * (b - a) / denominator
            let p11 = (slow * a - fast * b) / denominator
            return (target + p00 * x + p01 * v, p10 * x + p11 * v)
        }
        let envelope = exp(-w * dt)
        let c = v + w * x
        return (target + (x + c * dt) * envelope, (v - w * c * dt) * envelope)
    }
}

public enum OverlayMotion {
    // Hex rune_hud/spring.rs, capture_capsule/tuning.rs and dictation/indicator.rs.
    public static let morph = OverlaySpring(0.30, 0.15)
    public static let hudIn = OverlaySpring(0.30, 0.10)
    public static let hudOut = OverlaySpring(0.24)
    public static let hudReduced = OverlaySpring(0.16)
    public static let hudHiddenScale = 0.92
    public static let blur = 3.0
    public static let doneHold = 0.10
    public static let doneWipe = 0.30
    public static let failedHold = 0.60

    // Hex meeting_capsules/stage.rs, throw.rs and BellaVox's offer lifetimes.
    public static let capsuleOpen = OverlaySpring(0.28)
    public static let capsuleClose = OverlaySpring(0.24)
    public static let capsuleWidthLead = 0.82
    public static let capsuleIn = OverlaySpring(0.20)
    public static let capsuleOut = OverlaySpring(0.16)
    public static let capsuleReduced = OverlaySpring(0.18)
    public static let capsuleHiddenScale = 0.96
    public static let stagger = 0.025
    public static let glide = OverlaySpring(0.32)
    public static let offerLifetime: Duration = .seconds(45)
    public static let cardLifetime: Duration = .seconds(90)
    public static let flashLifetime: Duration = .seconds(1.5)

    // Keep health and elapsed updates at the same cadence as the elapsed clock.
    public static let meetingClockInterval = 1.0

    // Hex capture_capsule/mod.rs.
    public static let breathPeriod = 1.6
    public static let spinnerPeriod = 1.0
    public static let spinnerCount = 8

    public static func recordingDot(at elapsed: Double, reduced: Bool) -> (scale: Double, ringScale: Double, ringOpacity: Double) {
        let phase = max(0, elapsed).truncatingRemainder(dividingBy: breathPeriod) / breathPeriod
        let breath = 0.5 + 0.5 * cos(2 * .pi * phase)
        return (reduced ? 1 : 0.78 + 0.22 * breath, (4 + 6 * phase) / 10, reduced ? 0 : 0.34 * pow(1 - phase, 2))
    }

    public static func spinnerOpacity(dot: Int, elapsed: Double) -> Double {
        let head = elapsed.truncatingRemainder(dividingBy: spinnerPeriod) / spinnerPeriod * Double(spinnerCount)
        let phase = (head - Double(dot) + Double(spinnerCount)).truncatingRemainder(dividingBy: Double(spinnerCount))
        return min(max(1 - phase / 7.5, 0.18), 1)
    }

    // Hex dot_scope/scope.rs: the wipe spreads outward from the middle, then clears the field.
    public static func wipeFraction(at elapsed: Double) -> Double {
        let t = min(max(elapsed / doneWipe, 0), 1)
        return t * t * (3 - 2 * t)
    }

    public static func wipeLight(distance: Double, front: Double) -> Double {
        let keep = min(max((distance - (front - 12)) / 10, 0), 1)
        return 0.5 * keep * keep * (3 - 2 * keep)
    }

}
