import Foundation
import LVCore
import LVDSP
import LVText
import os

/// The dictation state machine over every dictation protocol.
///
/// Invariants (implementation-plan §3):
/// - Job identity: every async step re-checks that its `JobID` is still current. Only the current
///   job may reach cleanup or delivery; delivery re-checks through `isCurrent` right before the
///   paste keystroke.
/// - Cancel writes a tombstone *before* awaiting anything. A tombstoned job never pastes and is
///   not kept for Paste Last.
/// - Rapid repeat: a new `.start` makes any in-flight job non-current. Its transcript is still
///   finished (deterministic rules only, no cleanup) and kept for Paste Last and history, but it
///   is never pasted.
/// - Silence never pastes. Errors never paste.
///
/// Logs carry state names, error codes and job prefixes only.
public actor DictationCoordinator {
    public typealias TargetProbe = @MainActor @Sendable () -> DeliveryTarget?

    public struct Configuration: Sendable {
        /// Deadline handed to the optional cleaner (plan: 3.0 s).
        public var cleanupTimeout: Duration
        /// How long `noSpeech` / `failed` / `modelMissing` stay visible before returning to idle.
        public var transientStateDuration: Duration
        /// How long `held` stays visible (Paste Last remains available afterwards).
        public var heldStateDuration: Duration
        /// Release the input after this long without dictation. Nil lets the recorder manage idle.
        public var recorderIdleDelay: Duration?

        public init(cleanupTimeout: Duration = .seconds(3), transientStateDuration: Duration = .seconds(2), heldStateDuration: Duration = .seconds(6), recorderIdleDelay: Duration? = .seconds(30)) {
            self.cleanupTimeout = cleanupTimeout
            self.transientStateDuration = transientStateDuration
            self.heldStateDuration = heldStateDuration
            self.recorderIdleDelay = recorderIdleDelay
        }
    }

    private struct ActiveRecording {
        let job: JobID
        let sequence: Int
        var mode: DictationMode
        var muted: Bool
        let target: DeliveryTarget?
    }

    // Dependencies
    private let recorder: any DictationRecording
    private let scheduler: any InferenceScheduling
    private let rules: any TextRuleApplying
    private let cleaner: any TextCleaning
    private let delivery: any TextDelivering
    private let history: any HistoryStoring
    private let targetProbe: TargetProbe
    private let settings: @Sendable () async -> AppSettings
    private let dictionary: @Sendable () async -> [DictionaryEntry]
    /// Clipboard text for the spoken clipboard phrase. Called only when the phrase was spoken.
    private let clipboardText: @Sendable () async -> String?
    private let readScreenVocabulary: @Sendable (DeliveryTarget, [DictionaryEntry]) -> [String]
    private var screenRead: (job: JobID, task: Task<Void, Never>)?
    private var screenTerms: [JobID: [String]] = [:]
    private let clock: any HostClock
    private let modelAvailable: @Sendable () async -> Bool
    /// Whether results may be pasted automatically (enhanced mode on *and* Accessibility
    /// trusted, checked live). When false the coordinator only copies to the clipboard: it never
    /// calls `deliver` / `pasteLast`, so no keystroke is synthesized and no AX element is read.
    private let autoPasteAllowed: @Sendable () async -> Bool
    private let onSessionEnded: @Sendable () -> Void
    private let onPipelineEnded: @Sendable () -> Void
    private let captureBoundary: @Sendable (JobID, HostTime, Bool) -> Void
    private let configuration: Configuration
    private let feedback: (any DictationFeedback)?

    // Job state
    private var recording: ActiveRecording?
    private var deadlineTask: Task<Void, Never>?
    private var currentJob: JobID?
    private var tombstones: Set<JobID> = []
    private var tombstoneOrder: [JobID] = []
    private var pipelines: [JobID: Task<Void, Never>] = [:]
    /// In-flight `recorder.finish` calls. A new `begin` waits for these so the recorder never sees
    /// `begin(job2)` before `finish(job1)` (the recorder slices one active job at a time).
    private var finishing: [JobID: Task<Result<AudioSpan, any Error>, Never>] = [:]
    private var nextSequence = 0
    private var lastResultSequence = -1
    private var liveTask: Task<Void, Never>?
    private var preview: String?

    /// Latest completed (non-cancelled) dictation, for Paste Last / Copy Last.
    public private(set) var lastResult: DictationResultRecord?
    public private(set) var state: DictationState = .idle

    // State publishing
    private var observers: [UUID: AsyncStream<DictationState>.Continuation] = [:]
    private var presentationObservers: [UUID: AsyncStream<DictationPresentation>.Continuation] = [:]
    private var stateGeneration = 0
    private var idleTask: Task<Void, Never>?

    public init(
        recorder: any DictationRecording,
        scheduler: any InferenceScheduling,
        rules: any TextRuleApplying,
        cleaner: any TextCleaning,
        delivery: any TextDelivering,
        history: any HistoryStoring,
        targetProbe: @escaping TargetProbe,
        settings: @escaping @Sendable () async -> AppSettings,
        dictionary: @escaping @Sendable () async -> [DictionaryEntry],
        clock: any HostClock = SystemHostClock(),
        modelAvailable: @escaping @Sendable () async -> Bool = { true },
        onSessionEnded: @escaping @Sendable () -> Void = {},
        onPipelineEnded: @escaping @Sendable () -> Void = {},
        captureBoundary: @escaping @Sendable (JobID, HostTime, Bool) -> Void = { _, _, _ in },
        configuration: Configuration = Configuration(),
        clipboardText: @escaping @Sendable () async -> String? = { nil },
        readScreenVocabulary: @escaping @Sendable (DeliveryTarget, [DictionaryEntry]) -> [String] = { _, _ in [] },
        autoPasteAllowed: @escaping @Sendable () async -> Bool = { true },
        feedback: (any DictationFeedback)? = nil
    ) {
        self.recorder = recorder
        self.scheduler = scheduler
        self.rules = rules
        self.cleaner = cleaner
        self.delivery = delivery
        self.history = history
        self.targetProbe = targetProbe
        self.settings = settings
        self.dictionary = dictionary
        self.clipboardText = clipboardText
        self.readScreenVocabulary = readScreenVocabulary
        self.clock = clock
        self.modelAvailable = modelAvailable
        self.autoPasteAllowed = autoPasteAllowed
        self.onSessionEnded = onSessionEnded
        self.onPipelineEnded = onPipelineEnded
        self.captureBoundary = captureBoundary
        self.configuration = configuration
        self.feedback = feedback
    }

    // MARK: - Public API

    /// Consumes hotkey intents until the stream ends.
    public func run(_ intents: AsyncStream<DictationIntent>) async {
        for await intent in intents {
            await handle(intent)
        }
    }

    /// Handles one intent. Long work (transcription, cleanup, delivery) runs in a pipeline task so
    /// a later `.cancel` or `.start` is handled immediately.
    public func handle(_ intent: DictationIntent) async {
        switch intent {
        case .start(let at):
            await start(at: at)
        case .continueHandsFree:
            await continueHandsFree()
        case .stop(let at):
            await stop(at: at)
        case .cancel(let at, let discard):
            await cancel(at: at, discard: discard)
        case .mute(let muted, let at):
            await mute(muted, at: at)
        case .cancelArmed, .pasteLastShortcut:
            // UI signals carried on the intent stream; the app layer reacts to them.
            break
        }
    }

    /// Menu-driven start/stop. A manual start records in hands-free mode until stopped.
    public func toggleManual() async {
        if recording == nil {
            await start(at: clock.now(), provisional: false)
            await continueHandsFree()
        } else {
            await stop(at: clock.now())
        }
    }

    /// Menu-driven cancel (no hotkey needed): discards the recording or in-flight dictation.
    public func cancelManual() async {
        guard recording != nil || state.isBusy else { return }
        await cancel(at: clock.now(), discard: false)
    }

    /// Re-delivers the latest result into the current frontmost app after the same safety gates.
    @discardableResult
    public func pasteLast() async -> DeliveryOutcome? {
        guard let text = await recoverableText() else { return nil }
        return await paste(text)
    }

    /// Pastes an earlier dictation (Paste Last picker) into the current frontmost app after the
    /// same safety gates as Paste Last. A refused guard surfaces as `.held` in the HUD.
    @discardableResult
    public func paste(_ text: String) async -> DeliveryOutcome? {
        guard !text.isEmpty else { return nil }
        guard await autoPasteAllowed() else {
            // Copy mode: the same request copies instead (manual ⌘V).
            let copied = await delivery.copyForRecovery(text)
            if recording == nil, !state.isBusy {
                if copied {
                    setState(.copied, transient: configuration.heldStateDuration)
                } else {
                    setState(.held(.copyFailed), transient: configuration.heldStateDuration)
                }
            }
            return copied ? nil : .held(.copyFailed)
        }
        let outcome = await delivery.pasteLast(text)
        if case .held(let reason) = outcome, recording == nil, !state.isBusy {
            setState(.held(reason), transient: configuration.heldStateDuration)
        }
        return outcome
    }

    /// Copies the latest result to the clipboard (explicit user action, no transient markers).
    @discardableResult
    public func copyLast() async -> Bool {
        guard let text = await recoverableText() else { return false }
        return await copyShowingResult(text)
    }

    /// Copies arbitrary earlier text (Paste Last picker, history) as an explicit user action.
    @discardableResult
    public func copy(_ text: String) async -> Bool {
        guard !text.isEmpty else { return false }
        return await copyShowingResult(text)
    }

    /// Copies and, when nothing else is on screen, confirms it ("Copied — press ⌘V") or reports
    /// a clipboard failure in the HUD.
    private func copyShowingResult(_ text: String) async -> Bool {
        let copied = await delivery.copyForRecovery(text)
        if recording == nil, !state.isBusy {
            setState(copied ? .copied : .held(.copyFailed), transient: configuration.heldStateDuration)
        }
        return copied
    }

    public func clearHistory() async throws {
        let sequence = lastResultSequence
        try await history.deleteAll()
        if lastResultSequence == sequence { lastResult = nil }
    }

    public func hasRecoverableResult() async -> Bool {
        await recoverableText() != nil
    }

    /// Dismisses a transient/held state.
    public func dismiss() {
        switch state {
        case .held, .copied, .noSpeech, .failed, .modelMissing: setState(.idle)
        default: break
        }
    }

    /// A new stream that yields the current state immediately and every change afterwards.
    public func stateUpdates() -> AsyncStream<DictationState> {
        let (stream, continuation) = AsyncStream<DictationState>.makeStream(bufferingPolicy: .bufferingNewest(32))
        let id = UUID()
        observers[id] = continuation
        continuation.yield(state)
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            Task { await self.removeObserver(id) }
        }
        return stream
    }

    /// State and HUD-only text share one stream so a delayed preview cannot appear in a later job.
    public func presentationUpdates() -> AsyncStream<DictationPresentation> {
        let (stream, continuation) = AsyncStream<DictationPresentation>.makeStream(bufferingPolicy: .bufferingNewest(32))
        let id = UUID()
        presentationObservers[id] = continuation
        continuation.yield(.init(state: state, preview: preview))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removePresentationObserver(id) }
        }
        return stream
    }

    /// Waits until every in-flight pipeline has finished (tests and orderly shutdown).
    public func awaitPendingWork() async {
        while let entry = pipelines.first {
            await entry.value.value
            pipelines.removeValue(forKey: entry.key)
        }
    }

    // MARK: - Intents

    private func start(at: HostTime, provisional: Bool = true) async {
        guard recording == nil else {
            LVLog.app.debug("dictation start ignored: already recording")
            return
        }
        // Reserve the new job before any suspension: an in-flight job becomes non-current right
        // now (rapid repeat), so its pipeline cannot report "session ended" for this new session
        // while we wait below (Neon re-review #3). A cancel during the waits tombstones it.
        let job = JobID()
        let sequence = nextSequence
        nextSequence += 1
        currentJob = job
        captureBoundary(job, at, true)
        defer {
            if recording?.job != job && finishing[job] == nil {
                captureBoundary(job, clock.now(), false)
            }
        }

        guard await modelAvailable() else {
            // A cancel or newer start during the check owns the state now.
            guard currentJob == job, !tombstones.contains(job) else { return }
            currentJob = nil
            feedback?.play(.error, job: job)
            setState(.modelMissing, transient: configuration.heldStateDuration)
            onSessionEnded()
            return
        }
        // Let any previous job's release tail finish before the recorder starts a new job.
        for pending in finishing.values { _ = await pending.value }
        guard currentJob == job, recording == nil, !tombstones.contains(job) else { return }
        idleTask?.cancel()
        idleTask = nil

        let target = await targetProbe()
        guard currentJob == job, recording == nil, !tombstones.contains(job) else { return }
        recording = ActiveRecording(job: job, sequence: sequence, mode: .pushToTalk, muted: false, target: target)
        setState(.recording(mode: .pushToTalk, muted: false))
        if let target { startScreenRead(for: job, target: target) }
        LVLog.app.info("dictation start job=\(job.description, privacy: .public)")

        do {
            try await recorder.begin(job, pressedAt: at, provisional: provisional)
            if tombstones.contains(job) {
                // Cancelled while the device was starting: make sure nothing is kept.
                await recorder.cancel(job)
            } else {
                startLiveRecognition(job)
                if let deadline = await recorder.recordingDeadline(job), recording?.job == job {
                    deadlineTask = Task { [weak self, clock] in
                        try? await Task.sleep(for: .seconds(max(0, deadline.seconds(since: clock.now()))))
                        guard !Task.isCancelled else { return }
                        await self?.finishAtLimit(job, deadline: deadline)
                    }
                }
            }
        } catch {
            guard recording?.job == job else { return }
            recording = nil
            dropScreenRead(job)
            if currentJob == job { currentJob = nil }
            let code = Self.code(for: error)
            feedback?.play(.error, job: job)
            LVLog.app.error("dictation begin failed code=\(code, privacy: .public)")
            setState(.failed(code), transient: configuration.transientStateDuration)
            onSessionEnded()
            scheduleRecorderIdle()
        }
    }

    private func startScreenRead(for job: JobID, target: DeliveryTarget) {
        if let existing = screenRead {
            guard existing.job != job else { return }
            existing.task.cancel()
            screenRead = nil
        }
        let task = Task { [settings, dictionary, autoPasteAllowed, readScreenVocabulary, targetProbe] in
            defer {
                if screenRead?.job == job { screenRead = nil }
            }
            guard await settings().screenVocabulary, !Task.isCancelled, await autoPasteAllowed(),
                  !Task.isCancelled else { return }
            let known = await dictionary()
            guard !Task.isCancelled, await targetProbe() == target, !Task.isCancelled else { return }
            let read = Task.detached {
                Task.isCancelled ? [] : readScreenVocabulary(target, known)
            }
            let terms = await withTaskCancellationHandler {
                await read.value
            } onCancel: {
                read.cancel()
            }
            guard !Task.isCancelled, recording?.job == job || finishing[job] != nil else { return }
            screenTerms[job] = terms
        }
        screenRead = (job, task)
    }

    private func dropScreenRead(_ job: JobID) {
        if screenRead?.job == job {
            screenRead?.task.cancel()
            screenRead = nil
        }
        screenTerms[job] = nil
    }

    private func continueHandsFree() async {
        guard var active = recording else { return }
        active.mode = .handsFree
        recording = active
        setState(.recording(mode: .handsFree, muted: active.muted))
        await recorder.markIntentional(active.job)
    }

    private func mute(_ muted: Bool, at: HostTime) async {
        guard var active = recording else { return }
        active.muted = muted
        recording = active
        stopLiveRecognition()
        setState(.recording(mode: active.mode, muted: muted))
        await recorder.setMuted(muted, at: at, job: active.job)
        if !muted { startLiveRecognition(active.job) }
    }

    private func startLiveRecognition(_ job: JobID) {
        guard recording?.job == job, recording?.muted == false, liveTask == nil else { return }
        liveTask = Task { [weak self] in
            await self?.recognizeLive(job)
        }
    }

    private func stopLiveRecognition() {
        liveTask?.cancel()
        liveTask = nil
        preview = nil
    }

    private func recognizeLive(_ job: JobID) async {
        let maximumSamples = 8 * CanonicalAudio.sampleRateInt
        var previousEnd: HostTime?
        var previousPhrase: String?
        var detector = SpokenStop()
        while !Task.isCancelled {
            let enabled = await settings().desktopLabs
            guard !Task.isCancelled, recording?.job == job, recording?.muted == false else { return }
            guard enabled[.liveDictation] || enabled[.spokenStop] else {
                stopLiveRecognition()
                publishPresentation()
                return
            }
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled,
                  enabled[.liveDictation] || recording?.mode == .handsFree,
                  let audio = await recorder.recentAudio(job, maximumSamples: maximumSamples),
                  !Task.isCancelled, audio.duration >= 1.5 else { continue }
            let end = audio.contiguousEnd
            guard previousEnd.map({ end > $0 }) ?? true, LevelGate(audio.samples).passes else { continue }
            previousEnd = end
            let result = try? await scheduler.transcribe(audio, job: JobID(), priority: .preview,
                                                        options: ASROptions(allowLongForm: false))
            guard !Task.isCancelled, recording?.job == job, recording?.muted == false else { return }
            let current = await settings()
            guard !Task.isCancelled, let active = recording, active.job == job, !active.muted else { return }
            let phrase = current.desktopLabs[.spokenStop] && active.mode == .handsFree
                ? OutputRules.resolve(RuleContext(dictionary: [], targetBundleID: active.target?.bundleID, output: current.output)).stopPhrase
                : ""
            if previousPhrase != phrase || result == nil { detector = SpokenStop() }
            previousPhrase = phrase
            if let result, let command = detector.observe(result, in: audio, phrase: phrase),
               let latest = await recorder.recentAudio(job, maximumSamples: maximumSamples),
               !Task.isCancelled, recording?.job == job, recording?.muted == false,
               latest.start <= command.start,
               clock.now().seconds(since: latest.contiguousEnd) <= 1,
               SpokenStop.isQuiet(after: command.end, in: latest) {
                await stop(at: latest.contiguousEnd, spokenPhrase: phrase)
                return
            }
            guard !Task.isCancelled, recording?.job == job, recording?.muted == false else { return }
            let text = current.desktopLabs[.liveDictation] && result?.rejectedAsSilence == false
                ? result.map { String(OutputTransforms.trimStopPhrase($0.text, phrase: phrase).suffix(300)) }
                : nil
            if preview != text {
                preview = text
                publishPresentation()
            }
        }
    }

    private func finishAtLimit(_ job: JobID, deadline: HostTime) async {
        guard recording?.job == job else { return }
        onSessionEnded()
        await stop(at: deadline)
    }

    private func stop(at: HostTime, spokenPhrase: String? = nil) async {
        guard let active = recording else { return }
        deadlineTask?.cancel()
        deadlineTask = nil
        recording = nil
        stopLiveRecognition()
        setState(.transcribing)

        // `finish` waits for the adaptive release tail. It runs inside the pipeline task so a
        // following `.cancel` or rapid-repeat `.start` is handled immediately by `run`.
        let job = active.job
        let sequence = active.sequence
        let target = active.target
        let recorder = self.recorder
        let finish = Task { () -> Result<AudioSpan, any Error> in
            // The hotkey only emits stop after an intentional capture.
            if !Task.isCancelled { await recorder.markIntentional(job) }
            // Cancelled together with the pipeline (see `cancel`).
            do {
                if spokenPhrase != nil { return .success(try await recorder.finishImmediately(job, at: at)) }
                return .success(try await recorder.finish(job, releasedAt: at))
            } catch { return .failure(error) }
        }
        finishing[job] = finish
        let task = Task {
            await self.finishAndProcess(job: job, sequence: sequence, finish: finish, target: target, spokenPhrase: spokenPhrase)
        }
        pipelines[job] = task
    }

    private func finishAndProcess(job: JobID, sequence: Int, finish: Task<Result<AudioSpan, any Error>, Never>, target: DeliveryTarget?, spokenPhrase: String?) async {
        let finished = await finish.value
        captureBoundary(job, clock.now(), false)
        finishing[job] = nil
        let terms = screenTerms.removeValue(forKey: job) ?? []
        dropScreenRead(job)
        let span: AudioSpan
        switch finished {
        case .success(let value):
            span = value
        case .failure(let error):
            if !tombstones.contains(job), isCurrent(job) {
                let code = Self.code(for: error)
                feedback?.play(.error, job: job)
                LVLog.app.error("dictation finish failed code=\(code, privacy: .public)")
                setState(.failed(code), transient: configuration.transientStateDuration)
            }
            endPipeline(job, externallyStopped: spokenPhrase != nil)
            return
        }
        if tombstones.contains(job) {
            endPipeline(job, externallyStopped: spokenPhrase != nil)
            return
        }
        await process(job: job, sequence: sequence, span: span, target: target, screenTerms: terms, spokenPhrase: spokenPhrase)
    }

    /// Called exactly once when a job's pipeline ends (any outcome). If that job is still the
    /// current one and nothing new is recording, the session is over: clear `currentJob` and tell
    /// the hotkey monitor, so it leaves its finalizing state and stops swallowing Escape.
    private func endPipeline(_ job: JobID, externallyStopped: Bool) {
        pipelines[job] = nil
        if currentJob == job, recording == nil {
            currentJob = nil
            if externallyStopped { onSessionEnded() }
            onPipelineEnded()
        }
        scheduleRecorderIdle()
    }

    private func cancel(at: HostTime, discard: Bool) async {
        deadlineTask?.cancel()
        deadlineTask = nil
        var jobs: [JobID] = []
        if let active = recording {
            jobs.append(active.job)
            recording = nil
        }
        if let current = currentJob, !jobs.contains(current) {
            jobs.append(current)
        }
        guard !jobs.isEmpty else {
            dismiss()
            return
        }
        // Tombstone first, before any await.
        stopLiveRecognition()
        for job in jobs {
            dropScreenRead(job)
            addTombstone(job)
            pipelines[job]?.cancel()
            finishing[job]?.cancel()
        }
        currentJob = nil
        setState(.idle)
        LVLog.app.info("dictation cancel jobs=\(jobs.count, privacy: .public) discard=\(discard, privacy: .public)")
        for job in jobs {
            feedback?.retractStart(for: job)
        }
        if !discard { feedback?.play(.cancel, job: jobs.first) }
        for job in jobs {
            await recorder.cancel(job)
            captureBoundary(job, clock.now(), false)
            await scheduler.cancel(job)
        }
        scheduleRecorderIdle()
    }

    // MARK: - Pipeline

    private func process(job: JobID, sequence: Int, span: AudioSpan, target: DeliveryTarget?, screenTerms: [String], spokenPhrase: String?) async {
        defer { endPipeline(job, externallyStopped: spokenPhrase != nil) }
        guard !tombstones.contains(job), !Task.isCancelled else { return }

        // Measure the unpadded clip; pauses and the silence added for short clips should
        // never lower a whole-clip RMS enough to reject a quiet utterance.
        guard LevelGate(span.samples).passes else {
            if isCurrent(job) { setState(.noSpeech, transient: configuration.transientStateDuration) }
            return
        }
        let vocabulary = await dictionary()
        guard !tombstones.contains(job), !Task.isCancelled else { return }
        let minimumSamples = CanonicalAudio.sampleRateInt * 3 / 2  // Hex src/dictation.rs.
        let input: AudioSpan
        if span.samples.count < minimumSamples {
            let padded = span.samples + Array(repeating: Float.zero, count: minimumSamples - span.samples.count)
            input = AudioSpan(samples: padded, start: span.start, gaps: span.gaps, muteRanges: span.muteRanges)
        } else {
            input = span
        }

        // Every pause piece reaches the decoder, including a soft final word the detector
        // might miss (Hex src/transcription/engine/pause_chunks.rs, #3502).
        let currentSettings = await settings()
        let ruleContextBase = RuleContext(dictionary: vocabulary, targetBundleID: target?.bundleID, output: currentSettings.output)
        let saved = OutputRules.resolve(ruleContextBase).replacements.map(\.replacement).filter { !$0.isEmpty }
        let contextualTerms = ScreenVocabulary.biasTerms(saved: saved, screen: screenTerms)
        let options = ASROptions(silenceRMSThreshold: 0, seamTerms: saved + screenTerms, screenTerms: contextualTerms)
        let result: ASRResult
        do {
            let decoded = try await scheduler.transcribe(input, job: job, priority: .dictation, options: options)
            guard !tombstones.contains(job), !Task.isCancelled else { return }
            result = QuietPieceTranscript.filter(decoded, unheard: QuietPieceAudio.heardNothing(span.samples[...]))
        } catch {
            guard !tombstones.contains(job), isCurrent(job) else { return }
            if Self.isCancellation(error) {
                setState(.idle)
            } else if let modelError = error as? ModelError, Self.isMissingModel(modelError) {
                feedback?.play(.error, job: job)
                LVLog.app.error("dictation model missing")
                setState(.modelMissing, transient: configuration.heldStateDuration)
            } else {
                let code = Self.code(for: error)
                feedback?.play(.error, job: job)
                LVLog.app.error("dictation transcribe failed code=\(code, privacy: .public)")
                setState(.failed(code), transient: configuration.transientStateDuration)
            }
            return
        }
        guard !tombstones.contains(job) else { return }

        // 2. Silence never pastes.
        if result.rejectedAsSilence || result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if isCurrent(job) { setState(.noSpeech, transient: configuration.transientStateDuration) }
            return
        }

        // 3. Deterministic rules (pure).
        let outputSettings = await settings()
        var ruleContext = RuleContext(dictionary: vocabulary, targetBundleID: target?.bundleID, output: outputSettings.output)
        let resolved = OutputRules.resolve(ruleContext)
        var raw = result.text
        if let spokenPhrase, spokenPhrase != resolved.stopPhrase {
            raw = OutputTransforms.trimStopPhrase(raw, phrase: spokenPhrase)
        }
        let usesClipboard = OutputTransforms.containsPhrase(raw, phrase: resolved.clipboardPhrase)
        if usesClipboard { ruleContext.clipboardText = await clipboardText() }
        guard !tombstones.contains(job) else { return }
        let deterministic = rules.apply(raw, context: ruleContext)
        if deterministic.isEmpty {
            if isCurrent(job) { setState(.noSpeech, transient: configuration.transientStateDuration) }
            return
        }

        guard isCurrent(job) else {
            await record(job: job, sequence: sequence, raw: result.text, finalText: rules.finalize(deterministic, context: ruleContext), cleanupApplied: false, outcome: DictationOutcomeCode.superseded, audio: span, targetBundleID: target?.bundleID)
            return
        }

        // 4. Optional cleanup; any non-cleaned outcome keeps the deterministic text. Skipped when
        //    the style or per-app rule forbids it, or clipboard text was pasted in (never rewritten).
        var finalText = deterministic
        var cleanupApplied = false
        let cleanupAllowed = resolved.allowsAICleanup && !(usesClipboard && ruleContext.clipboardText != nil)
        if currentSettings.appleIntelligenceCleanup, cleanupAllowed, isCurrent(job) {
            setState(.cleaning)
            let deadline = ContinuousClock.now.advanced(by: configuration.cleanupTimeout)
            let outcome = await cleaner.clean(deterministic, context: ruleContext, deadline: deadline)
            if case .cleaned(let cleaned) = outcome, !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finalText = cleaned
                cleanupApplied = true
            }
        }
        // 4b. Post-cleanup transforms (signature line) the model never sees.
        finalText = rules.finalize(finalText, context: ruleContext)
        guard !tombstones.contains(job) else { return }
        guard isCurrent(job) else {
            await record(job: job, sequence: sequence, raw: result.text, finalText: finalText, cleanupApplied: cleanupApplied, outcome: DictationOutcomeCode.superseded, audio: span, targetBundleID: target?.bundleID)
            return
        }

        // 5a. Copy mode (default, no Accessibility): clipboard only, then a manual ⌘V. The result
        // is recorded first so a clipboard failure never loses it (Copy Last / history).
        guard await autoPasteAllowed() else {
            guard isCurrent(job) else { return }
            setState(.delivering)
            let copied = await delivery.copyForRecovery(finalText)
            let code = copied ? DictationOutcomeCode.copied : DictationOutcomeCode.held(.copyFailed)
            await record(job: job, sequence: sequence, raw: result.text, finalText: finalText, cleanupApplied: cleanupApplied, outcome: code, audio: span, targetBundleID: target?.bundleID)
            if isCurrent(job) {
                feedback?.play(copied ? .done : .error, job: job)
                setState(copied ? .copied : .held(.copyFailed), transient: configuration.heldStateDuration)
            }
            LVLog.app.info("dictation done job=\(job.description, privacy: .public) copied=\(copied, privacy: .public)")
            return
        }

        // 5b. Guarded delivery (enhanced mode).
        guard let target else {
            await record(job: job, sequence: sequence, raw: result.text, finalText: finalText, cleanupApplied: cleanupApplied, outcome: DictationOutcomeCode.held(.targetGone), audio: span, targetBundleID: target?.bundleID)
            if isCurrent(job) {
                feedback?.play(.error, job: job)
                setState(.held(.targetGone), transient: configuration.heldStateDuration)
            }
            return
        }
        setState(.delivering)
        let outcome = await delivery.deliver(finalText, job: job, to: target, allowCorrectionLearning: !usesClipboard, isCurrent: { [weak self] in
            guard let self else { return false }
            return await self.isCurrent(job)
        }, onPastePosted: { [weak self] in
            await self?.didPostPaste(for: job)
        })

        switch outcome {
        case .pasted:
            if isCurrent(job) { feedback?.play(.done, job: job) }
            await record(job: job, sequence: sequence, raw: result.text, finalText: finalText, cleanupApplied: cleanupApplied, outcome: DictationOutcomeCode.pasted, audio: span, targetBundleID: target.bundleID)
            if isCurrent(job) { setState(.idle) }
        case .held(let reason):
            await record(job: job, sequence: sequence, raw: result.text, finalText: finalText, cleanupApplied: cleanupApplied, outcome: DictationOutcomeCode.held(reason), audio: span, targetBundleID: target.bundleID)
            if isCurrent(job) {
                feedback?.play(.error, job: job)
                setState(.held(reason), transient: configuration.heldStateDuration)
            }
        case .cancelled:
            if tombstones.contains(job) { return }
            // Superseded between the fence checks: keep for Paste Last, never paste.
            await record(job: job, sequence: sequence, raw: result.text, finalText: finalText, cleanupApplied: cleanupApplied, outcome: DictationOutcomeCode.superseded, audio: span, targetBundleID: target.bundleID)
        }
        LVLog.app.info("dictation done job=\(job.description, privacy: .public)")
    }

    private func record(job: JobID, sequence: Int, raw: String, finalText: String, cleanupApplied: Bool, outcome: String, audio: AudioSpan, targetBundleID: String?) async {
        // Only the newest job's result is offered by Paste Last.
        if sequence > lastResultSequence {
            lastResultSequence = sequence
            lastResult = DictationResultRecord(job: job, rawText: raw, finalText: finalText, cleanupApplied: cleanupApplied, outcome: outcome)
        }
        let current = await settings()
        guard current.historyRetentionDays != DictationRetention.off else { return }
        let entry = DictationEntry(rawText: raw, finalText: finalText, cleanupApplied: cleanupApplied, outcome: outcome, durationSeconds: audio.duration, targetBundleID: targetBundleID)
        do {
            if current.retainDictationAudio {
                try await history.append(entry, audio: audio)
            } else {
                try await history.append(entry)
            }
        } catch {
            LVLog.storage.error("history append failed code=\(Self.code(for: error), privacy: .public)")
        }
    }

    // MARK: - Helpers

    private func isCurrent(_ job: JobID) -> Bool {
        currentJob == job && !tombstones.contains(job)
    }

    private func addTombstone(_ job: JobID) {
        guard tombstones.insert(job).inserted else { return }
        tombstoneOrder.append(job)
        // Bounded. Pruning an old tombstone is safe: a pruned job is never current again
        // (currentJob only ever takes fresh JobIDs), so it still cannot paste.
        if tombstoneOrder.count > 256 {
            let old = tombstoneOrder.removeFirst()
            if pipelines[old] == nil { tombstones.remove(old) }
        }
    }

    private func recoverableText() async -> String? {
        if let lastResult { return lastResult.finalText }
        guard await settings().historyRetentionDays != DictationRetention.off else { return nil }
        if let entry = try? await history.last() { return entry.finalText }
        return nil
    }

    private func didPostPaste(for job: JobID) {
        if isCurrent(job) { setState(.delivered) }
    }

    private func setState(_ newState: DictationState, transient: Duration? = nil) {
        state = newState
        stateGeneration &+= 1
        for continuation in observers.values { continuation.yield(newState) }
        publishPresentation()
        if let transient {
            let generation = stateGeneration
            Task { [weak self] in
                try? await Task.sleep(for: transient)
                await self?.expireTransient(generation)
            }
        }
    }

    private func expireTransient(_ generation: Int) {
        if generation == stateGeneration { setState(.idle) }
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }

    private func removePresentationObserver(_ id: UUID) {
        presentationObservers[id] = nil
    }

    private func publishPresentation() {
        let presentation = DictationPresentation(state: state, preview: preview)
        for continuation in presentationObservers.values { continuation.yield(presentation) }
    }

    private func scheduleRecorderIdle() {
        guard recording == nil, pipelines.isEmpty else { return }
        idleTask?.cancel()
        guard let delay = configuration.recorderIdleDelay else { return }
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.releaseRecorderIfIdle()
        }
    }

    private func releaseRecorderIfIdle() async {
        guard recording == nil, pipelines.isEmpty else { return }
        await recorder.idle()
    }

    static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let inference = error as? InferenceError, inference == .cancelled { return true }
        return false
    }

    static func isMissingModel(_ error: ModelError) -> Bool {
        switch error {
        case .notProvisioned, .missingFile, .sizeMismatch, .hashMismatch, .unexpectedFile, .unsafePath:
            return true
        case .manifestInvalid, .loadFailed, .contractViolation, .unavailable:
            return false
        }
    }

    /// Non-sensitive error code: domain + enum case name, never associated values.
    static func code(for error: any Error) -> String {
        switch error {
        case let e as CaptureError: return "capture.\(caseName(e))"
        case let e as ModelError: return "model.\(caseName(e))"
        case let e as InferenceError: return "inference.\(caseName(e))"
        case let e as StorageError: return "storage.\(caseName(e))"
        case is CancellationError: return "cancelled"
        default: return "unknown"
        }
    }

    static func caseName(_ value: Any) -> String {
        let description = String(describing: value)
        return description.split(separator: "(", maxSplits: 1).first.map(String.init) ?? description
    }
}
