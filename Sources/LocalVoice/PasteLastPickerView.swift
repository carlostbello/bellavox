import AppKit
import LVCore
import LVInput
import Observation
import SwiftUI

/// Picker state. Owned by `PasteLastPickerController`; the view only renders it.
@MainActor
@Observable
final class PasteLastPickerModel {
    var entries: [DictationEntry] = []
    var query = ""
    var selectedID: UUID?
    var message: String?
    /// Enhanced (Accessibility) mode: Return pastes. Copy mode: Return copies and closes, then
    /// the user presses ⌘V.
    var canPaste = false

    var filtered: [DictationEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return entries }
        return entries.filter { entry in
            entry.finalText.localizedCaseInsensitiveContains(trimmed)
                || entry.rawText.localizedCaseInsensitiveContains(trimmed)
                || (AppDisplay.name(for: entry.targetBundleID)?.localizedCaseInsensitiveContains(trimmed) ?? false)
        }
    }

    var selected: DictationEntry? {
        let list = filtered
        return list.first { $0.id == selectedID } ?? list.first
    }

    func move(_ delta: Int, wrap: Bool = false) {
        let list = filtered
        guard !list.isEmpty else { selectedID = nil; return }
        let current = list.firstIndex { $0.id == selectedID } ?? 0
        let next = wrap ? (current + delta + list.count) % list.count : min(max(current + delta, 0), list.count - 1)
        selectedID = list[next].id
    }

    /// Keeps the selection valid after the query changes.
    func normalizeSelection() {
        let list = filtered
        if !list.contains(where: { $0.id == selectedID }) { selectedID = list.first?.id }
    }
}

/// The ⌥⇧V Paste Last picker: a non-activating floating panel listing recent dictations.
///
/// Keyboard: ↑/↓ move, Return pastes the selection into the app that was frontmost when the
/// picker opened (same guarded delivery as Paste Last), ⌘C copies it, Esc closes. Clicking
/// outside closes it too.
@MainActor
final class PasteLastPickerController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let state = PasteLastPickerModel()
    private var panel: OverlayPanel?
    private var keyMonitor: Any?
    private var shown = false
    private var presentation = 0
    private var gesture: Task<Void, Never>?
    private var holdRevealed = false

    init(model: AppModel) {
        self.model = model
    }

    var isVisible: Bool { shown }

    #if DEBUG
    var panelForQA: NSWindow? { panel }
    #endif

    func toggle() {
        if isVisible { close() } else { show() }
    }

    // Hex src/paste/browse.rs and gesture.rs. Rows are already in memory when the hold fires.
    func handleShortcut(_ event: PasteLastShortcutEvent) {
        switch event {
        case .pressed(let at):
            guard model.hotkeyActive, model.settings.hotkey.pasteLastPickerShortcut else { return }
            resetShortcut()
            if shown {
                state.move(1, wrap: true)
                return
            }
            let elapsed = SystemHostClock().now().seconds(since: at)
            let delay = max(0, HotkeyStateMachine.pickerHoldSeconds - elapsed)
            gesture = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, self.gesture != nil, self.model.hotkeyActive,
                      self.model.settings.hotkey.pasteLastPickerShortcut else { return }
                self.holdRevealed = true
                self.show()
            }
        case .released(let held):
            let pending = gesture != nil
            let revealed = holdRevealed
            resetShortcut()
            guard pending, !revealed, model.hotkeyActive, model.settings.hotkey.pasteLastPickerShortcut else { return }
            if held {
                show()
            } else {
                Task { await model.pasteLast(fromMenu: false) }
            }
        case .cancelled:
            resetShortcut()
        }
    }

    func resetShortcut() {
        gesture?.cancel()
        gesture = nil
        holdRevealed = false
    }

    // Hex src/rune_ui/paste_picker.rs.
    func show() {
        guard !shown else { return }
        state.entries = model.history
        state.canPaste = model.enhancedModeActive
        state.query = ""
        state.message = nil
        state.selectedID = state.entries.first?.id

        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.hiddenFromCapture = model.hideOverlaysFromCapture
        let pointer = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
        }

        presentation += 1
        shown = true
        (model.services.hotkeys as? EventTapHotkeyMonitor)?.setPickerVisible(true)
        panel.ignoresMouseEvents = false
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        installKeyMonitor()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.12
            panel.animator().alphaValue = 1
        }
        let current = presentation
        Task { [weak self, model] in
            await model.reloadHistory()
            guard let self, self.shown, self.presentation == current else { return }
            self.state.entries = model.history
            self.state.normalizeSelection()
        }
    }

    func close() {
        guard shown, let panel else { return }
        shown = false
        presentation += 1
        let current = presentation
        (model.services.hotkeys as? EventTapHotkeyMonitor)?.setPickerVisible(false)
        resetShortcut()
        removeKeyMonitor()
        panel.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.1
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.presentation == current else { return }
                self.panel?.orderOut(nil)
            }
        }
    }

    func applyPrivacy(_ hidden: Bool) {
        guard let panel else { return }
        let alpha: CGFloat = shown ? 1 : 0
        self.panel = updateOverlaySharing(panel, hidden: hidden) {
            let replacement = OverlayPanel(size: panel.frame.size, acceptsKey: true)
            replacement.alphaValue = alpha
            return replacement
        }
    }

    private func makePanel() -> OverlayPanel {
        let panel = OverlayPanel(size: PasteLastPickerView.size, acceptsKey: true)
        let view = PasteLastPickerView(
            state: state,
            paste: { [weak self] entry in self?.paste(entry) },
            copy: { [weak self] entry in self?.copy(entry) },
            close: { [weak self] in self?.close() }
        )
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: panel.frame.size)
        panel.contentView = hosting
        panel.delegate = self
        return panel
    }

    // MARK: Actions

    private func paste(_ entry: DictationEntry) {
        close()
        guard state.canPaste else {
            // Copy mode: copy and close; the HUD confirms "Copied — press ⌘V".
            Task { await model.copy(text: entry.finalText) }
            return
        }
        // Delivery re-checks focus, secure input and editability in the frontmost app.
        Task { await model.paste(text: entry.finalText) }
    }

    private func copy(_ entry: DictationEntry) {
        Task { await model.copy(text: entry.finalText) }
        state.message = "Copied"
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            self?.state.message = nil
        }
    }

    // MARK: Keyboard

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Local monitors run on the main thread.
            let windowNumber = event.windowNumber
            let keyCode = event.keyCode
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let characters = event.charactersIgnoringModifiers?.lowercased()
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, let panel = self.panel, windowNumber == panel.windowNumber else { return false }
                return self.handleKey(keyCode: keyCode, flags: flags, characters: characters)
            }
            return consumed ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    /// Returns true when the event was consumed.
    private func handleKey(keyCode: UInt16, flags: NSEvent.ModifierFlags, characters: String?) -> Bool {
        switch keyCode {
        case 125: state.move(1); return true                   // ↓
        case 126: state.move(-1); return true                  // ↑
        case 53: close(); return true                          // Esc
        case 36, 76:                                           // Return, Enter
            if let entry = state.selected { paste(entry) }
            return true
        default:
            break
        }
        if flags == .command, characters == "c" {
            // Let ⌘C copy selected search text; otherwise copy the selected dictation.
            if let editor = panel?.firstResponder as? NSTextView, editor.selectedRange().length > 0 { return false }
            if let entry = state.selected { copy(entry) }
            return true
        }
        return false
    }

    func windowDidResignKey(_ notification: Notification) {
        close()
    }
}

