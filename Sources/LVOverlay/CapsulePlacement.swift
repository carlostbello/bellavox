import CoreGraphics
import Foundation

/// Hex meeting_capsules/stage.rs. The outline steers its pull over four spring substeps
/// when reversing in flight, so it keeps momentum without a jump in acceleration.
struct CapsuleTrack {
    private(set) var position: Double
    private(set) var velocity: Double = 0
    private var pull: Double
    private var target: Double
    private var ease = 0.0

    init(_ position: Double) {
        self.position = position
        self.pull = position
        self.target = position
    }

    mutating func advance(to target: Double, spring: OverlaySpring, elapsed: Double, rest: Double) {
        if position == target, velocity == 0 {
            self = Self(target)
            return
        }
        if target != self.target {
            let reach = spring.omega * abs(target - position)
            let carried = min(abs(velocity) / max(0.25 * reach, Double(Float.ulpOfOne)), 1)
            self.target = target
            ease = 0.03 * carried
        }
        let substeps = 4
        let h = elapsed / Double(substeps)
        for _ in 0..<substeps {
            pull = ease < 1e-4 ? target : target + (pull - target) * exp(-h / ease)
            (position, velocity) = spring.sample(position, velocity: velocity, toward: pull, elapsed: h)
        }
        if abs(position - target) < rest, abs(velocity) < rest * 20, abs(pull - target) < rest {
            self = Self(target)
        }
    }
}

public struct CapsuleOutline: Sendable {
    public struct Pose: Equatable, Sendable {
        public var size: CGSize
        public var veil: CGSize = .zero
        public var radius: CGFloat
    }

    private var width: CapsuleTrack
    private var height: CapsuleTrack
    private var radius: CapsuleTrack
    private var veil: CGSize = .zero

    public init(size: CGSize, expanded: Bool) {
        width = CapsuleTrack(size.width)
        height = CapsuleTrack(size.height)
        radius = CapsuleTrack(Self.radius(expanded))
    }

    private static func radius(_ expanded: Bool) -> Double { expanded ? 14 : 20 }

    public var pose: Pose {
        // Hex stage.rs: the outline and the layout it reveals agree at rest, on a 1/64-pt grid.
        func grid(_ value: Double) -> Double { (value * 64).rounded() / 64 }
        return Pose(size: CGSize(width: grid(width.position), height: grid(height.position)), veil: veil, radius: grid(radius.position))
    }

    public mutating func advance(to size: CGSize, expanded: Bool, elapsed: Double, reduced: Bool) {
        guard !reduced else {
            self = Self(size: size, expanded: expanded)
            return
        }
        let spring = size.width * size.height >= width.position * height.position ? OverlayMotion.capsuleOpen : OverlayMotion.capsuleClose
        // Cap a suspended display frame the same way Hex's stage clock does.
        let dt = min(max(elapsed, 0), 0.1)
        let widthSpring = OverlaySpring(spring.duration * OverlayMotion.capsuleWidthLead)
        width.advance(to: size.width, spring: widthSpring, elapsed: dt, rest: 0.01)
        height.advance(to: size.height, spring: spring, elapsed: dt, rest: 0.01)
        radius.advance(to: Self.radius(expanded), spring: spring, elapsed: dt, rest: 0.01)
        let ease = 1 - exp(-dt / 0.05)
        veil.width = Self.veil(veil.width, size: width.position, speed: width.velocity, ease: ease)
        veil.height = Self.veil(veil.height, size: height.position, speed: height.velocity, ease: ease)
    }

    private static func veil(_ current: Double, size: Double, speed: Double, ease: Double) -> Double {
        let target = max(0, min(abs(speed) * 0.035, 24, size / 2))
        let next = current + (target - current) * ease
        return target == 0 && next < 0.05 ? 0 : next
    }
}

/// Hex meeting_capsules/throw.rs, in Cocoa (y-up) coordinates.
public struct CapsuleThrow: Sendable {
    private static let velocityWindow = 0.08
    private static let minimumSampleTime = 0.008
    private static let maximumSpeed = 6000.0
    private static let deceleration = 0.998
    private static let settled = 0.5
    private var samples: [(time: Double, point: CGPoint)] = []

    public init() {}

