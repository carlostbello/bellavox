import AppKit
import LVOverlay
import Observation
import QuartzCore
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

    init(size: NSSize, acceptsKey: Bool, drawsPlate: Bool = false) {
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
        hasShadow = !drawsPlate
        collectionBehavior = drawsPlate
            ? Self.passiveSpaceBehavior
            : [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = !acceptsKey
    }

    // Hex rune_hud/macos.rs: passive overlays also join another app's fullscreen Space.
    static let passiveSpaceBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle, .canJoinAllApplications,
    ]

    nonisolated static let forceReducedMotion: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.environment["LV_UI_QA_REDUCE_MOTION"] == "1"
        #else
        false
        #endif
    }()

    static var reduceMotion: Bool {
        forceReducedMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    func repairActiveSpace() {
        orderOut(nil)
        collectionBehavior = Self.passiveSpaceBehavior.subtracting(.canJoinAllSpaces).union(.moveToActiveSpace)
        orderFrontRegardless()
        collectionBehavior = Self.passiveSpaceBehavior
    }

    func installCanvas<Content: View>(_ content: Content) {
        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        let hosting = NSHostingView(rootView: content)
        hosting.sizingOptions = []
        hosting.frame = container.bounds
        container.addSubview(hosting)
        contentView = container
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
    var onPress: (TimeInterval) -> Void = { _ in }
    var onDragSample: (NSPoint, TimeInterval) -> Void = { _, _ in }
    var onRelease: (NSPoint, TimeInterval) -> Void = { _, _ in }

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.onClick = onClick
        view.onDragBegan = onDragBegan
        view.onDragEnded = onDragEnded
        view.onPress = onPress
        view.onDragSample = onDragSample
        view.onRelease = onRelease
        return view
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.onClick = onClick
        view.onDragBegan = onDragBegan
        view.onDragEnded = onDragEnded
        view.onPress = onPress
        view.onDragSample = onDragSample
        view.onRelease = onRelease
    }

    final class DragView: NSView {
        var onClick: () -> Void = {}
        /// Fires once when a press turns into a drag (past the click slop), before the first
        /// move, so the owner can stop resizing from its anchor while the user moves the panel.
        var onDragBegan: () -> Void = {}
        var onDragEnded: () -> Void = {}
        var onPress: (TimeInterval) -> Void = { _ in }
        var onDragSample: (NSPoint, TimeInterval) -> Void = { _, _ in }
        var onRelease: (NSPoint, TimeInterval) -> Void = { _, _ in }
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
            onPress(event.timestamp)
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
            onDragSample(origin, event.timestamp)
        }

        override func mouseUp(with event: NSEvent) {
            defer { lastMouse = nil; dragged = false }
            guard lastMouse != nil else { return }
            if dragged {
                if let point = screenPoint(event) { onRelease(point, event.timestamp) }
                onDragEnded()
            } else {
                onClick()
            }
        }
    }
}

/// One native display link for window geometry and pointer queries. It does not mutate view state
/// unless a placement or motion value actually changes.
@MainActor
final class OverlayDisplayLink: NSObject {
    private var link: CADisplayLink?
    var onFrame: (Double) -> Void = { _ in }

    func start(on screen: NSScreen?) {
        guard link == nil, let screen else { return }
        let link = screen.displayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func frame(_ link: CADisplayLink) { onFrame(link.timestamp) }
}

extension EnvironmentValues {
    var overlayReduceMotion: Bool { accessibilityReduceMotion || OverlayPanel.forceReducedMotion }
}

extension OverlaySpring {
    var animation: Animation { .spring(duration: duration, bounce: bounce) }
}

@MainActor
@Observable
final class OverlayPresence {
    private(set) var shown = false
    private(set) var opacity = 0.0
    private(set) var softness = 1.0
    private(set) var scaleProgress = 0.0
    @ObservationIgnored private var generation = 0

    func update(_ visible: Bool, motion: OverlaySpring, reduced: Bool, completion: @escaping () -> Void = {}) {
        guard shown != visible else { return }
        shown = visible
        generation += 1
        let transition = generation
        if reduced { scaleProgress = 1 }
        else { withAnimation(motion.animation) { scaleProgress = visible ? 1 : 0 } }
        let fade = reduced ? Animation.easeInOut(duration: motion.duration) : motion.withoutBounce.animation
        withAnimation(fade, completionCriteria: .logicallyComplete) {
            opacity = visible ? 1 : 0
            softness = reduced || visible ? 0 : 1
        } completion: { [weak self] in
            guard self?.generation == transition else { return }
            completion()
        }
    }

    func reset() {
        opacity = 0
        softness = 1
        scaleProgress = 0
    }
}

struct OverlayPlate<Outline: InsettableShape>: View {
    let shape: Outline
    // Hex dot_scope/scope.rs and docs/design-system.md.
    private let tint = Color(red: 17.0 / 255, green: 17.0 / 255, blue: 20.0 / 255)

    var body: some View {
        shape.fill(tint.opacity(0.94))
            .shadow(color: .black.opacity(0.46), radius: 9, y: 3)
            .overlay { shape.strokeBorder(.white.opacity(0.11), lineWidth: 1) }
            .allowsHitTesting(false)
    }
}

struct OverlayRecordingDot: View {
    let active: Bool
    @Environment(\.overlayReduceMotion) private var reduced
    @ViewState private var start = Date.now

    var body: some View {
        TimelineView(.animation(paused: !active || reduced)) { tick in
            let dot = OverlayMotion.recordingDot(at: tick.date.timeIntervalSince(start), reduced: reduced)
            ZStack {
                if active && !reduced {
                    Circle().strokeBorder(Color.red.opacity(dot.ringOpacity), lineWidth: 1)
                        .frame(width: 20, height: 20)
                        .scaleEffect(dot.ringScale)
                }
                Circle().fill(active ? Color.red : Color.secondary)
                    .frame(width: 8, height: 8)
                    .scaleEffect(active ? dot.scale : 1)
            }
            .frame(width: 16, height: 18)
        }
        .accessibilityHidden(true)
    }
}
