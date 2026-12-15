import AppKit
import LVCapture
import LVCore
import LVInput
import LVAppUI
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// Hex src/rune_ui/general/page.rs, output.rs and list_detail.rs.
struct SettingsView: View {
    @Bindable var model: AppModel
    let pane: DesktopPane
    @ViewState private var dockVisible = true
    @ViewState private var loginStatus = SMAppService.Status.notFound
    @ViewState private var loginError: String?
    @ViewState private var clearHistoryArmed = false

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(pane.rawValue)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        switch pane {
                        case .general: general
                        case .output: output
                        default: EmptyView()
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.windows.navigation.settingsAnchor, initial: true) { _, anchor in
                    if let anchor { proxy.scrollTo(anchor, anchor: .top) }
                }
            }
        }
        .onAppear {
            dockVisible = model.windows.showDockIcon
            if pane == .general { loginStatus = SMAppService.mainApp.status }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if pane == .general { loginStatus = SMAppService.mainApp.status }
        }
        .onDisappear { if pane == .general { model.cancelRecordingCopyShortcut() } }
    }

    // Hex general/page.rs. macOS's platform capabilities omit the listener card.
    private var general: some View {
        Group {
            permissions
            if let error = model.settingsError {
                SettingsGroup(title: "Status") {
                    SettingsRow(error, icon: "exclamationmark.triangle") { EmptyView() }
                }
            }
            basics
            dictation
            generalOutput
            history
            application
        }
    }

    @ViewBuilder
    private var permissions: some View {
        if !model.windows.isOpen(id: AppModel.onboardingWindowID),
           model.microphonePermission != .granted || model.accessibilityPermission != .granted {
            SettingsGroup(title: "Permissions needed") {
                if model.microphonePermission != .granted {
                    SettingsRow("Microphone", detail: "BellaVox cannot record dictation until microphone access is restored.") {
                        if model.microphonePermission == .denied {
                            Button("Open settings") { model.openSystemSettings(.microphone) }
                        } else {
                            Button("Allow") { Task { await model.requestMicrophone() } }
                        }
                    }
                    .id("Microphone permission")
                }
                if model.accessibilityPermission != .granted {
                    SettingsRow("Accessibility", detail: "BellaVox cannot recognize the dictation shortcut or paste into other apps.") {
                        Button("Allow") { model.promptAccessibility() }
                    }
                    .id("Accessibility")
                }
            }
        }
    }

    private var basics: some View {
        SettingsGroup {
            SettingsRow("Shortcut", icon: "keyboard") {
                if model.enhancedModeActive {
                    Picker("Shortcut", selection: $model.settings.hotkey.trigger) {
                        ForEach(HotkeyConfiguration.Trigger.allCases, id: \.self) { trigger in
                            Text(MenuShortcuts.triggerName(trigger, side: model.settings.hotkey.shortcutSide)).tag(trigger)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                } else if model.settings.copyShortcut.isEnabled {
                    CopyShortcutControls(model: model)
                } else {
                    Text("Off").foregroundStyle(.secondary)
                }
            }
            .id("Shortcut")
            SettingsRow("Shortcut mode", icon: "hand.raised") {
                if model.enhancedModeActive {
                    valueButton(model.settings.hotkey.shortcutMode.rawValue, label: "Shortcut mode") {
                        model.windows.navigation.sheet = .shortcutMode
                    }
                } else {
                    Text("Tap").foregroundStyle(.secondary)
                }
            }
            .id("Shortcut mode")
            if model.enhancedModeActive && model.settings.hotkey.shortcutMode != .hold {
                SettingsRow("Cancel", detail: "Discards the recording", icon: "xmark.circle") {
                    keyToggle("Cancel", key: "Esc", binding: $model.settings.hotkey.escapeCancels)
                }
                .id("Cancel")
            }
            SettingsRow("Language", icon: "character.bubble") {
                Text("English").foregroundStyle(.secondary)
            }
            .id("Language")
            speechModel
            SettingsRow("Vocabulary", icon: "book") {
                valueButton(vocabularySummary, label: "Vocabulary") {
                    model.openVocabulary()
                }
            }
            .id("Vocabulary")
            MicrophoneSettingsRows(model: model)
            SettingsRow("Launch at login", icon: "power") {
                switch loginStatus {
                // macOS reports .notFound for a main app that has never been registered, so it
                // offers the switch too; register() makes the first registration.
                case .enabled, .notRegistered, .notFound:
                    rowToggle("Launch at login", Binding(get: { loginStatus == .enabled }, set: setLaunchAtLogin))
                case .requiresApproval:
                    Button("Open settings") { SMAppService.openSystemSettingsLoginItems() }
                default:
                    Text("Unavailable").foregroundStyle(.secondary)
                }
            }
            .id("Launch at login")
            if let loginError {
                SettingsRow(loginError, icon: "exclamationmark.triangle") { EmptyView() }
            }
        }
    }

    private var vocabularySummary: String {
        switch model.dictionary.count {
        case 0: "None"
        case 1: "1 term"
        case let count: "\(count) terms"
        }
    }

    private var speechModel: some View {
        let state = model.modelState(.asr)
        let detail: String? = switch state {
        case .missing: "No speech model installed. Download one or add a model file."
        case .queued, .downloading: "BellaVox can't listen until the speech model has downloaded"
        case .verifying: "Verifying model"
        case .error(let error): "No speech model installed: \(error)"
        case .working(let label): label
        case .installed: nil
        }
        return SettingsRow("Speech model", detail: detail, icon: "waveform") {
            switch state {
            case .downloading(let progress):
                ProgressView(value: Double(progress.percent), total: 100)
                    .frame(width: 68)
                Text("\(progress.percent)%").monospacedDigit().foregroundStyle(.secondary)
            case .missing, .error:
                Button("Download") { model.downloadModels([.asr]) }
                    .disabled(!model.canModifyModels)
                Button("Add model file…") { model.importModelsFolder() }
                    .disabled(!model.canRemoveModel)
            default: EmptyView()
            }
            valueButton("Parakeet", label: "Speech model") { model.openSpeechModels() }
        }
        .id("Speech model")
    }

    private var dictation: some View {
        SettingsGroup(title: "Dictation") {
            if model.enhancedModeActive,
               [.rightOption, .rightCommand].contains(model.settings.hotkey.trigger) {
                SettingsRow("Shortcut side", icon: "arrow.left.and.right") {
                    Picker("Shortcut side", selection: $model.settings.hotkey.shortcutSide) {
                        ForEach(HotkeyConfiguration.ShortcutSide.allCases, id: \.self) { side in
                            Text(side.rawValue).tag(side)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .id("Shortcut side")
            }
            // Hex general.rs: Avoid Bluetooth, then Words on screen, then Learn from corrections.
            BluetoothMicrophoneSettingsRow(model: model)
            dictationVocabularyRows
            SettingsRow("Copy-mode shortcut", detail: copyStatusDescription, icon: "keyboard") {
                if model.enhancedModeActive && model.settings.copyShortcut.isEnabled {
                    CopyShortcutControls(model: model)
                }
                rowToggle("Copy-mode shortcut", $model.settings.copyShortcut.isEnabled)
            }
            .id("Copy-mode shortcut")
            if model.recordingCopyShortcut, let validation = model.copyShortcutValidationMessage {
                SettingsRow(validation, icon: "exclamationmark.triangle") { EmptyView() }
            } else if model.copyShortcutStatus.canRetry {
                SettingsRow("Copy-mode shortcut", icon: "keyboard") {
                    Button("Retry Shortcut") { model.retryCopyShortcutRegistration() }
                }
            }
            ForEach(AdditionalShortcut.allCases, id: \.self) { action in
                additionalShortcutRow(action)
                    .id(action.title)
            }
            if model.enhancedModeActive {
                if model.settings.hotkey.shortcutMode == .hold {
                    SettingsRow("Esc cancels dictation", icon: "xmark.circle") {
                        rowToggle("Esc cancels dictation", $model.settings.hotkey.escapeCancels)
                    }
                }
                SettingsRow("Hold threshold", icon: "timer") {
                    Slider(value: $model.settings.hotkey.holdThresholdSeconds, in: 0.15...0.6, step: 0.05)
                        .accessibilityLabel("Hold threshold")
                        .frame(width: 100)
                    Text("\(Int((model.settings.hotkey.holdThresholdSeconds * 1000).rounded())) ms")
                        .monospacedDigit()
                }
                SettingsRow("Hold Space to mute while hands-free", icon: "mic.slash") {
                    rowToggle("Hold Space to mute while hands-free", $model.settings.hotkey.holdSpaceToMute)
                }
                SettingsRow("Confirm before discarding long dictations", icon: "exclamationmark.shield") {
                    rowToggle("Confirm before discarding long dictations", $model.settings.hotkey.confirmLongCancel)
                        .disabled(!model.settings.hotkey.escapeCancels)
                }
            }
        }
    }

    private var generalOutput: some View {
        SettingsGroup(title: "Output") {
            let pasteLast = $model.settings.hotkey.pasteLastPickerShortcut
            SettingsRow("Paste last dictation", detail: pasteLast.wrappedValue ? nil : "Default shortcut: ⌥+⇧+V", icon: "clipboard") {
                keyToggle("Paste last dictation", key: MenuShortcuts.pasteLastHint, binding: pasteLast)
                    .disabled(!model.enhancedModeActive)
            }
            .id("Paste last dictation")
            SettingsRow("While dictating", icon: "speaker.slash") {
                Picker("While dictating", selection: $model.settings.recordingAudioBehavior) {
                    ForEach(RecordingAudioBehavior.allCases, id: \.self) { behavior in
                        Text(behavior.rawValue).tag(behavior)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            .id("While dictating")
            if model.settings.recordingAudioBehavior == .lowerAudio {
                SettingsRow("Lower to", detail: "Percent of the current output volume", icon: "speaker.wave.2") {
                    Slider(value: $model.settings.recordingDuckVolume, in: 0...1, step: 0.01)
                        .frame(width: 150)
                        .accessibilityLabel("Volume while recording")
                    Text(model.settings.recordingDuckVolume.formatted(.percent.precision(.fractionLength(0))))
                        .monospacedDigit()
                }
            }
            SettingsRow("Dictation HUD", icon: "macwindow") {
                Picker("Dictation HUD", selection: $model.settings.dictationHUDPosition) {
                    ForEach(DictationHUDPosition.allCases, id: \.self) { position in
                        Text(position.rawValue).tag(position)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            .id("Dictation HUD")
        }
    }

    private var history: some View {
        let days = model.settings.historyRetentionDays
        let choices = DictationRetention.choices
        return SettingsGroup(title: "History") {
            SettingsRow("Retention", detail: days == DictationRetention.off ? "Keeps no new dictations" : nil, icon: "clock") {
                Picker("History retention", selection: Binding(get: { model.settings.historyRetentionDays }, set: model.setDictationRetention)) {
                    ForEach(choices, id: \.self) { option in
                        Text(DictationRetention.label(option)).tag(option)
                    }
                    if !choices.contains(days) {
                        Text(DictationRetention.label(days)).tag(days)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            .id("Retention")
            SettingsRow("Keep audio too", detail: "Lets you transcribe a dictation again", icon: "speaker.wave.2", tag: "Lab") {
                rowToggle("Keep audio too", $model.settings.retainDictationAudio)
            }
            .id("Keep audio too")
            SettingsRow("Clear all history", icon: "trash") {
                if clearHistoryArmed {
                    Button("Cancel") { clearHistoryArmed = false }
                    Button("Clear all history", role: .destructive) {
                        clearHistoryArmed = false
                        Task { await model.deleteAllHistory() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button("Clear…", role: .destructive) { clearHistoryArmed = true }
                        .foregroundStyle(.red)
                }
            }
            .id("Clear all history")
        }
    }

    private var application: some View {
        SettingsGroup(title: "Application") {
            SettingsRow("Show Dock icon", icon: "dock.rectangle") { rowToggle("Show Dock icon", $dockVisible) }
                .onChange(of: dockVisible) { _, visible in model.windows.showDockIcon = visible }
                .id("Show Dock icon")
            SoundSettingsRows(model: model)
            SettingsRow("Hide overlays from screen sharing", icon: "rectangle.on.rectangle.slash") {
                rowToggle("Hide overlays from screen sharing", $model.settings.hideOverlaysFromScreenSharing)
                    .disabled(model.demoMode)
            }
            SettingsRow("Demo Mode", detail: "Show overlays in screen shares until you quit.", icon: "record.circle") {
                rowToggle("Demo Mode", Binding(get: { model.demoMode }, set: { model.setDemoMode($0) }))
            }
            .id("Demo Mode")
            SettingsRow("Setup Assistant", icon: "sparkles") {
                Button("Open Setup…") { model.openOnboarding() }
            }
            .id("Setup Assistant")
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled { try service.register() } else { try service.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        loginStatus = service.status
    }

    private func valueButton(_ value: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Text(value)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }

    private func keyToggle(_ title: String, key: String, binding: Binding<Bool>) -> some View {
        HStack(spacing: 6) {
            if !binding.wrappedValue { Button("Reset") { binding.wrappedValue = true } }
            Button(binding.wrappedValue ? key : "Off") { binding.wrappedValue.toggle() }
                .font(.body.monospaced())
                .accessibilityLabel(title)
                .accessibilityValue(binding.wrappedValue ? key : "Off")
        }
    }

    var dictationVocabularyRows: some View {
        Group {
            SettingsRow("Words on screen", detail: "Names in the window you're dictating into help BellaVox spell them. Never saved", icon: "macwindow") {
                rowToggle("Words on screen", $model.settings.screenVocabulary)
            }
            .id("Words on screen")
            SettingsRow("Learn from corrections", detail: "Correct the same spelling in two separate pastes to review it in Output. Only approved terms are saved.", icon: "pencil") {
                rowToggle("Learn from corrections", $model.settings.learnFromCorrections)
            }
            .id("Learn from corrections")
        }
    }

    private var output: some View {
        Group {
            SettingsGroup(title: "Dictation") {
                SettingsRow("Style", detail: Self.styleDescription(model.settings.dictationStyle)) {
                    Picker("Style", selection: $model.settings.dictationStyle) {
                        ForEach(DictationStyle.allCases, id: \.self) { style in
                            Text(Self.styleName(style)).tag(style)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .id("Style")
                SettingsRow("Remove filler words", detail: "Remove hesitations such as “um” and “uh.”") {
                    rowToggle("Remove filler words", $model.settings.removeFillerWords)
                        .disabled(model.settings.dictationStyle == .verbatim)
                }
                SettingsRow("Spoken formatting", detail: "Apply phrases such as “new line.”") {
                    rowToggle("Spoken formatting", $model.settings.spokenFormatting)
                        .disabled(model.settings.dictationStyle == .verbatim)
                }
                SettingsRow("Spoken numbers", detail: "Convert spoken numbers to digits.") {
                    rowToggle("Spoken numbers", $model.settings.output.spokenNumbers)
                        .disabled(model.settings.dictationStyle == .verbatim)
                }
                SettingsRow("Apple Intelligence cleanup", detail: cleanupDescription) {
                    rowToggle("Apple Intelligence cleanup", $model.settings.appleIntelligenceCleanup)
                }
                .id("Apple Intelligence cleanup")
                SettingsRow("Restore clipboard after pasting") {
                    rowToggle("Restore clipboard after pasting", $model.settings.restoreClipboard)
                }
            }
            SettingsGroup(title: "Customization") {
                SettingsRow("Per-app rules", detail: "Set style, speech formatting, and signatures by app.", icon: "app.badge") {
                    Button("Manage…") { model.windows.navigation.sheet = .appRules }
                }
                .id("Per-app rules")
                OutputPractice(model: model).id("Try your output rules")
                ForEach(model.correctionSuggestions, id: \.self) { spelling in
                    SettingsRow(spelling, detail: "Vocabulary suggestion from repeated corrections") {
                        HStack {
                            Button("Dismiss") { model.resolveCorrection(spelling, save: false) }
                            Button("Add to Vocabulary") { model.resolveCorrection(spelling, save: true) }
                        }
                    }
                }
            }
        }
    }

    private var cleanupDescription: String {
        switch model.cleanupAvailability {
        case .available: "Polish dictation and generate meeting notes on this Mac."
        case .disabledByUser: "Use on-device cleanup for plain prose in the Polished style."
        case .unavailable(let reason): "Unavailable on this Mac (\(reason))."
        }
    }

    private var copyStatusDescription: String? {
        if model.recordingCopyShortcut { return "Press a Control or Command combination, or Esc to cancel." }
        switch model.copyShortcutStatus {
        case .pausedForEnhancedMode: return "Resumes if Accessibility access is removed."
        case .conflict: return "This combination is already in use."
        case .unavailable: return "macOS could not register this combination."
        default: return nil
        }
    }

    private func additionalShortcutRow(_ action: AdditionalShortcut) -> some View {
        let binding = model.additionalShortcuts[action]
        let status = model.additionalShortcutStatuses[action]
        let recording = model.recordingAdditionalShortcut == action
        let anotherCapture = model.recordingCopyShortcut || (model.recordingAdditionalShortcut != nil && !recording)
        let purpose = action == .dictationToggle
            ? "Starts or stops dictation with a press."
            : "Starts a meeting or stops and saves the current recording."
        let detail = recording
            ? model.copyShortcutValidationMessage ?? "Press a Control or Command combination, or Esc to cancel."
            : status?.detail ?? purpose
        return SettingsRow(action.title, detail: detail, icon: "keyboard") {
            if recording {
                Button("Cancel") { model.cancelRecordingCopyShortcut() }
            } else {
                if let binding {
                    Text(binding.displayString)
                        .monospaced()
                        .accessibilityLabel(binding.spokenDescription)
                    if status?.canRetry == true {
                        Button("Retry") { model.reconcileInputShortcuts(retryAdditionalShortcut: action) }
                            .accessibilityLabel("Retry \(action.title.lowercased())")
                            .disabled(anotherCapture)
                    }
                    Button("Remove") { model.setAdditionalShortcut(nil, for: action) }
                        .accessibilityLabel("Remove \(action.title.lowercased())")
                        .disabled(anotherCapture)
                }
                Button(binding == nil ? "Set Shortcut…" : "Change…") { model.beginRecordingAdditionalShortcut(action) }
                    .accessibilityLabel("\(binding == nil ? "Set" : "Change") \(action.title.lowercased())")
                    .disabled(anotherCapture)
            }
        }
    }
    static func runningApps() -> [(name: String, bundleID: String)] {
        let own = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> (name: String, bundleID: String)? in
                guard let id = app.bundleIdentifier, id != own, seen.insert(id).inserted else { return nil }
                return (app.localizedName ?? id, id)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func styleName(_ style: DictationStyle) -> String {
        switch style {
        case .polished: return "Polished"
        case .casual: return "Casual"
        case .notes: return "Notes"
        case .verbatim: return "Verbatim"
        }
    }

    static func styleDescription(_ style: DictationStyle) -> String {
        switch style {
        case .polished: return "Capitalized sentences; optional Apple Intelligence cleanup fixes punctuation."
        case .casual: return "Relaxed messages: no forced capital at the start and no final period."
        case .notes: return "Each sentence becomes a \u{201C}- \u{201D} bullet line."
        case .verbatim: return "Exactly as transcribed: only your vocabulary is applied."
        }
    }

}

struct PaneHeader<Actions: View>: View {
    let title: String
    @ViewBuilder var actions: Actions

    init(_ title: String, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                actions
            }
            .controlSize(.small)
            .padding(.horizontal, 16)
            .frame(height: 52)
            Divider()
        }
    }
}

extension PaneHeader where Actions == EmptyView {
    init(_ title: String) { self.init(title) { EmptyView() } }
}

struct SettingsGroup<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        row
                        if row.id != rows.last?.id {
                            Divider().padding(.horizontal, 16)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.36), in: RoundedRectangle(cornerRadius: 8))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.10))
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsRow<Control: View>: View {
    let title: String
    let detail: String?
    let icon: String?
    let tag: String?
    let control: Control

    init(_ title: String, detail: String? = nil, icon: String? = nil, tag: String? = nil,
         @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.icon = icon
        self.tag = tag
        self.control = control()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .frame(width: 20)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                        if let tag {
                            Text(tag)
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 5)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                        }
                    }
                    if let detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 4)
                HStack(spacing: 6) { control }
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .frame(minHeight: detail == nil ? 48 : 60)
        }
    }
}

private func rowToggle(_ title: String, _ binding: Binding<Bool>) -> some View {
    Toggle(title, isOn: binding).labelsHidden().toggleStyle(.switch)
}

struct SettingsSearchView: View {
    let navigation: DesktopNavigation
    @FocusState private var focused: Bool
    @ViewState private var query = ""
    @ViewState private var highlighted = 0

    private struct Result: Identifiable {
        let title: String
        let pane: DesktopPane
        var anchor: String?
        var sheet: DesktopSheet?
        var keywords = ""
        var id: String { title }
    }

    private static let catalog: [Result] = [
        Result(title: "Accessibility", pane: .general, anchor: "Accessibility", keywords: "permissions auto paste"),
        Result(title: "Microphone", pane: .general, anchor: "Microphone permission", keywords: "permission capture"),
        Result(title: "Shortcut", pane: .general, anchor: "Shortcut", keywords: "keybind trigger dictation"),
        Result(title: "Shortcut mode", pane: .general, anchor: "Shortcut mode", keywords: "hold tap"),
        Result(title: "Shortcut side", pane: .general, anchor: "Shortcut side", keywords: "left either right"),
        Result(title: "Cancel", pane: .general, anchor: "Cancel", keywords: "discard escape"),
        Result(title: "Language", pane: .general, anchor: "Language", keywords: "transcription"),
        Result(title: "Speech model", pane: .general, anchor: "Speech model", keywords: "parakeet download import"),
        Result(title: "Vocabulary", pane: .general, anchor: "Vocabulary", keywords: "terms dictionary spelling"),
        Result(title: "Launch at login", pane: .general, anchor: "Launch at login", keywords: "startup"),
        Result(title: "Copy-mode shortcut", pane: .general, anchor: "Copy-mode shortcut", keywords: "hotkey keybind"),
        Result(title: AdditionalShortcut.dictationToggle.title, pane: .general, anchor: AdditionalShortcut.dictationToggle.title, keywords: "second shortcut hotkey keybind"),
        Result(title: AdditionalShortcut.meetingToggle.title, pane: .general, anchor: AdditionalShortcut.meetingToggle.title, keywords: "start stop recording shortcut hotkey keybind"),
        Result(title: "While dictating", pane: .general, anchor: "While dictating", keywords: "mute lower audio"),
        Result(title: "Paste last dictation", pane: .general, anchor: "Paste last dictation", keywords: "shortcut picker browse clipboard"),
        Result(title: "Dictation HUD", pane: .general, anchor: "Dictation HUD", keywords: "indicator overlay"),
        Result(title: "Retention", pane: .general, anchor: "Retention", keywords: "history storage"),
        Result(title: "Keep audio too", pane: .general, anchor: "Keep audio too", keywords: "history lab recordings"),
        Result(title: "Clear all history", pane: .general, anchor: "Clear all history", keywords: "delete dictations"),
        Result(title: "Show Dock icon", pane: .general, anchor: "Show Dock icon"),
        Result(title: "Demo Mode", pane: .general, anchor: "Demo Mode", keywords: "privacy screen sharing overlays"),
        Result(title: "Setup Assistant", pane: .general, anchor: "Setup Assistant", keywords: "onboarding"),
        Result(title: "Style", pane: .output, anchor: "Style", keywords: "dictation spoken formatting fillers"),
        Result(title: "Apple Intelligence cleanup", pane: .output, anchor: "Apple Intelligence cleanup"),
        Result(title: "Words on screen", pane: .general, anchor: "Words on screen", keywords: "names spelling vocabulary"),
        Result(title: "Learn from corrections", pane: .general, anchor: "Learn from corrections", keywords: "spelling vocabulary"),
        Result(title: "Try your output rules", pane: .output, anchor: "Try your output rules", keywords: "practice test preview formatting vocabulary"),
        Result(title: "Per-app rules", pane: .output, anchor: "Per-app rules", keywords: "signature output"),
        Result(title: "Meeting Settings", pane: .meetings, sheet: .meetingSettings, keywords: "calendar export retention recording"),
        Result(title: "History", pane: .history, keywords: "dictation")
    ] + DesktopLabRow.all.map { lab in
        Result(title: lab.title, pane: .labs, anchor: lab.title, keywords: lab.detail)
    }

    var body: some View {
        let terms = query.split(whereSeparator: \.isWhitespace)
        let results = terms.isEmpty ? [] : Self.catalog.filter { entry in
            terms.allSatisfy {
                "\(entry.title) \(entry.pane.rawValue) \(entry.keywords)".localizedCaseInsensitiveContains(String($0))
            }
        }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find a setting or lab", text: $query)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onSubmit {
                        if results.indices.contains(highlighted) { choose(results[highlighted]) }
                    }
                    .onKeyPress(.downArrow) {
                        if !results.isEmpty { highlighted = min(highlighted + 1, results.count - 1) }
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        highlighted = max(highlighted - 1, 0)
                        return .handled
                    }
            }
            .padding(10)
            if !terms.isEmpty {
                Divider()
                if results.isEmpty {
                    Text("No matching settings or labs").foregroundStyle(.secondary).padding(12)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(spacing: 2) {
                                ForEach(Array(results.enumerated()), id: \.element.id) { index, result in
                                    Button { choose(result) } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: result.pane.icon)
                                                .frame(width: 16)
                                                .foregroundStyle(.secondary)
                                            Text(result.title).fontWeight(.medium)
                                            Spacer()
                                            Text(result.pane.rawValue).font(.caption).foregroundStyle(.secondary)
                                        }
                                        .padding(8)
                                        .contentShape(Rectangle())
                                        .background(index == highlighted ? Color.primary.opacity(0.08) : .clear,
                                                    in: RoundedRectangle(cornerRadius: 5))
                                    }
                                    .buttonStyle(.plain)
                                    .id(index)
                                }
                            }
                            .padding(4)
                        }
                        .frame(height: min(202, CGFloat(results.count * 36 + 8)))
                        .onChange(of: highlighted) { _, index in proxy.scrollTo(index) }
                    }
                }
            }
        }
        .frame(width: 448)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.15)).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.2), radius: 12, y: 5)
        .onAppear { focused = true }
        .onChange(of: query) { _, _ in highlighted = 0 }
        .onExitCommand { navigation.searchOpen = false }
        .accessibilityLabel("Find a setting or lab")
    }

    private func choose(_ result: Result) {
        navigation.select(result.pane, anchor: result.anchor)
        navigation.sheet = result.sheet
    }
}