    public mutating func record(_ point: CGPoint, at time: Double) {
        samples.append((time, point))
        while samples.count > 2, let first = samples.first, time - first.time > Self.velocityWindow {
            samples.removeFirst()
        }
    }

    public func velocity(at time: Double) -> CGPoint {
        guard let first = samples.first(where: { time - $0.time <= Self.velocityWindow }),
              let last = samples.last, last.time - first.time >= Self.minimumSampleTime else { return .zero }
        let dt = last.time - first.time
        let dx = (last.point.x - first.point.x) / dt
        let dy = (last.point.y - first.point.y) / dt
        let speed = hypot(dx, dy)
        let scale = speed > Self.maximumSpeed ? Self.maximumSpeed / speed : 1
        return CGPoint(x: dx * scale, y: dy * scale)
    }

    public static func coast(_ point: CGPoint, velocity: CGPoint) -> CGPoint {
        let multiplier = deceleration / (1 - deceleration) / 1_000
        return CGPoint(x: point.x + velocity.x * multiplier, y: point.y + velocity.y * multiplier)
    }

    public struct Glide: Sendable {
        public let start: CGPoint
        public let target: CGPoint
        public let velocity: CGPoint
        public let beganAt: Double

        public init(start: CGPoint, target: CGPoint, velocity: CGPoint, beganAt: Double) {
            self.start = start
            self.target = target
            self.velocity = velocity
            self.beganAt = beganAt
        }

        public func position(at time: Double) -> CGPoint? {
            let elapsed = time - beganAt
            let x = OverlayMotion.glide.sample(start.x, velocity: velocity.x, toward: target.x, elapsed: elapsed)
            let y = OverlayMotion.glide.sample(start.y, velocity: velocity.y, toward: target.y, elapsed: elapsed)
            let close = abs(x.position - target.x) <= settled && abs(y.position - target.y) <= settled
            let slow = abs(x.velocity) <= 10 * settled && abs(y.velocity) <= 10 * settled
            return close && slow ? nil : CGPoint(x: x.position, y: y.position)
        }
    }
}

public enum CapsulePlacement {
    public static let canvas = CGSize(width: 424, height: 320)
    public static let padding: CGFloat = 20
    public static let cornerMargin: CGFloat = 12

    public enum Anchor: Sendable {
        case topLeading, topTrailing, bottomLeading, bottomTrailing

        public var right: Bool { self == .topTrailing || self == .bottomTrailing }
        public var top: Bool { self == .topLeading || self == .topTrailing }

        public func plate(in canvas: CGRect, size: CGSize) -> CGRect {
            CGRect(
                x: right ? canvas.maxX - padding - size.width : canvas.minX + padding,
                y: top ? canvas.maxY - padding - size.height : canvas.minY + padding,
                width: size.width,
                height: size.height
            )
        }

        public func canvasOrigin(holding plate: CGRect) -> CGPoint {
            CGPoint(
                x: right ? plate.maxX + padding - canvas.width : plate.minX - padding,
                y: top ? plate.maxY + padding - canvas.height : plate.minY - padding
            )
        }

        public func restingCanvas(in screen: CGRect) -> CGPoint {
            CGPoint(
                x: right ? screen.maxX - cornerMargin + padding - canvas.width : screen.minX + cornerMargin - padding,
                y: top ? screen.maxY - cornerMargin + padding - canvas.height : screen.minY + cornerMargin - padding
            )
        }
    }

    /// BellaVox's default before the user throws the capsule to a corner.
    public static func initialCanvas(in screen: CGRect, plateWidth: CGFloat) -> CGPoint {
        Anchor.topLeading.canvasOrigin(holding: CGRect(x: screen.midX - plateWidth / 2, y: screen.maxY - 10, width: plateWidth, height: 0))
    }

    public static func nearestCorner(to point: CGPoint, in screen: CGRect) -> Anchor {
        if point.y >= screen.midY { return point.x >= screen.midX ? .topTrailing : .topLeading }
        return point.x >= screen.midX ? .bottomTrailing : .bottomLeading
    }

    /// Hex meeting_capsules/screen.rs: use the pointer's display or the display the drag
    /// started on if the pointer is in a gap, then use projected velocity within that display.
    public static func destinationScreen(pointer: CGPoint, screens: [CGRect], source: Int?) -> Int? {
        screens.firstIndex { $0.contains(pointer) } ?? source ?? screens.indices.first
    }
}
