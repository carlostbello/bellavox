import Foundation
import LVCore
import SwiftUI

struct OnboardingView: View {
    let model: AppModel

    var body: some View {
        Form {
            Section {
                Text("Local Voice transcribes on this Mac. Audio and text never leave it, and the app never downloads anything.")
                    .foregroundStyle(.secondary)
            }

            Section("Microphone") {
                PermissionRow(
                    title: "Microphone",
                    detail: "Needed to record dictation and meetings.",
                    state: model.microphonePermission
                )
                if model.microphonePermission != .granted {
                    Button("Allow Microphone Access") {
                        Task { await model.requestMicrophone() }
                    }
                }
            }

            Section("Accessibility") {
                PermissionRow(
                    title: "Accessibility",
                    detail: "Needed for the global hotkey (hold Right Option) and to paste into the app you were using. Local Voice never presses Return for you.",
                    state: model.accessibilityPermission
                )
                if model.accessibilityPermission != .granted {
                    Button("Open Accessibility Prompt") { model.promptAccessibility() }
                    Text("After enabling Local Voice in System Settings › Privacy & Security › Accessibility, this window updates on its own.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !model.hotkeyActive {
                    Button("Start Hotkey") { Task { await model.startHotkeysIfPossible() } }
                }
            }

            Section("Models") {
                ForEach(ModelKind.allCases, id: \.self) { kind in
                    ModelRow(model: model, kind: kind)
                }
                Text("Provision the pinned model files (see the manifest) on this Mac, then choose their folder. Files are copied, checked against the manifest's sizes and SHA-256 hashes, and only then used.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let message = model.importMessage {
                    Text(message).font(.callout)
                }
            }

            Section("System audio") {
                Text("The first time you start a meeting, macOS asks whether Local Voice may capture system audio so other participants are transcribed. If you decline, meetings record your microphone only, and the meeting says so.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 520, minHeight: 560)
        .task {
            await model.refreshPermissions()
            model.refreshModelStatus()
        }
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let state: PermissionState

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Label(label, systemImage: state == .granted ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(state == .granted ? Color.green : Color.orange)
                .labelStyle(.titleAndIcon)
        }
    }

    private var label: String {
        switch state {
        case .granted: return "Allowed"
        case .denied: return "Denied"
        case .notDetermined: return "Not set"
        case .unknown: return "Unknown"
        }
    }
}

private struct ModelRow: View {
    let model: AppModel
    let kind: ModelKind

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(AppModel.modelName(kind).capitalized(with: nil)).font(.headline)
                Text(AppModel.statusText(status))
                    .font(.callout)
                    .foregroundStyle(status == .ready ? Color.green : Color.orange)
                if kind == .diarizer && status != .ready {
                    Text("Without it, meetings are recorded but cannot be finalized with speaker labels.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if model.importing.contains(kind) {
                ProgressView().controlSize(.small)
            } else {
                Button("Import model folder…") { model.importModel(kind) }
            }
        }
    }

    private var status: ModelAssetStatus {
        kind == .asr ? model.asrStatus : model.diarizerStatus
    }
}