struct ShortcutModeSheet: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader("Shortcut mode") { Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
            SettingsGroup {
                option(.hold, "Hold to talk, let go to paste")
                option(.tap, "Tap to talk hands-free, tap again to paste")
                option(.holdOrTap, "Hold to talk, or tap to talk hands-free")
            }
            .padding(16)
        }
        .frame(width: 640)
        .onExitCommand { dismiss() }
    }

    private func option(_ mode: HotkeyConfiguration.ShortcutMode, _ detail: String) -> some View {
        SettingsRow(mode.rawValue, detail: detail, icon: "hand.raised") {
            if model.settings.hotkey.shortcutMode == mode {
                Image(systemName: "checkmark").accessibilityLabel("Selected")
            } else {
                Button("Choose") {
                    model.settings.hotkey.shortcutMode = mode
                    model.persistSettings()
                    dismiss()
                }
            }
        }
    }
}

struct VocabularySheet: View {
    @Bindable var model: AppModel
    let addTerm: Bool
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedTerm: UUID?

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader("Vocabulary") { Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
            ScrollViewReader { proxy in
                ScrollView {
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                        GridRow {
                            Text("Spell as")
                            Text("Misheard as (optional)")
                            Color.clear.frame(width: 20, height: 1)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        // Rows bind by id, not by index: a removed row's fields may still be read
                        // during the update that deletes it, and an index binding traps there.
                        ForEach(model.dictionary) { entry in
                            GridRow {
                                TextField("Spell as", text: binding(entry.id, \.replacement))
                                    .focused($focusedTerm, equals: entry.id)
                                TextField("Misheard as", text: binding(entry.id, \.heard))
                                Button {
                                    remove(entry.id)
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Remove term")
                            }
                            .id(entry.id)
                        }
                    }
                    .padding(16)
                }
                .onChange(of: focusedTerm) { _, id in if let id { proxy.scrollTo(id) } }
            }
            Divider()
            HStack {
                Button("Add Term") { append() }
                Spacer()
                Button("Import CSV…") { model.importVocabularyCSV() }
                Button("Export CSV…") { model.exportVocabularyCSV() }.disabled(model.dictionary.isEmpty)
            }
            .padding(14)
            if let message = model.vocabularyMessage {
                Text(message).font(.caption).foregroundStyle(.secondary).padding(.bottom, 10)
            }
        }
        .frame(width: 570, height: 370)
        .onAppear { if addTerm { append() } }
        .onExitCommand { dismiss() }
    }

