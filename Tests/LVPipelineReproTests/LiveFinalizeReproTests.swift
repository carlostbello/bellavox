import CryptoKit
import Foundation
import LVCore
import LVDiarization
import LVInference
import LVMeetings
import LVModelAssets
import LVParakeet
import LVStorage
import LVTestSupport
import Testing

// Controlled reproduction of "finalize fails with live transcription on, succeeds with it off".
//
// Everything is the production pipeline except the audio source: synthetic, non-private
// speech-like audio (`SyntheticSpeech`) is paced into a real `MeetingSession` through a scripted
// `MeetingCapturing`, written by the real `CAFTrackWriter` into a real `FileMeetingStore` on a
// fresh temporary data root. The ON arm runs the real `RollingTranscriber` (real scheduler, real
// Parakeet, real draft storage); Stop follows `AppModel.stopMeeting` (drain capture, then finish the live draft); then the real `MeetingFinalizer` runs on the real
// `InferenceScheduler` with the pinned Parakeet and Sortformer weights.
//
// Opt-in only: `LV_REPRO=1 LV_MODELS_DIR=<models root>`; trials from `LV_REPRO_TRIALS`
// (comma-separated `arm:seconds:speed:stop:seed`, e.g. `off:1722:8:idle:7,on:1722:8:inflight:7`)
// and a JSON report per trial in `LV_REPRO_OUT`. No user audio or user data root is touched.

enum ReproEnvironment {
    static let env = ProcessInfo.processInfo.environment
    static var enabled: Bool { env["LV_REPRO"] == "1" && (env["LV_MODELS_DIR"]?.isEmpty == false) }
    static var trials: [Trial] { (env["LV_REPRO_TRIALS"] ?? "").split(separator: ",").compactMap { Trial(String($0)) } }
    static var outDir: URL {
        URL(fileURLWithPath: env["LV_REPRO_OUT"] ?? NSTemporaryDirectory(), isDirectory: true)
    }
    static var manifestURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Support/ModelManifest.json")
    }
}

struct Trial: Sendable, CustomStringConvertible {
    enum Stop: String, Sendable {
        /// Stop once the live draft has caught up (no unit in flight is expected).
        case idle
        /// Stop the moment a live ASR unit is in flight on the scheduler.
        case inflight
        /// Stop immediately after the last audio chunk is delivered, without waiting.
        case immediate
    }

    var live: Bool
    var seconds: Double
    var speed: Double
    var stop: Stop
    var seed: UInt64
    /// Read the document and draft in a loop (what MCP/lvtool do) during Stop and finalize.
    var concurrentReads: Bool

    init?(_ text: String) {
        let parts = text.split(separator: ":").map(String.init)
        guard parts.count >= 5, let seconds = Double(parts[1]), let speed = Double(parts[2]),
              let stop = Stop(rawValue: parts[3]), let seed = UInt64(parts[4].drop(while: { !$0.isNumber })) else { return nil }
        live = parts[0] == "on"
        self.seconds = seconds
        self.speed = speed
        self.stop = stop
        self.seed = seed
        concurrentReads = parts.count > 5 && parts[5] == "reads"
    }

    var description: String { "\(live ? "on" : "off")-\(Int(seconds))s-x\(speed)-\(stop.rawValue)-s\(seed)\(concurrentReads ? "-reads" : "")" }
}

/// Synthetic two-track meeting: the microphone carries the local talker plus speaker bleed of
/// the remote side (like a laptop without headphones); system audio carries two remote talkers.
enum SyntheticMeeting {
    static func tracks(seconds: Double, seed: UInt64) -> (microphone: [Float], system: [Float]) {
        // `LV_REPRO_AUDIO=<dir>` with `mic.s16` / `system.s16` (16 kHz mono Int16, generated
        // locally with macOS text-to-speech from made-up text): realistic speech, still non-private.
        if let dir = ReproEnvironment.env["LV_REPRO_AUDIO"], !dir.isEmpty {
            let n = Int(seconds * CanonicalAudio.sampleRate)
            func load(_ name: String) -> [Float] {
                let data = (try? Data(contentsOf: URL(fileURLWithPath: dir).appendingPathComponent(name))) ?? Data()
                var out = [Float](repeating: 0, count: n)
                data.withUnsafeBytes { raw in
                    let values = raw.bindMemory(to: Int16.self)
                    for i in 0..<min(n, values.count) { out[i] = Float(Int16(littleEndian: values[i])) / 32768 }
                }
                return out
            }
            var mic = load("mic.s16")
            let system = load("system.s16")
            let delay = Int(0.04 * CanonicalAudio.sampleRate)
            for i in delay..<n { mic[i] += 0.12 * system[i - delay] }
            return (mic, system)
        }
        let remote = SyntheticSpeech.conversation([.mid, .high], seconds: seconds, seed: seed)
        var local = SyntheticSpeech.conversation([.low], seconds: seconds, seed: seed &+ 101).mix
        // Delayed, attenuated bleed of the far end (echo the finalizer and rolling both handle).
        let delay = Int(0.04 * CanonicalAudio.sampleRate)
        for i in delay..<min(local.count, remote.mix.count) { local[i] += 0.12 * remote.mix[i - delay] }
        return (local, remote.mix)
    }
}

