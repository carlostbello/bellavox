import Foundation
import LVCore
import LVDSP
import os

public struct FinalizeProgress: Sendable, Equatable {
    public enum Stage: String, Sendable, Equatable {
        case reading, diarizing, transcribing, aligning, publishing, done
    }
    public let stage: Stage
    public let source: CaptureSourceID?
    /// Overall fraction 0...1.
    public let fraction: Double

    public init(stage: Stage, source: CaptureSourceID?, fraction: Double) {
        self.stage = stage
        self.source = source
        self.fraction = min(max(fraction, 0), 1)
    }
}

public enum MeetingFinalizeError: Error, Sendable, Equatable {
    /// The meeting has no recorded source tracks.
    case noTracks
    case stageFailed(Stage, reason: String)

    public enum Stage: Sendable, Equatable {
        case loadMeeting
        case readAudio(CaptureSourceID)
        case diarize(CaptureSourceID)
        case transcribe(CaptureSourceID, startSeconds: Int)
        case saveTranscript

        public var description: String {
            switch self {
            case .loadMeeting: return "loading the meeting"
            case .readAudio(let source): return "reading \(Self.trackName(source)) audio"
            case .diarize(let source): return "identifying speakers on the \(Self.trackName(source)) track"
            case .transcribe(let source, let start):
                return "transcribing the \(Self.trackName(source)) track (chunk starting at \(start / 60)m \(start % 60)s)"
            case .saveTranscript: return "saving the final transcript"
            }
        }

        private static func trackName(_ source: CaptureSourceID) -> String {
            switch source {
            case .microphone: return "microphone"
            case .systemAudio: return "system"
            }
        }
    }
}

/// Post-call pipeline: per track, diarize and transcribe the whole track at meeting priority,
/// align words to speakers, build segments, merge sources, then publish atomically.
///
/// - Speaker labels are never faked, but a broken diarizer does not cost the user their
///   transcript: if diarization throws any `ModelError` (not provisioned, missing or corrupt
///   files / hash mismatch, unexpected files, load failure, ...), finalize logs a warning, still
///   transcribes every track with ASR, attributes every word as `Attribution.unknown(source)` and
///   publishes with `diarizerModel: nil`. Other errors (cancellation, scheduler failures) still
///   fail the run. Raw tracks are never touched.
/// - Memory: only one track is decoded at a time, and only for the stages that need it whole
///   (diarization, echo energies, ASR unit planning). The full buffer is released before ASR,
///   which reads each ≤ 30 s unit back through `MeetingStoring.readTrack(_:source:frames:)`, so
///   the long transcription stage holds one unit instead of the whole track.
/// - Cancellation (task cancellation or `cancel(job)`) throws before `publishDerived`, so the
///   previously published derived run stays current.
/// - Scheduler fairness (plan §3 invariant 3): each track is transcribed as a series of bounded
///   units (≤ 30 s, cut at the quietest point near the end, see `ASRUnitPlanner`), so a dictation
///   job waits at most one unit. Diarization is one call per track, but the scheduler runs queued
///   dictation ASR between Sortformer chunks (`InferenceScheduler.diarize`).
///
/// Cross-track echo: when the microphone picks up the speakers, the far end would otherwise be
/// transcribed twice. With `echoSuppression` enabled (the default) and both tracks present, each
/// microphone segment is classified against the system track by `EchoBleedClassifier` (frame
/// energies, lag, bleed gain and a reverberation tail) and segments that are pure speaker bleed
/// are dropped from the derived transcript. Double-talk survives: any segment with enough frames
/// louder than the predicted bleed is kept. Raw tracks are never modified.
public struct MeetingFinalizer: Sendable {
    private let scheduler: any InferenceScheduling
    private let store: any MeetingStoring
    private let asrModel: ModelDescriptor
    private let diarizerModel: ModelDescriptor?
    private let attribute: WordAttributor
    private let segmentation: SegmentBuilder.Options
    private let echoSuppression: EchoSuppression

    public init(
        scheduler: any InferenceScheduling,
        store: any MeetingStoring,
        asrModel: ModelDescriptor = ModelDescriptor(kind: .asr, assetSetId: "unknown", componentId: "asr", revision: "unknown"),
        diarizerModel: ModelDescriptor? = nil,
        attribute: @escaping WordAttributor = DiarizationAlignment.sortformer,
        segmentation: SegmentBuilder.Options = SegmentBuilder.Options(),
        echoSuppression: EchoSuppression = EchoSuppression()
    ) {
        self.scheduler = scheduler
        self.store = store
        self.asrModel = asrModel
        self.diarizerModel = diarizerModel
        self.attribute = attribute
        self.segmentation = segmentation
        self.echoSuppression = echoSuppression
    }