    private func binding(_ id: UUID, _ field: WritableKeyPath<DictionaryEntry, String>) -> Binding<String> {
        Binding(
            get: { model.dictionary.first { $0.id == id }?[keyPath: field] ?? "" },
            set: { value in
                guard let index = model.dictionary.firstIndex(where: { $0.id == id }) else { return }
                model.dictionary[index][keyPath: field] = value
            }
        )
    }

    private func remove(_ id: UUID) {
        if focusedTerm == id { focusedTerm = nil }
        model.dictionary.removeAll { $0.id == id }
    }

    private func append() {
        let entry = DictionaryEntry(heard: "", replacement: "")
        model.dictionary.append(entry)
        focusedTerm = entry.id
    }
}

struct AppRulesSheet: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader("Per-app rules") { Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
            if model.settings.output.appRules.isEmpty {
                ContentUnavailableView("No app rules", systemImage: "app.badge", description: Text("Add a rule to customize dictation for an app."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        // Bind by id (see VocabularySheet): an index binding traps when a rule is removed.
                        ForEach(model.settings.output.appRules) { rule in
                            AppRuleEditor(rule: Binding(
                                get: { model.settings.output.appRules.first { $0.id == rule.id } ?? rule },
                                set: { value in
                                    guard let index = model.settings.output.appRules.firstIndex(where: { $0.id == rule.id }) else { return }
                                    model.settings.output.appRules[index] = value
                                }
                            )) {
                                model.settings.output.appRules.removeAll { $0.id == rule.id }
                            }
                            Divider()
                        }
                    }
                    .padding(16)
                }
            }
            HStack {
                Menu("Add Rule") {
                    Button("Custom Rule") {
                        model.settings.output.appRules.append(AppOutputRule(name: "New rule"))
                    }
                    ForEach(SettingsView.runningApps(), id: \.bundleID) { app in
                        Button(app.name) {
                            model.settings.output.appRules.append(AppOutputRule(name: app.name, bundleIdentifier: app.bundleID))
                        }
                    }
                }
                .fixedSize()
                Spacer()
            }
            .padding(14)
        }
        .frame(width: 580, height: 420)
        .onExitCommand { dismiss() }
    }
}

