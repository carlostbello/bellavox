import AppKit
import LVAppUI
import LVCore
import Observation
import SwiftUI

// Hex src/rune_ui/onboarding.rs and onboarding_kit/first_run.rs.
enum OnboardingStep: Int, CaseIterable {
    case welcome, setup, practice, done

    var title: String {
        switch self {
        case .welcome: "Welcome"
        case .setup: "Setup"
        case .practice: "Try It"
        case .done: "Done"
        }
    }
}

@MainActor
@Observable
final class OnboardingNavigation {
    var step: OnboardingStep = .welcome
    var copyModeAccepted = false
    var practiceResult = false
    #if DEBUG
    var setupReadyForQA: Bool?
    #endif

    func reset() {
        step = .welcome
        copyModeAccepted = false
        practiceResult = false
    }
}

struct OnboardingView: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var practiceText = ""
    @FocusState private var practiceFocused: Bool

    private var flow: OnboardingNavigation { model.onboarding }
    private var speechReady: Bool { model.asrStatus == .ready && model.modelVerification[.asr] == .verified }
    private var essentialsReady: Bool { model.microphonePermission == .granted && speechReady }
    private var setupReady: Bool {
        #if DEBUG
        if let ready = flow.setupReadyForQA { return ready }
        #endif
        return essentialsReady && (model.enhancedModeActive || flow.copyModeAccepted)
    }

    private var advancesAfterCheck: Bool {
        switch flow.step {
        case .setup: setupReady
        case .practice: flow.practiceResult
        default: false
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                ForEach(OnboardingStep.allCases, id: \.self) { step in
                    Capsule()
                        .fill(step.rawValue <= flow.step.rawValue ? Color.accentColor : Color.secondary.opacity(0.19))
                        .frame(width: 14, height: 3)
                }
            }
            .accessibilityLabel("Step \(flow.step.rawValue + 1) of 4, \(flow.step.title)")
            .padding(.top, 32)

            Group {
                switch flow.step {
                case .welcome: welcome
                case .setup: setup
                case .practice: practice
                case .done: done
                }
            }
            .id(flow.step)
            .transition(.opacity)
            .frame(maxHeight: .infinity)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: flow.step)
        }
        .padding(.horizontal, 34)
        .padding(.bottom, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: flow.step) {
            if flow.step == .setup {
                await model.refreshSetupStatus()
                model.verifyModels()
            }
        }
        .task(id: advancesAfterCheck) {
            guard advancesAfterCheck else { return }
            let checkedStep = flow.step
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            guard flow.step == checkedStep, advancesAfterCheck,
                  model.windows.isOpen(id: AppModel.onboardingWindowID) else { return }
            flow.step = checkedStep == .setup ? .practice : .done
        }
    }

    private var welcome: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(nsImage: Brand.appIcon).resizable().frame(width: 94, height: 94).accessibilityHidden(true)
            heading("Your voice, on your Mac", Brand.tagline)
            Spacer()
            Button("Get Started") { flow.step = .setup }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
    }

    private var setup: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 4)
            heading("Set up BellaVox", "Connect your microphone and choose how to receive dictation.")
            VStack(spacing: 0) {
                setupRow("Microphone", icon: "mic", detail: "Capture your voice.") {
                    if model.microphonePermission == .granted {
                        checkmark
                    } else if model.microphonePermission == .denied {
                        Button("Open Settings…") { model.openSystemSettings(.microphone) }
                    } else {
                        Button("Allow Microphone…") { Task { await model.requestMicrophone() } }
                    }
                }
                setupRow("Accessibility", icon: "accessibility", detail: "Paste automatically and use push-to-talk.") {
                    if model.enhancedModeActive {
                        checkmark
                    } else {
                        Button("Allow Accessibility…") { model.promptAccessibility() }
                    }
                }
                setupRow("Speech model", icon: "waveform", detail: "Transcribe offline with Parakeet.") {
                    if speechReady {
                        checkmark
                    } else if model.modelVerification[.asr] == .verifying || model.importing.contains(.asr) {
                        ProgressView().controlSize(.small).accessibilityLabel("Verifying speech model")
                    } else {
                        Button("Import Models…") { model.importModelsFolder() }.disabled(!model.importing.isEmpty)
                    }
                }
            }
            .padding(.horizontal, 12)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            if let message = model.importMessage, !speechReady {
                Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(message)
            }
            Spacer(minLength: 4)
            HStack {
                Button("Back") { flow.step = .welcome }
                Spacer()
                if setupReady {
                    Label("Ready", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                } else if essentialsReady {
                    Button("Continue in Copy Mode") { flow.copyModeAccepted = true }
                } else {
                    Button("Finish Later") { model.windows.close(id: AppModel.onboardingWindowID) }
                }
            }
        }
    }

    private var practice: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 4)
            heading("Try a dictation", practiceInstruction)
            Text("“Let’s move the design review to Thursday.”")
                .font(.callout.weight(.medium))
            TextEditor(text: $practiceText)
                .font(.body)
                .focused($practiceFocused)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: 106)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityLabel("Practice dictation")
            Spacer(minLength: 4)
            HStack {
                Button("Back") { flow.step = .setup }
                Spacer()
                Button(model.isDictating ? "Stop & Transcribe" : "Start Dictation") {
                    practiceFocused = true
                    Task { await model.toggleDictation() }
                }
                .disabled(flow.practiceResult || (model.dictationState.isBusy && !model.isDictating))
                Button("Skip") { flow.step = .done }
            }
        }
        .onAppear {
            practiceText = ""
            flow.practiceResult = false
            practiceFocused = true
        }
        .onChange(of: model.history.first?.id) { old, new in
            guard old != new, new != nil, let entry = model.history.first,
                  model.windows.window(id: AppModel.onboardingWindowID)?.isKeyWindow == true else { return }
            if practiceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { practiceText = entry.finalText }
            flow.practiceResult = true
        }
    }

    private var practiceInstruction: String {
        if model.hotkeyActive {
            return "Hold \(MenuShortcuts.triggerName(model.settings.hotkey.trigger)) and say the line below."
        }
        if case .enabled(let shortcut) = model.copyShortcutStatus {
            return "Press \(shortcut.displayString), say the line below, then press it again."
        }
        return "Start dictation, say the line below, then stop."
    }

    private var done: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 58, weight: .light))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            heading("You’re ready to dictate", "Your dictations are available in History.")
            Spacer()
            Button("Open BellaVox") {
                model.openHistory()
                model.completeOnboarding()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
    }

    private var checkmark: some View {
        Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(.green)
            .accessibilityLabel("Ready")
    }

    private func heading(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 7) {
            Text(title).font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(detail).font(.callout).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
    }

    private func setupRow<Control: View>(_ title: String, icon: String, detail: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            control().controlSize(.small)
        }
        .frame(height: 52)
    }
}