    /// Cancels scheduler work for a finalize job (also cancel the task running `finalize`).
    public func cancel(_ job: JobID) async {
        await scheduler.cancel(job)
    }

    @discardableResult
    public func finalize(_ id: MeetingID, job: JobID = JobID(), progress: @escaping @Sendable (FinalizeProgress) -> Void = { _ in }) async throws -> DerivedTranscript {
        let document = try await Self.atStage(.loadMeeting) { try await store.loadDocument(id) }
        let header = document.header
        let sources = header.sources
        guard !sources.isEmpty else { throw MeetingFinalizeError.noTracks }
        LVLog.meetings.info("finalize start job=\(job.description, privacy: .public) sources=\(sources.count, privacy: .public)")

        var segments: [TranscriptSegment] = []
        var saturated: [CaptureSourceID] = []
        let count = Double(sources.count)
        // Frame energies (one Float per 20 ms) for the echo classifier; samples are not retained.
        let echoEnabled = echoSuppression.enabled && sources.contains(.microphone) && sources.contains(.systemAudio)
        var energies: [CaptureSourceID: EchoFrameEnergies] = [:]

        // Set once diarization reports a speaker-model failure; later tracks skip it.
        var diarizerMissing = false

        for (index, source) in sources.enumerated() {
            try Task.checkCancellation()
            let base = Double(index) / count
            let share = 1.0 / count
            progress(FinalizeProgress(stage: .reading, source: source, fraction: base))

            let gaps = header.gaps[source] ?? []
            // Whole-track stages run in a helper so the decoded track is released on return.
            guard let prepared = try await prepareTrack(
                id, source: source, origin: header.origin, gaps: gaps, job: job,
                runDiarizer: !diarizerMissing, echoParameters: echoEnabled ? echoSuppression.parameters : nil,
                progress: { p in progress(FinalizeProgress(stage: .diarizing, source: source, fraction: base + share * 0.4 * p)) }
            ) else { continue }
            if let energy = prepared.energies { energies[source] = energy }
            if prepared.diarizerMissing { diarizerMissing = true }

            try Task.checkCancellation()
            progress(FinalizeProgress(stage: .transcribing, source: source, fraction: base + share * 0.4))
            var words: [TimedWord] = []
            let units = prepared.units
            for (unitIndex, unit) in units.enumerated() {
                try Task.checkCancellation()
                let offset = Double(unit.lowerBound) / CanonicalAudio.sampleRate
                let unitSamples = try await Self.atStage(.readAudio(source)) {
                    try await store.readTrack(id, source: source, frames: unit)
                }
                let unitSpan = AudioSpan(samples: unitSamples, start: header.origin.adding(seconds: offset))
                let asr = try await Self.atStage(.transcribe(source, startSeconds: Int(offset))) {
                    try await scheduler.transcribe(unitSpan, job: job, priority: .meeting, options: ASROptions(allowLongForm: true))
                }
                words += asr.words.map {
                    TimedWord(text: $0.text, start: $0.start + offset, end: $0.end + offset, confidence: $0.confidence)
                }
                let done = Double(unitIndex + 1) / Double(units.count)
                progress(FinalizeProgress(stage: .transcribing, source: source, fraction: base + share * (0.4 + 0.5 * done)))
            }

            try Task.checkCancellation()
            progress(FinalizeProgress(stage: .aligning, source: source, fraction: base + share * 0.9))
            let attributions: [Attribution]
            if let diarization = prepared.diarization {
                attributions = attribute(words, diarization, source)
                if diarization.saturated { saturated.append(source) }
            } else {
                attributions = words.map { _ in .unknown(source) }
            }
            let gapRanges = gaps.map {
                TimeRange(start: $0.start.seconds(since: header.origin), end: $0.end.seconds(since: header.origin))
            }
            segments += SegmentBuilder.build(words: words, attributions: attributions, source: source, gaps: gapRanges, options: segmentation)
        }

        try Task.checkCancellation()
        if echoEnabled, let mic = energies[.microphone], let system = energies[.systemAudio] {
            let analysis = EchoBleedAnalysis(microphone: mic, system: system, parameters: echoSuppression.parameters)
            let filtered = SegmentBuilder.suppressingBleed(segments, analysis: analysis)
            segments = filtered.kept
            if !filtered.suppressed.isEmpty {
                LVLog.meetings.info("finalize suppressed bleed segments=\(filtered.suppressed.count, privacy: .public)")
            }
        }

        try Task.checkCancellation()
        let transcript = DerivedTranscript(
            asrModel: asrModel,
            // Only claim a diarizer when every track was actually diarized.
            diarizerModel: diarizerMissing ? nil : diarizerModel,
            segments: SegmentBuilder.merge(segments),
            saturatedSources: saturated
        )
        progress(FinalizeProgress(stage: .publishing, source: nil, fraction: 0.98))
        try await Self.atStage(.saveTranscript) { try await store.publishDerived(transcript, for: id) }
        progress(FinalizeProgress(stage: .done, source: nil, fraction: 1))
        LVLog.meetings.info("finalize done job=\(job.description, privacy: .public) segments=\(transcript.segments.count, privacy: .public)")
        return transcript
    }

