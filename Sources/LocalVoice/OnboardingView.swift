import AppKit
import LVAppUI
import LVCore
import LVModelAssets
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
    private var speechReady: Bool {
        #if DEBUG
        if let state = model.modelStatesForQA?[.asr] {
            if case .installed = state { return true }
            return false
        }
        #endif
        return model.asrStatus == .ready && model.speechModelLoaded
    }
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
                model.startSetupDownload()
                model.prewarmIfReady()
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
                    } else if !model.modelStatesAreSimulated && model.loadingModels.contains(.asr) {
                        ProgressView().controlSize(.small).accessibilityLabel("Loading speech model")
                    }
                }
            }
            .padding(.horizontal, 12)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            downloadStatus
            if let message = model.importMessage, !speechReady {
                Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(message)
            }
            HStack {
                Button("Import Models Folder…") { model.importModelsFolder() }
                    .buttonStyle(.link)
                    .disabled(model.modelPreparation.isBusy || !model.canModifyModels)
                Spacer()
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

    @ViewBuilder private var downloadStatus: some View {
        let states = ModelKind.allCases.map { ($0, model.modelState($0)) }
        if let (kind, state) = states.first(where: {
            switch $0.1 {
            case .downloading, .verifying, .queued: true
            case .working, .installed, .missing, .error: false
            }
        }) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    let name = AppModel.componentName(kind)
                    if case .downloading(let progress) = state {
                        Text("Downloading \(name) · \(progress.overallPercent)% overall").font(.callout)
                    } else {
                        Text("\(name) · \(state.label)").font(.callout)
                    }
                    Spacer()
                    if model.modelPreparation.requested.contains(kind) || model.modelStatesAreSimulated {
                        Button("Cancel") { model.modelPreparation.cancel() }.controlSize(.small)
                    }
                }
                if case .downloading(let progress) = state {
                    ModelDownloadMeter(progress: progress, overall: true)
                }
            }
        } else if let (kind, state) = states.first(where: { if case .error = $0.1 { true } else { false } }),
                  case .error(let message) = state {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(AppModel.componentName(kind)) · Error").font(.callout)
                    Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(message)
                }
                Spacer()
                Button("Retry") { model.downloadSetupModels() }.controlSize(.small)
                    .disabled(!model.canModifyModels)
            }
        } else {
            let missing = states.filter { $0.1 == .missing }.map(\.0)
            if !missing.isEmpty {
                HStack {
                    let sizes = missing.map { model.modelSize($0) }.joined(separator: " + ")
                    Text("Model downloads · \(sizes)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(missing.count == 1 ? "Download \(AppModel.componentName(missing[0]))" : "Download Models") {
                        model.downloadSetupModels()
                    }
                    .controlSize(.small)
                    .disabled(!model.canModifyModels)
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
        .onAppear { model.services.soundPlayer.play(.success, job: nil) }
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

struct ModelDownloadMeter: View {
    let progress: ModelDownloader.Progress
    var overall = false

    var body: some View {
        let bytes = overall ? progress.overallBytes : progress.bytes
        let total = overall ? progress.overallTotal : progress.total
        ProgressView(value: Double(bytes), total: Double(max(1, total))) {
            Text("\(AppModel.byteCount(bytes)) of \(AppModel.byteCount(total))")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .accessibilityLabel(overall ? "Total model download" : "Model download")
    }
}

// Hex src/rune_ui/picker/list.rs.
struct SpeechModelsSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader("Speech model for English") { Button("Close") { dismiss() }.keyboardShortcut(.cancelAction) }
            ScrollView { SpeechModelSettings(model: model).padding(16) }
        }
        .frame(width: 640, height: 420)
    }
}

struct SpeechModelSettings: View {
    let model: AppModel

    var body: some View {
        SettingsGroup(title: "Local Models") {
            component(.asr, detail: "Speech recognition for dictation and meetings.")
            component(.diarizer, detail: "Speaker labels in meeting transcripts.")
            HStack {
                Button("Import Models Folder…") { model.importModelsFolder() }
                    .buttonStyle(.link)
                    .disabled(model.modelPreparation.isBusy || !model.canModifyModels)
                Button("Verify Integrity") { model.verifyModels(force: true) }
                    .disabled(model.modelPreparation.isBusy || !model.canModifyModels || model.modelVerification.values.contains(.verifying))
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 16)
            if let message = model.importMessage {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .task { model.verifyModels() }
    }

    @ViewBuilder private func component(_ kind: ModelKind, detail: String) -> some View {
        let state = model.modelState(kind)
        SettingsRow(AppModel.componentName(kind), detail: detail) {
            Text(state.label).foregroundStyle(.secondary).font(.callout).monospacedDigit()
            switch state {
            case .missing:
                Button("Download") { model.downloadModels([kind]) }.disabled(!model.canModifyModels)
            case .error:
                Button("Retry") { model.downloadModels([kind]) }.disabled(!model.canModifyModels)
            case .downloading:
                Button("Cancel") { model.modelPreparation.cancel() }
            case .verifying where model.modelPreparation.requested.contains(kind) || model.modelStatesAreSimulated:
                Button("Cancel") { model.modelPreparation.cancel() }
            case .installed, .verifying, .working, .queued: EmptyView()
            }
            if model.canDelete(kind) || (model.modelStatesAreSimulated && state == .installed(model.modelSize(kind))) {
                Button("Delete…") { model.confirmDeleteModel(kind) }.disabled(!model.canRemoveModel)
            }
        }
        if case .downloading(let progress) = state {
            ModelDownloadMeter(progress: progress).padding(.vertical, 7)
        }
        if case .error(let message) = state {
            Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                .padding(.vertical, 7)
        }
    }
}
