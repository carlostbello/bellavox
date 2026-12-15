import os
import AppKit
import Foundation
import LVAppUI
import LVCapture
import LVCleanup
import LVCore
import LVDictation
import LVInput
import LVMeetings
import LVModelAssets
import LVOverlay
import LVStorage
import LVText
import Observation
import UniformTypeIdentifiers

/// Finalize progress for one meeting, as shown in the Meetings window.
struct FinalizeUIState: Equatable {
    var job: JobID
    var progress: FinalizeProgress?
    var running: Bool
    var errorMessage: String?
}

/// What the app knows about a model's on-disk integrity. `quickStatus` only checks presence and
/// sizes. A verified model passed SHA-256 verification or matched its on-disk receipt.
enum ModelVerificationState: Equatable {
    case unverified
    case verifying
    case verified
    case failed(ModelError)
}

enum SpeechModelState: Equatable {
    case missing
    case installed(String)
    case queued
    case downloading(ModelDownloader.Progress)
    case verifying
    case working(String)
    case error(String)

    var label: String {
        switch self {
        case .missing: "Available to download"
        case .installed(let size): "Installed · \(size)"
        case .queued: "Waiting to download…"
        case .downloading(let progress): "Downloading \(progress.percent)%"
        case .verifying: "Verifying…"
        case .working(let label): label
        case .error: "Error"
        }
    }
}

private extension ModelError {
    var descriptionForModelUI: String {
        switch self {
        case .unavailable(_, let reason), .loadFailed(_, let reason), .contractViolation(_, let reason): reason
        default: AppModel.describe(self)
        }
    }
}

/// One meeting matched by the Meetings search field: best-ranked snippet first.
struct MeetingSearchMatch: Equatable {
    let meetingID: MeetingID
    let snippet: String
}

/// Per-source capture health for the recording capsule.
enum SourceHealth: Equatable {
    case ok
    /// Delivering only digital silence for a while (denied permission or nothing playing).
    case silent
    /// Failed mid-meeting or never started.
    case failed
    case muted
}

/// App-wide observable state and actions. All UI reads go through here.
@MainActor
@Observable
final class AppModel {
    @ObservationIgnored let services: AppServices
    @ObservationIgnored let windows = WindowManager()
    @ObservationIgnored private(set) var hud: HUDController?
    @ObservationIgnored private(set) var pasteLastPicker: PasteLastPickerController?
    @ObservationIgnored private(set) var capsule: MeetingCapsuleController?

    var dictationState: DictationState = .idle
    var meetingState: MeetingSessionState = .idle
    /// Only changes when a source enters or leaves digital silence. Level meters sample
    /// MeetingSession's atomics directly and do not publish through AppModel.
    private var silentMeetingSources: [CaptureSourceID: Date] = [:]

    var meetingLevels: [MeetingSourceLevel] {
        guard case .recording(_, let sources, _) = meetingState else { return [] }
        let now = Date.now
        return sources.map { source in
            MeetingSourceLevel(source: source, peak: services.meetingSession.meterPeak(for: source),
                               silentSeconds: silentMeetingSources[source].map { now.timeIntervalSince($0) } ?? 0)
        }
    }
    var startingMeeting = false
    var menuTranscribingMeeting: MeetingID?
    var shortcutsPaused = false
    var settingsError: String?
    /// True from the moment a meeting start begins until its stop has fully closed the tracks.
    var meetingLifecycleBusy: Bool { startingMeeting || meetingState != .idle || stopGate.inFlight != nil }
    var isMeetingStopping: Bool {
        if case .stopping = meetingState { return true }
        return false
    }
    var hasLastResult = false
    var microphonePermission: PermissionState = .unknown
    private(set) var microphoneDevices = MicrophoneDevices.current()
    @ObservationIgnored private var microphoneDeviceObserver: MicrophoneDeviceObserver?
    var accessibilityPermission: PermissionState = .unknown
    /// Optional calendar access for meeting titles and attendees.
    var calendarAccess: CalendarAccess = .notDetermined
    private(set) var requestingCalendarAccess = false
    private(set) var calendarAccessRequestUnresolved = false
    var asrStatus: ModelAssetStatus = .notProvisioned
    var diarizerStatus: ModelAssetStatus = .notProvisioned
    var hotkeyActive = false
    var copyShortcutStatus: CopyShortcutStatus = .disabled
    var copyShortcutValidationMessage: String?
    var recordingCopyShortcut = false
    var copyShortcutActive: Bool { copyShortcutStatus.isActive }
    private(set) var additionalShortcuts: [AdditionalShortcut: CopyShortcutConfiguration] = [:]
    private(set) var additionalShortcutStatuses: [AdditionalShortcut: AdditionalShortcutStatus] = [:]
    private(set) var recordingAdditionalShortcut: AdditionalShortcut?
    @ObservationIgnored private let additionalHotkeys = AdditionalShortcutController()
    private static let additionalShortcutDefaultsKey = "additionalGlobalShortcuts"
    #if DEBUG
    /// Debug/QA: how many times this session asked macOS to show the Accessibility prompt.
    @ObservationIgnored private(set) var accessibilityPromptCount = 0
    #endif
    @ObservationIgnored private var inputController: InputModeController?
    @ObservationIgnored private var togglingDictation = false
    @ObservationIgnored private let recordingAudio = RecordingAudioEnvironment()
    @ObservationIgnored private var shortcutCaptureMonitor: Any?
    @ObservationIgnored private var shortcutWindowObservers: [any NSObjectProtocol] = []

    /// Enhanced mode is in effect: the user opted in *and* Accessibility is trusted. Otherwise
    /// dictation copies its result (manual ⌘V) and is driven from the copy-mode global shortcut
    /// (⌃⌥D by default) or the menu bar.
    var enhancedModeActive: Bool {
        settings.accessibilityEnhancedMode && accessibilityPermission == .granted
    }
    var cleanupAvailability: CleanupAvailability = .disabledByUser
    /// On-device model availability independent of the cleanup toggle (shown during setup).
    var appleIntelligenceAvailability: CleanupAvailability = .unavailable(reason: "checking")
    var settings = AppSettings() {
        didSet {
            if oldValue.learnFromCorrections && !settings.learnFromCorrections {
                correctionEvidence = LearnedVocabulary.Evidence()
            }
        }
    }
    /// A temporary screen-sharing override. Quitting restores the saved overlay preference.
    private(set) var demoMode = false {
        didSet {
            if demoMode { correctionEvidence = LearnedVocabulary.Evidence() }
        }
    }
    var hideOverlaysFromCapture: Bool { settings.hideOverlaysFromScreenSharing && !demoMode }
    var dictionary: [DictionaryEntry] = []
    var history: [DictationEntry] = []
    var finalizeStates: [MeetingID: FinalizeUIState] = [:]
    /// Bumped when the meeting list changes (start, stop, import, delete, rename, notes).
    var meetingsRevision = 0
    /// Bumped per meeting when its stored content changed outside its editor (finalize, notes,
    /// rename), so an open editor reloads only for its own meeting.
    var meetingRevisions: [MeetingID: Int] = [:]
    /// Meetings whose notes/chapters are being regenerated after a transcript edit; their old
    /// notes are hidden meanwhile so deleted text is not shown.
    var intelligencePending: Set<MeetingID> = []
    /// SHA-256 verification state per model, shown in the setup assistant.
    var modelVerification: [ModelKind: ModelVerificationState] = [:]
    let modelPreparation = ModelPreparation()
    private(set) var loadingModels: Set<ModelKind> = []
    private(set) var removingModels: Set<ModelKind> = []
    var modelLoadErrors: [ModelKind: String] = [:]
    var speechModelLoaded = false
    private var attemptedSetupDownload = false
    #if DEBUG
    var modelStatesForQA: [ModelKind: SpeechModelState]?
    #endif
    /// Result line of the setup assistant's "Test System Audio" button.
    var systemAudioTestMessage: String?
    var testingSystemAudio = false
    var lastMeetingMessage: String?
    var importMessage: String?
    var vocabularyMessage: String?
    var importing: Set<ModelKind> = []

    /// Wall-clock start of the current meeting recording (for the live elapsed timer).
    var meetingStartedAt: Date?
    /// Whole seconds since `meetingStartedAt`; ticks once per second while recording.
    var meetingElapsed: TimeInterval = 0
    var meetingMicMuted = false
    /// The call app that triggered "Call detected" stopped using the microphone mid-recording.
    /// Mic activity is NOT a reliable end-of-call signal (mute, silence and device switches look
    /// the same), so this only shows an "unconfirmed" Stop reminder and never stops anything.
    var callEndedWhileRecording = false
    /// Meetings known to have a finalized transcript (enables the capsule's copy actions).
    var readyTranscripts: Set<MeetingID> = []
    /// A meeting the Meetings window should select when it next appears.
    var meetingsSelectionRequest: MeetingID?
    /// Meetings with a provisional live (rolling) transcript draft but no finalized transcript
    /// yet (enables the capsule's Copy Transcript while recording or finalizing).
    var draftTranscripts: Set<MeetingID> = []
    /// Audio/video files being imported as meetings.
    var importingMeetingFiles = 0
    /// Live rolling transcription of the current recording (nil when off or idle).
    @ObservationIgnored private(set) var rollingTranscriber: RollingTranscriber?
    /// The meeting `rollingTranscriber` follows; updates for any other meeting are ignored.
    @ObservationIgnored private var rollingMeetingID: MeetingID?
    @ObservationIgnored private var liveRollingRevision = -1
    @ObservationIgnored private var liveChapterRevision = -1
    private(set) var liveRollingUpdate: RollingTranscriber.Update?
    private(set) var liveIntelligenceHeader: MeetingHeader?
    /// Settled live transcript coverage (seconds of meeting audio) for the capsule.
    var liveRollingCoveredSeconds: Double = 0
    var liveRollingSegmentCount: Int = 0
    /// Content-free live transcription status ("paused: speech model unavailable"…).
    var liveRollingError: String?
    /// Opt-in Markdown auto-export, serialized and debounced per meeting.
    @ObservationIgnored private var autoExportTasks: [MeetingID: Task<Void, Never>] = [:]
    @ObservationIgnored private var recoveryStarted = false
    /// Calendar reminder poll (only while enabled *and* Calendar access is already granted).
    @ObservationIgnored private var reminderPoll: Task<Void, Never>?
    @ObservationIgnored private var calendarFilters = CalendarMeetingMonitor.Filters()
    @ObservationIgnored private var calendarFilterRevision = 0
    @ObservationIgnored private var reminderLead = AppSettings.CalendarReminderLead.two
    /// The calendar event the visible reminder capsule refers to.
    @ObservationIgnored private var activeReminder: MeetingCalendarContext?
    /// Event occurrences already reminded about or dismissed (one reminder per occurrence).
    @ObservationIgnored private var reminderSchedule = ReminderSchedule()
    /// Index over dictation history (BM25, stemmed, typo-tolerant); rebuilt when history reloads.
    @ObservationIgnored private(set) var historyIndex = TranscriptSearchIndex(documents: [])
    /// The detected call the visible offer refers to, with its matched calendar event.
    @ObservationIgnored private var pendingCallOffer: (detection: CallDetection, calendar: MeetingCalendarContext?)?
    /// App identity of the call the current recording was started from.
    @ObservationIgnored private var recordingCallAppID: String?
    @ObservationIgnored private var meetingFromCallOffer = false
    @ObservationIgnored private var calendarSuppression = CalendarPromptSuppression()
    @ObservationIgnored private var callMonitorRunning = false
    @ObservationIgnored private var callEventsTask: Task<Void, Never>?
    /// One stop (drain + finalize) per recording, whichever path asks first.
    private var stopGate = MeetingStopGate()
    @ObservationIgnored private var deferredMeetingIdle = false
    /// Callers that lost the stop race wait here until the owner's drain has finished, so e.g.
    /// app termination never proceeds while another stop is still closing the tracks.
    @ObservationIgnored private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var notesTasks: [MeetingID: Task<Void, Never>] = [:]
    /// Bumped on every transcript text edit/delete/restore and every finalize. A notes/chapters
    /// run persists only if the generation it started from is still current, so a run that
    /// read an older transcript can never publish over newer edits.
    @ObservationIgnored private var intelligenceGeneration: [MeetingID: Int] = [:]
    /// What the scheduled (not yet persisted) notes/chapters run for a meeting will produce.
    @ObservationIgnored private var pendingIntelligence: [MeetingID: IntelligenceTargets] = [:]
    /// The recording whose total source loss has already been handled (one stop per meeting).
    @ObservationIgnored private var sourceLossHandled: MeetingID?
    /// System audio looked digitally silent at some point during the current recording.
    @ObservationIgnored private var systemAudioSilenceSeen = false
    /// Cached BM25 index over every meeting (titles, notes, chapters, visible edited rows).
    @ObservationIgnored private var meetingSearchIndex: TranscriptSearchIndex?
    @ObservationIgnored private let meetingHeaderUpdates = SerialTaskQueue()
    @ObservationIgnored private var activationObserver: (any NSObjectProtocol)?

