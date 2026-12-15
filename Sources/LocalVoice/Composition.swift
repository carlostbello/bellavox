import os
import Foundation
import LVCapture
import LVCleanup
import LVCore
import LVDelivery
import LVDiarization
import LVDictation
import LVInference
import LVInput
import LVMeetings
import LVModelAssets
import LVParakeet
import LVStorage
import LVText

// Every use of another agent's concrete type is confined to this file (implementation-plan §3.1),
// so a signature mismatch found by the compile reviewer is fixed in one place.

/// Builds engines on the scheduler's dedicated thread. Each engine is constructed only from a
/// `VerifiedComponent` (full size + SHA-256 verification happens here, off the main thread).
struct CoreMLEngineFactory: EngineFactory {
    let assets: (any ModelAssetProviding)?

    func makeASR() throws -> any ASREngine {
        guard let assets else { throw ModelError.notProvisioned(component: "asr") }
        return try ParakeetEngine(component: assets.verify(.asr))
    }

    func makeDiarizer() throws -> any Diarizer {
        guard let assets else { throw ModelError.notProvisioned(component: "diarizer") }
        return try SortformerDiarizer(component: assets.verify(.diarizer))
    }
}

/// Composition root: every service the app uses, wired once at launch.
@MainActor
final class AppServices {
    let manifest: ModelManifest?
    let assetStore: ModelAssetStore?
    var assets: (any ModelAssetProviding)? { assetStore }
    let settingsStore: any SettingsStoring
    private let dictationSettings: OSAllocatedUnfairLock<AppSettings>
    let retention: RetentionManager
    let historyStore: any HistoryStoring
    let meetingStore: any MeetingStoring
    let scheduler: InferenceScheduler
    let recorder: MicrophoneRecorder
    let meetingCapture: MeetingCaptureEngine
    let soundPlayer: DictationSoundPlayer
    private var settingsGeneration = 0
    let hotkeys: any HotkeyMonitoring
    let copyHotkeys: any CopyShortcutMonitoring
    let delivery: any TextDelivering
    let pasteboardDelivery: PasteboardDelivery
    let correctionWatch: AXCorrectionWatch
    let probe: any DeliveryTargetProbing
    let permissions: any PermissionChecking
    let rules: any TextRuleApplying
    let cleaner: any TextCleaning
    /// Concrete cleaner, for the toggle-independent availability shown during setup.
    let foundationCleaner: FoundationModelsCleaner
    /// Optional calendar access (meeting titles and attendees). Prompts only from `requestAccess()`.
    let calendar: any CalendarEventProviding
    let coordinator: DictationCoordinator
    let meetingSession: MeetingSession
    private var meetingEcho: EchoSuppression {
        var suppression = EchoSuppression()
        suppression.parameters.suppressPostMuteCopies = ProcessInfo.processInfo.environment["LV_ECHO_EXPERIMENT"] == "1"
        let labs = dictationSettings.withLock { $0.desktopLabs }
        suppression.parameters.reduceReference = labs[.referenceReduction]
        suppression.parameters.reconcileTranscriptEcho = labs[.speakerphone] || labs[.referenceReduction]
            || ProcessInfo.processInfo.environment["LV_ECHO_PARITY"] == "1"
        return suppression
    }
    /// Call detection: Core Audio mic-holding processes through `LVCapture.CallDetector`
    /// (2 s known-app / 20 s generic-browser stability, dropout grace, 3 s call end, 60 s snooze).
    let callMonitor: MicrophoneActivityMonitor
    /// Calendar context (title, attendees, join link) for call offers and meeting starts.
    let calendarMonitor: CalendarMeetingMonitor
    /// Post-finalize meeting title + summary with Apple Intelligence (on device).
    let notesGenerator: MeetingNotesGenerator
    /// Post-finalize chapter titles with Apple Intelligence (same toggle as notes).
    let chapterJudge: any MeetingTopicJudging
    /// Launch recovery for meetings interrupted while recording (crash, power loss).
    let meetingRecovery = MeetingRecovery()

