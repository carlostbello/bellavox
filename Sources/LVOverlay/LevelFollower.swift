import Foundation

/// Hex rune_hud/dot_scope.rs and dot_scope/scope.rs. Feed one RMS sample per display frame;
/// the peak, room and voice envelopes advance in fixed 240 Hz simulation steps.
public struct LevelFollower: Sendable {
    public private(set) var level: Double = 0
    static let step = 1.0 / 240.0
    private static let maximumFrame = 0.25
    private static let voiceRise = 0.035
    private static let voiceFall = 0.095
    private var pending: Double = 0
    private var automatic = AutoLevel()

    public init() {}

    public static func loudness(_ rms: Float) -> Double {
        20 * log10((rms.isFinite ? max(Double(rms), 0) : 0) + 1e-6)
    }

    public mutating func advance(rms: Float, elapsed: Double) {
        guard elapsed.isFinite, elapsed > 0 else { return }
        let db = Self.loudness(rms)
        pending += min(elapsed, Self.maximumFrame)
        while pending >= Self.step {
            pending -= Self.step
            let raw = automatic.advance(db, elapsed: Self.step)
            let time = raw > level ? Self.voiceRise : Self.voiceFall
            level += (raw - level) * (1 - exp(-Self.step / time))
        }
    }
}

// Hex dot_scope.rs: the peak tracks the speaker and the room tracks the quiet underneath.
struct AutoLevel {
    private(set) var peak = -30.0
    private(set) var room = -55.0
    private static let noiseFloor = -60.0
    private static let minimumSpan = 16.0
    private static let peakRange = 24.0
    private static let roomMargin = 5.0
    private static let peakRise = 0.04
    private static let peakFall = 3.0
    private static let roomFall = 0.3
    private static let roomRise = 6.0

    mutating func advance(_ loudness: Double, elapsed h: Double) -> Double {
        let db = max(loudness, -120)
        let roomTime = db < room ? Self.roomFall : Self.roomRise
        room += (db - room) * (1 - exp(-h / roomTime))
        let lowest = max(room, Self.noiseFloor) + Self.minimumSpan
        let peakTarget = db > peak ? db : lowest
        let peakTime = db > peak ? Self.peakRise : Self.peakFall
        peak = max(lowest, peak + (peakTarget - peak) * (1 - exp(-h / peakTime)))
        let low = max(max(room, Self.noiseFloor) + Self.roomMargin, peak - Self.peakRange)
        return min(max((db - low) / max(peak - low, 1), 0), 1)
    }
}

/// Hex capture_capsule/mod.rs: instant rise, linear fall, and rounded bars.
public struct CapsuleBarFollower: Sendable {
    public private(set) var level: Double = 0
    private static let gain = 3.0
    private static let fall = 3.0
    private static let maximumFrame = 0.1
    public static let weights: [Double] = [0.6, 1, 0.75]

    public init() {}

    public mutating func advance(peak: Float, elapsed: Double) {
        let dt = elapsed.isFinite ? min(max(elapsed, 0), Self.maximumFrame) : 0
        let input = peak.isFinite ? min(max(Double(peak) * Self.gain, 0), 1) : 0
        level = max(input, level - dt * Self.fall)
    }

    public func height(for index: Int) -> Double {
        let weight = Self.weights[index]
        return (2 + weight * 3 + level * weight * 9).rounded()
    }

    public var opacity: Double {
        ((0.4 + 0.6 * min(level * Self.gain, 1)) * 20).rounded() / 20
    }
}