    @ObservationIgnored private var intentTask: Task<Void, Never>?
    @ObservationIgnored private var finalizeTasks: [MeetingID: Task<Void, Never>] = [:]
    @ObservationIgnored private var editors: [MeetingID: MeetingEditor] = [:]
    @ObservationIgnored private var permissionPoll: Task<Void, Never>?
    @ObservationIgnored private var meetingClock: Timer?
    @ObservationIgnored private var meetingHealthTask: Task<Void, Never>?
    @ObservationIgnored private var awaitingAccessibility = false
    @ObservationIgnored private lazy var settingsSave = makeSettingsDebouncer()
    @ObservationIgnored private lazy var dictionarySave = makeDictionaryDebouncer()
    @ObservationIgnored private var lastSubmittedSettings = AppSettings()
    @ObservationIgnored private var settingsLoaded = false
    @ObservationIgnored private var reopenAfterLoad = false

    init(services: AppServices) {
        self.services = services
        self.inputController = InputModeController(
            copyHotkeys: services.copyHotkeys,
            enhancedHotkeys: services.hotkeys,
            onEnhancedStarted: { [weak self] intents in
                self?.consumeEnhancedIntents(intents)
            },
            onEnhancedStopped: { [weak self] in
                self?.intentTask?.cancel()
                self?.intentTask = nil
                self?.pasteLastPicker?.resetShortcut()
            }
        )
        services.copyHotkeys.setTriggerHandler { [weak self] in
            Task { @MainActor in
                await self?.toggleDictation()
            }
        }
        if let data = UserDefaults.standard.data(forKey: Self.additionalShortcutDefaultsKey),
           let bindings = try? JSONDecoder().decode([String: CopyShortcutConfiguration].self, from: data) {
            for action in AdditionalShortcut.allCases {
                additionalShortcuts[action] = bindings[action.rawValue]
            }
        }
        additionalHotkeys.setTriggerHandler { [weak self] action, registrationID in
            guard let self else { return }
            switch action {
            case .dictationToggle:
                Task { @MainActor [weak self] in
                    guard let self, self.additionalHotkeys.isCurrent(action, registrationID: registrationID) else { return }
                    await self.toggleDictation()
                }
            case .meetingToggle:
                self.handleMeetingShortcut(registrationID: registrationID)
            }
        }
    }

    // MARK: - Launch

    private var correctionEvidence = LearnedVocabulary.Evidence()
    var correctionSuggestions: [String] { correctionEvidence.suggestions }

    func resolveCorrection(_ spelling: String, save: Bool) {
        guard settingsLoaded, settings.learnFromCorrections, !demoMode,
              correctionEvidence.suggestions.contains(spelling) else { return }
        correctionEvidence.dismiss(spelling)
        if save, LearnedVocabulary.insert([spelling], into: &dictionary) > 0 {
            persistDictionary()
        }
    }

    func start() {
        services.correctionWatch.onEdit = { [weak self] baseline, inserted, edited in
            guard let self, self.settingsLoaded, self.settings.learnFromCorrections, !self.demoMode else { return }
            self.correctionEvidence.observe(baseline: baseline, inserted: inserted, edited: edited, known: self.dictionary)
        }
        let recorder = services.recorder
        hud = HUDController(level: { recorder.currentLevel() }, model: self)
        pasteLastPicker = PasteLastPickerController(model: self)
        capsule = MeetingCapsuleController(model: self)
        refreshModelStatus()

        Task {
            for await presentation in await services.coordinator.presentationUpdates() {
                let state = presentation.state
                let previous = self.dictationState
                self.hud?.setPreview(state.isRecording && self.settings.desktopLabs[.liveDictation] ? presentation.preview : nil)
                if state.isRecording, state == previous { continue }
                self.dictationState = state
                self.hud?.update(state)
                if previous.isRecording != state.isRecording {
                    if state.isRecording {
                        self.recordingAudio.begin(self.settings.recordingAudioBehavior, volume: self.settings.recordingDuckVolume)
                    } else {
                        self.recordingAudio.end()
                    }
                }
                guard !state.isBusy else { continue }
                self.hasLastResult = await self.services.coordinator.hasRecoverableResult()
                if Self.shouldReloadHistory(after: previous, now: state) { await self.reloadHistory() }
            }
        }
        Task {
            for await state in await services.meetingSession.stateUpdates() {
                self.meetingStateChanged(state)
            }
        }
        // Call detection: `MicrophoneActivityMonitor` polls Core Audio (1 s) and feeds
        // `LVCapture.CallDetector`; events arrive here on the main actor.
        let callMonitor = services.callMonitor
        callEventsTask = Task {
            for await event in await callMonitor.events() {
                await self.handleCallEvent(event)
            }
        }
        calendarAccess = services.calendarMonitor.access()
        observeActivation()
        Task {
            await loadSettings()
            observeMicrophoneDevices()
            await refreshPermissions()
            await runRetention()
            if !settings.onboardingCompleted {
                openOnboarding()
            } else if reopenAfterLoad {
                openDesktop()
            }
            prewarmIfReady()
            // After the first model status check: finish meetings a crash or power loss
            // interrupted, one at a time, so launch stays bounded and dictation stays responsive.
            Task { await self.recoverInterruptedMeetings() }
        }
    }

    private func observeMicrophoneDevices() {
        microphoneDeviceObserver = MicrophoneDeviceObserver { [weak self] devices in
            Task { @MainActor in await self?.updateMicrophoneDevices(devices) }
        }
    }

    private func updateMicrophoneDevices(_ devices: MicrophoneDevices) async {
        microphoneDevices = devices
        guard settingsLoaded else { return }
        async let dictation: Void = services.recorder.routeChanged(devices)
        async let meeting: Void = services.meetingCapture.microphoneRouteChanged(devices)
        _ = await (dictation, meeting)
    }

    #if DEBUG
    func setMicrophoneDevicesForQA(_ devices: MicrophoneDevices) {
        microphoneDevices = devices
    }
    #endif