struct MeetingSettingsSheet: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var pendingAudioDays: Int?
    @ViewState private var calendars: [MeetingCalendarChoice] = []
    @ViewState private var appSelectionError: String?

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader("Meeting Settings") { Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SettingsGroup(title: "Recording") {
                        SettingsRow("Offer to record calls", detail: "Show a recording offer when a call starts.") {
                            rowToggle("Offer to record calls", $model.settings.offerToRecordCalls)
                        }
                        if model.settings.offerToRecordCalls {
                            DisclosureGroup("Call apps") {
                                SettingsRow("Browsers", detail: "Applies to all tabs. BellaVox does not inspect URLs.") {
                                    rowToggle("Browsers", $model.settings.offerBrowserCalls)
                                }
                                ForEach(Array(Set(CallAppCatalog.apps.values)).sorted { $0.displayName < $1.displayName }, id: \.self) { provider in
                                    SettingsRow(provider.displayName) {
                                        rowToggle(provider.displayName, Binding(
                                            get: { !model.settings.excludedCallProviders.contains(provider.rawValue) },
                                            set: { enabled in
                                                if enabled { model.settings.excludedCallProviders.remove(provider.rawValue) }
                                                else { model.settings.excludedCallProviders.insert(provider.rawValue) }
                                            }
                                        ))
                                    }
                                }
                            }
                        }
                        SettingsRow("Live transcription", detail: "Generate a draft transcript during recording.") {
                            rowToggle("Live transcription", $model.settings.liveRollingTranscription)
                        }
                    }
                    SettingsGroup(title: "Calendar") {
                        SettingsRow("Calendar access", detail: "Use meeting titles, attendees and call links.") {
                            if model.calendarAccess == .granted {
                                Label("Allowed", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                            } else {
                                CalendarAccessControls(model: model)
                            }
                        }
                        SettingsRow("Calendar reminders", detail: "Offer to join or record before a meeting starts.") {
                            rowToggle("Calendar reminders", $model.settings.showCalendarReminders)
                                .disabled(model.calendarAccess != .granted)
                        }
                        SettingsRow("Remind me") {
                            Picker("Remind me", selection: $model.settings.calendarReminderLead) {
                                ForEach(AppSettings.CalendarReminderLead.allCases, id: \.self) { lead in
                                    Text(lead == .atStart ? "At start" : lead.rawValue == 1 ? "1 minute before" : "\(lead.rawValue) minutes before").tag(lead)
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                            .disabled(model.calendarAccess != .granted || !model.settings.showCalendarReminders)
                        }
                        if model.calendarAccess == .granted {
                            SettingsRow("Skip events marked Free") {
                                rowToggle("Skip events marked Free", $model.settings.hideFreeCalendarEvents)
                            }
                            SettingsRow("Skip unanswered invitations") {
                                rowToggle("Skip unanswered invitations", $model.settings.hideUnansweredCalendarInvites)
                            }
                            DisclosureGroup("Included calendars") {
                                Text("Used for meeting details, upcoming events and reminders.")
                                    .foregroundStyle(.secondary)
                                if calendars.isEmpty {
                                    Text("No calendars available").foregroundStyle(.secondary)
                                }
                                ForEach(calendars) { calendar in
                                    Toggle("\(calendar.title) · \(calendar.account)", isOn: Binding(
                                        get: { !model.settings.excludedCalendarIDs.contains(calendar.id) },
                                        set: { included in
                                            if included {
                                                model.settings.excludedCalendarIDs.remove(calendar.id)
                                            } else {
                                                model.settings.excludedCalendarIDs.insert(calendar.id)
                                            }
                                        }
                                    ))
                                }
                            }
                            .padding(10)
                        }
                    }
                    SettingsGroup(title: "Audio") {
                        SettingsRow("Audio for new meetings", detail: appSelectionError ?? meetingAudioDetail) {
                            Menu(meetingAudioLabel) {
                                Button("All apps") { selectMeetingAudio(.allApps) }
                                Button("Microphone only") { selectMeetingAudio(.microphoneOnly) }
                                Divider()
                                Button("Choose an app…") { chooseMeetingAudioApp() }
                            }
                            .fixedSize()
                        }
                        SettingsRow("System audio access", detail: model.settings.meetingSystemAudio == .allApps ? model.systemAudioTestMessage : nil) {
                            if model.settings.meetingSystemAudio == .allApps {
                                Button(model.testingSystemAudio ? "Testing…" : "Test System Audio") {
                                    model.testSystemAudio()
                                }
                                .disabled(model.testingSystemAudio)
                            }
                            Button("Privacy Settings…") { model.openSystemSettings(.screenAndAudioCapture) }
                        }
                    }
                    SettingsGroup(title: "Storage") {
                        SettingsRow("Export Markdown", detail: "Save finalized transcripts to a local folder.") {
                            rowToggle("Export Markdown", $model.settings.autoExportMarkdown)
                        }
                        SettingsRow("Export folder", detail: model.settings.autoExportFolderPath ?? "No folder chosen") {
                            Button("Choose…") { model.chooseAutoExportFolder() }
                        }
                        SettingsRow("Meetings", detail: "Unpublished recordings awaiting recovery are kept until finalized or manually deleted.") {
                            RetentionMenu(days: model.settings.meetingRetentionDays) { model.settings.meetingRetentionDays = $0 }
                        }
                        SettingsRow("Meeting audio", detail: "Expired audio can’t be played or reprocessed.") {
                            RetentionMenu(days: model.settings.meetingAudioRetentionDays, foreverLabel: "Same as meetings") { days in
                                if RetentionChoices.shortensAudio(from: model.settings.meetingAudioRetentionDays, to: days, meetingDays: model.settings.meetingRetentionDays) {
                                    pendingAudioDays = days
                                } else {
                                    pendingAudioDays = nil
                                    model.updateAudioRetentionDays(days)
                                }
                            }
                        }
                        if let days = pendingAudioDays {
                            InlineDeletePrompt(title: "Delete meeting audio older than \(days) days?", confirmTitle: "Delete Older Audio") {
                                pendingAudioDays = nil
                            } confirm: {
                                model.updateAudioRetentionDays(days)
                                pendingAudioDays = nil
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 595, height: 470)
        .onChange(of: model.calendarAccess, initial: true) { _, access in
            calendars = access == .granted ? model.services.calendarMonitor.calendars() : []
        }
        .onExitCommand {
            if pendingAudioDays != nil { pendingAudioDays = nil } else { dismiss() }
        }
    }

    private var meetingAudioLabel: String {
        switch model.settings.meetingSystemAudio {
        case .allApps: "All apps"
        case .microphoneOnly: "Microphone only"
        case .application(_, let name): name
        }
    }

    private var meetingAudioDetail: String {
        switch model.settings.meetingSystemAudio {
        case .allApps: "Record your microphone and audio from all apps."
        case .microphoneOnly: "Record only your microphone."
        case .application:
            "Open the app before recording. If its audio is unavailable, recording uses the microphone only. A browser selection can include audio from any tab."
        }
    }

    private func selectMeetingAudio(_ selection: AppSettings.MeetingSystemAudio) {
        appSelectionError = nil
        model.settings.meetingSystemAudio = selection
    }

    private func chooseMeetingAudioApp() {
        let panel = NSOpenPanel()
        panel.prompt = "Choose App"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            guard let bundleID = Bundle(url: url)?.bundleIdentifier, !bundleID.isEmpty,
                  bundleID != Bundle.main.bundleIdentifier else {
                appSelectionError = "Choose another app with a valid bundle identifier."
                return
            }
            let name = FileManager.default.displayName(atPath: url.path)
            selectMeetingAudio(.application(bundleID: bundleID, name: name))
        }
    }
}

struct RetentionMenu: View {
    let days: Int
    var foreverLabel = "Kept forever"
    let choose: (Int) -> Void

    var body: some View {
        Picker("Retention", selection: Binding(get: { days }, set: { choose($0) })) {
            ForEach(RetentionChoices.days(including: days), id: \.self) { option in
                Text(option == 0 ? foreverLabel : RetentionChoices.label(option)).tag(option)
            }
        }
        .labelsHidden()
        .fixedSize()
    }
}

struct CopyShortcutControls: View {
    let model: AppModel

    private var isDefaultBinding: Bool {
        let def = CopyShortcutConfiguration()
        return model.settings.copyShortcut.keyCode == def.keyCode
            && model.settings.copyShortcut.modifiers == def.modifiers
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(model.recordingCopyShortcut ? "Press shortcut…" : model.settings.copyShortcut.displayString)
                .font(.body.monospaced())
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(model.recordingCopyShortcut ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.14))
                )
                .accessibilityLabel(
                    model.recordingCopyShortcut
                        ? "Listening for new shortcut"
                        : "Current shortcut \(model.settings.copyShortcut.spokenDescription)"
                )
            if model.recordingCopyShortcut {
                Button("Cancel") { model.cancelRecordingCopyShortcut() }
                    .controlSize(.small)
            } else {
                Button("Change…") { model.beginRecordingCopyShortcut() }
                    .controlSize(.small)
            }
            if !isDefaultBinding || !model.settings.copyShortcut.isValid {
                Button("Reset to ⌃⌥D") { model.resetCopyShortcutToDefault() }
                    .controlSize(.small)
            }
        }
    }
}

