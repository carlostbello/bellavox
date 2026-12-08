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
    private(set) var liveSpans: [ReproSpan] = []
    private(set) var finalizeCalls = 0
    private var finalizing = false

    func beginFinalize() { finalizing = true }

    let origin: HostTime
    let tracks: [CaptureSourceID: [Float]]

    init(inner: InferenceScheduler, origin: HostTime, tracks: [CaptureSourceID: [Float]]) {
        self.inner = inner
        self.origin = origin
        self.tracks = tracks
    }

    /// Match scheduler input to its capture track. Cosine similarity ignores the uniform
    /// microphone gain. Compare only a bounded number of samples because clips can be 16 s.
    private func source(of audio: AudioSpan, start: Int) -> CaptureSourceID? {
        func similarity(to track: [Float]) -> Double {
            guard start >= 0, start + audio.samples.count <= track.count else { return -.infinity }
            var cross = 0.0, clipPower = 0.0, trackPower = 0.0
            for index in stride(from: 0, to: audio.samples.count, by: max(1, audio.samples.count / 257)) {
                let a = Double(audio.samples[index]), b = Double(track[start + index])
                cross += a * b
                clipPower += a * a
                trackPower += b * b
            }
            guard clipPower > 0, trackPower > 0 else { return -.infinity }
            return cross / sqrt(clipPower * trackPower)
        }
        let scores = tracks.mapValues(similarity)
        guard let best = scores.max(by: { $0.value < $1.value }), best.value >= 0.99 else { return nil }
        return best.key
    }

    func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority, options: ASROptions) async throws -> ASRResult {
        let live = !finalizing
        if live {
            liveCalls += 1
            liveJobs.insert(job)
            let start = Int((audio.start.seconds(since: origin) * CanonicalAudio.sampleRate).rounded())
            liveSpans.append(ReproSpan(source: source(of: audio, start: start), start: start, samples: audio.samples.count))
        } else {
            finalizeCalls += 1
        }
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

struct ReproSpan: Codable {
    let source: CaptureSourceID?
    let start: Int
    let samples: Int
    var end: Int { start + samples }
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
    var completeByTrack: [String: Bool]?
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
    var liveSpans: [ReproSpan]?
    var finalizeCalls: Int?
    var draftByTrack: [String: [TranscriptSegment]]?
    var finalByTrack: [String: [TranscriptSegment]]?
    var pauseMeeting: [String: PauseTrackMetrics]?
}

struct PauseTrackMetrics: Codable {
    let equalText: Bool?
    let equalBoundaries: Bool?
    let liveWER: Double?
    let finalWER: Double
    let liveSeams: Int
    let estimatedMidWordSeams: Int
    let hardOverlapSeams: Int

    init(draft: [TranscriptSegment]?, final: [TranscriptSegment], script: String,
         reference: [TranscriptSegment], spans: [ReproSpan], trackFrames: Int, cleanPCM: [Int16]) {
        func text(_ segments: [TranscriptSegment]) -> String { segments.map(\.text).joined(separator: " ") }
        equalText = draft.map { $0.map(\.text) == final.map(\.text) }
        equalBoundaries = draft.map {
            $0.count == final.count && zip($0, final).allSatisfy {
                $0.id == $1.id && $0.start == $1.start && $0.end == $1.end && $0.words == $1.words
            }
        }
        liveWER = draft.map { wordErrorRate(reference: script, hypothesis: text($0)) }
        finalWER = wordErrorRate(reference: script, hypothesis: text(final))
        let cuts = spans.filter { $0.end < trackFrames }
        let words = reference.flatMap(\.words)
        liveSeams = cuts.count
        // Use the same baseline offline word timing for both builds. TDT can stretch the
        // last word into silence, so also require audible clean TTS on both sides of the cut.
        let acousticWindow = CanonicalAudio.sampleRateInt / 100
        func audible(_ region: ArraySlice<Int16>) -> Bool {
            let meanSquare = region.reduce(0.0) { $0 + pow(Double($1) / 32_768, 2) } / Double(region.count)
            return meanSquare >= pow(10, -55.0 / 10)
        }
        estimatedMidWordSeams = cuts.count { cut in
            let edge = cut.end
            let time = Double(edge) / CanonicalAudio.sampleRate
            guard edge >= acousticWindow, edge + acousticWindow <= cleanPCM.count,
                  audible(cleanPCM[(edge - acousticWindow)..<edge]),
                  audible(cleanPCM[edge..<(edge + acousticWindow)]) else { return false }
            return words.contains { $0.start + 0.04 < time && time < $0.end - 0.04 }
        }
        hardOverlapSeams = zip(spans, spans.dropFirst()).count {
            $0.end - $1.start == 2 * CanonicalAudio.sampleRateInt
        }
    }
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
        defer { Task { await real.shutdown() } }

        let audio = SyntheticMeeting.tracks(seconds: trial.seconds, seed: trial.seed)
        let origin = HostTime(nanos: 50_000_000_000)
        let scheduler = ObservingScheduler(inner: real, origin: origin, tracks: [.microphone: audio.microphone, .systemAudio: audio.system])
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
            report.completeByTrack = draft.completeBySource.map { tracks in
                Dictionary(uniqueKeysWithValues: tracks.map { ($0.key.rawValue, $0.value) })
            }
            if ReproEnvironment.env["LV_REPRO_AUDIO"] != nil {
                report.draftByTrack = Self.byTrack(draft.segments)
            }
        }
        report.liveCalls = await scheduler.liveCalls
        report.liveErrors = await scheduler.liveErrors

        // Finalize exactly as AppModel.finalize does (same scheduler the live path used).
        let finalizer = MeetingFinalizer(
            scheduler: scheduler, store: store,
            asrModel: ModelDescriptor(kind: .asr, assetSetId: manifest.assetSetId, componentId: "asr", revision: "repro"),
            diarizerModel: ModelDescriptor(kind: .diarizer, assetSetId: manifest.assetSetId, componentId: "diarizer", revision: "repro")
        )
        await scheduler.beginFinalize()
        started = clock.now
        do {
            let transcript = try await finalizer.finalize(id)
            report.outcome = "published"
            report.publishedSegments = transcript.segments.count
            if ReproEnvironment.env["LV_REPRO_AUDIO"] != nil {
                report.finalByTrack = Self.byTrack(transcript.segments)
            }
            report.publishedStats = TranscriptStats(model: MeetingDocumentModel(document: try await store.loadDocument(id)))
        } catch {
            report.outcome = "failed"
            report.failure = Sanitize.error(error)
        }
        report.finalizeSeconds = (clock.now - started).seconds
        report.liveSpans = await scheduler.liveSpans
        report.finalizeCalls = await scheduler.finalizeCalls
        report.derivedPublished = await store.currentRunID(id) != nil
        report.pauseMeeting = try pauseMetrics(report)
        if trial.live, ReproEnvironment.env["LV_REPRO_EXPECT_REUSE"] == "1" {
            #expect(report.finalizeCalls == 0)
            let metrics = try #require(report.pauseMeeting)
            #expect(metrics.values.allSatisfy { $0.equalText == true && $0.equalBoundaries == true })
            #expect(metrics[CaptureSourceID.systemAudio.rawValue]?.hardOverlapSeams ?? 0 > 0)
        }
        if trial.live { report.draftKeptAfterFinalize = (try? await store.loadRolling(id)) != nil }
        if let readsTask {
            readsTask.cancel()
            let (reads, errors) = await readsTask.value
            report.concurrentReads = reads
            report.concurrentReadErrors = errors
        }
        return report
    }

    private static func pauseMetrics(_ report: TrialReport) throws -> [String: PauseTrackMetrics]? {
        guard let directory = ReproEnvironment.env["LV_REPRO_AUDIO"], let final = report.finalByTrack else { return nil }
        let folder = URL(fileURLWithPath: directory)
        let scripts: [CaptureSourceID: URL] = [
            .microphone: folder.appendingPathComponent("mic.txt"),
            .systemAudio: folder.appendingPathComponent("system.txt"),
        ]
        guard scripts.values.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { return nil }
        let reference: [String: [TranscriptSegment]]
        if let path = ReproEnvironment.env["LV_REPRO_SEAM_REFERENCE"] {
            let baseline = try JSONDecoder().decode(TrialReport.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            #expect(report.trackFrames == baseline.trackFrames)
            #expect(report.trackSHA256 == baseline.trackSHA256)
            reference = try #require(baseline.finalByTrack)
        } else {
            reference = final
        }
        let spans = report.liveSpans ?? []
        #expect(spans.allSatisfy { $0.source != nil })
        return try Dictionary(uniqueKeysWithValues: scripts.map { source, script in
            let key = source.rawValue
            let pcm = try Data(contentsOf: script.deletingPathExtension().appendingPathExtension("s16"))
            let cleanPCM = pcm.withUnsafeBytes { $0.bindMemory(to: Int16.self).map(Int16.init(littleEndian:)) }
            let metrics = try PauseTrackMetrics(
                draft: report.draftByTrack.map { $0[key] ?? [] }, final: final[key] ?? [],
                script: String(contentsOf: script, encoding: .utf8), reference: reference[key] ?? [],
                spans: spans.filter { $0.source == source }, trackFrames: Int(report.trackFrames[key] ?? 0), cleanPCM: cleanPCM
            )
            return (key, metrics)
        })
    }

    private static func byTrack(_ segments: [TranscriptSegment]) -> [String: [TranscriptSegment]] {
        Dictionary(grouping: segments, by: { $0.source.rawValue })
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