    /// For the app's lifetime: whenever BellaVox becomes active again (typically after the
    /// user granted Accessibility in System Settings), refresh permissions and reconcile active
    /// shortcuts. No relaunch needed.
    private func observeActivation() {
        guard activationObserver == nil else { return }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                await self.refreshPermissions()
            }
        }
    }

    /// A finished dictation lands in history when it is pasted (`.idle` after a busy state) or
    /// held for Paste Last, so an open History window updates live.
    static func shouldReloadHistory(after previous: DictationState, now state: DictationState) -> Bool {
        switch state {
        case .held, .copied: return true
        case .idle: return previous != .idle
        default: return false
        }
    }

    /// Loads the speech model in the background once it is verified, so the first dictation
    /// does not pay the cold Core ML loads.
    func prewarmIfReady() {
        guard asrStatus == .ready, !speechModelLoaded, !removingModels.contains(.asr) else { return }
        Task { try? await loadInstalledModel(.asr) }
    }

    // MARK: - Meeting clock and source health

    private func startMeetingClock() {
        guard meetingClock == nil else { return }
        let timer = Timer(timeInterval: OverlayMotion.meetingClockInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMeetingClock() }
        }
        meetingClock = timer
        RunLoop.main.add(timer, forMode: .common)
        updateMeetingClock()
    }

    private func updateMeetingClock() {
        if let started = meetingStartedAt {
            let elapsed = Date().timeIntervalSince(started).rounded(.down)
            if elapsed != meetingElapsed { meetingElapsed = elapsed }
        }
        guard meetingHealthTask == nil, case .recording(let id, _, _) = meetingState else { return }
        meetingHealthTask = Task { [weak self] in
            guard let self else { return }
            let levels = await self.services.meetingSession.sourceLevels()
            guard !Task.isCancelled else { return }
            self.meetingHealthTask = nil
            guard case .recording(let current, _, _) = self.meetingState, current == id else { return }
            let now = Date.now
            let silent = Dictionary(uniqueKeysWithValues: levels.filter(\.looksDigitallySilent).map { level in
                (level.source, self.silentMeetingSources[level.source] ?? now.addingTimeInterval(-level.silentSeconds))
            })
            if silent != self.silentMeetingSources { self.silentMeetingSources = silent }
            if silent[.systemAudio] != nil { self.systemAudioSilenceSeen = true }
        }
    }

    private func stopMeetingClock() {
        meetingClock?.invalidate()
        meetingClock = nil
        meetingHealthTask?.cancel()
        meetingHealthTask = nil
    }

    // MARK: - Status

    var menuBarBrandState: BrandMenuState {
        if meetingState.isRecording { return meetingMicMuted ? .muted : .recording }
        switch dictationState {
        case .recording(_, let muted): return muted ? .muted : .recording
        case .transcribing, .cleaning, .delivering: return .processing
        case .held, .modelMissing, .failed: return .attention
        case .copied, .delivered: return .ready
        case .idle, .noSpeech: return asrStatus == .ready ? .ready : .attention
        }
    }

    var statusLine: String {
        if case .recording = meetingState { return "Recording meeting" }
        if asrStatus != .ready { return "Speech model missing" }
        switch dictationState {
        case .idle:
            if settings.accessibilityEnhancedMode && !hotkeyActive {
                if case .enabled(let shortcut) = copyShortcutStatus {
                    return "Ready (\(shortcut.displayString) copy fallback · needs Accessibility for Enhanced Mode)"
                }
                return "Ready (enhanced mode paused: needs Accessibility)"
            }
            if case .enabled(let shortcut) = copyShortcutStatus {
                return "Ready (\(shortcut.displayString))"
            }
            return "Ready"
        case .recording(let mode, let muted): return muted ? "Muted" : (mode == .handsFree ? "Recording (hands-free)" : "Recording")
        case .transcribing: return "Transcribing…"
        case .cleaning: return "Cleaning up…"
        case .delivering: return enhancedModeActive ? "Pasting…" : "Copying…"
        case .delivered: return "Pasted"
        case .copied: return "Copied — press ⌘V to paste"
        case .held(.copyFailed): return "Couldn't copy: use Copy Last"
        case .held: return enhancedModeActive ? "Held: Paste Last available" : "Held: use Copy Last"
        case .noSpeech: return "No speech"
        case .failed(let code): return HUDText.failure(code)
        case .modelMissing: return "Speech model missing"
        }
    }

    var isDictating: Bool { dictationState.isRecording }
    var isMeetingRecording: Bool { meetingState.isRecording }

    func refreshModelStatus() {
        asrStatus = services.status(.asr)
        diarizerStatus = services.status(.diarizer)
        // A model that is no longer present (or changed size) loses its verified state.
        for kind in ModelKind.allCases where status(of: kind) != .ready {
            modelVerification[kind] = nil
            modelLoadErrors[kind] = nil
            if kind == .asr { speechModelLoaded = false }
        }
    }

    func status(of kind: ModelKind) -> ModelAssetStatus {
        kind == .asr ? asrStatus : diarizerStatus
    }

    /// Full size + SHA-256 verification of every present model, off the main actor (hashing
    /// ~700 MB takes a while). Models already verified this session are skipped unless `force`.
    func verifyModels(force: Bool = false) {
        guard let assets = services.assetStore else { return }
        refreshModelStatus()
        for kind in ModelKind.allCases where status(of: kind) == .ready && !importing.contains(kind) {
            switch modelVerification[kind] {
            case .verifying: continue
            case .verified where !force: continue
            default: break
            }
            modelVerification[kind] = .verifying
            Task {
                let result: ModelVerificationState = await Task.detached(priority: .utility) {
                    do {
                        _ = try assets.verify(kind, useReceipt: !force)
                        return .verified
                    } catch let error as ModelError {
                        return .failed(error)
                    } catch {
                        return .failed(.unavailable(component: kind.rawValue, reason: "verification failed"))
                    }
                }.value
                // A re-import may have replaced the files while hashing; its own result wins.
                guard self.modelVerification[kind] == .verifying else { return }
                self.modelVerification[kind] = result
            }
        }
    }

    private func readAccessibilityTrust() -> PermissionState {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if environment["LV_UI_QA"] != nil, environment["LV_DATA_DIR"] != nil,
           environment["LV_UI_QA_AX_DENIED"] == "1" { return .denied }
        #endif
        return services.permissions.accessibility()
    }

    func refreshPermissions() async {
        microphonePermission = await services.permissions.microphone()
        await updateMicrophoneDevices(.current())
        accessibilityPermission = readAccessibilityTrust()
        if accessibilityPermission == .granted, settingsLoaded {
            awaitingAccessibility = false
            if !settings.accessibilityEnhancedMode {
                settings.accessibilityEnhancedMode = true
                persistSettings()
                await settingsSave.flush()
            }
        }
        calendarAccess = services.calendarMonitor.access()
        reconcileInputShortcuts()
        updateCalendarReminderMonitoring()
    }

    /// Everything the setup assistant shows: permissions, model verification and on-device
    /// cleanup availability. Called when the assistant appears and whenever the app reactivates
    /// (for example after returning from System Settings).
    func refreshSetupStatus() async {
        await refreshPermissions()
        refreshModelStatus()
        appleIntelligenceAvailability = await services.foundationCleaner.modelAvailability()
    }

    /// Privacy panes of System Settings, opened by their documented deep links.
    enum PrivacyPane: String {
        case microphone = "Privacy_Microphone"
        case accessibility = "Privacy_Accessibility"
        case screenAndAudioCapture = "Privacy_ScreenCapture"
        case calendars = "Privacy_Calendars"
    }

    /// The one calendar-permission request (setup assistant and Settings).
    func requestCalendarAccess() async {
        guard !requestingCalendarAccess else { return }
        requestingCalendarAccess = true
        calendarAccessRequestUnresolved = false
        defer { requestingCalendarAccess = false }
        calendarAccess = await services.calendarMonitor.requestAccess()
        calendarAccessRequestUnresolved = calendarAccess == .notDetermined
        updateCalendarReminderMonitoring()
    }

    func openSystemSettings(_ pane: PrivacyPane) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane.rawValue)") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Dictation

    func toggleDictation() async {
        guard !togglingDictation else { return }
        togglingDictation = true
        defer { togglingDictation = false }
        if !isDictating && asrStatus != .ready {
            refreshModelStatus()
            if asrStatus != .ready {
                await services.coordinator.toggleManual()
                return
            }
        }
        if microphonePermission != .granted {
            microphonePermission = await services.permissions.requestMicrophone()
            guard microphonePermission == .granted else { openOnboarding(); return }
        }
        await services.coordinator.toggleManual()
    }

    func pasteLast(fromMenu: Bool = true) async {
        if fromMenu { try? await Task.sleep(for: .milliseconds(200)) }
        await services.coordinator.pasteLast()
    }

    /// Pastes an earlier dictation chosen in the Paste Last picker, through the same guarded
    /// delivery as Paste Last.
    func paste(text: String) async {
        // Let the picker panel resign so focus is back on the user's app.
        try? await Task.sleep(for: .milliseconds(150))
        await services.coordinator.paste(text)
    }

    func copy(text: String) async {
        await services.coordinator.copy(text)
    }

    func openPasteLastPicker() {
        pasteLastPicker?.toggle()
    }

    func copyLast() async {
        await services.coordinator.copyLast()
    }

    func dismissHUD() async {
        await services.coordinator.dismiss()
    }

    private func consumeEnhancedIntents(_ intents: AsyncStream<DictationIntent>) {
        intentTask?.cancel()
        let coordinator = services.coordinator
        intentTask = Task.detached { [weak self] in
            for await intent in intents {
                switch intent {
                case .cancelArmed:
                    await self?.hud?.showHint("Press Esc again to discard")
                case .pasteLastShortcut(let event):
                    await self?.pasteLastPicker?.handleShortcut(event)
                default:
                    break
                }
                await coordinator.handle(intent)
            }
        }
    }

    func requestMicrophone() async {
        microphonePermission = await services.permissions.requestMicrophone()
        if settingsLoaded { await services.recorder.refreshIdleMicrophone() }
    }

    // Hex src/rune_ui/settings/grants.rs. Request only from the Allow Accessibility button.
    func promptAccessibility() {
        #if DEBUG
        accessibilityPromptCount += 1
        #endif
        awaitingAccessibility = true
        services.permissions.promptAccessibility()
        if services.permissions.accessibility() != .granted { openSystemSettings(.accessibility) }
        startPermissionPolling()
    }

    func stopHotkeys() {
        inputController?.stopEnhanced()
        hotkeyActive = false
    }

    /// Reconciles the copy-mode Carbon shortcut and Enhanced Mode event tap synchronously on the
    /// main actor so the two never run concurrently and revoked Accessibility falls back to copy.
    func reconcileInputShortcuts(
        forceRetryCopyShortcut: Bool = false,
        retryAdditionalShortcut: AdditionalShortcut? = nil
    ) {
        guard settingsLoaded, let inputController else { return }
        if settings.accessibilityEnhancedMode {
            accessibilityPermission = readAccessibilityTrust()
        }
        var effectiveSettings = settings
        if shortcutsPaused {
            effectiveSettings.accessibilityEnhancedMode = false
            effectiveSettings.copyShortcut.isEnabled = false
        }
        let recordingShortcut = recordingCopyShortcut || recordingAdditionalShortcut != nil
        additionalHotkeys.reconcile(
            bindings: additionalShortcuts,
            copyShortcut: settings.copyShortcut,
            enhancedConfiguration: settings.accessibilityEnhancedMode ? settings.hotkey : nil,
            paused: shortcutsPaused || recordingShortcut,
            retry: retryAdditionalShortcut
        ) {
            inputController.reconcile(
                settings: effectiveSettings,
                isAccessibilityGranted: accessibilityPermission == .granted,
                isRecordingShortcut: recordingShortcut,
                forceRetryCopyShortcut: forceRetryCopyShortcut
            )
        }
        additionalShortcutStatuses = additionalHotkeys.statuses
        hotkeyActive = inputController.enhancedActive
        copyShortcutStatus = inputController.copyStatus
        if settings.accessibilityEnhancedMode && !hotkeyActive {
            startPermissionPolling()
        }
        hud?.setEnhanced(enhancedModeActive)
        if case .enabled(let shortcut) = copyShortcutStatus {
            hud?.setCopyShortcut(shortcut.displayString)
        } else {
            hud?.setCopyShortcut(nil)
        }
    }

    func toggleShortcutsPaused() {
        shortcutsPaused.toggle()
        reconcileInputShortcuts()
    }

    func retryCopyShortcutRegistration() {
        copyShortcutValidationMessage = nil
        reconcileInputShortcuts(forceRetryCopyShortcut: true)
    }

    func resetCopyShortcutToDefault() {
        cancelRecordingCopyShortcut()
        copyShortcutValidationMessage = nil
        let def = CopyShortcutConfiguration()
        if settings.copyShortcut == def {
            reconcileInputShortcuts(forceRetryCopyShortcut: true)
        } else {
            settings.copyShortcut = def
            persistSettings()
        }
    }

    func beginRecordingCopyShortcut() {
        guard !recordingCopyShortcut, recordingAdditionalShortcut == nil else { return }
        recordingCopyShortcut = true
        copyShortcutValidationMessage = nil
        reconcileInputShortcuts()
        installCopyShortcutCaptureMonitor()
    }

    func cancelRecordingCopyShortcut() {
        removeCopyShortcutCaptureMonitor()
        guard recordingCopyShortcut || recordingAdditionalShortcut != nil else { return }
        recordingCopyShortcut = false
        recordingAdditionalShortcut = nil
        copyShortcutValidationMessage = nil
        reconcileInputShortcuts()
    }

    @discardableResult
    func handleCapturedCopyShortcutKey(keyCode: UInt16, modifiers: CopyShortcutModifiers, isRepeat: Bool = false) -> Bool {
        guard recordingCopyShortcut || recordingAdditionalShortcut != nil else { return false }
        if isRepeat { return true }
        // Bare Escape cancels rebinding and restores the previous shortcut.
        if keyCode == 0x35 && modifiers.isEmpty {
            cancelRecordingCopyShortcut()
            return true
        }
        if CopyShortcutKeyCatalog.isModifierKey(keyCode) {
            return true
        }
        let candidate = CopyShortcutConfiguration(isEnabled: true, keyCode: keyCode, modifiers: modifiers)
        if let issue = candidate.validationIssue {
            copyShortcutValidationMessage = issue.userMessage
            return true
        }
        if let action = recordingAdditionalShortcut {
            if AdditionalShortcutController.conflicts(candidate, with: settings.copyShortcut) {
                copyShortcutValidationMessage = AdditionalShortcutStatus.conflictsWithCopyShortcut.detail
                return true
            }
            if AdditionalShortcutController.conflictsWithEnhanced(candidate, configuration: settings.accessibilityEnhancedMode ? settings.hotkey : nil) {
                copyShortcutValidationMessage = AdditionalShortcutStatus.conflictsWithEnhancedShortcut.detail
                return true
            }
            if let other = additionalShortcutConflict(candidate, excluding: action) {
                copyShortcutValidationMessage = AdditionalShortcutStatus.conflictsWith(other).detail
                return true
            }
            recordingAdditionalShortcut = nil
            copyShortcutValidationMessage = nil
            removeCopyShortcutCaptureMonitor()
            setAdditionalShortcut(candidate, for: action)
            return true
        }
        if let other = additionalShortcutConflict(candidate, excluding: nil) {
            copyShortcutValidationMessage = AdditionalShortcutStatus.conflictsWith(other).detail
            return true
        }
        recordingCopyShortcut = false
        copyShortcutValidationMessage = nil
        removeCopyShortcutCaptureMonitor()
        if settings.copyShortcut == candidate {
            reconcileInputShortcuts(forceRetryCopyShortcut: true)
        } else {
            settings.copyShortcut = candidate
            persistSettings()
        }
        return true
    }

    func beginRecordingAdditionalShortcut(_ action: AdditionalShortcut) {
        guard !recordingCopyShortcut, recordingAdditionalShortcut == nil else { return }
        recordingAdditionalShortcut = action
        copyShortcutValidationMessage = nil
        reconcileInputShortcuts()
        installCopyShortcutCaptureMonitor()
    }

    func setAdditionalShortcut(_ binding: CopyShortcutConfiguration?, for action: AdditionalShortcut) {
        additionalShortcuts[action] = binding
        let saved = Dictionary(uniqueKeysWithValues: additionalShortcuts.map { ($0.key.rawValue, $0.value) })
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: Self.additionalShortcutDefaultsKey)
        }
        reconcileInputShortcuts(retryAdditionalShortcut: action)
    }

    private func additionalShortcutConflict(_ candidate: CopyShortcutConfiguration, excluding action: AdditionalShortcut?) -> AdditionalShortcut? {
        AdditionalShortcut.allCases.first { other in
            other != action && AdditionalShortcutController.conflicts(candidate, with: additionalShortcuts[other])
        }
    }

    private var meetingShortcutCommand: MeetingShortcutCommand? {
        MeetingShortcutCommand.resolve(
            recording: activeMeetingID,
            transitioning: startingMeeting || stopGate.inFlight != nil || isMeetingStopping
        )
    }

    private func handleMeetingShortcut(registrationID: UInt32) {
        guard let command = meetingShortcutCommand else { return }
        Task { @MainActor [weak self] in
            guard let self, self.additionalHotkeys.isCurrent(.meetingToggle, registrationID: registrationID),
                  self.meetingShortcutCommand == command else { return }
            switch command {
            case .start:
                await self.startMeeting()
            case .stop(let id):
                await self.stopMeeting(finalizeAfter: true, expecting: id)
            }
        }
    }

    private func installCopyShortcutCaptureMonitor() {
        removeCopyShortcutCaptureMonitor()
        guard let window = windows.window(id: WindowManager.mainID) else { return }
        let targetWindowNumber = window.windowNumber
        shortcutCaptureMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let windowNumber = event.windowNumber
            let keyCode = event.keyCode
            let isRepeat = event.isARepeat
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            var mods: CopyShortcutModifiers = []
            if flags.contains(.control) { mods.insert(.control) }
            if flags.contains(.option) { mods.insert(.option) }
            if flags.contains(.shift) { mods.insert(.shift) }
            if flags.contains(.command) { mods.insert(.command) }
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, windowNumber == targetWindowNumber else {
                    return false
                }
                return self.handleCapturedCopyShortcutKey(keyCode: keyCode, modifiers: mods, isRepeat: isRepeat)
            }
            return consumed ? nil : event
        }
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.cancelRecordingCopyShortcut()
                }
            }
            shortcutWindowObservers.append(token)
        }
    }

    private func removeCopyShortcutCaptureMonitor() {
        if let shortcutCaptureMonitor {
            NSEvent.removeMonitor(shortcutCaptureMonitor)
            self.shortcutCaptureMonitor = nil
        }
        for observer in shortcutWindowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        shortcutWindowObservers.removeAll()
    }

    var hasPendingRecordingAudio: Bool { recordingAudio.hasPendingEffect }

    func restoreRecordingAudio() async {
        recordingAudio.end()
        await recordingAudio.flush()
    }

    /// Releases global input registrations and observers cleanly on app quit.
    func shutdown() {
        removeCopyShortcutCaptureMonitor()
        recordingCopyShortcut = false
        recordingAdditionalShortcut = nil
        permissionPoll?.cancel()
        permissionPoll = nil
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        inputController?.shutdown()
        additionalHotkeys.shutdown()
        additionalShortcutStatuses = [:]
        hotkeyActive = false
        copyShortcutStatus = .disabled
    }

    /// Menu: discard the dictation being recorded or processed (Esc without the hotkey).
    func cancelDictation() async {
        await services.coordinator.cancelManual()
    }

    /// Re-checks permissions (no notifications exist for TCC): every 2 s while the setup
    /// assistant is open, then every 5 s until Accessibility is granted and the hotkey runs, so a
    /// grant made in System Settings after setup starts the hotkey without a relaunch (a menu bar
    /// app is not always reactivated when the user comes back).
    func startPermissionPolling() {
        guard permissionPoll == nil else { return }
        permissionPoll = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshPermissions()
                let setupOpen = self.windows.isOpen(id: Self.onboardingWindowID)
                let accessibilitySettled = self.accessibilityPermission == .granted || !self.awaitingAccessibility
                if accessibilitySettled && (self.microphonePermission == .granted || !setupOpen) { break }
                try? await Task.sleep(for: .seconds(setupOpen ? 2 : 5))
            }
            self?.permissionPoll = nil
        }
    }

    // MARK: - Models

    var canRemoveModel: Bool {
        !dictationState.isBusy && !togglingDictation && !meetingState.isRecording && !meetingLifecycleBusy
            && finalizeTasks.isEmpty && importing.isEmpty && removingModels.isEmpty && !modelPreparation.isBusy
    }

    var canModifyModels: Bool { importing.isEmpty && removingModels.isEmpty }

    func startSetupDownload() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["LV_UI_QA"] != nil { return }
        #endif
        guard !settings.onboardingCompleted, !attemptedSetupDownload, !modelPreparation.isBusy else { return }
        refreshModelStatus()
        guard let store = services.assetStore, (try? store.checkApproval()) != nil else { return }
        let missing = ModelKind.allCases.filter { status(of: $0) != .ready }
        guard !missing.isEmpty else { return }
        attemptedSetupDownload = true
        downloadModels(missing)
    }

    func downloadSetupModels() {
        let kinds = ModelKind.allCases.filter {
            switch modelState($0) {
            case .missing, .error: true
            default: false
            }
        }
        downloadModels(kinds)
    }

    func downloadModels(_ kinds: [ModelKind]) {
        guard canModifyModels, !kinds.isEmpty, kinds != modelPreparation.requested,
              let store = services.assetStore else { return }
        for kind in kinds { modelLoadErrors[kind] = nil }
        importMessage = nil
        let downloader = ModelDownloader(store: store)
        modelPreparation.start(kinds) { [weak self] requested, progress in
            guard let self else { return }
            try await downloader.download(requested, progress: progress) { component in
                // If cancellation reached us after publication, still load the installed copy.
                try await Task { @MainActor in
                    self.refreshModelStatus()
                    try await self.loadInstalledModel(component.component.kind, reloading: true)
                }.value
            }
        }
    }

    private func loadInstalledModel(_ kind: ModelKind, reloading: Bool = false) async throws {
        guard status(of: kind) == .ready else {
            let failure = ModelError.unavailable(component: kind.rawValue, reason: "The installed model is unavailable in the active model folder.")
            modelLoadErrors[kind] = failure.descriptionForModelUI
            throw failure
        }
        if !loadingModels.insert(kind).inserted { return }
        defer { loadingModels.remove(kind) }
        do {
            try await services.scheduler.prewarmModel(kind, reloading: reloading)
            modelVerification[kind] = .verified
            modelLoadErrors[kind] = nil
            if kind == .asr { speechModelLoaded = true }
        } catch {
            if kind == .asr { speechModelLoaded = false }
            if let modelError = error as? ModelError {
                modelLoadErrors[kind] = modelError.descriptionForModelUI
                modelVerification[kind] = .failed(modelError)
            } else {
                modelLoadErrors[kind] = "The model could not be loaded. Try again."
            }
            throw error
        }
    }

    func canDelete(_ kind: ModelKind) -> Bool {
        guard let store = services.assetStore, let root = store.importRoot,
              let component = store.manifest.component(kind), let installed = store.locate(component) else { return false }
        return installed.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path
    }

    func confirmDeleteModel(_ kind: ModelKind) {
        guard canRemoveModel, canDelete(kind) else { return }
        let alert = NSAlert()
        alert.messageText = "Delete \(Self.componentName(kind))?"
        alert.informativeText = "This frees \(modelSize(kind)) of disk space. You can download the model again."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn, canRemoveModel, canDelete(kind),
              let store = services.assetStore else { return }
        removingModels.insert(kind)
        Task {
            defer { removingModels.remove(kind) }
            do {
                try await services.scheduler.removeModel(kind) { try ModelDownloader.remove(kind, from: store) }
                modelPreparation.clearError(kind)
                modelVerification[kind] = nil
                modelLoadErrors[kind] = nil
                if kind == .asr { speechModelLoaded = false }
            } catch {
                importMessage = ModelDownloader.message(for: error)
                if kind == .asr { speechModelLoaded = false }
            }
            refreshModelStatus()
        }
    }

    static func componentName(_ kind: ModelKind) -> String { kind == .asr ? "Parakeet" : "Sortformer" }

    static func byteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    func modelSize(_ kind: ModelKind) -> String {
        Self.byteCount(services.assetStore?.manifest.component(kind)?.files.reduce(0) { $0 + $1.bytes } ?? 0)
    }

    var modelStatesAreSimulated: Bool {
        #if DEBUG
        return modelStatesForQA != nil
        #else
        return false
        #endif
    }

    func modelState(_ kind: ModelKind) -> SpeechModelState {
        #if DEBUG
        if let status = modelStatesForQA?[kind] { return status }
        #endif
        if removingModels.contains(kind) { return .working("Deleting…") }
        if importing.contains(kind) { return .working("Importing…") }
        if loadingModels.contains(kind) { return .working("Loading…") }
        if let progress = modelPreparation.progress, progress.kind == kind {
            return progress.stage == .downloading ? .downloading(progress) : .verifying
        }
        if let message = modelLoadErrors[kind] ?? modelPreparation.errors[kind] { return .error(message) }
        if modelPreparation.requested.contains(kind), status(of: kind) != .ready { return .queued }
        if modelVerification[kind] == .verifying { return .verifying }
        if case .failed(let error) = modelVerification[kind] { return .error(error.descriptionForModelUI) }
        switch status(of: kind) {
        case .ready: return .installed(modelSize(kind))
        case .notProvisioned: return .missing
        case .invalid(let error): return .error(error.descriptionForModelUI)
        }
    }

    /// One folder for every model: either a component folder itself or a parent that contains the
    /// component folders (as `Scripts/provision-models.sh` lays them out). Imports each component
    /// that is not ready yet, one after another.
    func importModelsFolder() {
        guard let store = services.assetStore else {
            importMessage = "The bundled model manifest is missing or invalid, so models cannot be imported."
            return
        }
        guard canRemoveModel else {
            importMessage = "Finish dictation, meeting recording and finalizing before importing a model."
            return
        }
        refreshModelStatus()
        var kinds = ModelKind.allCases.filter { (($0 == .asr) ? asrStatus : diarizerStatus) != .ready }
        if kinds.isEmpty { kinds = ModelKind.allCases }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Import"
        panel.message = "Choose the folder that contains the provisioned model folders (or one model's folder)."
        guard panel.runModal() == .OK, let folder = panel.url else { return }

        importing.formUnion(kinds)
        for kind in kinds { modelVerification[kind] = nil }
        importMessage = "Importing and verifying models…"
        Task {
            var results: [String] = []
            for kind in kinds {
                do {
                    try await AppServices.importModel(from: folder, kind: kind, store: store)
                    self.modelVerification[kind] = .verified
                    results.append("\(Self.modelName(kind).capitalized(with: nil)): imported and verified.")
                } catch let error as ModelError {
                    results.append("\(Self.modelName(kind).capitalized(with: nil)): \(Self.describe(error)).")
                } catch {
                    results.append("\(Self.modelName(kind).capitalized(with: nil)): import failed.")
                }
                self.importing.remove(kind)
            }
            self.importMessage = results.joined(separator: "\n")
            self.refreshModelStatus()
            for kind in kinds where self.modelVerification[kind] == .verified {
                self.modelPreparation.clearError(kind)
                try? await self.loadInstalledModel(kind, reloading: true)
            }
        }
    }

    static func modelName(_ kind: ModelKind) -> String {
        switch kind {
        case .asr: return "speech model (Parakeet)"
        case .diarizer: return "speaker model (Sortformer)"
        }
    }

    nonisolated static func describe(_ error: ModelError) -> String {
        switch error {
        case .notProvisioned: return "model not provisioned"
        case .missingFile(_, let path): return "missing file \(path)"
        case .sizeMismatch(_, let path, _, _): return "wrong size for \(path)"
        case .hashMismatch(_, let path): return "checksum mismatch for \(path)"
        case .unexpectedFile(_, let path): return "unexpected file \(path)"
        case .unsafePath(_, let path): return "unsafe path \(path)"
        case .manifestInvalid: return "manifest invalid"
        case .loadFailed: return "model failed to load"
        case .contractViolation: return "model contract mismatch"
        case .unavailable: return "model unavailable"
        }
    }

    static func statusText(_ status: ModelAssetStatus) -> String {
        switch status {
        case .ready: return "Ready"
        case .notProvisioned: return "Not provisioned"
        case .invalid(let error): return "Invalid: \(describe(error))"
        }
    }

    // MARK: - Settings, dictionary, history

    func loadSettings() async {
        settings = await services.settingsStore.loadSettings()
        services.updateDictationSettings(settings)
        lastSubmittedSettings = settings
        dictionary = await services.settingsStore.loadDictionary()
        settingsLoaded = true
        applyOverlayPrivacy()
        hud?.setPlacement(settings.dictationHUDPosition, state: dictationState)
        if shortcutsPaused && !settings.desktopLabs[.pause] { shortcutsPaused = false }
        updateCallMonitoring()
        updateCalendarReminderMonitoring()
        reconcileInputShortcuts()
        await services.applySettings(settings)
        await refreshCleanupAvailability()
        await reloadHistory()
    }

    private func makeSettingsDebouncer() -> SettingsDebounce<AppSettings> {
        SettingsDebounce { [weak self] snapshot in
            guard let self else { return }
            do {
                try await self.services.settingsStore.saveSettings(snapshot)
                self.settingsError = nil
            } catch {
                LVLog.storage.error("settings save failed")
                self.settingsError = "BellaVox could not apply this change."
            }
            await self.refreshCleanupAvailability()
        }
    }

    private func makeDictionaryDebouncer() -> SettingsDebounce<[DictionaryEntry]> {
        SettingsDebounce(delay: .milliseconds(600)) { [store = services.settingsStore] entries in
            do { try await store.saveDictionary(entries) }
            catch { LVLog.storage.error("dictionary save failed") }
        }
    }

    func persistSettings() {
        guard settingsLoaded, settings != lastSubmittedSettings else { return }
        lastSubmittedSettings = settings
        services.updateDictationSettings(settings)
        applyOverlayPrivacy()
        hud?.setPlacement(settings.dictationHUDPosition, state: dictationState)
        if shortcutsPaused && !settings.desktopLabs[.pause] { shortcutsPaused = false }
        updateCallMonitoring()
        updateCalendarReminderMonitoring()
        reconcileInputShortcuts()
        settingsSave.submit(settings)
        // Push overlay and hotkey configuration immediately; only disk writes are debounced.
        let snapshot = settings
        Task {
            guard snapshot == self.settings else { return }
            await self.services.applySettings(snapshot)
        }
    }

    func persistDictionary() {
        guard settingsLoaded else { return }
        dictionarySave.submit(dictionary)
    }

    var hasPendingSettingsWrites: Bool { settingsSave.hasPendingWork || dictionarySave.hasPendingWork }

    func flushSettingsWrites() async {
        await settingsSave.flush()
        await dictionarySave.flush()
    }

    // MARK: - Vocabulary CSV

    func exportVocabularyCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "BellaVox Vocabulary.csv"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let entries = dictionary.filter { !$0.replacement.trimmingCharacters(in: .whitespaces).isEmpty }
        do {
            try Data(VocabularyCSV.export(entries).utf8).write(to: url, options: .atomic)
            vocabularyMessage = "Exported \(entries.count) word(s)."
        } catch {
            vocabularyMessage = "The vocabulary could not be exported."
        }
    }

    func importVocabularyCSV() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .plainText]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Import"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            vocabularyMessage = "The file is not UTF-8 text."
            return
        }
        do {
            let result = try VocabularyCSV.parseEntries(text)
            let merged = VocabularyCSV.merge(dictionary, with: result.entries)
            let added = merged.count - dictionary.count
            dictionary = merged
            persistDictionary()
            var message = "Added \(added) of \(result.entries.count) word(s)."
            if !result.skippedRows.isEmpty {
                message += " Skipped \(result.skippedRows.count) row(s) without a \u{201C}Spell as\u{201D} value."
            }
            vocabularyMessage = message
        } catch VocabularyCSV.ImportError.unterminatedQuote(let record) {
            vocabularyMessage = "Import failed: unterminated quote in record \(record)."
        } catch {
            vocabularyMessage = "Import failed."
        }
    }

    // MARK: - Setup assistant

    /// Persists the defaults chosen in the setup assistant, marks it finished and closes it.
    func completeOnboarding() {
        settings.onboardingCompleted = true
        persistSettings()
        windows.close(id: Self.onboardingWindowID)
    }

    func refreshCleanupAvailability() async {
        cleanupAvailability = await services.cleaner.availability()
    }

    private var historyReloadGeneration = 0

    func reloadHistory() async {
        historyReloadGeneration += 1
        let generation = historyReloadGeneration
        let entries = (try? await services.historyStore.recent(limit: 1_000)) ?? []
        guard generation == historyReloadGeneration else { return }
        history = entries
        historyIndex = Self.historyIndex(entries)
    }

    /// Dictation documents: delivered text plus raw text (when different) and the target app's
    /// name, so a search can find any of them.
    static func historyIndex(_ entries: [DictationEntry]) -> TranscriptSearchIndex {
        TranscriptSearchIndex(documents: entries.map { entry in
            var parts = [entry.finalText]
            if entry.rawText != entry.finalText { parts.append(entry.rawText) }
            if let app = AppDisplay.name(for: entry.targetBundleID) { parts.append(app) }
            return SearchDocument(kind: .dictation, entryID: entry.id, date: entry.createdAt, text: parts.joined(separator: "\n"))
        })
    }

    /// History matching `query`: BM25-ranked stemmed/fuzzy hits first, then plain substring
    /// matches the ranker missed (e.g. a word still being typed), newest first.
    func searchHistory(_ query: String) -> [DictationEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return history }
        let byID = Dictionary(history.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<UUID> = []
        var result: [DictationEntry] = []
        for hit in historyIndex.search(SearchQuery(trimmed, limit: SearchQuery.maxLimit, kinds: [.dictation])) {
            guard let id = hit.document.entryID, let entry = byID[id], seen.insert(id).inserted else { continue }
            result.append(entry)
        }
        for entry in history where !seen.contains(entry.id) {
            if entry.finalText.localizedCaseInsensitiveContains(trimmed)
                || entry.rawText.localizedCaseInsensitiveContains(trimmed)
                || (AppDisplay.name(for: entry.targetBundleID)?.localizedCaseInsensitiveContains(trimmed) ?? false) {
                result.append(entry)
            }
        }
        return result
    }

    func deleteHistoryEntry(_ id: UUID) async {
        try? await services.historyStore.delete(id)
        await reloadHistory()
    }

    func deleteHistoryEntries(_ ids: Set<UUID>) async {
        for id in ids { try? await services.historyStore.delete(id) }
        await reloadHistory()
    }

    func setDemoMode(_ enabled: Bool) {
        demoMode = enabled
        applyOverlayPrivacy()
    }

    /// Applies the effective sharing preference to existing overlay windows.
    func applyOverlayPrivacy() {
        let hidden = hideOverlaysFromCapture
        hud?.applyPrivacy(hidden)
        capsule?.applyPrivacy(hidden)
        pasteLastPicker?.applyPrivacy(hidden)
    }

    func deleteAllHistory() async {
        do {
            try await services.coordinator.clearHistory()
            hasLastResult = await services.coordinator.hasRecoverableResult()
        } catch {
            settingsError = "BellaVox could not clear history."
        }
        await reloadHistory()
    }

    func setDictationRetention(_ days: Int) {
        guard days != settings.historyRetentionDays else { return }
        settings.historyRetentionDays = days
        persistSettings()
        Task {
            guard days == settings.historyRetentionDays else { return }
            await pruneDictationHistory()
        }
    }

    private func pruneDictationHistory(now: Date = Date()) async {
        do {
            try await services.retention.applyDictationRetention(days: settings.historyRetentionDays, now: now)
        } catch {
            settingsError = "BellaVox could not apply this change."
        }
        await reloadHistory()
    }

    func runRetention() async {
        let now = Date()
        await pruneDictationHistory(now: now)
        if settings.meetingRetentionDays > 0 {
            try? await services.meetingStore.purge(olderThan: now.addingTimeInterval(-Double(settings.meetingRetentionDays) * 86_400))
        }
        await runAudioRetention(now: now)
    }

    /// Separate, shorter retention for raw meeting audio: tracks of finalized meetings older than
    /// `meetingAudioRetentionDays` are removed; transcripts, edits and notes stay. 0 = disabled
    /// (audio lives as long as its meeting).
    private func runAudioRetention(now: Date = Date()) async {
        let days = settings.meetingAudioRetentionDays
        guard days > 0 else { return }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        do {
            try await services.meetingStore.purgeAudioTracks(olderThan: cutoff)
        } catch {
            LVLog.storage.error("meeting audio retention failed")
        }
        meetingsRevision += 1
        meetingSearchIndex = nil
    }

    /// Applies a new audio retention window. Settings asks for confirmation before calling this
    /// with a shorter window; expired audio is removed right away.
    func updateAudioRetentionDays(_ days: Int) {
        let clamped = min(max(0, days), 3_650)
        guard settings.meetingAudioRetentionDays != clamped else { return }
        settings.meetingAudioRetentionDays = clamped
        persistSettings()
        guard clamped > 0 else { return }
        Task { await self.runAudioRetention() }
    }

    /// Picks the folder that opt-in Markdown auto-export writes to (explicit user action).
    func chooseAutoExportFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder where BellaVox saves a Markdown copy of each finalized meeting."
        let fileManager = FileManager.default
        if let current = settings.autoExportFolderPath, !current.isEmpty, fileManager.fileExists(atPath: current) {
            panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true)
        } else {
            panel.directoryURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.autoExportFolderPath = url.path
        persistSettings()
    }

    // MARK: - Meetings

    func toggleMeeting() async {
        if isMeetingRecording {
            await stopMeeting(finalizeAfter: true)
        } else {
            await startMeeting()
        }
    }

    /// Starts a recording. `calendar` comes from a call offer; without one, an in-progress
    /// calendar event (when calendar access is granted) names the meeting and lists attendees.
    /// Returns whether the recording started.
    @discardableResult
    func startMeeting(title: String? = nil, calendar: MeetingCalendarContext? = nil) async -> Bool {
        // Ignore overlapping Start clicks (e.g. while the permission dialog is up).
        guard !meetingLifecycleBusy else { return false }
        startingMeeting = true
        defer { startingMeeting = false }
        let filterRevision = calendarFilterRevision
        if microphonePermission != .granted {
            microphonePermission = await services.permissions.requestMicrophone()
            guard microphonePermission == .granted else {
                lastMeetingMessage = "Microphone access is required to record a meeting."
                openOnboarding()
                return false
            }
        }
        let sources = await services.configureMeetingAudio(settings.meetingSystemAudio)
        var calendar = filterRevision == calendarFilterRevision ? calendar : nil
        if calendar == nil, services.calendarMonitor.access() == .granted {
            calendar = await services.calendarMonitor.context(for: nil, now: Date())
        }
        let resolvedTitle: String
        if let eventTitle = calendar?.title, !eventTitle.isEmpty {
            resolvedTitle = eventTitle
        } else {
            resolvedTitle = (title ?? "Meeting") + " " + Date().formatted(date: .abbreviated, time: .shortened)
        }
        do {
            systemAudioSilenceSeen = false
            let id = try await services.meetingSession.start(title: resolvedTitle, sources: sources, calendar: calendar)
            lastMeetingMessage = nil
            meetingsRevision += 1
            if settings.liveRollingTranscription {
                await startRollingTranscription(id)
            }
            return true
        } catch {
            lastMeetingMessage = "The meeting could not start (\(String(describing: type(of: error))))."
            return false
        }
    }

    /// Stops the recording. `expecting` names the recording when the caller reacts to the
    /// session stopping itself (every source failed): if that stop already finished, its summary
    /// is taken from the session instead of reporting a failure.
    func stopMeeting(finalizeAfter: Bool, expecting expected: MeetingID? = nil) async {
        // One stop per recording: a manual Stop, quitting and a total source loss can race; the
        // first owns the drain and the single finalize, the rest wait for that drain here.
        // A stop aimed at a specific recording never falls through to whatever is active now.
        let target = expected ?? activeMeetingID ?? stopGate.inFlight
        if let expected, let active = activeMeetingID, active != expected { return }
        if let target, !stopGate.begin(target) {
            // Another path owns this stop: wait for its drain (not its finalize) to finish.
            if stopGate.inFlight == target {
                await withCheckedContinuation { stopWaiters.append($0) }
            }
            return
        }
        defer {
            if deferredMeetingIdle {
                deferredMeetingIdle = false
                meetingStateChanged(.idle)
            }
            let waiters = stopWaiters
            stopWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        let duration = meetingElapsed
        // Only a call that actually ended says "Call ended"; a manual stop says "Meeting saved".
        // Captured before `stop()`, whose `.idle` state resets the flag.
        let callEnded = callEndedWhileRecording
        let silenceSeen = systemAudioSilenceSeen
        let summary: MeetingRecordingSummary
        do {
            if let target {
                summary = try await services.meetingSession.stop(expecting: target)
            } else {
                summary = try await services.meetingSession.stop()
            }
        } catch MeetingSessionError.notRecording {
            // The session may have stopped itself (every source failed) just before this stop.
            guard let expectedID = expected ?? target, let last = await services.meetingSession.lastStopSummary, last.header.id == expectedID else {
                abandonStop(target)
                lastMeetingMessage = "The meeting could not be stopped cleanly."
                return
            }
            summary = last
        } catch {
            // The header write can fail after the session has already closed its track writers.
            if let target, let stopped = await services.meetingSession.lastStopSummary, stopped.header.id == target,
               rollingMeetingID == target {
                await stopRollingTranscription()
            }
            abandonStop(target)
            lastMeetingMessage = "The meeting could not be stopped cleanly."
            return
        }
        if rollingMeetingID == summary.header.id { await stopRollingTranscription() }
        stopGate.end(summary.header.id)
        if deferredMeetingIdle {
            deferredMeetingIdle = false
            meetingStateChanged(.idle)
        }
        let warning = Self.captureWarning(summary, systemAudioSilenceSeen: silenceSeen)
        lastMeetingMessage = warning
        meetingChanged(summary.header.id)
        // A meeting that lost every source before producing audio has nothing to transcribe.
        if finalizeAfter, !summary.header.sources.isEmpty {
            menuTranscribingMeeting = summary.header.id
            finalize(summary.header.id)
        }
        capsule?.showFinished(summary.header.id, title: summary.header.title, duration: duration, callEnded: callEnded, warning: warning)
    }

    /// A stop that failed before taking effect: allow another attempt.
    private func abandonStop(_ target: MeetingID?) {
        guard let target else { return }
        stopGate.abandon(target)
    }

    /// Shown when every audio source failed and the session stopped itself.
    static let noAudioSourcesMessage = "Recording stopped — no audio sources available."

    /// Partial or total source loss at stop, from every recorded issue (not only "system audio
    /// missing from the header"), plus a system track that went digitally silent.
    static func captureWarning(_ summary: MeetingRecordingSummary, systemAudioSilenceSeen: Bool) -> String? {
        var parts: [String] = []
        if summary.stoppedForSourceLoss { parts.append(noAudioSourcesMessage) }
        let losses = summary.sourceLosses
        for loss in losses {
            switch loss {
            case .partial(let source):
                parts.append("\(source == .microphone ? "Microphone" : "System audio") stopped partway through; the recording keeps what was captured before that.")
            case .notRecorded(.systemAudio):
                parts.append("System audio was not available, so this meeting recorded the microphone only.")
            case .notRecorded(.microphone):
                parts.append("The microphone was not recorded.")
            }
        }
        let systemLost = losses.contains { $0 == .partial(.systemAudio) || $0 == .notRecorded(.systemAudio) }
        if systemAudioSilenceSeen, !systemLost, summary.header.sources.contains(.systemAudio) {
            parts.append("No system audio reached BellaVox for part of this meeting. If the other side is missing, check Screen & System Audio Recording in System Settings.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Per-source health for the capsule: a source that failed (from the live state's issues),
    /// one that has only delivered digital silence for a while, or fine.
    func sourceHealth(_ source: CaptureSourceID) -> SourceHealth? {
        guard case .recording(_, let active, let issues) = meetingState else { return nil }
        let requested = active.contains(source) || issues.contains { $0.source == source }
        guard requested else { return nil }
        if !active.contains(source) || issues.contains(where: { $0.source == source }) { return .failed }
        if source == .microphone && meetingMicMuted { return .muted }
        if silentMeetingSources[source] != nil { return .silent }
        return .ok
    }

    /// Amber warning for the capsule: a source failed or system audio is digitally silent. It
    /// only claims "microphone only" while the microphone really is still recording.
    var captureHealthWarning: String? {
        guard case .recording(_, let active, _) = meetingState else { return nil }
        if active.isEmpty { return Self.noAudioSourcesMessage }
        switch sourceHealth(.systemAudio) {
        case .failed:
            return active.contains(.microphone) ? "System audio stopped. Recording the microphone only." : "System audio stopped."
        case .silent:
            return "No system audio is reaching BellaVox."
        default:
            break
        }
        if sourceHealth(.microphone) == .failed, active.contains(.systemAudio) {
            return "The microphone stopped. Recording system audio only."
        }
        return nil
    }

    private func meetingStateChanged(_ state: MeetingSessionState) {
        if state == .idle, let following = rollingMeetingID, stopGate.inFlight == following {
            deferredMeetingIdle = true
            return
        }
        let wasIdle = meetingState == .idle
        meetingState = state
        switch state {
        case .recording(let id, let active, _):
            if wasIdle || meetingStartedAt == nil {
                meetingStartedAt = Date()
                meetingElapsed = 0
            }
            // A visible calendar reminder is answered by any recording start.
            activeReminder = nil
            capsule?.showRecording()
            startMeetingClock()
            if active.isEmpty, sourceLossHandled != id {
                // Every source failed: the session is stopping itself. Surface it and show the
                // finished card (with whatever audio was captured before) like a manual stop.
                sourceLossHandled = id
                lastMeetingMessage = Self.noAudioSourcesMessage
                Task { await self.stopMeeting(finalizeAfter: true, expecting: id) }
            }
        case .stopping:
            break
        case .idle:
            stopMeetingClock()
            silentMeetingSources = [:]
            meetingStartedAt = nil
            meetingMicMuted = false
            callEndedWhileRecording = false
            meetingFromCallOffer = false
            recordingCallAppID = nil
            if capsule?.state.mode == .recording { capsule?.hide() }
            // Normally already stopped by `stopMeeting`; covers any other way a session ends.
            if let following = rollingMeetingID {
                Task {
                    guard self.rollingMeetingID == following, self.activeMeetingID != following,
                          self.stopGate.inFlight != following else { return }
                    await self.stopMeeting(finalizeAfter: true, expecting: following)
                }
            }
        }
        updateCallMonitoring()
    }

    // MARK: - Live rolling transcription

    /// The meeting being recorded or stopped, if any.
    var activeMeetingID: MeetingID? {
        switch meetingState {
        case .recording(let id, _, _), .stopping(let id): return id
        case .idle: return nil
        }
    }

    /// True while `id` is the meeting being recorded (or stopped) in this app.
    func isRecordingMeeting(_ id: MeetingID) -> Bool {
        activeMeetingID == id
    }

    /// Starts following the new recording with a `RollingTranscriber`. Failures stay inside the
    /// transcriber (content-free status on the draft); capture is never affected.
    private func startRollingTranscription(_ id: MeetingID) async {
        await stopRollingTranscription()
        guard let header = try? await services.meetingStore.loadDocument(id).header else {
            LVLog.meetings.error("live transcription not started: meeting header unreadable")
            return
        }
        // The recording may have stopped while the header was read.
        guard await services.meetingSession.currentMeeting == id else { return }
        let transcriber = services.makeRollingTranscriber(calendar: header.calendar) { [weak self] update in
            Task { @MainActor in self?.handleRollingUpdate(update) }
        }
        rollingTranscriber = transcriber
        rollingMeetingID = id
        liveRollingRevision = -1
        liveChapterRevision = -1
        liveRollingUpdate = nil
        liveIntelligenceHeader = nil
        liveRollingCoveredSeconds = 0
        liveRollingSegmentCount = 0
        liveRollingError = nil
        await transcriber.start(meetingID: id, origin: header.origin, sources: header.sources)
    }

    /// Drains the draft after capture closes the tracks and clears the recording-only status.
    private func stopRollingTranscription() async {
        guard let transcriber = rollingTranscriber, let id = rollingMeetingID else { return }
        if let tail = await transcriber.stop(), rollingMeetingID == id {
            handleRollingUpdate(RollingTranscriber.Update(meetingID: id, transcript: tail))
        }
        guard rollingMeetingID == id else { return }
        rollingTranscriber = nil
        rollingMeetingID = nil
        liveRollingRevision = -1
        liveRollingCoveredSeconds = 0
        liveRollingSegmentCount = 0
        liveRollingError = nil
    }

    private func handleRollingUpdate(_ update: RollingTranscriber.Update) {
        let id = update.meetingID
        guard id == rollingMeetingID, rollingTranscriber != nil else { return }
        // Publish and intelligence callbacks arrive separately. Move the draft forward only.
        if update.transcript.revision > liveRollingRevision {
            liveRollingRevision = update.transcript.revision
            liveRollingCoveredSeconds = update.transcript.coveredSeconds
            liveRollingSegmentCount = update.transcript.segments.count
            liveRollingError = update.transcript.errorMessage
            if !update.transcript.segments.isEmpty { draftTranscripts.insert(id) }
            liveRollingUpdate = update
            meetingSearchIndex = nil
        }
        if update.provisionalNotes != nil || update.chapters != nil {
            let session = services.meetingSession
            Task {
                guard await session.currentMeeting == id, self.rollingMeetingID == id else { return }
                let chapters: [MeetingChapter]?
                if let newer = update.chapters, update.transcript.revision >= self.liveChapterRevision {
                    self.liveChapterRevision = update.transcript.revision
                    chapters = newer
                } else {
                    chapters = nil
                }
                let notes = update.provisionalNotes
                guard notes != nil || chapters != nil else { return }
                do {
                    let header = try await session.updateIntelligence(notes: notes, chapters: chapters)
                    guard self.rollingMeetingID == id else { return }
                    self.liveIntelligenceHeader = header
                    self.meetingsRevision += 1
                    self.meetingSearchIndex = nil
                } catch {
                    LVLog.meetings.info("live meeting intelligence not saved")
                }
            }
        }
    }

    func toggleMeetingMute() async {
        meetingMicMuted = await services.meetingSession.setMicrophoneMuted(!meetingMicMuted)
    }

    // MARK: - Call detection

    /// Polls only while offers are wanted or a call-started recording needs its end detected.
    /// Stopping resets the detector (accumulation, active calls and snoozes).
    private func updateCallMonitoring() {
        if let offer = pendingCallOffer, !settings.allowsCallOffer(offer.detection) {
            pendingCallOffer = nil
            capsule?.withdrawOffer()
        }
        let wanted = settings.offerToRecordCalls || meetingFromCallOffer
        guard wanted != callMonitorRunning else { return }
        callMonitorRunning = wanted
        let monitor = services.callMonitor
        if wanted {
            Task { await monitor.start() }
        } else {
            pendingCallOffer = nil
            capsule?.withdrawOffer()
            Task { await monitor.stop() }
        }
    }

    private func handleCallEvent(_ event: CallDetectorEvent) async {
        switch event {
        case .callDetected(let detection):
            // An offer that timed out on its own no longer blocks a new one.
            if pendingCallOffer != nil, !isOfferVisible { pendingCallOffer = nil }
            guard !meetingLifecycleBusy, settings.allowsCallOffer(detection), pendingCallOffer == nil else { return }
            let now = Date()
            let filterRevision = calendarFilterRevision
            calendarAccess = services.calendarMonitor.access()
            let match = calendarAccess == .granted ? await services.calendarMonitor.context(for: detection, now: now) : nil
            let calendar = filterRevision == calendarFilterRevision ? match : nil
            calendarSuppression.prune(now: now)
            // A dismissed calendar event suppresses offers from any app until it ends.
            guard !calendarSuppression.isSuppressed(calendar, now: now) else { return }
            // State may have changed during the calendar lookup.
            guard !meetingLifecycleBusy, settings.allowsCallOffer(detection), pendingCallOffer == nil else { return }
            pendingCallOffer = (detection, calendar)
            // A call offer replaces a visible calendar reminder.
            activeReminder = nil
            let event = calendar.map {
                let line = Self.eventLine($0)
                return detection.kind == .genericBrowser ? "Calendar: \(line)" : line
            }
            capsule?.showOffer(app: Self.callAppName(detection), event: event)
        case .callEnded(let detection, _):
            if pendingCallOffer?.detection.appID == detection.appID {
                pendingCallOffer = nil
                capsule?.withdrawOffer()
            }
            if meetingFromCallOffer, isMeetingRecording, recordingCallAppID == detection.appID {
                callEndedWhileRecording = true
                capsule?.expandRecording()
            }
        }
    }

    private var isOfferVisible: Bool {
        if case .offer = capsule?.state.mode { return true }
        return false
    }

    static func callAppName(_ detection: CallDetection) -> String {
        if let provider = detection.provider { return provider.displayName }
        if detection.appID == "com.google.chrome" { return "Google Chrome" }
        return AppDisplay.name(for: detection.appID) ?? "An app"
    }

    /// "Weekly sync · 4 attendees" for the offer capsule.
    static func eventLine(_ context: MeetingCalendarContext) -> String {
        let title = context.title.isEmpty ? "Calendar event" : context.title
        let count = context.attendees.count
        return count > 0 ? "\(title) · \(count) attendee\(count == 1 ? "" : "s")" : title
    }

    func startMeetingFromOffer() async {
        guard let offer = pendingCallOffer else { capsule?.hide(); return }
        pendingCallOffer = nil
        meetingFromCallOffer = true
        recordingCallAppID = offer.detection.appID
        updateCallMonitoring()
        let started = await startMeeting(title: "\(Self.callAppName(offer.detection)) call", calendar: offer.calendar)
        if !started {
            meetingFromCallOffer = false
            recordingCallAppID = nil
            updateCallMonitoring()
            capsule?.hide()
        }
    }

    /// Dismiss = snooze this app (until it has been off the mic for 60 s) and, when the call
    /// matched a calendar event, suppress offers for that event.
    func dismissCallOffer() {
        if let offer = pendingCallOffer {
            let monitor = services.callMonitor
            let appID = offer.detection.appID
            Task { await monitor.snooze(appID: appID) }
            if let calendar = offer.calendar { calendarSuppression.dismiss(calendar) }
        }
        pendingCallOffer = nil
        capsule?.hide()
    }

    // MARK: - Calendar reminders

    /// Polls every 30 s only while reminders are on *and* Calendar access was already granted
    /// (from Setup or Settings). Never asks for Calendar access and never records on its own.
    private func updateCalendarReminderMonitoring() {
        let filters = CalendarMeetingMonitor.Filters(
            excludedCalendarIDs: settings.excludedCalendarIDs,
            hideFreeEvents: settings.hideFreeCalendarEvents,
            hideUnansweredInvites: settings.hideUnansweredCalendarInvites
        )
        let filtersChanged = filters != calendarFilters
        if filtersChanged {
            calendarFilters = filters
            calendarFilterRevision += 1
            services.calendarMonitor.updateFilters(filters)
            if let offer = pendingCallOffer, offer.calendar != nil {
                pendingCallOffer = (offer.detection, nil)
                if isOfferVisible { capsule?.showOffer(app: Self.callAppName(offer.detection), event: nil) }
            }
        }
        if filtersChanged || reminderLead != settings.calendarReminderLead {
            reminderLead = settings.calendarReminderLead
            reminderPoll?.cancel()
            reminderPoll = nil
            if case .reminder = capsule?.state.mode {
                if let activeReminder { reminderSchedule.reconsider(activeReminder) }
                capsule?.hide()
            }
            activeReminder = nil
        }
        let wanted = settingsLoaded && settings.showCalendarReminders && calendarAccess == .granted
        if wanted {
            guard reminderPoll == nil else { return }
            reminderPoll = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    await self.checkCalendarReminders()
                    try? await Task.sleep(for: .seconds(30))
                }
            }
        } else {
            reminderPoll?.cancel()
            reminderPoll = nil
            if case .reminder = capsule?.state.mode { capsule?.hide() }
            activeReminder = nil
        }
    }

    /// Stable key per event occurrence (recurring events share an identifier).
    static func reminderKey(_ context: MeetingCalendarContext) -> String {
        "\(context.eventIdentifier)@\(Int(context.start.timeIntervalSince1970))"
    }

    /// True while nothing else owns the capsule and no meeting is starting, recording or stopping.
    private var canShowReminder: Bool {
        !meetingLifecycleBusy && pendingCallOffer == nil && (capsule?.state.mode ?? .hidden) == .hidden
    }

    private func checkCalendarReminders() async {
        guard settings.showCalendarReminders, calendarAccess == .granted, canShowReminder else { return }
        // Read-only status check; never a permission request.
        guard services.calendarMonitor.access() == .granted else { return }
        let now = Date()
        calendarSuppression.prune(now: now)
        let lead = settings.calendarReminderLead
        let upcoming = await services.calendarMonitor.upcomingMeetings(now: now, horizon: lead.seconds + 1)
        // State may have changed during the calendar read.
        guard !Task.isCancelled, settings.showCalendarReminders, settings.calendarReminderLead == lead,
              calendarAccess == .granted, services.calendarMonitor.access() == .granted, canShowReminder else { return }
        let checkedAt = Date()
        reminderSchedule.prune(now: checkedAt)
        let candidate = upcoming.first { event in
            CalendarMeetingMonitor.isReminderCandidate(event, now: checkedAt, lead: lead)
                && !calendarSuppression.isSuppressed(event, now: now)
                && reminderSchedule.ready(event, now: checkedAt)
        }
        guard let candidate else { return }
        // One reminder per occurrence, even if it times out unanswered.
        reminderSchedule.markShown(candidate)
        activeReminder = candidate
        capsule?.showReminder(candidate)
    }

    /// "Join & Record" (opens the meeting link first) or "Record". Explicit user action only.
    func startMeetingFromReminder(joinFirst: Bool) async {
        var reminder = activeReminder
        if reminder == nil, case .reminder(let shown) = capsule?.state.mode { reminder = shown }
        guard let reminder else { capsule?.hide(); return }
        activeReminder = nil
        reminderSchedule.markShown(reminder)
        if joinFirst, let url = reminder.joinURL, Self.isOpenableJoinURL(url) {
            NSWorkspace.shared.open(url)
        }
        let started = await startMeeting(calendar: reminder)
        if !started, case .reminder = capsule?.state.mode { capsule?.hide() }
    }

    func joinCalendarMeeting(_ meeting: MeetingCalendarContext) {
        guard let url = meeting.joinURL, Self.isOpenableJoinURL(url) else { return }
        reminderSchedule.markShown(meeting)
        if activeReminder.map(Self.reminderKey) == Self.reminderKey(meeting) { dismissCalendarReminder() }
        NSWorkspace.shared.open(url)
    }

    func snoozeCalendarReminder() {
        guard case .reminder(let event) = capsule?.state.mode, event == activeReminder else { return }
        reminderSchedule.snooze(event, now: Date())
        activeReminder = nil
        capsule?.hide()
    }

    func dismissCalendarReminder() {
        if let reminder = activeReminder { reminderSchedule.markShown(reminder) }
        activeReminder = nil
        if case .reminder = capsule?.state.mode { capsule?.hide() }
    }

    /// Call links only (the schemes `CallLinkParser` recognizes), never local files or scripts.
    static func isOpenableJoinURL(_ url: URL) -> Bool {
        ["https", "http", "zoommtg", "zoomus", "msteams", "facetime"].contains(url.scheme?.lowercased() ?? "")
    }

    // MARK: - Launch recovery

    /// Finish unpublished recordings after a crash or quit, one at a time when ASR is ready.
    func recoverInterruptedMeetings() async {
        guard !recoveryStarted else { return }
        refreshModelStatus()
        guard asrStatus == .ready else { return }
        recoveryStarted = true
        let store = services.meetingStore
        let recovery = services.meetingRecovery
        let recoverable = await recovery.recoverableMeetings(in: store, excluding: activeMeetingID)
        guard !recoverable.isEmpty else { return }
        LVLog.meetings.info("recovery: interrupted meetings=\(recoverable.count, privacy: .public)")
        for header in recoverable {
            guard !isRecordingMeeting(header.id), finalizeTasks[header.id] == nil else { continue }
            refreshModelStatus()
            guard asrStatus == .ready else { break }
            finalize(header.id, recovering: header)
            await finalizeTasks[header.id]?.value
        }
    }

    // MARK: - Meeting transcript actions

    func refreshTranscriptReadiness(_ id: MeetingID) async {
        guard let document = try? await loadDocument(id) else { return }
        if document.hasLiveTranscript { draftTranscripts.insert(id) }
        guard finalizeStates[id]?.running != true else { return }
        if document.hasTranscript {
            readyTranscripts.insert(id)
            draftTranscripts.remove(id)
        }
    }

    /// Plain transcript: the finalized, edited transcript, or the settled live draft while the
    /// meeting records or finalizes.
    func copyMeetingTranscript(_ id: MeetingID) async -> Bool {
        guard let document = try? await loadDocument(id), document.hasAnyTranscript else { return false }
        await copy(text: TranscriptExporter.plainText(document))
        return true
    }

    /// Short pointer prompt (meeting id, MCP calls with a cursor, exact `lvtool` path, security
    /// line) instead of the transcript itself. Valid while recording, finalizing and after.
    func copyMeetingAgentPrompt(_ id: MeetingID) async -> Bool {
        guard let document = try? await loadDocument(id) else { return false }
        let inProgress = isRecordingMeeting(id) || document.isRecordingActive
        // Coverage only while live: it sets the "transcribed through" status and the `--from`
        // catch-up example, which would point past the end of a finished meeting.
        let prompt = TranscriptExporter.pointerAgentPrompt(
            header: document.header,
            lvtoolPath: services.lvtoolPath,
            inProgress: inProgress,
            coveredSeconds: inProgress ? document.coveredSeconds : nil
        )
        await copy(text: prompt)
        return true
    }

    /// The whole transcript inline in a summarize / decisions / action-items prompt.
    func copyMeetingFullTranscriptPrompt(_ id: MeetingID) async -> Bool {
        guard let document = try? await loadDocument(id), document.hasAnyTranscript else { return false }
        await copy(text: TranscriptExporter.agentPrompt(document))
        return true
    }

    /// One chapter's transcript as Markdown.
    func copyMeetingSection(_ id: MeetingID, chapter: MeetingChapter) async -> Bool {
        guard let document = try? await loadDocument(id), document.hasAnyTranscript else { return false }
        await copy(text: TranscriptExporter.sectionMarkdown(document, chapter: chapter))
        return true
    }

    // MARK: - Automatic Markdown export (opt-in)

    /// Writes (or updates) the meeting's Markdown file in the user's chosen folder when automatic
    /// export is on. Finalized transcripts only (never a live draft). Runs serialized per meeting,
    /// debounced by `delay`, with the file write off the main actor; failures are logged without
    /// content and never block the UI. Exported files live outside BellaVox's retention.
    func autoExportMeetingIfEnabled(_ id: MeetingID, delay: Duration = .milliseconds(500)) {
        guard settings.autoExportMarkdown,
              let path = settings.autoExportFolderPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return }
        let previous = autoExportTasks[id]
        previous?.cancel()
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        autoExportTasks[id] = Task {
            // A write already running finishes first, so two never race on the same file.
            await previous?.value
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            // Settings may have changed during the debounce.
            guard self.settings.autoExportMarkdown, self.settings.autoExportFolderPath == path else { return }
            guard let document = try? await self.loadDocument(id), document.hasTranscript else { return }
            let written = await Task.detached(priority: .utility) { () -> Bool in
                do {
                    try MarkdownAutoExporter.export(document, toDirectory: directory)
                    return true
                } catch {
                    return false
                }
            }.value
            if !written { LVLog.storage.error("meeting markdown auto-export failed") }
        }
    }

    func listMeetings() async -> [MeetingHeader] {
        // The list is reloaded after every change; the search index follows it.
        meetingSearchIndex = nil
        let headers = (try? await services.meetingStore.list()) ?? []
        return headers.sorted { $0.createdAt > $1.createdAt }
    }

    func editor(for id: MeetingID) -> MeetingEditor {
        if let existing = editors[id] { return existing }
        let editor = MeetingEditor(store: services.meetingStore, meeting: id)
        editors[id] = editor
        return editor
    }

    func loadDocument(_ id: MeetingID) async throws -> MeetingDocumentModel {
        try await editor(for: id).load()
    }

    func applyEdit(_ operation: MeetingEditOperation, to id: MeetingID) async throws -> MeetingDocumentModel {
        let updated = try await editor(for: id).perform(operation)
        meetingSearchIndex = nil
        if operation.affectsTranscriptText {
            // Deleted or corrected text must not survive in generated notes or chapters.
            await invalidateMeetingIntelligence(id, shown: updated.header)
        }
        // Debounced: a burst of edits rewrites the exported file once.
        autoExportMeetingIfEnabled(id, delay: .seconds(2))
        return updated
    }

    /// After a transcript text change: stop any notes/chapters run (including a first-time run
    /// after finalize, when the header has no notes yet), durably clear the stored notes and
    /// chapters right away (quitting during the debounce must not leave deleted text in
    /// `meeting.json` for search and MCP), then regenerate what existed after a short debounce.
    private func invalidateMeetingIntelligence(_ id: MeetingID, shown: MeetingHeader) async {
        intelligenceGeneration[id, default: 0] += 1
        notesTasks[id]?.cancel()
        notesTasks[id] = nil
        let generation = intelligenceGeneration[id, default: 0]
        var targets = pendingIntelligence[id] ?? IntelligenceTargets()
        targets.include(shown)
        pendingIntelligence[id] = targets
        if targets.any { intelligencePending.insert(id) }

        do {
            try await editLibraryHeader(id) { stored in
                targets.include(stored)
                stored.notes = nil
                stored.chapters = nil
            }
        } catch {
            LVLog.storage.error("meeting notes clear failed")
        }
        // A newer edit ran while this one was clearing: it schedules the regeneration.
        guard intelligenceGeneration[id, default: 0] == generation else {
            pendingIntelligence[id, default: IntelligenceTargets()].formUnion(targets)
            return
        }
        guard targets.any else {
            pendingIntelligence[id] = nil
            intelligencePending.remove(id)
            return
        }
        refreshMeetingIntelligence(id, trigger: .edited(targets), delay: .seconds(1.5))
    }

    func finalize(_ id: MeetingID, recovering candidate: MeetingHeader? = nil) {
        guard finalizeStates[id]?.running != true, stopGate.inFlight != id else { return }
        let job = JobID()
        finalizeStates[id] = FinalizeUIState(job: job, progress: nil, running: true, errorMessage: nil)
        let finalizer = services.finalizer
        let store = services.meetingStore
        finalizeTasks[id] = Task {
            do {
                let lock = try await store.acquireActiveLock(id)
                do {
                    try Task.checkCancellation()
                    if let candidate {
                        _ = try await self.services.meetingRecovery.prepareForFinalize(candidate, in: store)
                        self.meetingChanged(id)
                    }
                    _ = try await finalizer.finalize(id, job: job, progress: { progress in
                        Task { @MainActor in
                            if self.finalizeStates[id]?.job == job { self.finalizeStates[id]?.progress = progress }
                        }
                    })
                } catch {
                    if Task.isCancelled, var header = try? await store.meetingHeader(id) {
                        header.pendingFinalization = false
                        try? await store.updateHeader(header)
                    }
                    await lock?.release()
                    throw error
                }
                await lock?.release()
                self.finalizeStates[id] = nil
                self.readyTranscripts.insert(id)
                self.draftTranscripts.remove(id)
                // A new transcript: anything generated from the previous one is stale.
                self.intelligenceGeneration[id, default: 0] += 1
                self.refreshMeetingIntelligence(id, trigger: .finalized)
                self.autoExportMeetingIfEnabled(id)
            } catch is CancellationError {
                self.finalizeStates[id] = FinalizeUIState(job: job, progress: nil, running: false, errorMessage: "Cancelled. The recording and any previous transcript are unchanged.")
            } catch {
                self.finalizeStates[id] = FinalizeUIState(job: job, progress: nil, running: false, errorMessage: self.finalizeMessage(for: error))
            }
            self.finalizeTasks[id] = nil
            if self.menuTranscribingMeeting == id { self.menuTranscribingMeeting = nil }
            // The cached editor stays: its next load re-reads the new derived output and keeps
            // any edits made meanwhile (dropping it could race an in-flight edits save).
            self.meetingChanged(id)
        }
    }

    func canRestorePreviousTranscript(_ id: MeetingID, current: UUID) async -> Bool {
        guard let store = services.meetingStore as? FileMeetingStore else { return false }
        return await store.previousTranscriptRunID(id, current: current) != nil
    }

    func restorePreviousTranscript(_ id: MeetingID, current: UUID) async {
        guard canModifyMeeting(id), finalizeTasks[id] == nil,
              finalizeStates[id]?.running != true,
              let store = services.meetingStore as? FileMeetingStore else { return }
        finalizeStates[id] = FinalizeUIState(job: JobID(), progress: nil, running: true, errorMessage: nil)
        defer {
            finalizeStates[id] = nil
            meetingChanged(id)
        }
        intelligenceGeneration[id, default: 0] += 1
        let previousNotesTask = notesTasks[id]
        previousNotesTask?.cancel()
        notesTasks[id] = nil
        await previousNotesTask?.value
        do {
            guard try await store.restorePreviousTranscript(id, current: current) else { return }
            refreshMeetingIntelligence(id, trigger: .finalized)
            autoExportMeetingIfEnabled(id)
        } catch {
            lastMeetingMessage = "The previous transcript could not be restored."
        }
    }

    /// Which meeting intelligence a run produces.
    struct IntelligenceTargets: Equatable {
        var notes = false
        var chapters = false
        var any: Bool { notes || chapters }
        mutating func include(_ header: MeetingHeader) {
            if header.notes != nil { notes = true }
            if !(header.chapters ?? []).isEmpty { chapters = true }
        }
        mutating func formUnion(_ other: IntelligenceTargets) {
            notes = notes || other.notes
            chapters = chapters || other.chapters
        }
        static let all = IntelligenceTargets(notes: true, chapters: true)
    }

    /// Why meeting intelligence is being (re)generated.
    enum IntelligenceTrigger {
        /// A transcript was just published: notes and chapters from scratch.
        case finalized
        /// The user edited or deleted transcript text (stored notes/chapters were already
        /// cleared): regenerate `targets`, i.e. what the meeting had or was about to get.
        case edited(IntelligenceTargets)

        var targets: IntelligenceTargets {
            switch self {
            case .finalized: return .all
            case .edited(let targets): return targets
            }
        }
    }

    /// Final title + summary (Apple Intelligence, when enabled and available) and chapters,
    /// persisted on the header so the UI, search and MCP all see the same thing.
    ///
    /// Input is the *visible, edited* transcript (`MeetingDocumentModel.rows`): deleted segments
    /// are excluded and corrected text replaces the model's. Without a model, a calendar title is
    /// stored as fallback notes only if none exist yet (after finalize); after an edit, notes that
    /// cannot be regenerated are replaced by the fallback (or stay cleared).
    ///
    /// The run captures `intelligenceGeneration[id]` and refuses to persist once it changed
    /// (any later edit or finalize), even if it was not cancelled in time.
    private func refreshMeetingIntelligence(_ id: MeetingID, trigger: IntelligenceTrigger, delay: Duration = .zero) {
        notesTasks[id]?.cancel()
        let generator = services.notesGenerator
        let judge = services.chapterJudge
        let generation = intelligenceGeneration[id, default: 0]
        pendingIntelligence[id, default: IntelligenceTargets()].formUnion(trigger.targets)
        if case .edited = trigger { intelligencePending.insert(id) }
        notesTasks[id] = Task {
            // A replaced (cancelled or superseded) run must not clear its successor's entries.
            defer {
                if !Task.isCancelled, self.intelligenceGeneration[id, default: 0] == generation {
                    self.notesTasks[id] = nil
                    self.pendingIntelligence[id] = nil
                    self.intelligencePending.remove(id)
                }
            }
            if delay > .zero {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            // Read after the debounce: an edit that raced the clear may have widened it.
            let targets = self.pendingIntelligence[id] ?? trigger.targets
            guard let document = try? await self.loadDocument(id) else { return }
            let before = document.header
            let lines = document.visibleTranscriptLines
            let outcome: MeetingNotesOutcome? = lines.isEmpty || !targets.notes ? nil : await generator.finalNotes(from: lines, calendar: before.calendar)
            let chapters = lines.isEmpty || !targets.chapters ? [] : await MeetingChapterDetector.detectChapters(from: document.rows, judge: judge)
            guard !Task.isCancelled, self.intelligenceGeneration[id, default: 0] == generation else { return }
            do {
                let changed = try await self.editLibraryHeader(id) { header in
                    guard self.intelligenceGeneration[id, default: 0] == generation,
                          self.notesTasks[id]?.isCancelled == false else { return }
                    switch trigger {
                    case .finalized:
                        if let notes = outcome?.notes {
                            let keepExisting: Bool
                            if case .fallback = outcome, let existing = header.notes, !existing.isProvisional { keepExisting = true } else { keepExisting = false }
                            if !keepExisting { header.notes = notes }
                        }
                        if !chapters.isEmpty { header.chapters = chapters }
                    case .edited:
                        if targets.notes { header.notes = outcome?.notes }
                        if targets.chapters { header.chapters = chapters.isEmpty ? nil : chapters }
                    }
                }
                if changed { self.autoExportMeetingIfEnabled(id) }
            } catch {
                LVLog.storage.error("meeting notes save failed")
            }
        }
    }

    /// Records that a meeting's stored content changed: its editor reloads, the list refreshes,
    /// and the search index is rebuilt on the next query.
    func meetingChanged(_ id: MeetingID) {
        meetingRevisions[id, default: 0] += 1
        meetingsRevision += 1
        meetingSearchIndex = nil
    }

    // MARK: - Meeting management

    /// Permanently deletes a meeting (tracks, transcript, edits). Refused while it records or
    /// finalizes.
    @discardableResult
    func deleteMeeting(_ id: MeetingID) async -> Bool {
        guard canModifyMeeting(id), finalizeStates[id]?.running != true else {
            lastMeetingMessage = "Stop recording and finalizing before deleting this meeting."
            return false
        }
        intelligenceGeneration[id, default: 0] += 1
        notesTasks[id]?.cancel()
        notesTasks[id] = nil
        pendingIntelligence[id] = nil
        intelligencePending.remove(id)
        do {
            try await services.meetingStore.delete(id)
        } catch {
            lastMeetingMessage = "The meeting could not be deleted."
            return false
        }
        editors[id] = nil
        finalizeStates[id] = nil
        readyTranscripts.remove(id)
        draftTranscripts.remove(id)
        autoExportTasks[id]?.cancel()
        autoExportTasks[id] = nil
        meetingRevisions[id] = nil
        if case .finished(let shown, _, _, _, _) = capsule?.state.mode, shown == id { capsule?.hide() }
        meetingsRevision += 1
        meetingSearchIndex = nil
        return true
    }

    /// Renames a meeting (its header title). Refused while it records, because the live session
    /// owns the header until it stops.
    @discardableResult
    func renameMeeting(_ id: MeetingID, to title: String) async -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard canModifyMeeting(id) else {
            lastMeetingMessage = "Stop recording before renaming this meeting."
            return false
        }
        do {
            try await editLibraryHeader(id) { $0.title = trimmed }
            return true
        } catch {
            lastMeetingMessage = "The meeting could not be renamed."
            return false
        }
    }

    func setMeetingTags(_ id: MeetingID, tags: [String]) async {
        let tags = MeetingHeader.normalizedTags(tags)
        do {
            if try await editLibraryHeader(id, { header in
                guard self.canModifyMeeting(id), self.finalizeStates[id]?.running != true else {
                    self.lastMeetingMessage = "Wait for recording or transcription to finish before editing tags."
                    return
                }
                header.tags = tags.isEmpty ? nil : tags
            }) {
                autoExportMeetingIfEnabled(id)
            }
        } catch {
            lastMeetingMessage = "The meeting tags could not be saved."
        }
    }

    /// Serialize library header edits so each change starts from the last saved header.
    @discardableResult
    private func editLibraryHeader(_ id: MeetingID, _ edit: @escaping (inout MeetingHeader) -> Void) async throws -> Bool {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, any Error>) in
            meetingHeaderUpdates.enqueue {
                do {
                    let store = self.services.meetingStore
                    let original = try await store.meetingHeader(id)
                    var header = original
                    edit(&header)
                    if header != original {
                        try await store.updateHeader(header)
                        self.meetingChanged(id)
                    }
                    continuation.resume(returning: header != original)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// False while `id` is the meeting being recorded or stopped.
    func canModifyMeeting(_ id: MeetingID) -> Bool {
        guard stopGate.inFlight != id else { return false }
        switch meetingState {
        case .recording(let current, _, _), .stopping(let current): return current != id
        case .idle: return true
        }
    }

    /// Meetings matching `query`, best first: BM25 (stemmed, typo-tolerant) over titles, notes,
    /// chapters and the visible edited transcript, then title and tag substring matches.
    func searchMeetings(_ query: String, in headers: [MeetingHeader]) async -> [MeetingSearchMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let index: TranscriptSearchIndex
        if let cached = meetingSearchIndex {
            index = cached
        } else {
            var records: [MeetingRecord] = []
            for header in headers {
                guard let document = try? await services.meetingStore.loadDocument(header.id) else { continue }
                records.append(Self.meetingRecord(MeetingDocumentModel(document: document)))
            }
            index = TranscriptSearchIndex(meetings: records)
            meetingSearchIndex = index
        }
        var seen: Set<MeetingID> = []
        var matches: [MeetingSearchMatch] = []
        for hit in index.search(SearchQuery(trimmed, limit: SearchQuery.maxLimit, kinds: [.title, .notes, .chapter, .segment])) {
            guard let id = hit.meetingID, seen.insert(id).inserted else { continue }
            matches.append(MeetingSearchMatch(meetingID: id, snippet: hit.snippet))
        }
        for header in headers where !seen.contains(header.id) {
            let tag = header.tags?.first { $0.localizedCaseInsensitiveContains(trimmed) }
            if tag != nil || header.title.localizedCaseInsensitiveContains(trimmed) {
                matches.append(MeetingSearchMatch(meetingID: header.id, snippet: tag ?? ""))
            }
        }
        return matches
    }

    /// Search record for one meeting: header fields plus visible rows with edits applied (the
    /// same shape `lvtool` indexes), so deleted segments are never searchable.
    nonisolated static func meetingRecord(_ document: MeetingDocumentModel) -> MeetingRecord {
        let segments = document.rows.map { row in
            MeetingRecord.Segment(id: row.id, start: row.start, end: row.end, speaker: row.speakerLabel,
                                  source: row.source.rawValue, text: row.text, speakerKey: row.speaker)
        }
        return MeetingRecord(header: document.header, segments: segments)
    }

    // MARK: - System audio test

    /// Briefly runs a system-audio tap so macOS asks for System Audio Recording now, during
    /// setup, instead of in the middle of the first call.
    func testSystemAudio() {
        guard !testingSystemAudio else { return }
        guard !meetingLifecycleBusy else {
            systemAudioTestMessage = "A meeting is recording; its capsule already shows system audio health."
            return
        }
        testingSystemAudio = true
        systemAudioTestMessage = "Listening for system audio… play a sound to check it."
        Task {
            let result = await Task.detached { await SystemAudioPermissionProbe.run(duration: .seconds(3)) }.value
            self.testingSystemAudio = false
            switch result {
            case .receivedAudio:
                self.systemAudioTestMessage = "System audio works. Meetings will record the other participants."
            case .silent, .noAudioBlocks:
                self.systemAudioTestMessage = "No sound reached BellaVox. If you allowed access, play something and test again; if you declined, turn on BellaVox under Screen & System Audio Recording."
            case .failed:
                self.systemAudioTestMessage = "System audio could not start. Meetings will record the microphone only until it is allowed."
            }
        }
    }

    // MARK: - Import

    /// Imports a local audio or video file as a new meeting (one track), then finalizes it.
    func importMeetingAudio() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Import"
        panel.message = "Choose an audio or video recording to transcribe on this Mac."
        panel.allowedContentTypes = MeetingAudioImporter.supportedExtensions.sorted().compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard MeetingAudioImporter.isSupported(url) else {
            lastMeetingMessage = "That file type cannot be imported."
            return
        }
        importingMeetingFiles += 1
        let store = services.meetingStore
        Task {
            defer { self.importingMeetingFiles -= 1 }
            do {
                let id = try await Self.importMeeting(from: url, store: store)
                self.lastMeetingMessage = nil
                self.meetingsSelectionRequest = id
                self.meetingsRevision += 1
                self.finalize(id)
            } catch {
                self.lastMeetingMessage = Self.importMessage(for: error)
            }
        }
    }

    /// Creates the meeting, streams the decoded file into its track, and stamps the end time.
    /// On failure the partial meeting is deleted.
    nonisolated static func importMeeting(from url: URL, store: any MeetingStoring) async throws -> MeetingID {
        let origin = SystemHostClock().now()
        let createdAt = Date()
        let title = url.deletingPathExtension().lastPathComponent
        // An imported recording holds every voice, like the system-audio track of a live meeting.
        let source = CaptureSourceID.systemAudio
        var header = MeetingHeader(title: title.isEmpty ? "Imported recording" : title, createdAt: createdAt, origin: origin, sources: [source])
        try await store.create(header)
        do {
            let writer = try await store.trackWriter(header.id, source: source, origin: origin)
            let info: MeetingAudioImporter.Info
            do {
                info = try await MeetingAudioImporter.importTrack(url, into: writer, origin: origin)
            } catch {
                _ = try? await writer.close()
                throw error
            }
            _ = try await writer.close()
            header.endedAt = createdAt.addingTimeInterval(info.duration)
            try await store.updateHeader(header)
            return header.id
        } catch {
            try? await store.delete(header.id)
            throw error
        }
    }

    static func importMessage(for error: any Error) -> String {
        switch error as? MeetingImportError {
        case .unsupportedFormat: return "That file type cannot be imported."
        case .noAudioTrack: return "That file has no audio track."
        case .unreadable: return "That file could not be read."
        case .decodeFailed: return "That file could not be decoded."
        case nil: return "The recording could not be imported."
        }
    }

    func canCancelFinalize(_ id: MeetingID) -> Bool { finalizeTasks[id] != nil }

    func cancelFinalize(_ id: MeetingID) {
        guard let task = finalizeTasks[id], let job = finalizeStates[id]?.job else { return }
        task.cancel()
        let finalizer = services.finalizer
        Task { await finalizer.cancel(job) }
    }

    func finalizeMessage(for error: any Error) -> String {
        refreshModelStatus()
        if let modelError = error as? ModelError {
            // A missing diarizer no longer fails finalize (words are published unattributed), so
            // a model error here is about the speech model first.
            if asrStatus != .ready {
                return "The recording is saved. Download Parakeet in Speech Models, then finalize again."
            }
            return "Finalize failed: \(Self.describe(modelError))."
        }
        if let inference = error as? InferenceError, inference == .cancelled {
            return "Cancelled. The recording and any previous transcript are unchanged."
        }
        if let error = error as? MeetingFinalizeError {
            switch error {
            case .noTracks: return "This meeting has no recorded tracks."
            case .stageFailed(let stage, let reason):
                return "Finalize failed while \(stage.description): \(reason). The recording and previous transcript are unchanged."
            }
        }
        return "Finalize failed. The recording and any previous transcript are unchanged."
    }

    // MARK: - Windows

    static let onboardingWindowID = "onboarding"
    let onboarding = OnboardingNavigation()

    func openOnboarding() {
        if !windows.isOpen(id: Self.onboardingWindowID) { onboarding.reset() }
        windows.show(id: Self.onboardingWindowID, title: "Welcome to BellaVox",
                     size: NSSize(width: 570, height: 495), minSize: NSSize(width: 570, height: 495), headerless: true) {
            OnboardingView(model: self)
        }
        startPermissionPolling()
    }

    func reopenDesktop() {
        guard settingsLoaded else { reopenAfterLoad = true; return }
        if windows.isOpen(id: Self.onboardingWindowID) {
            openOnboarding()
        } else {
            openDesktop()
        }
    }

    func openDesktop(_ pane: DesktopPane? = nil) {
        if let pane { windows.navigation.select(pane) }
        windows.show(id: WindowManager.mainID, title: Brand.name,
                     size: NSSize(width: 980, height: 760), minSize: NSSize(width: 860, height: 560), autosave: true) {
            DesktopView(model: self)
        }
    }

    func openSettings() { openDesktop(.general) }

    func openSpeechModels() {
        openSettings()
        windows.navigation.sheet = .models
    }

    func openVocabulary(addTerm: Bool = false) {
        openDesktop(.general)
        windows.navigation.sheet = addTerm ? .addTerm : .vocabulary
    }

    func openMeetings(selecting id: MeetingID? = nil) {
        if let id { meetingsSelectionRequest = id }
        openDesktop(.meetings)
    }

    func openHistory() { openDesktop(.history) }
}