struct CopyShortcutStatusBadge: View {
    let status: CopyShortcutStatus
    let configured: CopyShortcutConfiguration

    var body: some View {
        switch status {
        case .enabled(let shortcut):
            Label("Enabled (\(shortcut.displayString))", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .disabled:
            Text("Disabled")
                .foregroundStyle(.secondary)
        case .pausedForEnhancedMode:
            Text("Inactive (Enhanced Mode on)")
                .foregroundStyle(.secondary)
        case .recording:
            Text("Recording shortcut…")
                .foregroundStyle(Color.accentColor)
        case .conflict(let shortcut, _):
            Label("Conflict (\(shortcut.displayString))", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        case .unavailable(let shortcut, _):
            Label("Unavailable (\(shortcut.displayString))", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }
}

struct CalendarAccessControls: View {
    let model: AppModel

    var body: some View {
        if model.requestingCalendarAccess {
            ProgressView("Waiting for macOS…")
                .controlSize(.small)
        } else {
            switch model.calendarAccess {
            case .granted:
                EmptyView()
            case .notDetermined:
                if model.calendarAccessRequestUnresolved {
                    Text("macOS did not grant Calendar access. Try again or check System Settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Open Calendar Privacy Settings") { model.openSystemSettings(.calendars) }
                }
                Button("Allow Calendar Access…") { Task { await model.requestCalendarAccess() } }
            case .denied, .writeOnly:
                Button("Open Calendar Privacy Settings") { model.openSystemSettings(.calendars) }
            }
        }
    }
}

/// One `AppOutputRule` in Settings › Per-app rules.
private struct AppRuleEditor: View {
    @Binding var rule: AppOutputRule
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("Enabled", isOn: $rule.isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                TextField("Name", text: $rule.name, prompt: Text("Rule name"))
                    .labelsHidden()
                    .font(.headline)
                Button(action: onRemove) {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove rule")
            }
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    Text("App bundle ID").font(.caption).foregroundStyle(.secondary)
                    TextField("App bundle ID", text: Self.optional($rule.bundleIdentifier), prompt: Text("e.g. com.tinyspeck.slackmacgap"))
                        .labelsHidden()
                }
                GridRow {
                    Text("Style").font(.caption).foregroundStyle(.secondary)
                    Picker("Style", selection: $rule.style) {
                        Text("Default").tag(DictationStyle?.none)
                        ForEach(DictationStyle.allCases, id: \.self) { style in
                            Text(SettingsView.styleName(style)).tag(DictationStyle?.some(style))
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                GridRow {
                    Text("Signature line").font(.caption).foregroundStyle(.secondary)
                    TextField("Signature line", text: Self.optional($rule.signatureLine), prompt: Text("Optional, added after the dictation"))
                        .labelsHidden()
                }
                overrideRow("Remove filler words", $rule.removeFillerWords)
                overrideRow("Spoken formatting", $rule.spokenFormatting)
                overrideRow("Spoken numbers", $rule.spokenNumbers)
                GridRow {
                    Text("Stop phrase").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Toggle("Use default", isOn: Binding(
                            get: { rule.stopPhrase == nil },
                            set: { rule.stopPhrase = $0 ? nil : DictationOutputSettings.defaultStopPhrase }
                        ))
                        if rule.stopPhrase != nil {
                            TextField("Stop phrase", text: Binding(
                                get: { rule.stopPhrase ?? "" },
                                set: { rule.stopPhrase = $0 }
                            ), prompt: Text("Blank disables"))
                            .labelsHidden()
                        }
                    }
                }
            }
            Toggle("Never use Apple Intelligence cleanup here", isOn: $rule.skipAICleanup)
            if rule.domainContains != nil {
                // Website matching needs the browser's current tab, which this build does not
                // read, so a rule that requires a website never matches.
                HStack {
                    Text("This rule also requires a website, which this version cannot detect, so it never applies.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Button("Remove Website") { rule.domainContains = nil }
                        .controlSize(.small)
                }
            }
            RuleVocabulary(entries: $rule.replacements)
        }
        .opacity(rule.isEnabled ? 1 : 0.6)
        .padding(.vertical, 4)
    }

    private func overrideRow(_ title: String, _ value: Binding<Bool?>) -> some View {
        GridRow {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Picker(title, selection: value) {
                Text("Default").tag(Bool?.none)
                Text("On").tag(Bool?.some(true))
                Text("Off").tag(Bool?.some(false))
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    /// Edits an optional string as plain text; blank stores nil.
    static func optional(_ binding: Binding<String?>) -> Binding<String> {
        Binding(
            get: { binding.wrappedValue ?? "" },
            set: { binding.wrappedValue = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        )
    }
}
