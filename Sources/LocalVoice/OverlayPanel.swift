import AppKit
import SwiftUI

/// Borderless, non-activating floating panel shared by every overlay (HUD, meeting capsule,
/// Paste Last picker). It never activates Local Voice, joins all Spaces and full-screen apps,
/// and requests exclusion from capture while `hiddenFromCapture` is on.
///
/// `acceptsKey` is true only for the picker, which needs typing and arrow keys; a non-activating
/// panel can become key without stealing activation from the app the user is working in, so
/// Paste Last still targets that app once the picker closes.
final class OverlayPanel: NSPanel {
    private let acceptsKey: Bool

    init(size: NSSize, acceptsKey: Bool) {
        self.acceptsKey = acceptsKey
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .statusBar
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = !acceptsKey
    }

    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }

    /// Some capture methods ignore `.none`; this preference is not a privacy guarantee.
    var hiddenFromCapture: Bool {
        get { sharingType == .none }
        set { sharingType = newValue ? .none : .readOnly }
    }
}

/// On some macOS versions, a realized window can't be made shareable again after `.none`.
/// If AppKit rejects the change, move the existing view into a fresh panel at the same location.
@MainActor
func updateOverlaySharing<Panel: NSPanel>(_ panel: Panel, hidden: Bool, makePanel: () -> Panel) -> Panel {
    let sharing: NSWindow.SharingType = hidden ? .none : .readOnly
    guard panel.sharingType != sharing else { return panel }
    panel.sharingType = sharing
    guard panel.sharingType != sharing else { return panel }

    let replacement = makePanel()
    replacement.sharingType = sharing
    replacement.ignoresMouseEvents = panel.ignoresMouseEvents
    replacement.setFrame(panel.frame, display: false)
    let content = panel.contentView
    let delegate = panel.delegate
    let visible = panel.isVisible
    let key = panel.isKeyWindow
    panel.delegate = nil
    panel.orderOut(nil)
    panel.contentView = nil
    replacement.contentView = content
    if key {
        replacement.makeKeyAndOrderFront(nil)
    } else if visible {
        replacement.orderFrontRegardless()
    }
    replacement.delegate = delegate
    return replacement
}

/// Display name and icon for an app bundle identifier, resolved locally through Launch Services
/// and cached for the session.
@MainActor
enum AppDisplay {
    private static var names: [String: String] = [:]
    private static var icons: [String: NSImage] = [:]

    static func name(for bundleID: String?) -> String? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        if let cached = names[bundleID] { return cached }
        var name = bundleID
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let display = FileManager.default.displayName(atPath: url.path)
            name = display.hasSuffix(".app") ? String(display.dropLast(4)) : display
        }
        names[bundleID] = name
        return name
    }

    static func icon(for bundleID: String?) -> NSImage? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        if let cached = icons[bundleID] { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icons[bundleID] = icon
        return icon
    }
}

/// `MM:SS`, or `H:MM:SS` from one hour on.
enum ElapsedFormat {
    static func string(_ seconds: TimeInterval) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds)) : 0
        let h = total / 3600, m = total % 3600 / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

/// Small app icon + name, used by the history list and the Paste Last picker.
struct AppBadge: View {
    let bundleID: String?

    var body: some View {
        if let name = AppDisplay.name(for: bundleID) {
            HStack(spacing: 4) {
                if let icon = AppDisplay.icon(for: bundleID) {
                    Image(nsImage: icon).resizable().frame(width: 14, height: 14)
                }
                Text(name).lineLimit(1)
            }
        }
    }
}

/// Transparent AppKit view that moves its (borderless overlay) window when dragged and reports a
/// plain click otherwise. Native mouse tracking is used because the SwiftUI hosting view swallows
/// mouse-downs, so `isMovableByWindowBackground` never fires. Place it as an `.overlay` over a
/// non-interactive area only (it takes every click inside its bounds). It never makes the panel
/// key or activates the app.
struct PanelDragRegion: NSViewRepresentable {
    var onClick: () -> Void = {}
    var onDragBegan: () -> Void = {}
    var onDragEnded: () -> Void = {}

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.onClick = onClick
        view.onDragBegan = onDragBegan
        view.onDragEnded = onDragEnded
        return view
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.onClick = onClick
        view.onDragBegan = onDragBegan
        view.onDragEnded = onDragEnded
    }

    final class DragView: NSView {
        var onClick: () -> Void = {}
        /// Fires once when a press turns into a drag (past the click slop), before the first
        /// move, so the owner can stop resizing from its anchor while the user moves the panel.
        var onDragBegan: () -> Void = {}
        var onDragEnded: () -> Void = {}
        private var lastMouse: NSPoint?
        private var dragged = false
        /// Movement (in points) below which a press counts as a click.
        private static let clickSlop: CGFloat = 3
        private var pressOrigin: NSPoint = .zero

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

        /// Global pointer position (Cocoa screen coordinates) carried by the event itself, so a
        /// window that moved since the event was queued cannot skew the delta.
        private func screenPoint(_ event: NSEvent) -> NSPoint? {
            if let cg = event.cgEvent { return cg.unflippedLocation }
            return window?.convertPoint(toScreen: event.locationInWindow)
        }

        override func mouseDown(with event: NSEvent) {
            lastMouse = screenPoint(event)
            pressOrigin = lastMouse ?? .zero
            dragged = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let last = lastMouse, let now = screenPoint(event) else { return }
            if !dragged, hypot(now.x - pressOrigin.x, now.y - pressOrigin.y) < Self.clickSlop { return }
            if !dragged { onDragBegan() }
            dragged = true
            // Incremental deltas keep the grab point under the cursor even if the capsule
            // resizes mid-drag (timer digits, warnings, hover).
            var origin = window.frame.origin
            origin.x += now.x - last.x
            origin.y += now.y - last.y
            window.setFrameOrigin(origin)
            lastMouse = now
        }

        override func mouseUp(with event: NSEvent) {
            defer { lastMouse = nil; dragged = false }
            guard lastMouse != nil else { return }
            if dragged { onDragEnded() } else { onClick() }
        }
    }
}
