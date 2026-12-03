import AppKit
import Foundation
import LVCapture
import LVCore
import SwiftUI

struct SettingsView: View {
    @Bindable var model: AppModel
    @ViewState private var confirmPurge = false

    var body: some View {
        Form {
            Section {
                BrandHeader(iconSize: 48, wordmarkHeight: 25)
            }

            Section {
                LabeledContent {
                    Button("Run Setup Assistant…") { model.openOnboarding() }
                } label: {
                    Text("Setup assistant")
                    Text("Permissions, speech models and defaults.")
                }
            }

            Section {
                Toggle(isOn: $model.settings.accessibilityEnhancedMode) {
                    Text("Enhanced mode")
                    Text("Global hotkey, Esc / Space control, ⌥⇧V and automatic paste. Needs Accessibility, which may need an administrator.")
                }
                LabeledContent("Dictation output") {
                    Text(model.enhancedModeActive ? "Pasted automatically" : "Copied — press ⌘V to paste")
                        .foregroundStyle(.secondary)
                }
                if model.settings.accessibilityEnhancedMode && model.accessibilityPermission != .granted {
                    Text(
                        model.copyShortcutActive
                            ? "Accessibility is not allowed for this copy of BellaVox, so dictation stays in copy mode (\(model.settings.copyShortcut.displayString) or the menu bar, then ⌘V)."
                            : "Accessibility is not allowed for this copy of BellaVox, so dictation keeps copying. Start and stop it from the menu bar."
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                    HStack {
                        Button("Request Accessibility") { model.promptAccessibility() }
                        Button("Open System Settings") { model.openSystemSettings(.accessibility) }
                    }
                } else if !model.settings.accessibilityEnhancedMode {
                    Text(
                        model.copyShortcutActive
                            ? "Press \(model.settings.copyShortcut.displayString) anywhere (or use the menu bar) to start and stop dictation, then press ⌘V to paste. No Accessibility permission is needed."
                            : "Start, stop and cancel dictation, and copy earlier results, from the menu bar. No Accessibility permission is needed."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            } header: {
                Text("Dictation")
            }

            Section("Shortcut (copy mode)") {
                Toggle(isOn: $model.settings.copyShortcut.isEnabled) {
                    Text("Use global shortcut")
                    Text("Press once to start dictation; press again to stop and copy, then paste with ⌘V. Uses macOS hotkey registration (no Accessibility or admin approval).")
                }
                LabeledContent("Shortcut") {
                    CopyShortcutControls(model: model)
                }
                LabeledContent("Status") {
                    CopyShortcutStatusBadge(status: model.copyShortcutStatus, configured: model.settings.copyShortcut)
                }
                if let detail = Self.copyShortcutDetail(status: model.copyShortcutStatus, configured: model.settings.copyShortcut, enhancedTrigger: Self.triggerName(model.settings.hotkey.trigger)) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(model.copyShortcutStatus.hasWarning ? .orange : .secondary)
                        if model.copyShortcutStatus.canRetry {
                            Button("Retry") { model.retryCopyShortcutRegistration() }
                                .controlSize(.small)
                        }
                    }
                }
                if let validation = model.copyShortcutValidationMessage {
                    Text(validation)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("Hotkey (enhanced mode)") {
                Picker("Trigger key", selection: $model.settings.hotkey.trigger) {
                    ForEach(HotkeyConfiguration.Trigger.allCases, id: \.self) { trigger in
                        Text(Self.triggerName(trigger)).tag(trigger)
                    }
                }
                LabeledContent("Hold to talk after") {
                    HStack {
                        Slider(value: $model.settings.hotkey.holdThresholdSeconds, in: 0.15...0.6, step: 0.05)
                        Text("\(Int((model.settings.hotkey.holdThresholdSeconds * 1000).rounded())) ms")
                            .monospacedDigit()
                            .frame(width: 60, alignment: .trailing)
                    }
                }
                Toggle("Quick tap starts hands-free mode", isOn: $model.settings.hotkey.tapTogglesHandsFree)
                Toggle("Hold Space to mute while hands-free", isOn: $model.settings.hotkey.holdSpaceToMute)
                Toggle("Esc cancels dictation", isOn: $model.settings.hotkey.escapeCancels)
                Toggle("Confirm before discarding long dictations", isOn: $model.settings.hotkey.confirmLongCancel)
                    .disabled(!model.settings.hotkey.escapeCancels)
                    .help("Dictations longer than \(Int(HotkeyConfiguration.longDictationSeconds)) s need a second Esc within \(Int(HotkeyConfiguration.cancelConfirmWindowSeconds)) s.")
                Toggle("⌥⇧V opens the Paste Last picker", isOn: $model.settings.hotkey.pasteLastPickerShortcut)
            }
            .disabled(!model.settings.accessibilityEnhancedMode)

            Section("Dictation style") {
                Picker("Style", selection: $model.settings.dictationStyle) {
                    ForEach(DictationStyle.allCases, id: \.self) { style in
                        Text(Self.styleName(style)).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                Text(Self.styleDescription(model.settings.dictationStyle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Remove filler words (um, uh, erm)", isOn: $model.settings.removeFillerWords)
                    .disabled(model.settings.dictationStyle == .verbatim)
                Toggle("Spoken formatting (\u{201C}new line\u{201D}, \u{201C}new paragraph\u{201D})", isOn: $model.settings.spokenFormatting)
                    .disabled(model.settings.dictationStyle == .verbatim)
            }

            Section("Cleanup") {
                Toggle("Clean up with Apple Intelligence (on device)", isOn: $model.settings.appleIntelligenceCleanup)
                Text("Also writes a meeting title and short summary after each meeting is finalized.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(cleanupStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.settings.appleIntelligenceCleanup && model.settings.dictationStyle != .polished {
                    Text("Cleanup runs only with the Polished style.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Overlays and meetings") {
                Toggle("Hide overlays from screen shares", isOn: $model.settings.hideOverlaysFromScreenSharing)
                Text("The dictation HUD, meeting capsule and Paste Last picker are left out of screen sharing, recordings and screenshots.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Offer to record when a call starts", isOn: $model.settings.offerToRecordCalls)
                Text("Shows a \u{201C}Call detected\u{201D} capsule when an app such as Zoom, Teams or FaceTime starts using the microphone. Nothing records until you click Start Recording.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Calendar: \(calendarStatus)")
                CalendarAccessControls(model: model)
                Text("With calendar access, meetings are named after the current event and list its attendees. Calendar data stays on this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Pasting") {
                Toggle("Restore the previous clipboard after pasting", isOn: $model.settings.restoreClipboard)
            }

            Section("Privacy and retention") {
                Stepper(Self.retentionLabel("Keep dictation history", days: model.settings.historyRetentionDays), value: $model.settings.historyRetentionDays, in: 0...365)
                Stepper(Self.retentionLabel("Keep meetings", days: model.settings.meetingRetentionDays), value: $model.settings.meetingRetentionDays, in: 0...3650)
                Text("Step down to 0 to keep forever. Dictation audio is never stored; only the text is kept.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Vocabulary") {
                Text("Teach BellaVox names and terms. \u{201C}Spell as\u{201D} is the exact spelling to use. Add \u{201C}Misheard as\u{201D} when the model hears it as something else; leave it empty to only fix spelling and capitalization. Matching ignores case and whole words only.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    GridRow {
                        Text("Spell as").font(.caption.weight(.semibold))
                        Text("Misheard as (optional)").font(.caption.weight(.semibold))
                        Color.clear.frame(width: 16, height: 1)
                    }
                    .foregroundStyle(.secondary)
                    ForEach($model.dictionary) { $entry in
                        GridRow {
                            TextField("Spell as", text: $entry.replacement, prompt: Text("e.g. Kubernetes"))
                                .labelsHidden()
                            TextField("Misheard as (optional)", text: $entry.heard, prompt: Text("e.g. cooper netties"))
                                .labelsHidden()
                            Button {
                                model.dictionary.removeAll { $0.id == entry.id }
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove entry")
                        }
                    }
                }
                HStack {
                    Button("Add Word") {
                        model.dictionary.append(DictionaryEntry(heard: "", replacement: ""))
                    }
                    Spacer()
                    Button("Import CSV…") { model.importVocabularyCSV() }
                    Button("Export CSV…") { model.exportVocabularyCSV() }
                        .disabled(model.dictionary.isEmpty)
                }
                if let message = model.vocabularyMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Per-app rules") {
                Text("Override the dictation style for one app, add a signature line, or skip Apple Intelligence cleanup there. Most specific matching rule wins; when two rules match equally, the one higher in the list wins.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach($model.settings.output.appRules) { $rule in
                    AppRuleEditor(rule: $rule) {
                        model.settings.output.appRules.removeAll { $0.id == rule.id }
                    }
                }
                Menu("Add Rule") {
                    Button("Custom Rule") {
                        model.settings.output.appRules.append(AppOutputRule(name: "New rule"))
                    }
                    let apps = Self.runningApps()
                    if !apps.isEmpty {
                        Divider()
                        ForEach(apps, id: \.bundleID) { app in
                            Button(app.name) {
                                model.settings.output.appRules.append(AppOutputRule(name: app.name, bundleIdentifier: app.bundleID))
                            }
                        }
                    }
                }
                .fixedSize()
            }

            Section("History") {
                LabeledContent("\(model.history.count) dictation(s) stored") {
                    HStack {
                        Button("Open History…") { model.openHistory() }
                        Button("Delete All…", role: .destructive) { confirmPurge = true }
                            .disabled(model.history.isEmpty)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: model.settings) { _, _ in model.persistSettings() }
        .onChange(of: model.dictionary) { _, _ in model.persistDictionary() }
        .onDisappear { model.cancelRecordingCopyShortcut() }
        .confirmationDialog("Delete all dictation history?", isPresented: $confirmPurge) {
            Button("Delete All", role: .destructive) { Task { await model.deleteAllHistory() } }
        } message: {
            Text("This cannot be undone.")
        }
    }

    /// "Keep meetings: Forever" for 0, otherwise "Keep meetings for 90 days".
    static func retentionLabel(_ prefix: String, days: Int) -> String {
        days <= 0 ? "\(prefix): Forever" : "\(prefix) for \(days) day\(days == 1 ? "" : "s")"
    }

    private var calendarStatus: String {
        if model.requestingCalendarAccess { return "waiting for macOS…" }
        switch model.calendarAccess {
        case .granted: return "allowed (read access is on)"
        case .notDetermined: return model.calendarAccessRequestUnresolved ? "not granted" : "not set up"
        case .writeOnly: return "add-only access (full access needed)"
        case .denied: return "not allowed"
        }
    }

    private var cleanupStatus: String {
        switch model.cleanupAvailability {
        case .available: return "Available. If cleanup is slow, fails or changes your words, the original text is pasted."
        case .disabledByUser: return "Off. Dictation uses the built-in text rules only."
        case .unavailable(let reason): return "Unavailable on this Mac (\(reason)). Dictation still works without it."
        }
    }

    /// Regular (Dock) apps currently running, for quick per-app rules. BellaVox itself excluded.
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

    static func triggerName(_ trigger: HotkeyConfiguration.Trigger) -> String {
        switch trigger {
        case .rightOption: return "Right Option"
        case .rightCommand: return "Right Command"
        case .function: return "Fn"
        case .leftControlOption: return "Left Control + Option"
        }
    }

    static func copyShortcutDetail(
        status: CopyShortcutStatus,
        configured: CopyShortcutConfiguration,
        enhancedTrigger: String
    ) -> String? {
        switch status {
        case .enabled:
            return nil
        case .disabled:
            return "Menu bar Start/Stop Dictation remains available."
        case .pausedForEnhancedMode:
            return "Enhanced Mode is active (\(enhancedTrigger)), so \(configured.displayString) is paused to avoid duplicate triggers. It resumes automatically if Enhanced Mode is turned off or Accessibility is revoked."
        case .recording:
            return "Press a key combination that includes Control (⌃) or Command (⌘), or press Esc to cancel."
        case .conflict(let shortcut, .systemShortcut):
            return "\(shortcut.displayString) conflicts with an enabled macOS system shortcut (left unchanged). Choose another shortcut or use Start/Stop Dictation in the menu bar."
        case .conflict(let shortcut, .alreadyInUse):
            return "\(shortcut.displayString) is already registered by another app or macOS. Choose another shortcut, close the other app and click Retry, or use the menu bar."
        case .unavailable(let shortcut, .invalidShortcut(let issue)):
            return "\(shortcut.displayString): \(issue.userMessage) Menu bar dictation remains available."
        case .unavailable(let shortcut, .registrationFailed(let code)):
            return "\(shortcut.displayString) could not be registered with macOS (OSStatus \(code)). Choose another shortcut or use Start/Stop Dictation in the menu bar."
        }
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
