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
            MenuBarLabel(model: appDelegate.model)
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
        #if DEBUG
        UIQA.runIfRequested(model)
        #endif
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A recording must never be killed silently: close the tracks and header first. This also
        // covers a meeting that is still starting or already stopping (Neon review 4, #2).
        guard model.meetingLifecycleBusy else { return .terminateNow }
        let model = self.model
        Task {
            // Let an in-flight start finish (bounded), then stop; a stop already in progress is
            // joined by MeetingSession.stop() rather than raced.
            for _ in 0..<100 where model.startingMeeting { try? await Task.sleep(for: .milliseconds(50)) }
            if model.meetingState != .idle {
                await model.stopMeeting(finalizeAfter: false)
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.shutdown()
    }
}

/// Menu bar icon, plus the live `MM:SS` of a recording meeting beside it.
struct MenuBarLabel: View {
    let model: AppModel

    private var mark: Image {
        Image(nsImage: Brand.menuImages[model.menuBarBrandState] ?? Brand.mark)
    }

    var body: some View {
        if let elapsed = model.menuBarElapsedText {
            HStack(spacing: 4) {
                mark
                Text(elapsed).monospacedDigit()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("BellaVox, meeting recording \(elapsed)")
            .accessibilityValue(model.meetingMicMuted ? "Microphone muted" : "")
        } else {
            mark
                .accessibilityLabel("BellaVox")
                .accessibilityValue(model.menuBarBrandState.accessibilityStatus)
        }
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
        // Esc without the hotkey: discards the recording or the dictation still processing.
        Button("Cancel Dictation") {
            Task { await model.cancelDictation() }
        }
        .disabled(!model.dictationState.isBusy)
        // Paste needs Accessibility (enhanced mode). Copy mode copies, then you press ⌘V.
        if model.enhancedModeActive {
            Button("Paste Last") {
                Task { await model.pasteLast() }
            }
            .disabled(!model.hasLastResult)
        }
        Button("Copy Last") {
            Task { await model.copyLast() }
        }
        .disabled(!model.hasLastResult)
        if model.enhancedModeActive {
            Button("Paste from History…") { openPicker() }
                .keyboardShortcut("v", modifiers: [.option, .shift])
        } else {
            Button("Copy from History…") { openPicker() }
        }
        Button("Dictation History…") { model.openHistory() }
        Divider()
        Button(model.startingMeeting ? "Starting Meeting…" : model.isMeetingStopping ? "Stopping Meeting…" : model.isMeetingRecording ? "Stop Meeting (\(ElapsedFormat.string(model.meetingElapsed)))" : "Start Meeting") {
            Task { await model.toggleMeeting() }
        }
        .disabled(model.startingMeeting || model.isMeetingStopping)
        Button("Meetings…") { model.openMeetings() }
        Divider()
        Toggle("Demo Mode", isOn: Binding(
            get: { model.demoMode },
            set: { model.setDemoMode($0) }
        ))
        Button("About BellaVox") { Brand.showAbout() }
        Button("Settings…") { model.openSettings() }
        Button("Run Setup Assistant…") {
            // Order the setup window after the status menu finishes handling the click.
            DispatchQueue.main.async { model.openOnboarding() }
        }
        Divider()
        Button("Quit BellaVox") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func openPicker() {
        // Let the menu close first so the picker opens over the user's app.
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            model.openPasteLastPicker()
        }
    }
}