/// Feeds both tracks in 100 ms chunks at `speed` x real time, with chunk timestamps on the
/// session's clock. Finishes the stream on `stop()` like the real capture engine.
actor PacedCapture: MeetingCapturing {
    let microphone: [Float]
    let system: [Float]
    let origin: HostTime
    let speed: Double
    private var continuation: AsyncStream<SourcedCaptureEvent>.Continuation?
    private var feeder: Task<Void, Never>?
    private(set) var deliveredSamples = 0
    private(set) var finishedFeeding = false

    init(microphone: [Float], system: [Float], origin: HostTime, speed: Double) {
        self.microphone = microphone
        self.system = system
        self.origin = origin
        self.speed = speed
    }

    func start(sources: Set<CaptureSourceID>) async throws -> AsyncStream<SourcedCaptureEvent> {
        let (stream, continuation) = AsyncStream<SourcedCaptureEvent>.makeStream()
        self.continuation = continuation
        let mic = microphone, sys = system, origin = origin, speed = speed
        feeder = Task { [weak self] in
            let chunk = 1_600
            let clock = ContinuousClock()
            let begin = clock.now
            var index = 0
            while index < mic.count, !Task.isCancelled {
                let end = min(index + chunk, mic.count)
                let start = origin.adding(seconds: Double(index) / CanonicalAudio.sampleRate)
                continuation.yield(SourcedCaptureEvent(source: .microphone, event: .audio(PCMChunk(samples: Array(mic[index..<end]), start: start))))
                continuation.yield(SourcedCaptureEvent(source: .systemAudio, event: .audio(PCMChunk(samples: Array(sys[index..<end]), start: start))))
                index = end
                await self?.delivered(index)
                let due = begin + .seconds(Double(index) / CanonicalAudio.sampleRate / speed)
                if due > clock.now { try? await Task.sleep(until: due, clock: clock) }
            }
            await self?.markFinished()
        }
        return stream
    }

    private func delivered(_ count: Int) { deliveredSamples = count }
    private func markFinished() { finishedFeeding = true }

    func stop() async {
        feeder?.cancel()
        feeder = nil
        continuation?.finish()
        continuation = nil
    }
}

/// Pass-through scheduler that records live (rolling) ASR in flight, cancellations and every
/// error, so a trial can prove what was running at Stop. Behaviour is unchanged.
actor ObservingScheduler: InferenceScheduling {
    let inner: InferenceScheduler
    private(set) var inFlight: Set<JobID> = []
    private(set) var cancelled: [JobID] = []
    private(set) var liveCalls = 0
    private(set) var liveErrors: [String] = []
    private var liveJobs: Set<JobID> = []

    init(inner: InferenceScheduler) { self.inner = inner }

    func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority, options: ASROptions) async throws -> ASRResult {
        // Rolling units are the only callers with allowLongForm == false here.
        let live = !options.allowLongForm
        if live { liveCalls += 1; liveJobs.insert(job) }
        inFlight.insert(job)
        defer { inFlight.remove(job) }
        do {
            return try await inner.transcribe(audio, job: job, priority: priority, options: options)
        } catch {
            if live { liveErrors.append(Sanitize.error(error)) }
            throw error
        }
    }

    func diarize(_ audio: AudioSpan, job: JobID, options: DiarizationOptions, progress: @escaping @Sendable (Double) -> Void) async throws -> DiarizationResult {
        try await inner.diarize(audio, job: job, options: options, progress: progress)
    }

    func cancel(_ job: JobID) async {
        cancelled.append(job)
        await inner.cancel(job)
    }

    func prewarm(_ kinds: Set<ModelKind>) async { await inner.prewarm(kinds) }
    nonisolated func statusUpdates() -> AsyncStream<SchedulerStatus> { inner.statusUpdates() }
    func shutdown() async { await inner.shutdown() }
    func unloadDiarizer() async { await inner.unloadDiarizer() }

    var liveInFlight: Bool { !inFlight.isDisjoint(with: liveJobs) }
    func cancelledLiveInFlight() -> Bool { cancelled.contains { liveJobs.contains($0) } }
}

struct ReproEngineFactory: EngineFactory {
    let assets: ModelAssetStore
    func makeASR() throws -> any ASREngine { ParakeetEngine(component: try assets.verify(.asr)) }
    func makeDiarizer() throws -> any Diarizer { SortformerDiarizer(component: try assets.verify(.diarizer)) }
}

