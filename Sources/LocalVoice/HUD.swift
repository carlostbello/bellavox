import AppKit
import LVCore
import LVDictation
import Observation
import SwiftUI

/// Non-activating status pill (neon.md §2): never becomes key or main, never activates the app,
/// joins all Spaces and full-screen apps, and lets clicks pass through except while the
/// recovery buttons are shown.
final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
@Observable
final class HUDViewModel {
    var state: DictationState = .idle
    var level: Float = 0
    /// Short instruction shown instead of the title (e.g. the long-dictation cancel confirmation).
    var hint: String?
    /// Enhanced (Accessibility) mode: hotkey + automatic paste. Otherwise copy mode: no Paste
    /// buttons and no hotkey hints.
    var enhanced = false
    /// Active copy-mode global shortcut label (e.g. `⌃⌥D`), or nil when disabled/unavailable.
    var copyShortcut: String?
}

enum HUDText {
    static func title(_ state: DictationState, enhanced: Bool = true, copyShortcut: String? = nil) -> String {
        switch state {
        case .idle: return ""
        case .recording(let mode, let muted):
            if muted { return "Muted" }
            guard enhanced else {
                if let copyShortcut, !copyShortcut.isEmpty {
                    return "Recording · press \(copyShortcut) to stop"
                }
                return "Recording · Stop Dictation in the menu bar"
            }
            return mode == .handsFree ? "Hands-free · Hold Space to mute" : "Recording"
        case .transcribing: return "Transcribing…"
        case .cleaning: return "Cleaning up…"
        case .delivering: return enhanced ? "Pasting…" : "Copying…"
        case .copied: return "Copied — press ⌘V to paste"
        case .held(.copyFailed): return "Couldn't copy · use Copy Last in the menu"
        case .held(let reason):
            return enhanced ? "Held (\(holdReason(reason))): Paste Last available" : "Held (\(holdReason(reason))): Copy to paste it yourself"
        case .noSpeech: return "No speech"
        case .failed(let code): return failure(code)
        case .modelMissing: return "Model missing · open Setup to import"
        }
    }

    static func holdReason(_ reason: DeliveryHoldReason) -> String {
        switch reason {
        case .focusChanged: return "app changed"
        case .targetGone: return "app closed"
        case .secureInput: return "secure field"
        case .notEditable: return "not a text field"
        case .noAccessibility: return "needs Accessibility"
        case .clipboardContended: return "clipboard busy"
        case .emptyText: return "nothing to paste"
        case .copyFailed: return "clipboard unavailable"
        }
    }

    static func failure(_ code: String) -> String {
        if code.contains("microphonePermissionDenied") { return "Microphone access needed" }
        if code.contains("noInputDevice") { return "No microphone found" }
        return "Something went wrong (\(code))"
    }

    static func symbol(_ state: DictationState) -> String {
        switch state {
        case .recording(_, true): return "mic.slash.fill"
        case .recording: return "mic.fill"
        case .transcribing, .cleaning, .delivering: return "waveform"
        case .held: return "doc.on.clipboard"
        case .copied: return "checkmark.circle.fill"
        case .noSpeech: return "speaker.slash"
        case .failed, .modelMissing: return "exclamationmark.triangle.fill"
        case .idle: return "waveform"
        }
    }
}

@MainActor
private final class HUDMoveRelay {
    var moved: () -> Void = {}
}

@MainActor
final class HUDController {
    private var panel: HUDPanel
    private let hosting: NSHostingView<HUDView>
    private let viewModel: HUDViewModel
    private let level: @Sendable () -> Float
    private var levelTask: Task<Void, Never>?
    private var hintTask: Task<Void, Never>?
    /// Where the user dropped the HUD (it can only be dragged while it shows its buttons and so
    /// already takes clicks); nil keeps the default bottom-centre placement.
    private var userOrigin: NSPoint?
    /// Lets the view (built before `self` is available) report a drag back to the controller.
    private let relay = HUDMoveRelay()

    init(level: @escaping @Sendable () -> Float, model: AppModel) {
        self.level = level
        let viewModel = HUDViewModel()
        self.viewModel = viewModel
        // AppModel owns this controller for the whole app session; strong captures are fine.
        let view = HUDView(
            viewModel: viewModel,
            pasteLast: { Task { await model.pasteLast() } },
            copyLast: { Task { await model.copyLast() } },
            dismiss: { Task { await model.dismissHUD() } },
            moved: { [relay] in relay.moved() }
        )
        hosting = NSHostingView(rootView: view)
        panel = Self.makePanel()
        panel.sharingType = model.hideOverlaysFromCapture ? .none : .readOnly
        panel.contentView = hosting
        relay.moved = { [weak self] in
            guard let self else { return }
            self.userOrigin = self.panel.frame.origin
        }
    }

