import AppKit
import LVCore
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

    /// Moves the selection within the filtered list, clamped at both ends.
    func move(_ delta: Int) {
        let list = filtered
        guard !list.isEmpty else { selectedID = nil; return }
        let current = list.firstIndex { $0.id == selectedID } ?? 0
        let next = min(max(current + delta, 0), list.count - 1)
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
    /// Where the user last dropped the picker; nil until they move it.
    private var userOrigin: NSPoint?

    init(model: AppModel) {
        self.model = model
    }

    var isVisible: Bool { panel?.isVisible == true }

    #if DEBUG
    var panelForQA: NSWindow? { panel }
    #endif

    func toggle() {
        if isVisible { close() } else { show() }
    }

    func show() {
        Task {
            await model.reloadHistory()
            present()
        }
    }

    private func present() {
        state.entries = model.history
        state.canPaste = model.enhancedModeActive
        state.query = ""
        state.message = nil
        state.selectedID = state.entries.first?.id

        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.hiddenFromCapture = model.hideOverlaysFromCapture
        if let userOrigin, NSScreen.screens.contains(where: { $0.visibleFrame.intersects(NSRect(origin: userOrigin, size: panel.frame.size)) }) {
            // Reopen where the user last dropped it.
            panel.setFrameOrigin(userOrigin)
        } else if let screen = NSScreen.main ?? NSScreen.screens.first {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2 + frame.height * 0.1))
        }
        // Key without activating Local Voice: the user's app stays frontmost.
        panel.makeKeyAndOrderFront(nil)
        installKeyMonitor()
    }

    func close() {
        removeKeyMonitor()
        panel?.orderOut(nil)
    }

    func applyPrivacy(_ hidden: Bool) {
        guard let panel else { return }
        self.panel = updateOverlaySharing(panel, hidden: hidden) {
            OverlayPanel(size: panel.frame.size, acceptsKey: true)
        }
    }

    private func makePanel() -> OverlayPanel {
        let panel = OverlayPanel(size: NSSize(width: 760, height: 460), acceptsKey: true)
        let view = PasteLastPickerView(
            state: state,
            paste: { [weak self] entry in self?.paste(entry) },
            copy: { [weak self] entry in self?.copy(entry) },
            close: { [weak self] in self?.close() },
            moved: { [weak self] in self?.userOrigin = self?.panel?.frame.origin }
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
    /// The user dragged the panel by its footer grip.
    var moved: () -> Void = {}
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                list
                    .frame(width: 300)
                Divider()
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer
        }
        .frame(width: 760, height: 460)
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
            List(state.filtered, selection: $state.selectedID) { entry in
                PickerRow(entry: entry)
                    .tag(entry.id)
                    .id(entry.id)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture(count: 2).onEnded { paste(entry) })
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .overlay {
                if state.filtered.isEmpty {
                    Text(state.entries.isEmpty ? "No dictations yet." : "No matches.")
                        .foregroundStyle(.secondary)
                }
            }
            .onChange(of: state.selectedID) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let entry = state.selected {
            DictationDetailView(entry: entry)
        } else {
            Text("Nothing selected").foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            // Grip + key hints double as the drag handle (the header holds the search field).
            HStack(spacing: 14) {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Hint(keys: "↑↓", label: "Navigate")
                Hint(keys: "↩", label: state.canPaste ? "Paste" : "Copy & close")
                Hint(keys: "⌘C", label: "Copy")
                Hint(keys: "esc", label: "Close")
            }
            .contentShape(Rectangle())
            .overlay { PanelDragRegion(onDragEnded: moved) }
            .help("Drag to move")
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

private struct PickerRow: View {
    let entry: DictationEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(entry.finalText)
                .lineLimit(2)
                .font(.callout)
            HStack(spacing: 6) {
                Text(entry.createdAt.formatted(.relative(presentation: .named)))
                AppBadge(bundleID: entry.targetBundleID)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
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
