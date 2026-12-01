import AppKit
import SwiftUI

/// Borderless, non-activating floating panel shared by every overlay (HUD, meeting capsule,
/// Paste Last picker). It never activates Local Voice, joins all Spaces and full-screen apps,
/// and is excluded from screen sharing and screenshots while `hiddenFromCapture` is on.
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

    /// `NSWindow.sharingType = .none` keeps the overlay out of screen shares, recordings and
    /// screenshots (Settings › Hide overlays from screen shares, on by default).
    var hiddenFromCapture: Bool {
        get { sharingType == .none }
        set { sharingType = newValue ? .none : .readOnly }
    }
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
