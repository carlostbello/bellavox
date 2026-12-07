import AppKit
import LVCapture
import LVCore
import LVAppUI
import SwiftUI

// Hex src/rune_ui/general/page.rs, output.rs and list_detail.rs.
struct SettingsView: View {
    @Bindable var model: AppModel
    let pane: DesktopPane
    @ViewState private var dockVisible = true

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(pane.rawValue)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        switch pane {
                        case .general: general
                        case .output: output
                        case .models: SpeechModelSettings(model: model)
                        default: EmptyView()
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: 780)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.windows.navigation.settingsAnchor, initial: true) { _, anchor in
                    if let anchor { proxy.scrollTo(anchor, anchor: .top) }
                }
            }
        }
        .onAppear { dockVisible = model.windows.showDockIcon }
        .onDisappear { if pane == .general { model.cancelRecordingCopyShortcut() } }
    }

    private var general: some View {
        Group {
            SettingsGroup(title: "Permissions") {
                SettingsRow("Accessibility", detail: model.enhancedModeActive ? "Automatic paste and push-to-talk are enabled." : "Allow automatic paste and push-to-talk.") {
                    if model.accessibilityPermission == .granted {
                        Label("Allowed", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                    } else {
                        Button("Allow Accessibility…") { model.promptAccessibility() }
                    }
                }
                .id("Accessibility")
                SettingsRow("Microphone", detail: "Capture your voice for dictation and meetings.") {
                    if model.microphonePermission == .granted {
                        Label("Allowed", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                    } else if model.microphonePermission == .denied {
                        Button("Open Settings…") { model.openSystemSettings(.microphone) }
                    } else {
                        Button("Allow Microphone…") { Task { await model.requestMicrophone() } }
                    }
                }
                .id("Microphone")
            }
            SettingsGroup(title: "Shortcuts") {
                SettingsRow("Copy-mode shortcut", detail: "Tap to start or stop dictation.") {
                    rowToggle("Copy-mode shortcut", $model.settings.copyShortcut.isEnabled)
                }
                .id("Copy-mode shortcut")
                if model.settings.copyShortcut.isEnabled {
                    SettingsRow("Key combination", detail: copyStatusDescription) {
                        CopyShortcutControls(model: model)
                    }
                    if let validation = model.copyShortcutValidationMessage {
                        Text(validation).font(.caption).foregroundStyle(.orange)
                    } else if model.copyShortcutStatus.canRetry {
                        Button("Retry Shortcut") { model.retryCopyShortcutRegistration() }
                    }
                }
                SettingsRow("Push-to-talk key", detail: "Hold to speak and release to transcribe.") {
                    Picker("Push-to-talk key", selection: $model.settings.hotkey.trigger) {
                        ForEach(HotkeyConfiguration.Trigger.allCases, id: \.self) { trigger in
                            Text(MenuShortcuts.triggerName(trigger)).tag(trigger)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .id("Push-to-talk key")
                SettingsRow("Hold threshold") {
                    HStack {
                        Slider(value: $model.settings.hotkey.holdThresholdSeconds, in: 0.15...0.6, step: 0.05)
                            .accessibilityLabel("Hold threshold")
                            .frame(width: 100)
                        Text("\(Int((model.settings.hotkey.holdThresholdSeconds * 1000).rounded())) ms")
                            .monospacedDigit()
                    }
                }
                SettingsRow("Tap for hands-free dictation") {
                    rowToggle("Tap for hands-free dictation", $model.settings.hotkey.tapTogglesHandsFree)
                }
                SettingsRow("Hold Space to mute while hands-free") {
                    rowToggle("Hold Space to mute while hands-free", $model.settings.hotkey.holdSpaceToMute)
                }
                SettingsRow("Esc cancels dictation") {
                    rowToggle("Esc cancels dictation", $model.settings.hotkey.escapeCancels)
                }
                SettingsRow("Confirm before discarding long dictations") {
                    rowToggle("Confirm before discarding long dictations", $model.settings.hotkey.confirmLongCancel)
                        .disabled(!model.settings.hotkey.escapeCancels)
                }
                SettingsRow("Paste Last shortcut", detail: "Tap ⌥⇧V to paste. Hold it to browse.") {
                    rowToggle("Paste Last shortcut", $model.settings.hotkey.pasteLastPickerShortcut)
                }
                .id("Paste Last shortcut")
                MicrophoneSettingsRows(model: model)
            }
            SettingsGroup(title: "Dictation") {
                // Hex general.rs: Avoid Bluetooth, then Words on screen, then Learn from corrections.
                BluetoothMicrophoneSettingsRow(model: model)
                dictationVocabularyRows
            }
            SettingsGroup(title: "Application") {
                SettingsRow("Show Dock icon") { rowToggle("Show Dock icon", $dockVisible) }
                    .onChange(of: dockVisible) { _, visible in model.windows.showDockIcon = visible }
                    .id("Show Dock icon")
                SoundSettingsRows(model: model)
                SettingsRow("Hide overlays from screen sharing") {
                    rowToggle("Hide overlays from screen sharing", $model.settings.hideOverlaysFromScreenSharing)
                        .disabled(model.demoMode)
                }
                SettingsRow("Demo Mode", detail: "Show overlays in screen shares until you quit.") {
                    rowToggle("Demo Mode", Binding(get: { model.demoMode }, set: { model.setDemoMode($0) }))
                }
                .id("Demo Mode")
                SettingsRow("Setup Assistant") {
                    Button("Open Setup…") { model.openOnboarding() }
                }
                .id("Setup Assistant")
            }
        }
    }

    var dictationVocabularyRows: some View {
        Group {
            SettingsRow("Words on screen", detail: "Names in the window you're dictating into help BellaVox spell them. Never saved") {
                rowToggle("Words on screen", $model.settings.screenVocabulary)
            }
            .id("Words on screen")
            SettingsRow("Learn from corrections", detail: "When you fix a name in text BellaVox just pasted, BellaVox adds the corrected spelling to Vocabulary") {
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
                SettingsRow("Apple Intelligence cleanup", detail: cleanupDescription) {
                    rowToggle("Apple Intelligence cleanup", $model.settings.appleIntelligenceCleanup)
                }
                .id("Apple Intelligence cleanup")
                SettingsRow("Restore clipboard after pasting") {
                    rowToggle("Restore clipboard after pasting", $model.settings.restoreClipboard)
                }
            }
            SettingsGroup(title: "Customization") {
                SettingsRow("Vocabulary", detail: "Set spellings for names and terms.") {
                    Button("Manage…") { model.openVocabulary() }
                }
                SettingsRow("Per-app rules", detail: "Set output style and signatures by app.") {
                    Button("Manage…") { model.windows.navigation.sheet = .appRules }
                }
            }
        }
    }

    private var cleanupDescription: String {
        switch model.cleanupAvailability {
        case .available: "Polish dictation and generate meeting notes on this Mac."
        case .disabledByUser: "Use on-device rewriting for the Polished style."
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
            .padding(.horizontal, 20)
            .frame(height: 46)
            Divider()
        }
    }
}

extension PaneHeader where Actions == EmptyView {
    init(_ title: String) { self.init(title) { EmptyView() } }
}

struct SettingsGroup<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.headline)
                .padding(.bottom, 7)
                .accessibilityAddTraits(.isHeader)
            Divider()
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsRow<Control: View>: View {
    let title: String
    let detail: String?
    let control: Control

    init(_ title: String, detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 6)
                control
                    .controlSize(.small)
            }
            .padding(.vertical, 7)
            .frame(minHeight: 34)
            Divider()
        }
    }
}