// Hex src/rune_ui/models.rs.
struct SpeechModelSettings: View {
    let model: AppModel

    var body: some View {
        SettingsGroup(title: "Local Models") {
            SettingsRow("Parakeet", detail: "Speech recognition for dictation and meetings.") {
                status(model.asrStatus, kind: .asr)
            }
            SettingsRow("Sortformer", detail: "Speaker labels in meeting transcripts.") {
                status(model.diarizerStatus, kind: .diarizer)
            }
            HStack {
                Button("Import Models Folder…") { model.importModelsFolder() }
                    .disabled(!model.importing.isEmpty)
                Button("Verify Integrity") {
                    model.refreshModelStatus()
                    model.verifyModels(force: true)
                }
                .disabled(!model.importing.isEmpty || model.modelVerification.values.contains(.verifying))
                if !model.importing.isEmpty { ProgressView().controlSize(.small) }
            }
            .padding(.vertical, 10)
            if let message = model.importMessage {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text("Import the model files from a local folder.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .task {
            model.refreshModelStatus()
            model.verifyModels()
        }
    }

    private func status(_ status: ModelAssetStatus, kind: ModelKind) -> some View {
        let label = switch (status, model.modelVerification[kind]) {
        case (.notProvisioned, _): "Missing"
        case (.invalid, _), (_, .failed): "Invalid"
        case (_, .verifying): "Verifying…"
        case (_, .verified): "Verified"
        case (.ready, _): "Installed"
        }
        return Text(label).foregroundStyle(.secondary).font(.callout)
    }
}
