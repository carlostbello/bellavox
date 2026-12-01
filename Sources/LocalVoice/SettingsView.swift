import Foundation
import LVCapture
import LVCore
import SwiftUI

struct SettingsView: View {
    @Bindable var model: AppModel
    @ViewState private var confirmPurge = false

    var body: some View {
        Form {
            Section("Hotkey") {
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
                HStack {
                    Text("Calendar: \(calendarStatus)")
                    Spacer()
                    if model.calendarAccess == .notDetermined {
                        Button("Allow Calendar Access…") { Task { await model.requestCalendarAccess() } }
                    }
                }
                Text("With calendar access, meetings are named after the current event and list its attendees. Calendar data stays on this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Pasting") {
                Toggle("Restore the previous clipboard after pasting", isOn: $model.settings.restoreClipboard)
            }

            Section("Privacy and retention") {
                Stepper("Keep dictation history for \(model.settings.historyRetentionDays) days", value: $model.settings.historyRetentionDays, in: 1...365)
                Stepper("Keep meetings for \(model.settings.meetingRetentionDays) days", value: $model.settings.meetingRetentionDays, in: 1...3650)
                Toggle("Retain dictation audio", isOn: $model.settings.retainDictationAudio)
                Text("This build never stores dictation audio, whatever this setting says; it is saved for a later build.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Vocabulary") {
                Text("Teach Local Voice names and terms. \u{201C}Spell as\u{201D} is the exact spelling to use. Add \u{201C}Misheard as\u{201D} when the model hears it as something else; leave it empty to only fix spelling and capitalization. Matching ignores case and whole words only.")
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
                Button("Add Word") {
                    model.dictionary.append(DictionaryEntry(heard: "", replacement: ""))
                }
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
        .frame(minWidth: 560, minHeight: 600)
        .onChange(of: model.settings) { _, _ in model.persistSettings() }
        .onChange(of: model.dictionary) { _, _ in model.persistDictionary() }
        .confirmationDialog("Delete all dictation history?", isPresented: $confirmPurge) {
            Button("Delete All", role: .destructive) { Task { await model.deleteAllHistory() } }
        } message: {
            Text("This cannot be undone.")
        }
    }

    private var calendarStatus: String {
        switch model.calendarAccess {
        case .granted: return "allowed"
        case .notDetermined: return "not set up"
        case .writeOnly: return "add-only access (full access needed)"
        case .denied: return "denied (change in System Settings › Privacy & Security › Calendars)"
        }
    }

    private var cleanupStatus: String {
        switch model.cleanupAvailability {
        case .available: return "Available. If cleanup is slow, fails or changes your words, the original text is pasted."
        case .disabledByUser: return "Off. Dictation uses the built-in text rules only."
        case .unavailable(let reason): return "Unavailable on this Mac (\(reason)). Dictation still works without it."
        }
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
}
