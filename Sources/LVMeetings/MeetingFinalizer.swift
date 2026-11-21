import Foundation
import LVCore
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
}

/// Post-call pipeline: per track, diarize and transcribe the whole track at meeting priority,
/// align words to speakers, build segments, merge sources, then publish atomically.
///
/// - Speaker labels are never faked: if the diarizer is not provisioned, finalize throws
///   `ModelError.notProvisioned` and publishes nothing. Raw tracks are never touched.
/// - Cancellation (task cancellation or `cancel(job)`) throws before `publishDerived`, so the
///   previously published derived run stays current.
/// - Long-form windowing is done inside the ASR engine (`allowLongForm`), which also bounds each
///   scheduler unit so dictation can pre-empt between windows (plan §3 invariant 3).
///
/// Known limitation: no cross-track echo handling. When the microphone picks up the speakers,
/// a system-track segment can be duplicated by an overlapping mic segment with nearly identical
/// text. Both are kept as-is; the editor lets the user reassign or edit them.
public struct MeetingFinalizer: Sendable {
    private let scheduler: any InferenceScheduling
    private let store: any MeetingStoring
    private let asrModel: ModelDescriptor
    private let diarizerModel: ModelDescriptor?
    private let attribute: WordAttributor
    private let segmentation: SegmentBuilder.Options

    public init(
        scheduler: any InferenceScheduling,
        store: any MeetingStoring,
        asrModel: ModelDescriptor = ModelDescriptor(kind: .asr, assetSetId: "unknown", componentId: "asr", revision: "unknown"),
        diarizerModel: ModelDescriptor? = nil,
        attribute: @escaping WordAttributor = DiarizationAlignment.sortformer,
        segmentation: SegmentBuilder.Options = SegmentBuilder.Options()
    ) {
        self.scheduler = scheduler
        self.store = store
        self.asrModel = asrModel
        self.diarizerModel = diarizerModel
        self.attribute = attribute
        self.segmentation = segmentation
    }

    /// Cancels scheduler work for a finalize job (also cancel the task running `finalize`).
    public func cancel(_ job: JobID) async {
        await scheduler.cancel(job)
    }

    @discardableResult
    public func finalize(_ id: MeetingID, job: JobID = JobID(), progress: @escaping @Sendable (FinalizeProgress) -> Void = { _ in }) async throws -> DerivedTranscript {
        let document = try await store.loadDocument(id)
        let header = document.header
        let sources = header.sources
        guard !sources.isEmpty else { throw MeetingFinalizeError.noTracks }
        LVLog.meetings.info("finalize start job=\(job.description, privacy: .public) sources=\(sources.count, privacy: .public)")

        var segments: [TranscriptSegment] = []
        var saturated: [CaptureSourceID] = []
        let count = Double(sources.count)

        for (index, source) in sources.enumerated() {
            try Task.checkCancellation()
            let base = Double(index) / count
            let share = 1.0 / count
            progress(FinalizeProgress(stage: .reading, source: source, fraction: base))

            let samples = try await store.readTrack(id, source: source)
            if samples.isEmpty { continue }
            let gaps = header.gaps[source] ?? []
            let span = AudioSpan(samples: samples, start: header.origin, gaps: gaps)

            // Diarize first: a missing diarizer fails fast, before any long ASR work.
            try Task.checkCancellation()
            progress(FinalizeProgress(stage: .diarizing, source: source, fraction: base))
            let diarization: DiarizationResult
            do {
                diarization = try await scheduler.diarize(span, job: job, options: DiarizationOptions(), progress: { p in
                    progress(FinalizeProgress(stage: .diarizing, source: source, fraction: base + share * 0.4 * min(max(p, 0), 1)))
                })
            } catch let error as ModelError {
                throw Self.diarizerFailure(error)
            }

            try Task.checkCancellation()
            progress(FinalizeProgress(stage: .transcribing, source: source, fraction: base + share * 0.4))
            let asr = try await scheduler.transcribe(span, job: job, priority: .meeting, options: ASROptions(allowLongForm: true))

            try Task.checkCancellation()
            progress(FinalizeProgress(stage: .aligning, source: source, fraction: base + share * 0.9))
            let attributions = attribute(asr.words, diarization, source)
            let gapRanges = gaps.map {
                TimeRange(start: $0.start.seconds(since: header.origin), end: $0.end.seconds(since: header.origin))
            }
            segments += SegmentBuilder.build(words: asr.words, attributions: attributions, source: source, gaps: gapRanges, options: segmentation)
            if diarization.saturated { saturated.append(source) }
        }

        try Task.checkCancellation()
        let transcript = DerivedTranscript(
            asrModel: asrModel,
            diarizerModel: diarizerModel,
            segments: SegmentBuilder.merge(segments),
            saturatedSources: saturated
        )
        progress(FinalizeProgress(stage: .publishing, source: nil, fraction: 0.98))
        try await store.publishDerived(transcript, for: id)
        progress(FinalizeProgress(stage: .done, source: nil, fraction: 1))
        LVLog.meetings.info("finalize done job=\(job.description, privacy: .public) segments=\(transcript.segments.count, privacy: .public)")
        return transcript
    }

    /// A diarizer that is absent or fails verification is reported as not provisioned.
    static func diarizerFailure(_ error: ModelError) -> ModelError {
        switch error {
        case .notProvisioned(let component), .missingFile(let component, _):
            return .notProvisioned(component: component)
        default:
            return error
        }
    }
}