private func rowToggle(_ title: String, _ binding: Binding<Bool>) -> some View {
    Toggle(title, isOn: binding).labelsHidden().toggleStyle(.switch)
}

struct SettingsSearchView: View {
    let navigation: DesktopNavigation
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @ViewState private var query = ""

    private struct Result: Identifiable {
        let title: String
        let pane: DesktopPane
        var anchor: String?
        var sheet: DesktopSheet?
        var keywords = ""
        var id: String { title }
    }

    private let catalog: [Result] = [
        Result(title: "Accessibility", pane: .general, anchor: "Accessibility", keywords: "permissions auto paste"),
        Result(title: "Microphone", pane: .general, anchor: "Microphone", keywords: "permission capture"),
        Result(title: "Copy-mode shortcut", pane: .general, anchor: "Copy-mode shortcut", keywords: "hotkey keybind"),
        Result(title: "Push-to-talk key", pane: .general, anchor: "Push-to-talk key"),
        Result(title: "Paste Last shortcut", pane: .general, anchor: "Paste Last shortcut", keywords: "picker browse clipboard"),
        Result(title: "Show Dock icon", pane: .general, anchor: "Show Dock icon"),
        Result(title: "Demo Mode", pane: .general, anchor: "Demo Mode", keywords: "privacy screen sharing overlays"),
        Result(title: "Setup Assistant", pane: .general, anchor: "Setup Assistant", keywords: "onboarding"),
        Result(title: "Dictation style", pane: .output, anchor: "Style", keywords: "spoken formatting fillers"),
        Result(title: "Apple Intelligence cleanup", pane: .output, anchor: "Apple Intelligence cleanup"),
        Result(title: "Words on screen", pane: .general, anchor: "Words on screen", keywords: "names spelling vocabulary"),
        Result(title: "Learn from corrections", pane: .general, anchor: "Learn from corrections", keywords: "spelling vocabulary"),
        Result(title: "Vocabulary", pane: .output, sheet: .vocabulary, keywords: "terms dictionary spelling"),
        Result(title: "Per-app rules", pane: .output, sheet: .appRules, keywords: "signature output"),
        Result(title: "Meeting Settings", pane: .meetings, sheet: .meetingSettings, keywords: "calendar export retention recording"),
        Result(title: "History", pane: .history, keywords: "dictation retention"),
        Result(title: "Speech Models", pane: .models, keywords: "parakeet sortformer download import delete"),
    ]