    init() {
        var paths = AppPaths.default
        #if DEBUG
        // Debug builds only: an isolated test profile (visual QA, seeded data). Release builds
        // always use ~/Library/Application Support/LocalVoice.
        if let root = ProcessInfo.processInfo.environment["LV_DATA_DIR"], !root.isEmpty {
            paths = AppPaths(root: URL(fileURLWithPath: root, isDirectory: true))
        }
        #endif
        let settingsStore = JSONSettingsStore(paths: paths)
        let dictationSettings = OSAllocatedUnfairLock(initialState: AppSettings())
        self.dictationSettings = dictationSettings
        let historyStore = JSONHistoryStore(paths: paths)
        let meetingStore = FileMeetingStore(paths: paths)
        self.settingsStore = settingsStore
        self.retention = RetentionManager(paths: paths, history: historyStore, meetings: meetingStore)
        self.historyStore = historyStore
        self.meetingStore = meetingStore

        // Model assets: the signed bundle carries the manifest; the local store manages separately installed weights.
        var manifest: ModelManifest?
        var assets: ModelAssetStore?
        if let manifestURL = ModelAssetStore.bundledManifestURL() {
            do {
                let loaded = try ModelAssetStore.loadManifest(from: manifestURL)
                manifest = loaded
                assets = ModelAssetStore(manifest: loaded, searchRoots: ModelAssetStore.defaultSearchRoots())
                // Approval policy comes from ModelAssetStore.defaultAllowCandidate: candidate assets
                // load only in debug builds or with LV_ALLOW_CANDIDATE_ASSETS=1 (verification runner).
            } catch {
                LVLog.app.error("model manifest could not be loaded")
            }
        } else {
            LVLog.app.error("model manifest missing from bundle")
        }
        self.manifest = manifest
        self.assetStore = assets

        let scheduler = InferenceScheduler(factory: CoreMLEngineFactory(assets: assets))
        let soundPlayer = DictationSoundPlayer()
        self.soundPlayer = soundPlayer
        let recorder = MicrophoneRecorder(config: CaptureConfig(), feedback: soundPlayer)
        let meetingCapture = MeetingCaptureEngine()
        let hotkeys = EventTapHotkeyMonitor()
        let copyHotkeys = CarbonCopyShortcutMonitor()
        // Starts with defaults; `applySettings` pushes the stored settings once loaded.
        let correctionWatch = AXCorrectionWatch()
        self.correctionWatch = correctionWatch
        let delivery = PasteboardDelivery(settings: AppSettings(), correctionWatch: correctionWatch)
        let probe = FrontmostTargetProbe()
        let rules = DictationPipeline()
        let cleaner = FoundationModelsCleaner(isEnabled: {
            await settingsStore.loadSettings().appleIntelligenceCleanup
        })
        self.scheduler = scheduler
        self.recorder = recorder
        self.meetingCapture = meetingCapture
        self.hotkeys = hotkeys
        self.copyHotkeys = copyHotkeys
        self.delivery = delivery
        self.pasteboardDelivery = delivery
        self.probe = probe
        let permissions = SystemPermissions()
        self.permissions = permissions
        self.rules = rules
        self.cleaner = cleaner
        self.foundationCleaner = cleaner
        let calendar = EventKitCalendarProvider()
        self.calendar = calendar

        let assetsForStatus = assets
        self.coordinator = DictationCoordinator(
            recorder: recorder,
            scheduler: scheduler,
            rules: rules,
            cleaner: cleaner,
            delivery: delivery,
            history: historyStore,
            targetProbe: { probe.currentTarget() },
            settings: { dictationSettings.withLock { $0 } },
            dictionary: { await settingsStore.loadDictionary() },
            clock: SystemHostClock(),
            modelAvailable: { assetsForStatus?.quickStatus(.asr) == .ready },
            onSessionEnded: { hotkeys.sessionEnded() },
            onPipelineEnded: { hotkeys.finalizingEnded() },
            captureBoundary: { [exclusion = meetingCapture.dictationExclusion] job, time, starting in
                if !starting {
                    exclusion.end(job, at: time)
                } else if dictationSettings.withLock({ $0.desktopLabs[.excludeDictation] }) {
                    exclusion.begin(job, at: time)
                }
            },
            configuration: .init(recorderIdleDelay: nil),
            clipboardText: { await SystemPasteboard.currentPlainText() },
            readScreenVocabulary: { target, known in
                guard let window = AXDictationText.window(pid: target.pid) else { return [] }
                let documents = window.documentAttributes.compactMap(ScreenVocabulary.documentBasename)
                return ScreenVocabulary.extract(documents: documents, text: window.text, known: known)
            },
            // Auto-paste only in the opt-in enhanced mode *and* while Accessibility is trusted
            // (re-checked per dictation, so a revoked grant falls back to copying). The setting
            // is checked first, so copy mode never even queries Accessibility here.
            autoPasteAllowed: { [permissions] in
                guard dictationSettings.withLock({ $0.accessibilityEnhancedMode }) else { return false }
                return permissions.accessibility() == .granted
            },
            feedback: soundPlayer
        )
        self.meetingSession = MeetingSession(store: meetingStore, capture: meetingCapture)
        // Never treat this app's own capture as a call, whatever its bundle identifier.
        var callConfiguration = CallDetector.Configuration()
        if let own = Bundle.main.bundleIdentifier { callConfiguration.excludedBundleIDs.insert(own.lowercased()) }
        self.callMonitor = MicrophoneActivityMonitor(configuration: callConfiguration)
        self.calendarMonitor = CalendarMeetingMonitor(provider: calendar)
        // Same toggle as dictation cleanup: Apple Intelligence is off unless the user enables it.
        self.notesGenerator = MeetingNotesGenerator(isEnabled: {
            await settingsStore.loadSettings().appleIntelligenceCleanup
        })
        self.chapterJudge = FoundationModelsChapterJudge(isEnabled: {
            await settingsStore.loadSettings().appleIntelligenceCleanup
        })
    }