/// Content-free error descriptions (type and case, no paths or text).
enum Sanitize {
    static func error(_ error: any Error) -> String {
        let typeName = String(describing: type(of: error))
        var text = String(describing: error)
        if let open = text.firstIndex(of: "(") { text = String(text[..<open]) }
        // Stage diagnostics (where present) are designed to be content-free; keep them whole.
        let full = String(describing: error)
        if full.contains("stageFailed") { return "\(typeName).\(full)" }
        return "\(typeName).\(text)"
    }
}

struct TrialReport: Codable {
    var trial: String
    var build: String
    var live: Bool
    var audioSeconds: Double
    var feedSeconds: Double
    var trackSHA256: [String: String] = [:]
    var trackFrames: [String: Int64] = [:]
    var liveCalls = 0
    var liveErrors: [String] = []
    var liveInFlightAtStop = false
    var liveCancelledAtStop = false
    var draftRevision: Int?
    var draftSegments: Int?
    var draftStats: TranscriptStats?
    var draftCoveredSeconds: Double?
    var draftError: String?
    var draftIncomplete: Bool?
    var rollingStopSeconds = 0.0
    var sessionStopSeconds = 0.0
    var sessionIssues = 0
    var headerEnded = false
    var lockHeldAfterStop = true
    var concurrentReads = 0
    var concurrentReadErrors: [String] = []
    var finalizeSeconds = 0.0
    var outcome = "not run"
    var failure: String?
    var publishedSegments: Int?
    var publishedStats: TranscriptStats?
    var derivedPublished = false
    var draftKeptAfterFinalize: Bool?
}

struct TranscriptStats: Codable {
    let shortSegments: Int
    let unknownLabels: Int
    let overlapLabels: Int
    let turns: Int
    let lastSegmentEnd: Double?

    init(model: MeetingDocumentModel) {
        let segments = model.segments
        shortSegments = segments.count { $0.text.split(whereSeparator: \.isWhitespace).count <= 2 }
        unknownLabels = segments.count { if case .unknown = $0.attribution { true } else { false } }
        overlapLabels = segments.count { if case .overlap = $0.attribution { true } else { false } }
        turns = model.turns.count
        lastSegmentEnd = segments.map(\.end).max()
    }
}

@Suite("Live transcription vs finalize (synthetic, real pipeline)", .serialized)
struct LiveFinalizeReproTests {
    @Test(.enabled(if: ReproEnvironment.enabled), .timeLimit(.minutes(180)))
    func runTrials() async throws {
        let trials = ReproEnvironment.trials
        #expect(!trials.isEmpty, "set LV_REPRO_TRIALS")
        try FileManager.default.createDirectory(at: ReproEnvironment.outDir, withIntermediateDirectories: true)
        for (index, trial) in trials.enumerated() {
            let report = try await Self.run(trial)
            let data = try JSONEncoder.pretty.encode(report)
            try data.write(to: ReproEnvironment.outDir.appendingPathComponent(String(format: "%02d-", index) + trial.description + ".json"))
            print("REPRO \(trial) outcome=\(report.outcome) failure=\(report.failure ?? "-") draftSegments=\(report.draftSegments.map(String.init) ?? "-") inFlightAtStop=\(report.liveInFlightAtStop) finalize=\(String(format: "%.1f", report.finalizeSeconds))s")
        }
    }

