import CoreGraphics

/// Hex rune_hud/hud_placement.rs: centre the padded window on a plate six points below
/// the menu bar, including displays whose fullscreen Spaces hide the menu bar.
public enum HUDPlacement {
    public static let canvas = CGSize(width: 320, height: 128)
    public static let plateHeight: CGFloat = 26
    public static let recordingWidth: CGFloat = 112
    public static let processingWidth: CGFloat = 76
    public static let startWidth: CGFloat = 30
    public static let menuBarGap: CGFloat = 6

    public static func origin(screen: CGRect, visible: CGRect, safeTop: CGFloat) -> CGPoint {
        let plateTop = min(visible.maxY, screen.maxY - safeTop) - menuBarGap
        return CGPoint(x: screen.midX - canvas.width / 2, y: plateTop - (plateHeight + canvas.height) / 2)
    }

    public static func screenIndex(pointer: CGPoint, screens: [CGRect], fallback: Int?) -> Int? {
        screens.firstIndex { $0.contains(pointer) } ?? fallback ?? screens.indices.first
    }
}

/// Hex rune_hud/rehome.rs: judge a stranded window only after the window server has
/// had time to apply the previous move. Reset once it arrives or the HUD hides.
public struct HUDRehome: Sendable {
    private var failed = 0
    private var sent: Double?
    static let maxAttempts = 8
    private static let initialSpacing = 0.15
    private static let maximumWait = 3.0

    public init() {}

    /// An activation-policy change can pin the window to the old Space while AppKit
    /// still reports it as active. Start a fresh repair budget.
    public mutating func reassert(at now: Double, visible: Bool) {
        self = Self()
        if visible { sent = now }
    }

    public mutating func shouldRehome(at now: Double, visible: Bool, onActiveSpace: Bool) -> Bool {
        guard visible else { return false }
        if onActiveSpace {
            self = Self()
            return false
        }
        if let sent {
            let wait = min(Self.initialSpacing * Double(1 << failed), Self.maximumWait)
            guard now - sent >= wait else { return false }
            failed += 1
            if failed == Self.maxAttempts { self.sent = nil }
        }
        guard failed < Self.maxAttempts else { return false }
        sent = now
        return true
    }
}
