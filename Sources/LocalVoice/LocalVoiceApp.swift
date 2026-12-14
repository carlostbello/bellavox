import AppKit
import LVCore
import LVMeetings
import SwiftUI

// Hex src/macos_rune/launch.rs and main_menu.rs.
@main
enum LocalVoiceApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Lazily built on first access (always on the main actor) to avoid an actor-isolated
    /// override of `NSObject.init()`.
    private(set) lazy var model = AppModel(services: AppServices())

    private var statusMenu: StatusItemController?
    private var quitting = false
    private lazy var localControl = LocalControlService(model: model) { [weak self] pane in
        guard let self, !hasModalLayer, !model.windows.isOpen(id: AppModel.onboardingWindowID),
              NSApp.modalWindow == nil,
              NSApp.keyWindow?.attachedSheet == nil else { return false }
        model.openDesktop(pane)
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        statusMenu = StatusItemController(model: model)
        model.windows.statusItemAvailable = statusMenu?.isAvailable == true
        model.windows.applyActivationPolicy()
        model.start()
        localControl.start()
        #if DEBUG
        UIQA.runIfRequested(model) { [weak self] url in
            self?.statusMenu?.renderMenuForQA(to: url)
        }
        #endif
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !quitting else { return .terminateLater }
        localControl.stop()
        guard model.meetingLifecycleBusy || model.hasPendingSettingsWrites || model.isDictating || model.hasPendingRecordingAudio else { return .terminateNow }
        quitting = true
        Task {
            for _ in 0..<100 where model.startingMeeting { try? await Task.sleep(for: .milliseconds(50)) }
            if model.meetingState != .idle {
                await model.stopMeeting(finalizeAfter: false)
            }
            if model.isDictating { await model.cancelDictation() }
            await model.restoreRecordingAudio()
            await model.flushSettingsWrites()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        localControl.stop()
        model.shutdown()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        model.reopenDesktop()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if NSApp.activationPolicy() == .regular, NSApp.keyWindow == nil,
           NSApp.orderedWindows.allSatisfy({ !$0.isVisible || $0 is NSPanel }) {
            model.reopenDesktop()
        }
    }

    private func installMainMenu() {
        let main = NSMenu()
        let app = NSMenu(title: Brand.name)
        let appRoot = NSMenuItem()
        main.addItem(appRoot)
        appRoot.submenu = app
        app.addItem(withTitle: "About BellaVox", action: #selector(about), keyEquivalent: "").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Settings…", action: #selector(settings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "Hide BellaVox", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit BellaVox", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editRoot = NSMenuItem()
        main.addItem(editRoot)
        let edit = NSMenu(title: "Edit")
        editRoot.submenu = edit
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowRoot = NSMenuItem()
        main.addItem(windowRoot)
        let window = NSMenu(title: "Window")
        windowRoot.submenu = window
        window.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Find a setting or lab…", action: #selector(findSetting), keyEquivalent: "k").target = self
        window.addItem(.separator())
        for (index, pane) in DesktopPane.keyboardOrder.enumerated() {
            let item = window.addItem(withTitle: pane.rawValue, action: #selector(selectPane(_:)), keyEquivalent: String(index + 1))
            item.target = self
            item.tag = index
        }
        NSApp.windowsMenu = window
        NSApp.mainMenu = main
    }

    @objc private func about() { Brand.showAbout() }
    @objc private func settings() { model.openSettings() }

    private var hasModalLayer: Bool {
        model.windows.navigation.sheet != nil || NSApp.keyWindow === model.windows.window(id: AppModel.onboardingWindowID)
            && NSApp.keyWindow != nil
    }

    @objc private func findSetting() {
        guard !hasModalLayer else { return }
        model.openDesktop()
        model.windows.navigation.searchOpen.toggle()
    }

    @objc private func selectPane(_ sender: NSMenuItem) {
        guard !hasModalLayer else { return }
        model.openDesktop(DesktopPane.keyboardOrder[sender.tag])
    }
}