    static func run(_ trial: Trial) async throws -> TrialReport {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lv-repro-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FileMeetingStore(paths: AppPaths(root: root))
        let manifest = try ModelAssetStore.loadManifest(from: ReproEnvironment.manifestURL)
        let modelsRoot = URL(fileURLWithPath: ReproEnvironment.env["LV_MODELS_DIR"]!, isDirectory: true)
        let assets = ModelAssetStore(manifest: manifest, searchRoots: [modelsRoot], allowCandidate: true)
        let real = InferenceScheduler(factory: ReproEngineFactory(assets: assets))
        let scheduler = ObservingScheduler(inner: real)
        defer { Task { await real.shutdown() } }

        let audio = SyntheticMeeting.tracks(seconds: trial.seconds, seed: trial.seed)
        let origin = HostTime(nanos: 50_000_000_000)
        let capture = PacedCapture(microphone: audio.microphone, system: audio.system, origin: origin, speed: trial.speed)
        let session = MeetingSession(store: store, capture: capture, clock: ManualClock(start: origin))
        var report = TrialReport(trial: trial.description, build: ReproEnvironment.env["LV_REPRO_BUILD"] ?? "?", live: trial.live, audioSeconds: trial.seconds, feedSeconds: trial.seconds / trial.speed)

        let id = try await session.start(title: "Synthetic repro", sources: [.microphone, .systemAudio])
        var rolling: RollingTranscriber?
        if trial.live {
            let header = try await store.loadDocument(id).header
            let transcriber = RollingTranscriber(store: store, scheduler: scheduler)
            await transcriber.start(meetingID: id, origin: header.origin, sources: header.sources)
            rolling = transcriber
        }

        // Feed the whole meeting (an `inflight` trial stops near the end, while feeding).
        if trial.stop == .inflight, trial.live {
            let target = Int(trial.seconds * 0.9 * CanonicalAudio.sampleRate)
            while await capture.deliveredSamples < target { try await Task.sleep(for: .milliseconds(20)) }
        } else {
            while await !capture.finishedFeeding { try await Task.sleep(for: .milliseconds(200)) }
        }
        switch trial.stop {
        case .immediate:
            break
        case .idle:
            // Let the live draft catch up (bounded), like a user who stops a little after.
            let deadline = ContinuousClock.now + .seconds(120)
            while trial.live, ContinuousClock.now < deadline {
                let covered = (try? await store.loadRolling(id))?.coveredSeconds ?? 0
                if covered >= trial.seconds - 15, await !scheduler.liveInFlight { break }
                try await Task.sleep(for: .milliseconds(250))
            }
        case .inflight:
            if trial.live {
                // Keep the live transcriber busy: wait for a unit in flight, then stop at once.
                let deadline = ContinuousClock.now + .seconds(120)
                while ContinuousClock.now < deadline, await !scheduler.liveInFlight {
                    try await Task.sleep(for: .milliseconds(2))
                }
            }
        }

        var readsTask: Task<(Int, [String]), Never>?
        if trial.concurrentReads {
            readsTask = Task {
                var reads = 0
                var errors: [String] = []
                while !Task.isCancelled {
                    do {
                        _ = try await store.loadDocument(id)
                        _ = try await store.loadRolling(id)
                        reads += 1
                    } catch {
                        errors.append(Sanitize.error(error))
                    }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                return (reads, errors)
            }
        }

        // App-equivalent Stop: capture closes and flushes its writers before live transcription finishes.
        report.liveInFlightAtStop = await scheduler.liveInFlight
        let clock = ContinuousClock()
        var started = clock.now
        let summary = try await session.stop()
        report.sessionStopSeconds = (clock.now - started).seconds
        started = clock.now
        if let rolling { _ = await rolling.stop() }
        report.rollingStopSeconds = (clock.now - started).seconds
        report.liveCancelledAtStop = await scheduler.cancelledLiveInFlight()
        report.sessionIssues = summary.issues.count
        report.headerEnded = summary.header.endedAt != nil
        report.lockHeldAfterStop = await store.isActiveLockHeld(id)
        for source in CaptureSourceID.allCases {
            let url = AppPaths(root: root).trackFile(id, source: source)
            if let data = try? Data(contentsOf: url) {
                report.trackSHA256[source.rawValue] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
            report.trackFrames[source.rawValue] = try await store.trackFrameCount(id, source: source)
        }
        if let draft = try await store.loadRolling(id) {
            report.draftRevision = draft.revision
            report.draftSegments = draft.segments.count
            report.draftStats = TranscriptStats(model: MeetingDocumentModel(document: try await store.loadDocument(id)))
            report.draftCoveredSeconds = draft.coveredSeconds
            report.draftError = draft.errorMessage
            report.draftIncomplete = draft.isIncomplete
        }
        report.liveCalls = await scheduler.liveCalls
        report.liveErrors = await scheduler.liveErrors

        // Finalize exactly as AppModel.finalize does (same scheduler the live path used).
        let finalizer = MeetingFinalizer(
            scheduler: scheduler, store: store,
            asrModel: ModelDescriptor(kind: .asr, assetSetId: manifest.assetSetId, componentId: "asr", revision: "repro"),
            diarizerModel: ModelDescriptor(kind: .diarizer, assetSetId: manifest.assetSetId, componentId: "diarizer", revision: "repro")
        )
        started = clock.now
        do {
            let transcript = try await finalizer.finalize(id)
            report.outcome = "published"
            report.publishedSegments = transcript.segments.count
            report.publishedStats = TranscriptStats(model: MeetingDocumentModel(document: try await store.loadDocument(id)))
        } catch {
            report.outcome = "failed"
            report.failure = Sanitize.error(error)
        }
        report.finalizeSeconds = (clock.now - started).seconds
        report.derivedPublished = await store.currentRunID(id) != nil
        if trial.live { report.draftKeptAfterFinalize = (try? await store.loadRolling(id)) != nil }
        if let readsTask {
            readsTask.cancel()
            let (reads, errors) = await readsTask.value
            report.concurrentReads = reads
            report.concurrentReadErrors = errors
        }
        return report
    }
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
