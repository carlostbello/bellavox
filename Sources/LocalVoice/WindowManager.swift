import AppKit
import Observation
import SwiftUI

// Hex src/macos_rune/activation.rs and src/rune_ui/sidebar.rs.
@MainActor
final class WindowManager: NSObject, NSWindowDelegate {
    let navigation = DesktopNavigation()
    static let mainID = "main"
    private static let dockKey = "ShowDockIcon"

    var showDockIcon: Bool {
        get { UserDefaults.standard.object(forKey: Self.dockKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.dockKey)
            applyActivationPolicy()
        }
    }

    func applyActivationPolicy(excluding closingWindow: NSWindow? = nil) {
        let hasOpenWindow = windows.values.contains { window in
            window !== closingWindow && (window.isVisible || window.isMiniaturized)
        }
        setRegular(showDockIcon || !statusItemAvailable || hasOpenWindow)
    }

    private func setRegular(_ regular: Bool) {
        let policy: NSApplication.ActivationPolicy = regular ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    var statusItemAvailable = true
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
    func show<Content: View>(id: String, title: String, size: NSSize, minSize: NSSize, headerless: Bool = false, autosave: Bool = false, @ViewBuilder content: () -> Content) {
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
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        if headerless { window.styleMask.subtract([.miniaturizable, .resizable]) }
        window.isMovableByWindowBackground = true
        window.isMovable = true
        window.contentMinSize = minSize
        window.setContentSize(Self.fitting(size, minSize: minSize))
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        #if DEBUG
        let isolatedQA = ProcessInfo.processInfo.environment["LV_UI_QA"] != nil
        #else
        let isolatedQA = false
        #endif
        if autosave && !isolatedQA {
            let frameName = "BellaVox Desktop"
            window.setFrameUsingName(frameName)
            window.setFrameAutosaveName(frameName)
        }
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
        windows[id]?.isVisible == true || windows[id]?.isMiniaturized == true
    }

    func close(id: String) {
        windows[id]?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === windows[Self.mainID] {
            navigation.searchOpen = false
            navigation.sheetAfterDismissal = nil
            navigation.sheet = nil
        }
        applyActivationPolicy(excluding: window)
    }

    private func present(_ window: NSWindow) {
        setRegular(true)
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
    override func cancelOperation(_ sender: Any?) {
        performClose(sender)
    }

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

// Hex src/rune_ui/sidebar.rs and src/rune_ui/find_popover/catalog.rs.
enum DesktopPane: String, CaseIterable, Identifiable {
    case general = "General"
    case output = "Output"
    case history = "History"
    case meetings = "Meetings"
    case labs = "Labs"
    case whatsNew = "What's new"

    static let sidebar: [Self] = [.general, .output, .history, .meetings, .labs]
    static let keyboardOrder: [Self] = sidebar + [.whatsNew]

    var id: Self { self }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .output: "text.alignleft"
        case .meetings: "person.2"
        case .history: "clock"
        case .labs: "flask"
        case .whatsNew: "book"
        }
    }
}

enum DesktopSheet: String, Identifiable {
    case vocabulary, addTerm, appRules, meetingSettings, shortcutMode, models
    var id: Self { self }
}

@MainActor
@Observable
final class DesktopNavigation {
    var pane = DesktopPane.general
    var searchOpen = false
    var sheet: DesktopSheet?
    var settingsAnchor: String?
    var sheetAfterDismissal: DesktopSheet?

    func select(_ pane: DesktopPane, anchor: String? = nil) {
        self.pane = pane
        searchOpen = false
        settingsAnchor = anchor
    }
}

struct DesktopView: View {
    let model: AppModel
    var navigation: DesktopNavigation { model.windows.navigation }

    var body: some View {
        @Bindable var navigation = navigation
        HStack(spacing: 0) {
            sidebar
                .frame(width: 220)
            VStack(spacing: 0) {
                switch navigation.pane {
                case .history: HistoryView(model: model)
                case .meetings: MeetingsView(model: model)
                case .labs: DesktopLabsView(model: model)
                case .whatsNew: WhatsNewView()
                default:
                    SettingsView(model: model, pane: navigation.pane)
                        .id(navigation.pane)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.12))
                    .allowsHitTesting(false)
            }
            .padding([.top, .bottom, .trailing], 8)
        }
        .background(.regularMaterial)
        .overlay {
            if navigation.searchOpen {
                Color.clear.contentShape(Rectangle())
                    .onTapGesture { navigation.searchOpen = false }
                    .overlay(alignment: .top) {
                        SettingsSearchView(navigation: navigation)
                            .padding(.top, 62)
                            .padding(.leading, 220)
                    }
            }
        }
        .sheet(item: $navigation.sheet, onDismiss: {
            if let next = navigation.sheetAfterDismissal {
                navigation.sheetAfterDismissal = nil
                navigation.sheet = next
            }
        }) { sheet in
            switch sheet {
            case .vocabulary, .addTerm: VocabularySheet(model: model, addTerm: sheet == .addTerm)
            case .appRules: AppRulesSheet(model: model)
            case .meetingSettings: MeetingSettingsSheet(model: model)
            case .shortcutMode: ShortcutModeSheet(model: model)
            case .models: SpeechModelsSheet(model: model)
            }
        }
        .environment(\.locale, model.settings.interfaceLanguage.locale)
        .onChange(of: model.settings) { _, _ in model.persistSettings() }
        .onChange(of: model.dictionary) { _, _ in model.persistDictionary() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(DesktopPane.sidebar) { pane in
                sidebarRow(pane)
            }
            Spacer()
            sidebarRow(.whatsNew)
            Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? Brand.name)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(8)
        }
        .padding(.top, 40)
        .padding(.horizontal, 8)
        .padding(.bottom, 12)
        .frame(maxHeight: .infinity)
    }

    private func sidebarRow(_ pane: DesktopPane) -> some View {
        SidebarButton(pane: pane, selected: navigation.pane == pane) {
            navigation.select(pane)
        }
        .frame(height: 28)
        .background(navigation.pane == pane ? Color.primary.opacity(0.075) : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct SidebarButton: NSViewRepresentable {
    let pane: DesktopPane
    let selected: Bool
    let select: () -> Void

    func makeNSView(context: Context) -> NavigationButton {
        let button = NavigationButton()
        button.setButtonType(.momentaryChange)
        button.bezelStyle = .rounded
        button.isBordered = false
        button.alignment = .left
        button.imagePosition = .imageLeading
        button.target = button
        button.action = #selector(NavigationButton.choose)
        return button
    }

    func updateNSView(_ button: NavigationButton, context: Context) {
        button.attributedTitle = NSAttributedString(string: "  " + pane.rawValue, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: selected ? .semibold : .regular),
        ])
        button.setAccessibilityLabel(pane.rawValue)
        button.setAccessibilityValue(selected ? "Selected" : "")
        button.image = NSImage(systemSymbolName: pane.icon, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        button.select = select
    }

    final class NavigationButton: NSButton {
        var select: (() -> Void)?
        @objc func choose() { select?() }

        override func mouseDown(with event: NSEvent) { choose() }
    }
}