    private static func makePanel() -> HUDPanel {
        let panel = HUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 48),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        return panel
    }

    #if DEBUG
    var panelForQA: NSWindow { panel }
    #endif

    func applyPrivacy(_ hidden: Bool) {
        panel = updateOverlaySharing(panel, hidden: hidden, makePanel: Self.makePanel)
    }

    /// Shows `text` in place of the title while dictation is recording, for the confirmation
    /// window of a long-dictation cancel.
    func showHint(_ text: String) {
        guard viewModel.state.isRecording else { return }
        viewModel.hint = text
        show()
        hintTask?.cancel()
        hintTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(HotkeyConfiguration.cancelConfirmWindowSeconds))
            guard !Task.isCancelled, let self else { return }
            self.viewModel.hint = nil
            if self.viewModel.state != .idle { self.show() }
        }
    }

    /// Copy mode vs enhanced (Accessibility) mode; changes wording and hides Paste buttons.
    func setEnhanced(_ enhanced: Bool) {
        viewModel.enhanced = enhanced
    }

    /// Active copy-mode global shortcut label (e.g. `⌃⌥D`), or nil when disabled/unavailable.
    func setCopyShortcut(_ shortcut: String?) {
        viewModel.copyShortcut = shortcut
    }

    func update(_ state: DictationState) {
        viewModel.state = state
        if !state.isRecording {
            hintTask?.cancel()
            viewModel.hint = nil
        }
        if case .idle = state {
            hide()
            return
        }
        // Interactive only while recovery buttons are visible.
        if case .held = state {
            panel.ignoresMouseEvents = false
        } else {
            panel.ignoresMouseEvents = true
        }
        if state.isRecording { startLevelPolling() } else { stopLevelPolling() }
        show()
    }

    private func show() {
        hosting.layoutSubtreeIfNeeded()   // size for the new state, not the previous one
        let size = hosting.fittingSize
        panel.setContentSize(NSSize(width: max(size.width, 200), height: max(size.height, 40)))
        if let userOrigin, NSScreen.screens.contains(where: { $0.visibleFrame.intersects(NSRect(origin: userOrigin, size: panel.frame.size)) }) {
            panel.setFrameOrigin(userOrigin)
        } else if let screen = NSScreen.main ?? NSScreen.screens.first {
            // Bottom-centre of the screen with the menu bar focus (falls back to the first screen).
            let frame = screen.visibleFrame
            let origin = NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + 56)
            panel.setFrameOrigin(origin)
        }
        panel.orderFrontRegardless()
    }

    private func hide() {
        stopLevelPolling()
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
    }

    /// 30 Hz poll of the recorder's lock-free post-excision level; never pushed from audio threads.
    private func startLevelPolling() {
        guard levelTask == nil else { return }
        let level = self.level
        levelTask = Task { [weak self] in
            while !Task.isCancelled {
                let value = level()
                self?.viewModel.level = value
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    private func stopLevelPolling() {
        levelTask?.cancel()
        levelTask = nil
        viewModel.level = 0
    }
}

struct HUDView: View {
    let viewModel: HUDViewModel
    let pasteLast: () -> Void
    let copyLast: () -> Void
    let dismiss: () -> Void
    var moved: () -> Void = {}

    private var isHeld: Bool {
        if case .held = viewModel.state { return true }
        return false
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Group {
                    if case .recording(_, false) = viewModel.state {
                        Image(nsImage: Brand.mark)
                    } else {
                        Image(systemName: HUDText.symbol(viewModel.state))
                    }
                }
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)
                Text(viewModel.hint ?? HUDText.title(viewModel.state, enhanced: viewModel.enhanced, copyShortcut: viewModel.copyShortcut))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(viewModel.hint == nil ? Color.primary : Color.orange)
                    .lineLimit(1)
            }
            .overlay {
                // Draggable only while the HUD already takes clicks (its buttons are shown).
                // While recording the panel ignores the mouse entirely, so it never blocks or
                // takes focus from the app being dictated into.
                if isHeld { PanelDragRegion(onDragEnded: moved) }
            }
            if case .recording(_, false) = viewModel.state {
                HUDLevelMeter(level: viewModel.level)
                    .frame(width: 44, height: 10)
            }
            if case .held = viewModel.state {
                // Paste needs Accessibility; copy mode offers Copy only (then ⌘V).
                if viewModel.enhanced { Button("Paste Last", action: pasteLast) }
                Button("Copy", action: copyLast)
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: Capsule())
        .fixedSize()
    }

    private var iconColor: Color {
        switch viewModel.state {
        case .recording(_, false): return .red
        case .failed, .modelMissing, .held(.copyFailed): return .orange
        case .copied: return .green
        default: return .secondary
        }
    }
}

struct HUDLevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.25))
                Capsule()
                    .fill(Color.red.opacity(0.8))
                    .frame(width: proxy.size.width * CGFloat(min(max(level * 4, 0.04), 1)))
            }
        }
    }
}
