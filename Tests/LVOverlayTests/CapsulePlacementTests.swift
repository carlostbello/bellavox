import CoreGraphics
import Testing
@testable import LVOverlay

// Geometry fixtures, not pointer input. Two displays like the host: a 3840x2040 main and a
// 2560x1410 display above it (Cocoa coordinates, y up).
private let main = CGRect(x: 0, y: 90, width: 3840, height: 2040)
private let upper = CGRect(x: 594, y: 2160, width: 2560, height: 1410)
private let screens = [main, upper]
private let collapsed = CGSize(width: 122, height: 32)
private let expanded = CGSize(width: 298, height: 91)

@Suite struct CapsulePlacementTests {
    @Test func firstPlacementIsTopCentreOfThePreferredScreen() throws {
        var p = CapsulePlacement()
        let fOpt1 = p.frame(for: collapsed, current: nil, screens: screens, preferred: main)
        let f = try #require(fOpt1)
        #expect(f.midX == main.midX)
        #expect(f.maxY == main.maxY - 10)
    }

    @Test func hoverExpandKeepsTheHeaderCornerFixedAndContainsTheCollapsedPill() throws {
        var p = CapsulePlacement()
        let smallOpt2 = p.frame(for: collapsed, current: nil, screens: screens, preferred: main)
        let small = try #require(smallOpt2)
        let bigOpt3 = p.frame(for: expanded, current: small, screens: screens, preferred: main)
        let big = try #require(bigOpt3)
        #expect(big.minX == small.minX && big.maxY == small.maxY, "header must not slide on hover")
        #expect(big.contains(small), "the pointer over the pill stays over the panel after expanding")
        // Repeated cycles never drift.
        for _ in 0..<50 {
            _ = p.frame(for: expanded, current: nil, screens: screens, preferred: main)
            let againOpt4 = p.frame(for: collapsed, current: nil, screens: screens, preferred: main)
        let again = try #require(againOpt4)
            #expect(again == small)
        }
    }

    @Test func timerWidthChangesDoNotMoveTheCapsule() throws {
        var p = CapsulePlacement()
        let aOpt5 = p.frame(for: CGSize(width: 122, height: 32), current: nil, screens: screens, preferred: main)
        let a = try #require(aOpt5)
        let bOpt6 = p.frame(for: CGSize(width: 136, height: 32), current: a, screens: screens, preferred: main)
        let b = try #require(bOpt6) // H:MM:SS
        #expect(a.origin == b.origin)
    }

    @Test func resizesDuringDragFollowThePanelAndDropCommits() throws {
        var p = CapsulePlacement()
        let startOpt7 = p.frame(for: collapsed, current: nil, screens: screens, preferred: main)
        let start = try #require(startOpt7)
        p.beginDrag()
        // The drag view moved the panel; a hover/timer resize arrives mid-drag.
        let moved = start.offsetBy(dx: -400, dy: -300)
        let midOpt8 = p.frame(for: expanded, current: moved, screens: screens, preferred: main)
        let mid = try #require(midOpt8)
        #expect(mid.minX == moved.minX && mid.maxY == moved.maxY, "a resize must not snap the panel back mid-drag")
        let dropped = p.endDrag(frame: mid.offsetBy(dx: -50, dy: 0), screens: screens)
        // After the drop, collapse/expand and ticks stay at the dropped corner.
        let afterOpt9 = p.frame(for: collapsed, current: dropped, screens: screens, preferred: main)
        let after = try #require(afterOpt9)
        #expect(after.minX == dropped.minX && after.maxY == dropped.maxY)
    }

    @Test func dropOutsideEveryScreenComesBackOnScreen() throws {
        var p = CapsulePlacement()
        let startOpt10 = p.frame(for: collapsed, current: nil, screens: screens, preferred: main)
        let start = try #require(startOpt10)
        p.beginDrag()
        let lost = CGRect(x: 7315, y: 7285, width: 122, height: 32) // measured before the fix
        let dropped = p.endDrag(frame: lost, screens: screens)
        #expect(screens.contains { $0.contains(dropped) })
        _ = start
        let expandedAfterOpt11 = p.frame(for: expanded, current: dropped, screens: screens, preferred: main)
        let expandedAfter = try #require(expandedAfterOpt11)
        #expect(screens.contains { $0.contains(expandedAfter) })
    }