    var finalizer: MeetingFinalizer {
        MeetingFinalizer(
            scheduler: scheduler,
            store: meetingStore,
            asrModel: Self.descriptor(.asr, manifest) ?? ModelDescriptor(kind: .asr, assetSetId: "unknown", componentId: "asr", revision: "unknown"),
            diarizerModel: Self.descriptor(.diarizer, manifest),
            echoSuppression: meetingEcho
        )
    }

    func status(_ kind: ModelKind) -> ModelAssetStatus {
        assets?.quickStatus(kind) ?? .notProvisioned
    }

    /// True when the bundled manifest is a candidate (pre-approval) asset set.
    var modelsAreCandidate: Bool {
        manifest?.approvalStatus == ModelAssetStore.candidateStatus
    }

    func updateDictationSettings(_ settings: AppSettings) {
        dictationSettings.withLock { $0 = settings }
    }

    func configureMeetingAudio(_ selection: AppSettings.MeetingSystemAudio) async -> Set<CaptureSourceID> {
        switch selection {
        case .allApps:
            guard await meetingCapture.setSystemAudioScope(.everything) else { return [.microphone] }
        case .application(let bundleID, _):
            guard await meetingCapture.setSystemAudioScope(.application(bundleID: bundleID)) else { return [.microphone] }
        case .microphoneOnly:
            return [.microphone]
        }
        return [.microphone, .systemAudio]
    }

    func applySettings(_ settings: AppSettings) async {
        settingsGeneration &+= 1
        let generation = settingsGeneration
        soundPlayer.configure(enabled: settings.soundEffects, set: settings.soundTheme.playing)
        hotkeys.update(settings.hotkey)
        await pasteboardDelivery.update(settings: settings)
        guard generation == settingsGeneration else { return }
        let selection = MicrophoneSelection(settings)
        await meetingCapture.configureMicrophone(selection)
        guard generation == settingsGeneration else { return }
        await recorder.configure(selection: selection, releaseWhileIdle: settings.releaseMicrophoneWhileIdle,
                                 extended: settings.desktopLabs[.longDictation])
    }

    /// Explicit, user-initiated import of a local model folder. Copies to staging,
    /// verifies sizes and SHA-256, then publishes atomically (LVModelAssets). Runs off the main
    /// actor because hashing ~700 MB takes a while.
    nonisolated static func importModel(from folder: URL, kind: ModelKind, store: ModelAssetStore) async throws {
        try ModelImporter.importFolder(folder, component: kind, into: store)
    }

    /// Live rolling transcription for one recording: tails the meeting's tracks through the
    /// store, runs bounded `.meeting`-priority ASR units on the shared scheduler (dictation
    /// preempts), and reports each publish through `onUpdate` (called off the main actor).
    /// Provisional titles and live chapters use Apple Intelligence only when the user enabled it
    /// (the generator and judge check the toggle per call); a fallback title is never stored
    /// live, because the meeting is already named after its calendar event.
    func makeRollingTranscriber(calendar: MeetingCalendarContext? = nil, onUpdate: @escaping @Sendable (RollingTranscriber.Update) -> Void) -> RollingTranscriber {
        let generator = notesGenerator
        let provisionalNotes: @Sendable ([MeetingTranscriptLine]) async -> MeetingNotes? = { lines in
            if case .generated(let notes) = await generator.provisionalNotes(from: lines, calendar: calendar) {
                return notes
            }
            return nil
        }
        return RollingTranscriber(
            store: meetingStore,
            scheduler: scheduler,
            asrModel: Self.descriptor(.asr, manifest),
            notesGenerator: provisionalNotes,
            chapterJudge: chapterJudge,
            configuration: .init(echoSuppression: meetingEcho),
            onUpdate: onUpdate
        )
    }

    /// The `lvtool` binary agents are pointed at: `BellaVox.app/Contents/MacOS/lvtool` in the app
    /// bundle, or the sibling `lvtool` next to the executable when run from a build directory
    /// (`swift run`).
    var lvtoolPath: String {
        let fileManager = FileManager.default
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/lvtool")
        if fileManager.isExecutableFile(atPath: bundled.path) { return bundled.path }
        if let executable = Bundle.main.executableURL {
            let sibling = executable.deletingLastPathComponent().appendingPathComponent("lvtool")
            if fileManager.isExecutableFile(atPath: sibling.path) { return sibling.path }
        }
        return bundled.path
    }

    static func descriptor(_ kind: ModelKind, _ manifest: ModelManifest?) -> ModelDescriptor? {
        guard let manifest, let component = manifest.component(kind) else { return nil }
        return ModelDescriptor(kind: kind, assetSetId: manifest.assetSetId, componentId: component.id, revision: component.source.revision)
    }

}
