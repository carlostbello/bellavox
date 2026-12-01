import os
import AppKit
import Foundation
import LVCapture
import LVCore
import LVDictation
import LVMeetings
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
    /// Per-source levels while a meeting records (polled at 2 Hz).
    var meetingLevels: [MeetingSourceLevel] = []
    var startingMeeting = false
    /// True from the moment a meeting start begins until its stop has fully closed the tracks.
    var meetingLifecycleBusy: Bool { startingMeeting || meetingState != .idle }
    var isMeetingStopping: Bool {
        if case .stopping = meetingState { return true }
        return false
    }
    var hasLastResult = false
    var microphonePermission: PermissionState = .unknown
    var accessibilityPermission: PermissionState = .unknown
    /// Optional calendar access for meeting titles and attendees.
    var calendarAccess: CalendarAccess = .notDetermined
    var asrStatus: ModelAssetStatus = .notProvisioned
    var diarizerStatus: ModelAssetStatus = .notProvisioned
    var hotkeyActive = false
    var cleanupAvailability: CleanupAvailability = .disabledByUser
    /// On-device model availability independent of the cleanup toggle (shown during setup).
    var appleIntelligenceAvailability: CleanupAvailability = .unavailable(reason: "checking")
    var settings = AppSettings()
    var dictionary: [DictionaryEntry] = []
    var history: [DictationEntry] = []
    var finalizeStates: [MeetingID: FinalizeUIState] = [:]
    var meetingsRevision = 0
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
    var callEndedWhileRecording = false
    /// Meetings known to have a finalized transcript (enables the capsule's copy actions).
    var readyTranscripts: Set<MeetingID> = []
    /// A meeting the Meetings window should select when it next appears.
    var meetingsSelectionRequest: MeetingID?
    @ObservationIgnored private var detectedCallApp: String?
    @ObservationIgnored private var meetingFromCallOffer = false

    @ObservationIgnored private var intentTask: Task<Void, Never>?
    @ObservationIgnored private var finalizeTasks: [MeetingID: Task<Void, Never>] = [:]
    @ObservationIgnored private var editors: [MeetingID: MeetingEditor] = [:]
    @ObservationIgnored private var permissionPoll: Task<Void, Never>?
    /// Level and elapsed-timer poll; runs only while a meeting is recording or stopping.
    @ObservationIgnored private var meetingPoll: Task<Void, Never>?
    @ObservationIgnored private var dictionarySave: Task<Void, Never>?
    @ObservationIgnored private var settingsLoaded = false

    init(services: AppServices) {
        self.services = services
    }

    // MARK: - Launch

    func start() {
        let recorder = services.recorder
        hud = HUDController(level: { recorder.currentLevel() }, model: self)
        pasteLastPicker = PasteLastPickerController(model: self)
        capsule = MeetingCapsuleController(model: self)
        refreshModelStatus()

        Task {
            for await state in await services.coordinator.stateUpdates() {
                let previous = self.dictationState
                self.dictationState = state
                self.hud?.update(state)
                self.hasLastResult = await self.services.coordinator.hasRecoverableResult()
                if Self.shouldReloadHistory(after: previous, now: state) { await self.reloadHistory() }
            }
        }
        Task {
            for await state in await services.meetingSession.stateUpdates() {
                self.meetingStateChanged(state)
            }
        }
        Task {
            // Call detection (Core Audio process list, off the main thread) every 3 s.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                let wanted = self.settings.offerToRecordCalls || self.meetingFromCallOffer
                let app = wanted ? await Task.detached { CallDetector.activeCallApp() }.value : nil
                self.callDetectionChanged(app)
            }
        }
        Task {
            await loadSettings()
            await refreshPermissions()
            await startHotkeysIfPossible()
            await runRetention()
            if !settings.onboardingCompleted {
                openOnboarding()
            }
            prewarmIfReady()
        }
    }

    /// A finished dictation lands in history when it is pasted (`.idle` after a busy state) or
    /// held for Paste Last, so an open History window updates live.
    static func shouldReloadHistory(after previous: DictationState, now state: DictationState) -> Bool {
        switch state {
        case .held: return true
        case .idle: return previous != .idle
        default: return false
        }
    }

    /// Loads the speech model in the background once it is verified, so the first dictation
    /// does not pay the cold Core ML loads.
    func prewarmIfReady() {
        guard asrStatus == .ready else { return }
        let services = self.services
        Task { await services.prewarmASR() }
    }

    // MARK: - Meeting poll

    /// Level poll: makes a silently-denied system audio tap visible (plan §8.1 #10) and drives the
    /// capsule's level bars and the elapsed timers. Started on recording, cancelled on idle.
    private func startMeetingPoll() {
        guard meetingPoll == nil else { return }
        meetingPoll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, !Task.isCancelled else { return }
                if self.meetingState.isRecording {
                    self.meetingLevels = await self.services.meetingSession.sourceLevels()
                }
                if let started = self.meetingStartedAt {
                    let elapsed = Date().timeIntervalSince(started).rounded(.down)
                    if elapsed != self.meetingElapsed { self.meetingElapsed = elapsed }
                }
            }
        }
    }

    private func stopMeetingPoll() {
        meetingPoll?.cancel()
        meetingPoll = nil
    }

    // MARK: - Status

    /// Live `MM:SS` shown beside the menu bar icon while a meeting records.
    var menuBarElapsedText: String? {
        guard meetingStartedAt != nil, meetingState != .idle else { return nil }
        return ElapsedFormat.string(meetingElapsed)
    }

    var menuBarSymbol: String {
        if meetingState.isRecording { return "record.circle" }
        switch dictationState {
        case .recording(_, let muted): return muted ? "mic.slash.fill" : "mic.fill"
        case .transcribing, .cleaning, .delivering: return "ellipsis.circle"
        case .held: return "doc.on.clipboard"
        case .modelMissing, .failed: return "exclamationmark.triangle"
        case .idle, .noSpeech: return asrStatus == .ready ? "waveform" : "exclamationmark.triangle"
        }
    }

    var statusLine: String {
        if case .recording = meetingState { return "Recording meeting" }
        if asrStatus != .ready { return "Speech model missing" }
        switch dictationState {
        case .idle: return hotkeyActive ? "Ready" : "Ready (hotkey needs Accessibility)"
        case .recording(let mode, let muted): return muted ? "Muted" : (mode == .handsFree ? "Recording (hands-free)" : "Recording")
        case .transcribing: return "Transcribing…"
        case .cleaning: return "Cleaning up…"
        case .delivering: return "Pasting…"
        case .held: return "Held: Paste Last available"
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
    }

    func refreshPermissions() async {
        microphonePermission = await services.permissions.microphone()
        accessibilityPermission = services.permissions.accessibility()
        calendarAccess = services.calendar.access()
    }

    /// Everything the setup assistant shows: permissions, model verification and on-device
    /// cleanup availability. Called when the assistant appears and whenever the app reactivates
    /// (for example after returning from System Settings).
    func refreshSetupStatus() async {
        await refreshPermissions()
        if accessibilityPermission == .granted { await startHotkeysIfPossible() }
        refreshModelStatus()
        appleIntelligenceAvailability = await services.foundationCleaner.modelAvailability()
    }

    func requestCalendar() async {
        calendarAccess = await services.calendar.requestAccess()
    }

    /// Privacy panes of System Settings, opened by their documented deep links.
    enum PrivacyPane: String {
        case microphone = "Privacy_Microphone"
        case accessibility = "Privacy_Accessibility"
        case screenAndAudioCapture = "Privacy_ScreenCapture"
        case calendars = "Privacy_Calendars"
    }

    func openSystemSettings(_ pane: PrivacyPane) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane.rawValue)") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Dictation

    func toggleDictation() async {
        if microphonePermission != .granted {
            microphonePermission = await services.permissions.requestMicrophone()
            guard microphonePermission == .granted else { openOnboarding(); return }
        }
        await services.coordinator.toggleManual()
    }

    func pasteLast() async {
        // Let the menu close so focus is back on the user's app before the safety gates run.
        try? await Task.sleep(for: .milliseconds(200))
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

    func startHotkeysIfPossible() async {
        guard !hotkeyActive else { return }
        guard services.permissions.accessibility() == .granted else { return }
        do {
            let intents = try services.hotkeys.start(settings.hotkey)
            hotkeyActive = true
            let coordinator = services.coordinator
            intentTask = Task.detached { [weak self] in
                for await intent in intents {
                    switch intent {
                    case .cancelArmed:
                        await self?.hud?.showHint("Press Esc again to discard")
                    case .openPasteLastPicker:
                        await self?.openPasteLastPicker()
                    default:
                        break
                    }
                    await coordinator.handle(intent)
                }
            }
        } catch {
            hotkeyActive = false
            LVLog.input.error("hotkey monitor did not start")
        }
    }

    func requestMicrophone() async {
        microphonePermission = await services.permissions.requestMicrophone()
    }

    func promptAccessibility() {
        services.permissions.promptAccessibility()
        startPermissionPolling()
    }

    /// While setup is incomplete, re-check permissions every 2 s (no notifications exist for TCC).
    func startPermissionPolling() {
        guard permissionPoll == nil else { return }
        permissionPoll = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshPermissions()
                if self.accessibilityPermission == .granted { await self.startHotkeysIfPossible() }
                if self.accessibilityPermission == .granted && self.microphonePermission == .granted { break }
                // Stop with the setup assistant; reactivation refreshes the status from then on.
                if !self.windows.isOpen(id: Self.onboardingWindowID) { break }
                try? await Task.sleep(for: .seconds(2))
            }
            self?.permissionPoll = nil
        }
    }

    // MARK: - Models

    func importModel(_ kind: ModelKind) {
        guard let store = services.assetStore else {
            importMessage = "The bundled model manifest is missing or invalid, so models cannot be imported."
            return
        }
        // Never swap model files under a running job (Neon review #9). The scheduler builds a
        // fresh, re-verified engine on its next load after a failed or replaced pack.
        guard !dictationState.isBusy, !isDictating, !meetingState.isRecording, finalizeTasks.isEmpty else {
            importMessage = "Finish dictation, meeting recording and finalizing before importing a model."
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Import"
        panel.message = "Choose the folder that contains the \(Self.modelName(kind)) files listed in the manifest."
        guard panel.runModal() == .OK, let folder = panel.url else { return }

        importing.insert(kind)
        importMessage = "Importing and verifying \(Self.modelName(kind))…"
        Task {
            do {
                try await AppServices.importModel(from: folder, kind: kind, store: store)
                self.importMessage = "\(Self.modelName(kind)) imported and verified."
                if kind == .asr {
                    self.refreshModelStatus()
                    self.prewarmIfReady()
                }
            } catch let error as ModelError {
                self.importMessage = "Import failed: \(Self.describe(error))"
            } catch {
                self.importMessage = "Import failed."
            }
            self.importing.remove(kind)
            self.refreshModelStatus()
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
        guard !dictationState.isBusy, !isDictating, !meetingState.isRecording, finalizeTasks.isEmpty else {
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
        importMessage = "Importing and verifying models…"
        Task {
            var results: [String] = []
            for kind in kinds {
                do {
                    try await AppServices.importModel(from: folder, kind: kind, store: store)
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
            self.prewarmIfReady()
        }
    }

    static func modelName(_ kind: ModelKind) -> String {
        switch kind {
        case .asr: return "speech model (Parakeet)"
        case .diarizer: return "speaker model (Sortformer)"
        }
    }

    static func describe(_ error: ModelError) -> String {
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
        dictionary = await services.settingsStore.loadDictionary()
        settingsLoaded = true
        applyOverlayPrivacy()
        await services.applySettings(settings)
        await refreshCleanupAvailability()
        await reloadHistory()
    }

    func persistSettings() {
        guard settingsLoaded else { return }
        applyOverlayPrivacy()
        let snapshot = settings
        let store = services.settingsStore
        Task {
            await self.services.applySettings(snapshot)
            do {
                try await store.saveSettings(snapshot)
            } catch {
                LVLog.storage.error("settings save failed")
            }
            await self.refreshCleanupAvailability()
        }
    }

    /// Debounced so typing in the dictionary editor does not write on every keystroke.
    func persistDictionary() {
        guard settingsLoaded else { return }
        dictionarySave?.cancel()
        let store = services.settingsStore
        dictionarySave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            let entries = self.dictionary
            do {
                try await store.saveDictionary(entries)
            } catch {
                LVLog.storage.error("dictionary save failed")
            }
        }
    }

    // MARK: - Vocabulary CSV

    func exportVocabularyCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Local Voice Vocabulary.csv"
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

    func reloadHistory() async {
        history = (try? await services.historyStore.recent(limit: 1_000)) ?? []
    }

    func deleteHistoryEntry(_ id: UUID) async {
        try? await services.historyStore.delete(id)
        await reloadHistory()
    }

    func deleteHistoryEntries(_ ids: Set<UUID>) async {
        for id in ids { try? await services.historyStore.delete(id) }
        await reloadHistory()
    }

    /// `NSWindow.sharingType = .none` on every overlay while the setting is on.
    func applyOverlayPrivacy() {
        let hidden = settings.hideOverlaysFromScreenSharing
        hud?.applyPrivacy(hidden)
        capsule?.applyPrivacy(hidden)
    }

    func deleteAllHistory() async {
        try? await services.historyStore.deleteAll()
        await reloadHistory()
    }

    func runRetention() async {
        let now = Date()
        if settings.historyRetentionDays > 0 {
            try? await services.historyStore.purge(olderThan: now.addingTimeInterval(-Double(settings.historyRetentionDays) * 86_400))
        }
        if settings.meetingRetentionDays > 0 {
            try? await services.meetingStore.purge(olderThan: now.addingTimeInterval(-Double(settings.meetingRetentionDays) * 86_400))
        }
    }

    // MARK: - Meetings

    func toggleMeeting() async {
        if isMeetingRecording {
            await stopMeeting(finalizeAfter: true)
        } else {
            await startMeeting()
        }
    }

    func startMeeting(title: String? = nil) async {
        // Ignore overlapping Start clicks (e.g. while the permission dialog is up).
        guard !startingMeeting else { return }
        startingMeeting = true
        defer { startingMeeting = false }
        if microphonePermission != .granted {
            microphonePermission = await services.permissions.requestMicrophone()
            guard microphonePermission == .granted else {
                lastMeetingMessage = "Microphone access is required to record a meeting."
                openOnboarding()
                return
            }
        }
        let title = (title ?? "Meeting") + " " + Date().formatted(date: .abbreviated, time: .shortened)
        do {
            try await services.meetingSession.start(title: title)
            lastMeetingMessage = nil
            meetingsRevision += 1
        } catch {
            lastMeetingMessage = "The meeting could not start (\(String(describing: type(of: error))))."
        }
    }

    func stopMeeting(finalizeAfter: Bool) async {
        let duration = meetingElapsed
        let fromCall = meetingFromCallOffer
        do {
            let summary = try await services.meetingSession.stop()
            lastMeetingMessage = summary.systemAudioUnavailable
                ? "System audio was not available, so this meeting recorded the microphone only."
                : nil
            meetingsRevision += 1
            if finalizeAfter { finalize(summary.header.id) }
            capsule?.showFinished(summary.header.id, title: summary.header.title, duration: duration, callEnded: fromCall)
        } catch {
            lastMeetingMessage = "The meeting could not be stopped cleanly."
        }
    }

    private func meetingStateChanged(_ state: MeetingSessionState) {
        let wasIdle = meetingState == .idle
        meetingState = state
        switch state {
        case .recording:
            if wasIdle || meetingStartedAt == nil {
                meetingStartedAt = Date()
                meetingElapsed = 0
            }
            capsule?.showRecording()
            startMeetingPoll()
        case .stopping:
            break
        case .idle:
            stopMeetingPoll()
            meetingLevels = []
            meetingStartedAt = nil
            meetingMicMuted = false
            callEndedWhileRecording = false
            meetingFromCallOffer = false
            if capsule?.state.mode == .recording { capsule?.hide() }
        }
    }

    func toggleMeetingMute() async {
        meetingMicMuted = await services.meetingSession.setMicrophoneMuted(!meetingMicMuted)
    }

    // MARK: - Call detection

    private func callDetectionChanged(_ app: String?) {
        let previous = detectedCallApp
        detectedCallApp = app
        if meetingLifecycleBusy {
            if meetingFromCallOffer, previous != nil, app == nil, isMeetingRecording {
                callEndedWhileRecording = true
                capsule?.state.expanded = true
            }
            return
        }
        if let app, previous == nil, settings.offerToRecordCalls {
            capsule?.showOffer(app: app)
        } else if app == nil {
            capsule?.withdrawOffer()
        }
    }

    func startMeetingFromOffer() async {
        let app = detectedCallApp
        meetingFromCallOffer = true
        await startMeeting(title: app.map { "\($0) call" })
        if !isMeetingRecording, meetingState == .idle {
            meetingFromCallOffer = false
            capsule?.hide()
        }
    }

    func dismissCallOffer() {
        capsule?.hide()
    }

    // MARK: - Meeting transcript actions

    func refreshTranscriptReadiness(_ id: MeetingID) async {
        guard finalizeStates[id]?.running != true else { return }
        if let document = try? await loadDocument(id), document.hasTranscript {
            readyTranscripts.insert(id)
        }
    }

    func copyMeetingTranscript(_ id: MeetingID) async -> Bool {
        guard let document = try? await loadDocument(id), document.hasTranscript else { return false }
        await copy(text: TranscriptExporter.plainText(document))
        return true
    }

    func copyMeetingAgentPrompt(_ id: MeetingID) async -> Bool {
        guard let document = try? await loadDocument(id), document.hasTranscript else { return false }
        await copy(text: TranscriptExporter.agentPrompt(document))
        return true
    }

    func listMeetings() async -> [MeetingHeader] {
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
        try await editor(for: id).perform(operation)
    }

    func finalize(_ id: MeetingID) {
        guard finalizeTasks[id] == nil else { return }
        let job = JobID()
        finalizeStates[id] = FinalizeUIState(job: job, progress: nil, running: true, errorMessage: nil)
        let finalizer = services.finalizer
        finalizeTasks[id] = Task {
            do {
                // AppModel lives for the whole app session, so a strong capture is fine here.
                try await finalizer.finalize(id, job: job, progress: { progress in
                    Task { @MainActor in self.finalizeStates[id]?.progress = progress }
                })
                self.finalizeStates[id] = nil
            } catch is CancellationError {
                self.finalizeStates[id] = FinalizeUIState(job: job, progress: nil, running: false, errorMessage: "Cancelled. The recording and any previous transcript are unchanged.")
            } catch {
                self.finalizeStates[id] = FinalizeUIState(job: job, progress: nil, running: false, errorMessage: self.finalizeMessage(for: error))
            }
            self.finalizeTasks[id] = nil
            self.editors[id] = nil
            self.meetingsRevision += 1
        }
    }

    func cancelFinalize(_ id: MeetingID) {
        guard let task = finalizeTasks[id], let job = finalizeStates[id]?.job else { return }
        task.cancel()
        let finalizer = services.finalizer
        Task { await finalizer.cancel(job) }
    }

    func finalizeMessage(for error: any Error) -> String {
        refreshModelStatus()
        if let modelError = error as? ModelError {
            if diarizerStatus != .ready {
                return "Speaker labels unavailable: diarizer not provisioned. The recording is kept; import the speaker model and finalize again."
            }
            if asrStatus != .ready {
                return "Speech model not provisioned. The recording is kept; import the speech model and finalize again."
            }
            return "Finalize failed: \(Self.describe(modelError))."
        }
        if let inference = error as? InferenceError, inference == .cancelled {
            return "Cancelled. The recording and any previous transcript are unchanged."
        }
        if error is MeetingFinalizeError { return "This meeting has no recorded tracks." }
        return "Finalize failed. The recording and any previous transcript are unchanged."
    }

    // MARK: - Windows

    static let onboardingWindowID = "onboarding"

    func openOnboarding() {
        windows.show(id: Self.onboardingWindowID, title: "Welcome to Local Voice", size: NSSize(width: 640, height: 600)) {
            OnboardingView(model: self)
        }
        startPermissionPolling()
    }

    func openSettings() {
        windows.show(id: "settings", title: "Local Voice Settings", size: NSSize(width: 620, height: 680)) {
            SettingsView(model: self)
        }
        Task { await loadSettings() }
    }

    func openMeetings(selecting id: MeetingID? = nil) {
        if let id { meetingsSelectionRequest = id }
        windows.show(id: "meetings", title: "Meetings", size: NSSize(width: 980, height: 680)) {
            MeetingsView(model: self)
        }
    }

    func openHistory() {
        windows.show(id: "history", title: "Dictation History", size: NSSize(width: 940, height: 620)) {
            HistoryView(model: self)
        }
        Task { await reloadHistory() }
    }
}