    @Test func dropOnTheSecondDisplayStaysThere() throws {
        var p = CapsulePlacement()
        _ = p.frame(for: collapsed, current: nil, screens: screens, preferred: main)
        p.beginDrag()
        let onUpper = CGRect(x: 1000, y: 3000, width: 122, height: 32)
        #expect(p.endDrag(frame: onUpper, screens: screens) == onUpper)
        let fOpt12 = p.frame(for: expanded, current: onUpper, screens: screens, preferred: main)
        let f = try #require(fOpt12)
        #expect(upper.contains(f) && f.minX == 1000)
    }

    @Test func expandingAtAScreenEdgeShiftsInwardButStillContainsThePillAndCollapsesBack() throws {
        var p = CapsulePlacement()
        _ = p.frame(for: collapsed, current: nil, screens: screens, preferred: main)
        p.beginDrag()
        let edge = p.endDrag(frame: CGRect(x: main.maxX - 122, y: main.minY, width: 122, height: 32), screens: screens)
        let bigOpt13 = p.frame(for: expanded, current: edge, screens: screens, preferred: main)
        let big = try #require(bigOpt13)
        #expect(main.contains(big))
        #expect(big.contains(edge), "edge clamping must keep the pill under the pointer")
        let backOpt14 = p.frame(for: collapsed, current: big, screens: screens, preferred: main)
        let back = try #require(backOpt14)
        #expect(back == edge, "collapse returns to the committed drop, not the clamped expansion")
    }

    @Test func partlyOffscreenDropStraddlingDisplaysPicksTheMostOverlapped() {
        let straddle = CGRect(x: 3800, y: 500, width: 122, height: 32)
        let clamped = CapsulePlacement.clamp(straddle, to: screens)
        #expect(clamped.maxX == main.maxX && clamped.minY == 500)
    }
}

@Suite struct CapsuleHoverPolicyTests {
    @Test func collapseNeedsThePointerReallyOutside() {
        #expect(!CapsuleHoverPolicy.shouldCollapse(pointerInPanel: true, dragging: false, mouseButtonsDown: false, secondsSinceDragEnded: nil),
                "a spurious exit while the pointer is inside the panel must not collapse")
        #expect(CapsuleHoverPolicy.shouldCollapse(pointerInPanel: false, dragging: false, mouseButtonsDown: false, secondsSinceDragEnded: nil))
    }

    @Test func noCollapseDuringOrJustAfterDragOrWithAButtonDown() {
        #expect(!CapsuleHoverPolicy.shouldCollapse(pointerInPanel: false, dragging: true, mouseButtonsDown: true, secondsSinceDragEnded: nil))
        #expect(!CapsuleHoverPolicy.shouldCollapse(pointerInPanel: false, dragging: false, mouseButtonsDown: true, secondsSinceDragEnded: nil))
        #expect(!CapsuleHoverPolicy.shouldCollapse(pointerInPanel: false, dragging: false, mouseButtonsDown: false, secondsSinceDragEnded: 0.1))
        #expect(CapsuleHoverPolicy.shouldCollapse(pointerInPanel: false, dragging: false, mouseButtonsDown: false, secondsSinceDragEnded: 1))
    }

    @Test func growsApplyAtOnceShrinksWaitForTheAnimation() {
        let grow = CapsuleHoverPolicy.resizePlan(current: collapsed, target: expanded, dragging: false)
        #expect(grow.now == expanded && grow.later == nil)
        let shrink = CapsuleHoverPolicy.resizePlan(current: expanded, target: collapsed, dragging: false)
        #expect(shrink.now == expanded && shrink.later == collapsed)
        let mixed = CapsuleHoverPolicy.resizePlan(current: CGSize(width: 300, height: 40), target: CGSize(width: 200, height: 90), dragging: false)
        #expect(mixed.now == CGSize(width: 300, height: 90) && mixed.later == CGSize(width: 200, height: 90))
        let dragging = CapsuleHoverPolicy.resizePlan(current: expanded, target: collapsed, dragging: true)
        #expect(dragging.now == collapsed && dragging.later == nil)
    }
}
