import AppKit
import SwiftUI

/// Owns the app's regular windows. The app is an accessory (menu bar) app; it becomes a regular,
/// active app only while one of these windows is open, and returns to accessory when the last
/// one closes. The HUD panel is not managed here and never activates the app.
@MainActor
final class WindowManager: NSObject, NSWindowDelegate {
    private var windows: [String: NSWindow] = [:]

    func show<Content: View>(id: String, title: String, size: NSSize, @ViewBuilder content: () -> Content) {
        if let existing = windows[id] {
            activate()
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let controller = NSHostingController(rootView: content())
        let window = NSWindow(contentViewController: controller)
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(size)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        windows[id] = window
        activate()
        window.makeKeyAndOrderFront(nil)
    }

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
        if windows.isEmpty {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func activate() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }
}
