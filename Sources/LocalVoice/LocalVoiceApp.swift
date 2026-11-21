import AppKit
import LVCore
import LVMeetings
import SwiftUI

/// Menu bar app (LSUIElement). No network, no URL schemes, no login items.
@main
struct LocalVoiceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: appDelegate.model)
        } label: {
            Image(systemName: appDelegate.model.menuBarSymbol)
                .accessibilityLabel("Local Voice")
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Lazily built on first access (always on the main actor) to avoid an actor-isolated
    /// override of `NSObject.init()`.
    private(set) lazy var model = AppModel(services: AppServices())

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        model.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A recording must never be killed silently: close the tracks and header first.
        guard model.isMeetingRecording else { return .terminateNow }
        let model = self.model
        Task {
            await model.stopMeeting(finalizeAfter: false)
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct MenuContent: View {
    let model: AppModel

    var body: some View {
        Text(model.statusLine)
        if let message = model.lastMeetingMessage {
            Text(message)
        }
        ForEach(model.meetingLevels, id: \.source) { level in
            let name = level.source == .microphone ? "Mic" : "System"
            if level.looksDigitallySilent {
                if level.source == .systemAudio {
                    Text("⚠︎ System: no audio for \(Int(level.silentSeconds)) s. If others are talking, check System Settings › Privacy & Security › Screen & System Audio Recording.")
                } else {
                    Text("⚠︎ Mic: no audio for \(Int(level.silentSeconds)) s. Check that the microphone is not muted.")
                }
            } else {
                let bars = min(10, Int((level.peak * 10).rounded(.up)))
                Text("\(name) level: \(bars > 0 ? String(repeating: "▮", count: bars) : "—")")
            }
        }
        Divider()
        Button(model.isDictating ? "Stop Dictation" : "Start Dictation") {
            Task { await model.toggleDictation() }
        }
        .disabled(model.asrStatus != .ready)
        Button("Paste Last") {
            Task { await model.pasteLast() }
        }
        .disabled(!model.hasLastResult)
        Button("Copy Last") {
            Task { await model.copyLast() }
        }
        .disabled(!model.hasLastResult)
        Divider()
        Button(model.isMeetingRecording ? "Stop Meeting" : "Start Meeting") {
            Task { await model.toggleMeeting() }
        }
        Button("Meetings…") { model.openMeetings() }
        Divider()
        Button("Settings…") { model.openSettings() }
        Button("Setup and Permissions…") { model.openOnboarding() }
        Divider()
        Button("Quit Local Voice") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
