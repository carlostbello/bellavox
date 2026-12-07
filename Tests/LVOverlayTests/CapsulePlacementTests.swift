import CoreGraphics
import Testing
@testable import LVOverlay

// Geometry fixtures in Cocoa coordinates: a second display above the main display.
private let main = CGRect(x: 0, y: 90, width: 3840, height: 2040)
private let upper = CGRect(x: 594, y: 2160, width: 2560, height: 1410)
private let compact = CGSize(width: 148, height: 36)
private let expanded = CGSize(width: 252, height: 227)

@Suite struct CapsulePlacementTests {
    @Test func startsUnderMenuBarAtTheCentreOfThePreferredScreen() {
        let frame = CGRect(origin: CapsulePlacement.initialCanvas(in: upper, plateWidth: compact.width), size: CapsulePlacement.canvas)
        let plate = CapsulePlacement.Anchor.topLeading.plate(in: frame, size: compact)
        #expect(plate.midX == upper.midX)
        #expect(plate.maxY == upper.maxY - 10)
    }

    @Test(arguments: [CapsulePlacement.Anchor.topLeading, .topTrailing, .bottomLeading, .bottomTrailing])
    func expandedPlateGrowsInwardWithoutMovingTheCanvas(anchor: CapsulePlacement.Anchor) {
        let frame = CGRect(origin: anchor.restingCanvas(in: main), size: CapsulePlacement.canvas)
        let small = anchor.plate(in: frame, size: compact)
        let big = anchor.plate(in: frame, size: expanded)
        #expect(big.contains(small))
        #expect(main.contains(big))
        #expect(frame.insetBy(dx: 12, dy: 12).contains(big), "leave room for the shadow")
    }

    @Test func changingAnchorOnReleasePreservesThePlatePosition() {
        let frame = CGRect(x: 1000, y: 1200, width: CapsulePlacement.canvas.width, height: CapsulePlacement.canvas.height)
        let plate = CapsulePlacement.Anchor.topLeading.plate(in: frame, size: expanded)
        let anchor = CapsulePlacement.Anchor.bottomTrailing
        let adjusted = CGRect(origin: anchor.canvasOrigin(holding: plate), size: CapsulePlacement.canvas)
        #expect(anchor.plate(in: adjusted, size: expanded) == plate)
    }

    @Test func throwChoosesThePointerDisplayAndCoastsTowardItsCorner() {
        let release = CGPoint(x: upper.midX - 30, y: upper.midY + 30)
        let coast = CapsuleThrow.coast(release, velocity: CGPoint(x: 1_200, y: 0))
        #expect(CapsulePlacement.destinationScreen(pointer: release, screens: [main, upper], source: 0) == 1)
        #expect(CapsulePlacement.nearestCorner(to: coast, in: upper) == .topTrailing)
        let offscreen = CGPoint(x: 7300, y: 7200)
        #expect(CapsulePlacement.destinationScreen(pointer: offscreen, screens: [main, upper], source: 1) == 1)
    }

    // Hex meeting_capsules/throw.rs.
    @Test func throwVelocityReadsRecentSamplesAndStopsWhenHeld() {
        var motion = CapsuleThrow()
        for frame in 0...10 {
            motion.record(CGPoint(x: -16 * frame, y: 0), at: Double(frame) * 0.016)
        }
        #expect(abs(motion.velocity(at: 0.16).x + 1000) < 0.001)
        #expect(motion.velocity(at: 0.26) == .zero)
    }

    @Test func glideLeavesAtReleaseSpeedAndEndsInTheCorner() throws {
        let start = CGPoint(x: 300, y: -30)
        let glide = CapsuleThrow.Glide(start: start, target: .zero, velocity: CGPoint(x: -500, y: 60), beganAt: 1)
        #expect(glide.position(at: 1) == start)
        let early = try #require(glide.position(at: 1.001))
        #expect(early.x < start.x - 0.5 && early.x > start.x - 0.6)
        let middle = try #require(glide.position(at: 1.2))
        #expect(middle.x > 0 && middle.x < 40)
        #expect(glide.position(at: 2) == nil)
    }

    // Hex meeting_capsules/stage.rs: width leads; an interruption carries on briefly then turns.
    @Test func widthLeadsAndReversalKeepsMomentum() {
        var outline = CapsuleOutline(size: compact, expanded: false)
        let step = 1.0 / 60.0
        for _ in 0..<6 {
            outline.advance(to: expanded, expanded: true, elapsed: step, reduced: false)
            let size = outline.pose.size
            #expect((size.width - compact.width) / (expanded.width - compact.width) >
                    (size.height - compact.height) / (expanded.height - compact.height))
        }
        let before = outline.pose.size.width
        outline.advance(to: compact, expanded: false, elapsed: step, reduced: false)
        #expect(outline.pose.size.width > before)
        var widths = [outline.pose.size.width]
        for _ in 0..<90 {
            outline.advance(to: compact, expanded: false, elapsed: step, reduced: false)
            widths.append(outline.pose.size.width)
        }
        if let peak = widths.indices.max(by: { widths[$0] < widths[$1] }) {
            #expect(zip(widths[peak...], widths.dropFirst(peak + 1)).allSatisfy { $0 >= $1 })
        }
        #expect(outline.pose.size == compact)
        #expect(outline.pose.veil == .zero)
    }

    // Hex capture_capsule/tests/motion.rs: every drawn rect stays inside its panel and settles.
    @Test func motionStaysInsideTheFixedCanvasAndReducedMotionLandsImmediately() {
        var outline = CapsuleOutline(size: compact, expanded: false)
        let canvas = CGRect(origin: .zero, size: CapsulePlacement.canvas)
        for frame in 0..<90 {
            outline.advance(to: expanded, expanded: true, elapsed: 1.0 / 60, reduced: false)
            let plate = CapsulePlacement.Anchor.topLeading.plate(in: canvas, size: outline.pose.size)
            #expect(canvas.insetBy(dx: 12, dy: 12).contains(plate))
            if frame == 0 { #expect(plate.width - compact.width < 40) }
        }
        #expect(outline.pose.size == expanded)
        outline.advance(to: compact, expanded: false, elapsed: 1.0 / 60, reduced: true)
        #expect(outline.pose.size == compact)
        #expect(outline.pose.veil == .zero)
    }
}
