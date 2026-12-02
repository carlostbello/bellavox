import AppKit
import Foundation
import LVCapture
import LVCore
import SwiftUI

/// First-launch setup assistant: Welcome → Permissions → Speech Models → Defaults.
///
/// Opens automatically until `AppSettings.onboardingCompleted` is set (by "Start Using Local
/// Voice" or "Skip Setup"), and any time from the menu bar or Settings ("Run Setup Assistant…").
struct OnboardingView: View {
    @Bindable var model: AppModel
    @ViewState private var step: OnboardingStep = Self.initialStep
    /// Debug/QA only changes this (to capture a later step); the app always starts at Welcome.
    @MainActor static var initialStep: OnboardingStep = .welcome
    /// Set after "Start Using Local Voice" was clicked without a speech model.
    @ViewState private var missingModelWarning = false

    var body: some View {
        VStack(spacing: 0) {
            OnboardingStepIndicator(current: step)
                .padding(.horizontal, 24)
                .padding(.top, 18)
                .padding(.bottom, 14)
            Divider()
            ScrollView {
                content
                    .padding(.horizontal, 28)
                    .padding(.vertical, 22)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            if missingModelWarning && model.asrStatus != .ready {
                missingModelBanner
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
            }
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
        }
        .task { await model.refreshSetupStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refreshSetupStatus() }
        }
        .onChange(of: model.settings) { _, _ in model.persistSettings() }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .welcome: WelcomeStep(model: model)
        case .permissions: PermissionsStep(model: model)
        case .models: ModelsStep(model: model)
        case .defaults: DefaultsStep(model: model)
        }
    }

    private var footer: some View {
        HStack {
            if step != .defaults {
                Button("Skip Setup") { model.completeOnboarding() }
                    .help("Finish later from the menu bar: Run Setup Assistant…")
            }
            Spacer()
            if let previous = step.previous {
                Button("Back") { step = previous }
                    .keyboardShortcut(.cancelAction)
            }
            if let next = step.next {
                Button("Next") { step = next }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            } else {
                Button(missingModelWarning && model.asrStatus != .ready ? "Start Anyway" : "Start Using Local Voice") { finish() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .controlSize(.large)
    }

    /// Finishing without a speech model is allowed, but the first click says what will not work.
    private func finish() {
        model.refreshModelStatus()
        if model.asrStatus != .ready && !missingModelWarning {
            missingModelWarning = true
            return
        }
        model.completeOnboarding()
    }

    private var missingModelBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("The speech model is not installed yet.").font(.callout.weight(.semibold))
                Text("Dictation and meeting transcripts will not work until you import it. You can start now and import it later from Setup Assistant in the menu bar; meetings you record meanwhile are kept and can be transcribed afterwards.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("Go to Speech Models") {
                missingModelWarning = false
                step = .models
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

enum OnboardingStep: Int, CaseIterable {
    case welcome, permissions, models, defaults

    var title: String {
        switch self {
        case .welcome: return "Welcome"
        case .permissions: return "Permissions"
        case .models: return "Speech Models"
        case .defaults: return "Defaults"
        }
    }

    var previous: OnboardingStep? { OnboardingStep(rawValue: rawValue - 1) }
    var next: OnboardingStep? { OnboardingStep(rawValue: rawValue + 1) }
}

// MARK: - Step indicator

private struct OnboardingStepIndicator: View {
    let current: OnboardingStep

    var body: some View {
        HStack(spacing: 8) {
            ForEach(OnboardingStep.allCases, id: \.self) { step in
                HStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .fill(step.rawValue <= current.rawValue ? Color.accentColor : Color.secondary.opacity(0.2))
                            .frame(width: 22, height: 22)
                        if step.rawValue < current.rawValue {
                            Image(systemName: "checkmark")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                        } else {
                            Text("\(step.rawValue + 1)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(step == current ? Color.white : Color.secondary)
                        }
                    }
                    Text(step.title)
                        .font(.callout.weight(step == current ? .semibold : .regular))
                        .foregroundStyle(step == current ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                if step != OnboardingStep.allCases.last {
                    Rectangle()
                        .fill(step.rawValue < current.rawValue ? Color.accentColor : Color.secondary.opacity(0.25))
                        .frame(height: 1)
                        .frame(minWidth: 12)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current.rawValue + 1) of \(OnboardingStep.allCases.count): \(current.title)")
    }
}

// MARK: - Step 1: Welcome

private struct WelcomeStep: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 16) {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 54))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Welcome to Local Voice").font(.largeTitle.weight(.semibold))
                    Text("Private dictation and meeting transcripts, entirely on this Mac.")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 16) {
                FeatureRow(
                    symbol: "lock.shield",
                    title: "100% local, zero network",
                    detail: "Audio and text never leave this Mac. The app has no network access and never downloads anything."
                )
                FeatureRow(
                    symbol: "mic",
                    title: "Dictate into any app",
                    detail: "Start and stop dictation from the menu bar; the text is copied for you to paste with ⌘V. Optional enhanced mode adds a global hotkey and automatic paste."
                )
                FeatureRow(
                    symbol: "person.2.wave.2",
                    title: "Meetings with speaker labels",
                    detail: "Record your microphone and system audio, then get a transcript with who said what."
                )
                FeatureRow(
                    symbol: "cpu",
                    title: "Apple Silicon Core ML",
                    detail: "Parakeet speech recognition and Sortformer speaker diarization run on the Neural Engine."
                )
            }
            Text("Setup takes about a minute: grant a few permissions, check the speech models, and pick your defaults.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

private struct FeatureRow: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .frame(width: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Step 2: Permissions

private struct PermissionsStep: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            StepHeader(
                title: "Permissions",
                subtitle: "macOS asks before Local Voice can listen. Only the microphone is needed to dictate. Status updates when you come back from System Settings."
            ) {
                Button {
                    Task { await model.refreshSetupStatus() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }

            SetupCard(
                symbol: "mic.fill",
                title: "Microphone",
                detail: "Records dictation and your side of meetings.",
                badge: microphoneBadge
            ) {
                switch model.microphonePermission {
                case .granted:
                    EmptyView()
                case .notDetermined, .unknown:
                    Button("Allow Microphone Access") { Task { await model.requestMicrophone() } }
                        .buttonStyle(.borderedProminent)
                    Button("Open System Settings") { model.openSystemSettings(.microphone) }
                case .denied:
                    Button("Open System Settings") { model.openSystemSettings(.microphone) }
                        .buttonStyle(.borderedProminent)
                }
            }

            SetupCard(
                symbol: "accessibility",
                title: "Enhanced Mode (Accessibility)",
                optional: true,
                detail: "Not needed to dictate. Without it, start and stop from the menu bar and press ⌘V to paste the copied text. Turn it on only if you want the global \(SettingsView.triggerName(model.settings.hotkey.trigger)) hotkey, Esc / Space control and automatic paste; macOS then requires Accessibility, which may need an administrator.",
                badge: accessibilityBadge
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Use enhanced mode", isOn: $model.settings.accessibilityEnhancedMode)
                    if model.settings.accessibilityEnhancedMode && model.accessibilityPermission != .granted {
                        HStack(spacing: 8) {
                            Button("Request Accessibility") { model.promptAccessibility() }
                            Button("Open System Settings") { model.openSystemSettings(.accessibility) }
                        }
                    }
                }
            }

            SetupCard(
                symbol: "speaker.wave.2.fill",
                title: "System Audio Recording",
                detail: "Lets meetings transcribe the other participants. Test it now so macOS asks here rather than in the middle of your first call. If you decline, meetings record your microphone only and say so. Manage it under Screen & System Audio Recording.",
                badge: model.testingSystemAudio ? .info("Testing…") : .info("Test to allow")
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Button("Test System Audio") { model.testSystemAudio() }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.testingSystemAudio)
                        Button("Open System Settings") { model.openSystemSettings(.screenAndAudioCapture) }
                        if model.testingSystemAudio { ProgressView().controlSize(.small) }
                    }
                    if let message = model.systemAudioTestMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            SetupCard(
                symbol: "calendar",
                title: "Calendar",
                optional: true,
                detail: "Names meetings after calendar events and lists attendees. Read on this Mac only.",
                badge: calendarBadge
            ) {
                switch model.calendarAccess {
                case .granted:
                    EmptyView()
                case .notDetermined:
                    Button("Allow Calendar Access") { Task { await model.requestCalendarAccess() } }
                case .denied, .writeOnly:
                    Button("Open System Settings") { model.openSystemSettings(.calendars) }
                }
            }
        }
    }

    private var microphoneBadge: SetupBadge {
        switch model.microphonePermission {
        case .granted: return .ok("Allowed")
        case .denied: return .action("Denied")
        case .notDetermined, .unknown: return .action("Not allowed yet")
        }
    }

    private var accessibilityBadge: SetupBadge {
        guard model.settings.accessibilityEnhancedMode else { return .info("Off · copy mode") }
        guard model.accessibilityPermission == .granted else { return .action("Needs Accessibility") }
        return model.hotkeyActive ? .ok("On") : .ok("Allowed, hotkey off")
    }

    private var calendarBadge: SetupBadge {
        switch model.calendarAccess {
        case .granted: return .ok("Allowed")
        case .notDetermined: return .info("Optional")
        case .denied: return .info("Off")
        case .writeOnly: return .action("Needs full access")
        }
    }
}

// MARK: - Step 3: Speech models

private struct ModelsStep: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            StepHeader(
                title: "Speech Models",
                subtitle: "Local Voice runs pinned Core ML models. Every file is checked against the bundled manifest's sizes and SHA-256 hashes before it is used."
            ) {
                HStack(spacing: 8) {
                    Button {
                        model.refreshModelStatus()
                        model.verifyModels()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    Button("Verify Integrity") { model.verifyModels(force: true) }
                        .disabled(isVerifying || !model.importing.isEmpty || (model.asrStatus != .ready && model.diarizerStatus != .ready))
                        .help("Re-check every model file's SHA-256 against the bundled manifest.")
                }
            }

            SetupCard(
                symbol: "waveform",
                title: "Parakeet speech recognition",
                detail: "Required for dictation and meeting transcripts.",
                badge: badge(model.asrStatus, kind: .asr)
            ) {
                EmptyView()
            }

            SetupCard(
                symbol: "person.2.fill",
                title: "Sortformer speaker diarizer",
                detail: "Optional. Labels who spoke in meetings. Without it, meetings are still recorded and transcribed, just without speaker labels; import it later and finalize again to add them.",
                badge: badge(model.diarizerStatus, kind: .diarizer)
            ) {
                EmptyView()
            }

            HStack(spacing: 10) {
                Button("Import Models Folder…") { model.importModelsFolder() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.importing.isEmpty)
                if !model.importing.isEmpty {
                    ProgressView().controlSize(.small)
                    Text("Verifying… this can take a minute.").font(.callout).foregroundStyle(.secondary)
                }
            }
            if let message = model.importMessage {
                Text(message)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            VStack(alignment: .leading, spacing: 6) {
                Label("Getting the model files", systemImage: "info.circle").font(.callout.weight(.semibold))
                Text("Local Voice never downloads anything. Get the models folder from whoever gave you the app (for example on a drive or a shared folder), then click Import Models Folder… and choose it. Each file is copied and checked before it is used. Models already in ~/Library/Application Support/LocalVoice/Models are found automatically; press Refresh.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.services.modelsAreCandidate {
                    Text(candidateNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
        // A green "Verified" badge must mean SHA-256 verified: hash the present models in the
        // background whenever this step appears (skipped for models already verified).
        .task { model.verifyModels() }
    }

    private var isVerifying: Bool {
        model.modelVerification.values.contains(.verifying)
    }

    private var candidateNote: String {
        let allowed = model.services.assetStore?.allowCandidate ?? false
        return allowed
            ? "This build uses a candidate (not yet approved) model set, allowed in debug builds or with LV_ALLOW_CANDIDATE_ASSETS=1."
            : "The bundled model set is a candidate (not yet approved) and this build does not load candidate models."
    }

    private func badge(_ status: ModelAssetStatus, kind: ModelKind) -> SetupBadge {
        if model.importing.contains(kind) { return .info("Importing and verifying…") }
        switch status {
        case .ready:
            switch model.modelVerification[kind] {
            case .verified:
                return model.services.modelsAreCandidate ? .ok("SHA-256 Verified (candidate)") : .ok("SHA-256 Verified")
            case .verifying:
                return .info("Checking SHA-256…")
            case .failed(let error):
                return .action("Invalid: \(AppModel.describe(error))")
            case .unverified, nil:
                return .info("Files present (unverified)")
            }
        case .notProvisioned:
            return kind == .diarizer ? .info("Not installed (optional)") : .action("Missing")
        case .invalid(let error):
            return .action("Invalid: \(AppModel.describe(error))")
        }
    }
}

// MARK: - Step 4: Defaults

private struct DefaultsStep: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            StepHeader(
                title: "Your Defaults",
                subtitle: "You can change all of these later in Settings."
            ) {
                EmptyView()
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Dictation style").font(.headline)
                ForEach(DictationStyle.allCases, id: \.self) { style in
                    StyleChoice(style: style, selected: model.settings.dictationStyle == style) {
                        model.settings.dictationStyle = style
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Text").font(.headline)
                DefaultToggle(
                    title: "Remove filler words",
                    detail: "Drops \u{201C}um\u{201D}, \u{201C}uh\u{201D} and \u{201C}erm\u{201D}.",
                    isOn: $model.settings.removeFillerWords
                )
                .disabled(model.settings.dictationStyle == .verbatim)
                DefaultToggle(
                    title: "Spoken formatting",
                    detail: "Say \u{201C}new line\u{201D} or \u{201C}new paragraph\u{201D} to format as you talk.",
                    isOn: $model.settings.spokenFormatting
                )
                .disabled(model.settings.dictationStyle == .verbatim)
                DefaultToggle(
                    title: "Apple Intelligence cleanup",
                    detail: appleIntelligenceDetail,
                    isOn: $model.settings.appleIntelligenceCleanup
                )
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Privacy and meetings").font(.headline)
                DefaultToggle(
                    title: "Hide floating overlays from screen shares",
                    detail: "The dictation HUD, meeting capsule and Paste Last picker stay out of screen sharing, recordings and screenshots.",
                    isOn: $model.settings.hideOverlaysFromScreenSharing
                )
                DefaultToggle(
                    title: "Offer to record detected calls",
                    detail: "Shows a \u{201C}Call detected\u{201D} capsule when Zoom, Teams, FaceTime and similar apps start using the microphone. Nothing records until you click Start Recording.",
                    isOn: $model.settings.offerToRecordCalls
                )
            }
        }
    }

    private var appleIntelligenceDetail: String {
        var text: String
        switch model.appleIntelligenceAvailability {
        case .available: text = "Available on this Mac. Fixes punctuation on device; if it is slow or changes your words, the original text is pasted."
        case .disabledByUser: text = "Fixes punctuation on device."
        case .unavailable(let reason): text = "Unavailable on this Mac (\(reason)). Dictation works without it."
        }
        if model.settings.appleIntelligenceCleanup && model.settings.dictationStyle != .polished {
            text += " Runs only with the Polished style."
        }
        return text
    }
}

private struct StyleChoice: View {
    let style: DictationStyle
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .font(.body)
                VStack(alignment: .leading, spacing: 1) {
                    Text(SettingsView.styleName(style)).font(.body.weight(.medium))
                    Text(SettingsView.styleDescription(style)).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(selected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct DefaultToggle: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.switch)
    }
}

// MARK: - Shared pieces

private struct StepHeader<Accessory: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let accessory: () -> Accessory

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title2.weight(.semibold))
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            accessory()
        }
    }
}

enum SetupBadge: Equatable {
    case ok(String)
    case action(String)
    case info(String)

    var text: String {
        switch self {
        case .ok(let text), .action(let text), .info(let text): return text
        }
    }

    var symbol: String {
        switch self {
        case .ok: return "checkmark.circle.fill"
        case .action: return "exclamationmark.circle.fill"
        case .info: return "info.circle"
        }
    }

    var color: Color {
        switch self {
        case .ok: return .green
        case .action: return .orange
        case .info: return .secondary
        }
    }
}

private struct SetupCard<Actions: View>: View {
    let symbol: String
    let title: String
    var optional = false
    let detail: String
    let badge: SetupBadge
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.headline)
                    if optional {
                        Text("Optional")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Label(badge.text, systemImage: badge.symbol)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(badge.color)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                }
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) { actions() }
                    .controlSize(.regular)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
    }
}