struct PasteLastPickerView: View {
    @Bindable var state: PasteLastPickerModel
    let paste: (DictationEntry) -> Void
    let copy: (DictationEntry) -> Void
    let close: () -> Void
    static let size = NSSize(width: 700, height: 365)
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                list
                    .frame(width: 310)
                Divider()
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .onAppear { searchFocused = true }
        .onChange(of: state.query) { _, _ in state.normalizeSelection() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search recent dictations", text: $state.query)
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($searchFocused)
            if let message = state.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(state.filtered) { entry in
                        Button {
                            if state.selectedID == entry.id { paste(entry) } else { state.selectedID = entry.id }
                        } label: {
                            HStack(spacing: 6) {
                                Text(entry.finalText).lineLimit(1)
                                Spacer(minLength: 4)
                                Text(entry.createdAt.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 34)
                            .background(state.selectedID == entry.id ? Color.accentColor.opacity(0.18) : .clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(entry.id)
                    }
                }
                .padding(.horizontal, 7)
            }
            .frame(height: 272)
            .overlay {
                if state.filtered.isEmpty {
                    ContentUnavailableView(state.entries.isEmpty ? "No dictations yet" : "No matches", systemImage: "text.document")
                        .controlSize(.small)
                }
            }
            .onChange(of: state.selectedID) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let entry = state.selected {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    AppBadge(bundleID: entry.targetBundleID)
                    Spacer()
                    Text(entry.createdAt.formatted(date: .abbreviated, time: .shortened))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                ScrollView {
                    Text(entry.finalText)
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(14)
            .background(Color.primary.opacity(0.035))
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Hint(keys: "↑↓", label: "Navigate")
            Hint(keys: "↩", label: state.canPaste ? "Paste" : "Copy & close")
            Hint(keys: "⌘C", label: "Copy")
            Button(action: close) {
                Hint(keys: "esc", label: "Close")
            }
            .buttonStyle(.plain)
            Spacer()
            if state.canPaste {
                Button("Copy") { if let entry = state.selected { copy(entry) } }
                    .disabled(state.selected == nil)
                Button("Paste") { if let entry = state.selected { paste(entry) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.selected == nil)
            } else {
                // No Accessibility: copy, then ⌘V in your app.
                Button("Copy & Close") { if let entry = state.selected { paste(entry) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.selected == nil)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

private struct Hint: View {
    let keys: String
    let label: String

    var body: some View {
        HStack(spacing: 4) {
            Text(keys)
                .font(.caption.monospaced())
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.15)))
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }
}
