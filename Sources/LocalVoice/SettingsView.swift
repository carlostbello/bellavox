import Foundation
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
            }

            Section("Cleanup") {
                Toggle("Clean up with Apple Intelligence (on device)", isOn: $model.settings.appleIntelligenceCleanup)
                Text(cleanupStatus)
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

            Section("Dictionary") {
                Text("Replace words the model tends to mishear. Matching ignores case and whole words only.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach($model.dictionary) { $entry in
                    HStack {
                        TextField("Heard as", text: $entry.heard)
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        TextField("Replace with", text: $entry.replacement)
                        Button {
                            model.dictionary.removeAll { $0.id == entry.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove entry")
                    }
                }
                Button("Add Entry") {
                    model.dictionary.append(DictionaryEntry(heard: "", replacement: ""))
                }
            }

            Section("History") {
                if model.history.isEmpty {
                    Text("No dictations yet.").foregroundStyle(.secondary)
                }
                ForEach(model.history) { entry in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.finalText).lineLimit(2)
                            Text("\(entry.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(entry.outcome)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            Task { await model.deleteHistoryEntry(entry.id) }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Delete entry")
                    }
                }
                Button("Delete All History…", role: .destructive) { confirmPurge = true }
                    .disabled(model.history.isEmpty)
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

    private var cleanupStatus: String {
        switch model.cleanupAvailability {
        case .available: return "Available. If cleanup is slow, fails or changes your words, the original text is pasted."
        case .disabledByUser: return "Off. Dictation uses the built-in text rules only."
        case .unavailable(let reason): return "Unavailable on this Mac (\(reason)). Dictation still works without it."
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
