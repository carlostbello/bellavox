import CoreGraphics

/// Frame policy for the floating meeting capsule (pure; Cocoa screen coordinates, y up).
///
/// The capsule's **top-leading corner** is its anchor: the header (dot, timer, meters) sits at
/// the top-leading corner of the content, so growing on hover or when the timer gains an hour
/// digit extends the panel right/down and never slides the header under the pointer. (A
/// centre anchor moved the header by half the width change on every hover.)
///
/// - First placement: top centre of the preferred screen's visible frame.
/// - While dragging: sizes change around the panel's *current* top-leading corner; nothing is
///   committed, so a resize can't fight the drag.
/// - Drop: the dropped position is clamped onto a visible screen and committed as the anchor.
/// - Otherwise: every size is placed at the committed anchor, clamped for display only (an
///   expansion near a screen edge shifts inward, and collapsing returns to the anchor).
public struct CapsulePlacement: Equatable, Sendable {
    /// Committed top-leading corner (x = minX, y = maxY).
    public private(set) var anchor: CGPoint?
    public private(set) var dragging = false
    public var topMargin: CGFloat = 10

    public init() {}

    public mutating func beginDrag() {
        dragging = true
    }

    /// Commits where the capsule was dropped (clamped onto a visible screen) and returns the
    /// frame to apply.
    public mutating func endDrag(frame: CGRect, screens: [CGRect]) -> CGRect {
        dragging = false
        let clamped = Self.clamp(frame, to: screens)
        anchor = CGPoint(x: clamped.minX, y: clamped.maxY)
        return clamped
    }

    /// Frame for a content size, or nil for an empty size.
    public mutating func frame(for size: CGSize, current: CGRect?, screens: [CGRect], preferred: CGRect?) -> CGRect? {
        guard size.width > 0, size.height > 0 else { return nil }
        if dragging, let current {
            return CGRect(x: current.minX, y: current.maxY - size.height, width: size.width, height: size.height)
        }
        if anchor == nil {
            guard let screen = preferred ?? screens.first else { return nil }
            anchor = CGPoint(x: screen.midX - size.width / 2, y: screen.maxY - topMargin)
        }
        guard let anchor else { return nil }
        let frame = CGRect(x: anchor.x, y: anchor.y - size.height, width: size.width, height: size.height)
        return Self.clamp(frame, to: screens)
    }

    /// Moves `frame` (keeping its size) fully inside the visible screen it overlaps most, or the
    /// nearest screen when it overlaps none. Larger-than-screen frames pin to the top-leading.
    public static func clamp(_ frame: CGRect, to screens: [CGRect]) -> CGRect {
        guard !screens.isEmpty else { return frame }
        let screen = screens.max { overlap($0, frame) < overlap($1, frame) }.flatMap { overlap($0, frame) > 0 ? $0 : nil }
            ?? screens.min { distance($0, frame) < distance($1, frame) }!
        var result = frame
        if result.width >= screen.width { result.origin.x = screen.minX } else {
            result.origin.x = min(max(result.minX, screen.minX), screen.maxX - result.width)
        }
        if result.height >= screen.height { result.origin.y = screen.maxY - result.height } else {
            result.origin.y = min(max(result.minY, screen.minY), screen.maxY - result.height)
        }
        return result
    }

    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        return i.isNull ? 0 : i.width * i.height
    }

    private static func distance(_ screen: CGRect, _ frame: CGRect) -> CGFloat {
        let dx = max(screen.minX - frame.maxX, 0, frame.minX - screen.maxX)
        let dy = max(screen.minY - frame.maxY, 0, frame.minY - screen.maxY)
        return dx * dx + dy * dy
    }
}

/// When a hover-expanded capsule may collapse. Collapse is decided geometrically (pointer
/// outside the panel's real frame) after a short delay, never from a single exit event, so a
/// resize that moves the hover target under a stationary pointer can't cause enter/exit
/// oscillation. Hover is ignored while dragging and briefly after a drop.
public enum CapsuleHoverPolicy {
    public static let collapseDelay: Double = 0.25
    public static let postDragGrace: Double = 0.4
    /// Panel shrink is applied after the SwiftUI collapse animation, so the shrinking content is
    /// never clipped by an already-small window.
    public static let shrinkDelay: Double = 0.3

    public static func shouldCollapse(pointerInPanel: Bool, dragging: Bool, mouseButtonsDown: Bool, secondsSinceDragEnded: Double?) -> Bool {
        if pointerInPanel || dragging || mouseButtonsDown { return false }
        if let since = secondsSinceDragEnded, since < postDragGrace { return false }
        return true
    }

    /// Applies grows at once and defers shrinks: returns the size to apply now and the size
    /// (if any) to apply after `shrinkDelay`.
    public static func resizePlan(current: CGSize, target: CGSize, dragging: Bool) -> (now: CGSize, later: CGSize?) {
        if dragging || (target.width >= current.width && target.height >= current.height) { return (target, nil) }
        let now = CGSize(width: max(current.width, target.width), height: max(current.height, target.height))
        return (now, target)
    }
}
