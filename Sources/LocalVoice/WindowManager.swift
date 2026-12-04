import AppKit
import SwiftUI

/// Owns the app's regular windows. The app is an accessory (menu bar) app; it becomes a regular,
/// active app only while one of these windows is open, and returns to accessory when the last
/// one closes. The HUD panel is not managed here and never activates the app.
@MainActor
final class WindowManager: NSObject, NSWindowDelegate {
    private var windows: [String: NSWindow] = [:]
    /// Minimum content size per window, enforced in `windowWillResize(_:to:)` because the hosting
    /// controller resets `contentMinSize` when it attaches.
    private var minimumSizes: [ObjectIdentifier: NSSize] = [:]

    /// Opens (or brings forward) a titled, movable, resizable window.
    ///
    /// `minSize` is the window's only minimum content size. SwiftUI's own minimum is deliberately
    /// not forwarded to the window (`sizingOptions = []`): otherwise long content (a meeting's
    /// notes, chapters or banners) raises the window's minimum height until it can no longer be
    /// shrunk. Every view shown here must scroll or reflow within `minSize`.
    func show<Content: View>(id: String, title: String, size: NSSize, minSize: NSSize, @ViewBuilder content: () -> Content) {
        if let existing = windows[id] {
            present(existing)
            return
        }
        let controller = NSHostingController(rootView: content())
        controller.sizingOptions = []
        let window = ManagedWindow(contentViewController: controller)
        window.minimumContentSize = minSize
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isMovable = true
        window.contentMinSize = minSize
        window.setContentSize(Self.fitting(size, minSize: minSize))
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        windows[id] = window
        minimumSizes[ObjectIdentifier(window)] = minSize
        present(window)
        window.contentMinSize = minSize
    }

    /// Clamps user resizing to the window's minimum content size.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard let minimum = minimumSizes[ObjectIdentifier(sender)] else { return frameSize }
        let minFrame = sender.frameRect(forContentRect: NSRect(origin: .zero, size: minimum)).size
        return NSSize(width: max(frameSize.width, minFrame.width), height: max(frameSize.height, minFrame.height))
    }

    /// The requested size, shrunk to the active screen's visible area (never below `minSize`).
    private static func fitting(_ size: NSSize, minSize: NSSize) -> NSSize {
        guard let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size else { return size }
        // Leave room for the title bar.
        return NSSize(
            width: max(minSize.width, min(size.width, visible.width - 40)),
            height: max(minSize.height, min(size.height, visible.height - 60))
        )
    }

    func window(id: String) -> NSWindow? { windows[id] }

    #if DEBUG
    /// Debug-only access for the visual QA driver (`UIQA`).
    func minimumSize(id: String) -> NSSize? { windows[id].flatMap { minimumSizes[ObjectIdentifier($0)] } }
    #endif

    func isOpen(id: String) -> Bool {
        windows[id] != nil
    }

    /// Closes a managed window (the delegate then forgets it and restores accessory mode).
    func close(id: String) {
        windows[id]?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if let key = windows.first(where: { $0.value === window })?.key {
            windows[key] = nil
        }
        minimumSizes[ObjectIdentifier(window)] = nil
        if windows.isEmpty {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func present(_ window: NSWindow) {
        NSApp.setActivationPolicy(.regular)
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        // Activation can lag behind ordering, especially for menu bar extras.
        if !NSApp.isActive { window.orderFrontRegardless() }
    }
}

/// A managed window whose AppKit `contentMinSize` never drops below `minimumContentSize`. The
/// hosting controller rewrites `contentMinSize` as it lays out; clamping here keeps the minimum
/// that tiling, zoom and edge drags honour (`windowWillResize` clamps edge drags as well).
final class ManagedWindow: NSWindow {
    var minimumContentSize: NSSize = .zero {
        didSet { contentMinSize = super.contentMinSize }
    }

    override var contentMinSize: NSSize {
        get { super.contentMinSize }
        set {
            super.contentMinSize = NSSize(
                width: max(newValue.width, minimumContentSize.width),
                height: max(newValue.height, minimumContentSize.height)
            )
        }
    }
}