    var body: some View {
        let results = catalog.filter { entry in
            query.split(whereSeparator: \.isWhitespace).allSatisfy {
                "\(entry.title) \(entry.pane.rawValue) \(entry.keywords)".localizedCaseInsensitiveContains(String($0))
            }
        }
        VStack(spacing: 10) {
            TextField("Find a setting…", text: $query)
                .focused($focused)
                .onSubmit { if let first = results.first { choose(first) } }
            if results.isEmpty {
                ContentUnavailableView("No matching settings", systemImage: "magnifyingglass")
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(results) { result in
                            Button { choose(result) } label: {
                                HStack {
                                    Text(result.title)
                                    Spacer()
                                    Text(result.pane.rawValue).foregroundStyle(.secondary)
                                }
                                .padding(6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 440, height: 330)
        .onAppear { focused = true }
        .onExitCommand { dismiss() }
    }

    private func choose(_ result: Result) {
        navigation.select(result.pane, anchor: result.anchor)
        navigation.sheet = nil
        navigation.sheetAfterDismissal = result.sheet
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
                        ForEach($model.dictionary) { $entry in
                            GridRow {
                                TextField("Spell as", text: $entry.replacement)
                                    .focused($focusedTerm, equals: entry.id)
                                TextField("Misheard as", text: $entry.heard)
                                Button {
                                    model.dictionary.removeAll { $0.id == entry.id }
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
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach($model.settings.output.appRules) { $rule in
                            AppRuleEditor(rule: $rule) {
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

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader("Meeting Settings") { Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SettingsGroup(title: "Recording") {
                        SettingsRow("Offer to record calls", detail: "Show a recording offer when a call starts.") {
                            rowToggle("Offer to record calls", $model.settings.offerToRecordCalls)
                        }
                        SettingsRow("Live transcription", detail: "Generate a draft transcript during recording.") {
                            rowToggle("Live transcription", $model.settings.liveRollingTranscription)
                        }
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
                    }
                    SettingsGroup(title: "Audio") {
                        SettingsRow("System audio", detail: model.systemAudioTestMessage ?? "Check if macOS is sending system audio.") {
                            Button(model.testingSystemAudio ? "Testing…" : "Test System Audio") {
                                model.testSystemAudio()
                            }
                            .disabled(model.testingSystemAudio)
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
                        SettingsRow("Meetings") {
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
        .onExitCommand {
            if pendingAudioDays != nil { pendingAudioDays = nil } else { dismiss() }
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
            if !rule.replacements.isEmpty {
                Text("\(rule.replacements.count) rule-specific replacement(s)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .opacity(rule.isEnabled ? 1 : 0.6)
        .padding(.vertical, 4)
    }

    /// Edits an optional string as plain text; blank stores nil.
    static func optional(_ binding: Binding<String?>) -> Binding<String> {
        Binding(
            get: { binding.wrappedValue ?? "" },
            set: { binding.wrappedValue = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        )
    }
}