    /// Output of the whole-track stages; holds no samples.
    struct PreparedTrack {
        /// Nil when the diarizer is missing or broken (words become `.unknown(source)`).
        let diarization: DiarizationResult?
        let diarizerMissing: Bool
        let units: [Range<Int>]
        let energies: EchoFrameEnergies?
    }

    /// Reads one whole track and runs every stage that needs it at once: echo frame energies,
    /// diarization (first, so a broken diarizer fails before any long ASR work) and ASR unit
    /// planning. Returns nil for an empty track. The decoded samples die with this frame.
    private func prepareTrack(
        _ id: MeetingID,
        source: CaptureSourceID,
        origin: HostTime,
        gaps: [TimelineGap],
        job: JobID,
        runDiarizer: Bool,
        echoParameters: EchoBleedClassifier.Parameters?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> PreparedTrack? {
        let samples = try await Self.atStage(.readAudio(source)) {
            try await store.readTrack(id, source: source)
        }
        if samples.isEmpty { return nil }
        let energies = echoParameters.map {
            EchoFrameEnergies.compute(samples: samples, sampleRate: CanonicalAudio.sampleRate, parameters: $0)
        }

        var diarization: DiarizationResult?
        var missing = !runDiarizer
        if runDiarizer {
            try Task.checkCancellation()
            progress(0)
            do {
                diarization = try await Self.atStage(.diarize(source)) {
                    try await scheduler.diarize(AudioSpan(samples: samples, start: origin, gaps: gaps), job: job, options: DiarizationOptions(), progress: { p in
                        progress(min(max(p, 0), 1))
                    })
                }
            } catch let error as ModelError {
                // Any model problem (absent, corrupt / hash mismatch, unexpected files, load
                // failure, ...) degrades to an unattributed transcript instead of losing ASR.
                LVLog.meetings.warning("finalize: diarizer unavailable (\(Self.describe(error), privacy: .public)); transcribing without speaker labels")
                missing = true
            }
        }
        return PreparedTrack(diarization: diarization, diarizerMissing: missing, units: ASRUnitPlanner.units(samples: samples), energies: energies)
    }

    private static func atStage<T>(_ stage: MeetingFinalizeError.Stage, operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch let error as CancellationError {
            throw error
        } catch let error as ModelError {
            // The app and diarizer fallback already handle typed model load/validation errors.
            throw error
        } catch let error as InferenceError {
            let reason: String
            switch error {
            case .cancelled: throw error
            case .decodeLimitExceeded: reason = "speech decoder reached its safety limit"
            case .invalidModelOutput: reason = "the model could not produce a valid result"
            case .audioTooShort: reason = "the audio chunk was too short"
            case .schedulerShutDown: reason = "the inference engine stopped"
            case .queueFull: reason = "the inference queue was full"
            }
            throw MeetingFinalizeError.stageFailed(stage, reason: reason)
        } catch let error as StorageError {
            let reason: String
            switch error {
            case .unsupportedSchema: reason = "unsupported data format"
            case .notFound: reason = "required data was missing"
            case .corrupt: reason = "data could not be decoded"
            case .ioFailure: reason = "a file operation failed"
            }
            throw MeetingFinalizeError.stageFailed(stage, reason: reason)
        } catch {
            // Don't surface paths, localized exception messages or meeting content in diagnostics.
            throw MeetingFinalizeError.stageFailed(stage, reason: "unexpected error")
        }
    }

    /// Short, path-free description of a diarizer model failure for the log.
    static func describe(_ error: ModelError) -> String {
        switch error {
        case .manifestInvalid: return "manifestInvalid"
        case .notProvisioned(let component): return "notProvisioned component=\(component)"
        case .missingFile(let component, _): return "missingFile component=\(component)"
        case .sizeMismatch(let component, _, _, _): return "sizeMismatch component=\(component)"
        case .hashMismatch(let component, _): return "hashMismatch component=\(component)"
        case .unexpectedFile(let component, _): return "unexpectedFile component=\(component)"
        case .unsafePath(let component, _): return "unsafePath component=\(component)"
        case .loadFailed(let component, _): return "loadFailed component=\(component)"
        case .contractViolation(let component, _): return "contractViolation component=\(component)"
        case .unavailable(let component, _): return "unavailable component=\(component)"
        }
    }
}
