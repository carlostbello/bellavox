import Foundation
import LVCore
import LVDSP
import LVText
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

/// Reuses complete rolling tracks or streams them from CAF through the same
/// chunker and sentence assembler. Sortformer only labels system sentences.
/// Cancellation or a stage failure leaves the previously published run current.
public struct MeetingFinalizer: Sendable {
    private let scheduler: any InferenceScheduling
    private let store: any MeetingStoring
    private let asrModel: ModelDescriptor
    private let diarizerModel: ModelDescriptor?
    private let attribute: WordAttributor
    private let echoSuppression: EchoSuppression

    /// Audio this short (4 s) that still hits the decoder budget is skipped instead of split again.
    public static let minimumRetrySamples = Int(4 * CanonicalAudio.sampleRate)

    public init(
        scheduler: any InferenceScheduling,
        store: any MeetingStoring,
        asrModel: ModelDescriptor = ModelDescriptor(kind: .asr, assetSetId: "unknown", componentId: "asr", revision: "unknown"),
        diarizerModel: ModelDescriptor? = nil,
        attribute: @escaping WordAttributor = DiarizationAlignment.sortformer,
        echoSuppression: EchoSuppression = EchoSuppression()
    ) {
        self.scheduler = scheduler
        self.store = store
        self.asrModel = asrModel
        self.diarizerModel = diarizerModel
        self.attribute = attribute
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

        // Hex src/meeting/transcript.rs: keep complete tracks and decode only the missing ones.
        var frameCounts: [CaptureSourceID: Int] = [:]
        var reusable: Set<CaptureSourceID> = []
        let draft = document.rolling
        for source in sources {
            let frames = try await Self.atStage(.readAudio(source)) {
                Int(clamping: try await store.trackFrameCount(id, source: source))
            }
            frameCounts[source] = frames
            if header.endedAt != nil, !document.isRecordingActive, draft?.completeBySource?[source] == true,
               let covered = draft?.coveredSecondsBySource[source],
               covered >= Double(frames) / CanonicalAudio.sampleRate,
               frames > 0 {
                reusable.insert(source)
            }
        }

        guard frameCounts.values.contains(where: { $0 > 0 }) else { throw MeetingFinalizeError.noTracks }
        let hasEchoTracks = (frameCounts[.microphone] ?? 0) > 0 && (frameCounts[.systemAudio] ?? 0) > 0
        let experimentalMic = echoSuppression.enabled && (echoSuppression.parameters.reconcileTranscriptEcho || echoSuppression.parameters.reduceReference)
        if hasEchoTracks, experimentalMic || draft?.experimentalMic == true {
            // A durable draft contains only visible mic text. Decode the raw mic again so
            // the full reference can rescue or suppress sentences outside the live tail.
            reusable.remove(.microphone)
        }

        var segments: [TranscriptSegment] = []
        var saturated: [CaptureSourceID] = []
        var didDiarize = false
        let count = Double(sources.count)
        // A reused mic track already passed live echo reconciliation, including the rule that a
        // sentence released after a stall stays visible. Only offline mic text needs this pass.
        let echoEnabled = echoSuppression.enabled && !reusable.contains(.microphone)
            && hasEchoTracks
        var energies: [CaptureSourceID: EchoFrameEnergies] = [:]

        for (index, source) in sources.enumerated() {
            try Task.checkCancellation()
            guard let frames = frameCounts[source], frames > 0 else { continue }
            let base = Double(index) / count
            let share = 1.0 / count
            progress(FinalizeProgress(stage: .reading, source: source, fraction: base))
            let gaps = header.gaps[source] ?? []
            let prepared = try await prepareTrack(
                id, source: source, origin: header.origin, gaps: gaps, job: job, echoEnabled: echoEnabled,
                progress: { p in progress(FinalizeProgress(stage: .diarizing, source: source, fraction: base + share * 0.4 * p)) }
            )
            energies[source] = prepared.energies

            var trackSegments: [TranscriptSegment]
            if reusable.contains(source), let draft {
                trackSegments = draft.segments.filter { $0.source == source }
            } else {
                progress(FinalizeProgress(stage: .transcribing, source: source, fraction: base + share * 0.4))
                trackSegments = try await transcribeTrack(
                    id, source: source, frames: frames, header: header, job: job,
                    progress: { p in progress(FinalizeProgress(stage: .transcribing, source: source, fraction: base + share * (0.4 + 0.5 * p))) }
                )
            }

            try Task.checkCancellation()
            progress(FinalizeProgress(stage: .aligning, source: source, fraction: base + share * 0.9))
            if let diarization = prepared.diarization {
                didDiarize = true
                if diarization.saturated { saturated.append(source) }
                let labels = attribute(trackSegments.flatMap(\.words), diarization, source)
                var offset = 0
                trackSegments = trackSegments.map { segment in
                    let sentenceLabels = Array(labels.dropFirst(offset).prefix(segment.words.count))
                    offset += segment.words.count
                    return SegmentBuilder.labeled(segment, attributions: sentenceLabels)
                }
            }
            segments += trackSegments
        }

        try Task.checkCancellation()
        if let mic = energies[.microphone], let system = energies[.systemAudio] {
            let analysis = EchoBleedAnalysis(microphone: mic, system: system, parameters: echoSuppression.parameters)
            let frames = echoSuppression.parameters.reconcileTranscriptEcho ? min(mic.count, system.count) : system.count
            let covered = Double(frames) * system.frameSeconds
            let filtered = SegmentBuilder.suppressingBleed(segments, analysis: analysis, covered: covered)
            segments = filtered.kept
            if !filtered.suppressed.isEmpty {
                LVLog.meetings.info("finalize suppressed bleed segments=\(filtered.suppressed.count, privacy: .public)")
            }
        }

        let decoded = sources.contains { (frameCounts[$0] ?? 0) > 0 && !reusable.contains($0) }
        let transcript = DerivedTranscript(
            asrModel: decoded ? asrModel : draft?.asrModel ?? asrModel,
            diarizerModel: didDiarize ? diarizerModel : nil,
            segments: SegmentBuilder.merge(segments),
            saturatedSources: saturated
        )
        progress(FinalizeProgress(stage: .publishing, source: nil, fraction: 0.98))
        try Task.checkCancellation()
        try await Self.atStage(.saveTranscript) { try await store.publishDerived(transcript, for: id) }
        progress(FinalizeProgress(stage: .done, source: nil, fraction: 1))
        LVLog.meetings.info("finalize done job=\(job.description, privacy: .public) segments=\(transcript.segments.count, privacy: .public)")
        return transcript
    }

    /// Reads a whole track only for the stages that require it. Offline ASR streams bounded reads.
    private func prepareTrack(
        _ id: MeetingID,
        source: CaptureSourceID,
        origin: HostTime,
        gaps: [TimelineGap],
        job: JobID,
        echoEnabled: Bool,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> (diarization: DiarizationResult?, energies: EchoFrameEnergies?) {
        guard echoEnabled || source == .systemAudio else { return (nil, nil) }
        let samples = try await Self.atStage(.readAudio(source)) { try await store.readTrack(id, source: source) }
        let energies = echoEnabled ? EchoFrameEnergies.compute(samples: samples, parameters: echoSuppression.parameters) : nil
        guard source == .systemAudio, !samples.isEmpty else { return (nil, energies) }
        try Task.checkCancellation()
        progress(0)
        do {
            let result = try await Self.atStage(.diarize(source)) {
                try await scheduler.diarize(
                    AudioSpan(samples: samples, start: origin, gaps: gaps), job: job,
                    options: DiarizationOptions(), progress: { progress(min(max($0, 0), 1)) }
                )
            }
            return (result, energies)
        } catch let error as ModelError {
            LVLog.meetings.warning("finalize: diarizer unavailable (\(Self.describe(error), privacy: .public))")
            return (nil, energies)
        }
    }

    private func transcribeTrack(
        _ id: MeetingID, source: CaptureSourceID, frames: Int, header: MeetingHeader, job: JobID,
        progress: (Double) -> Void
    ) async throws -> [TranscriptSegment] {
        var chunker = MeetingChunker(source: source)
        var transcript = MeetingTrackTranscript(source: source)
        transcript.gaps = SegmentBuilder.gaps(header, source: source)
        var segments: [TranscriptSegment] = []
        var skipped: [Range<Int>] = []

        func transcribe(_ chunk: MeetingChunk) async throws {
            let firstSkip = skipped.count
            let reduce = source == .microphone && echoSuppression.enabled && echoSuppression.parameters.reduceReference && header.sources.contains(.systemAudio)
            let samples = reduce ? await ReferenceReduction.input(chunk, id: id, store: store) : chunk.samples
            let result = try await transcribeChunk(samples, start: chunk.start, source: source, origin: header.origin, job: job, skipped: &skipped, unheard: chunk.unheard)
            for gap in skipped.dropFirst(firstSkip) {
                transcript.gaps.append(TimeRange(start: Double(gap.lowerBound) / CanonicalAudio.sampleRate,
                                                 end: Double(gap.upperBound) / CanonicalAudio.sampleRate))
            }
            segments += transcript.accept(result, chunk: chunk)
            progress(Double(chunk.end) / Double(frames))
        }

        for start in stride(from: 0, to: frames, by: MeetingChunker.readBlock) {
            try Task.checkCancellation()
            let end = min(frames, start + MeetingChunker.readBlock)
            let samples = try await Self.atStage(.readAudio(source)) {
                let samples = try await store.readTrack(id, source: source, frames: start..<end)
                guard samples.count == end - start else { throw StorageError.corrupt("short audio read") }
                return samples
            }
            for chunk in chunker.push(samples) { try await transcribe(chunk) }
        }
        if let tail = chunker.finish() { try await transcribe(tail) }
        segments += transcript.finish()

        // Overlapped decoder retries can skip the same audio twice. Count its union.
        if let first = skipped.min(by: { $0.lowerBound < $1.lowerBound }) {
            var through = 0
            var skippedSamples = 0
            for range in skipped.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                skippedSamples += max(0, range.upperBound - max(through, range.lowerBound))
                through = max(through, range.upperBound)
            }
            if skippedSamples > frames / 4 {
                throw MeetingFinalizeError.stageFailed(
                    .transcribe(source, startSeconds: first.lowerBound / CanonicalAudio.sampleRateInt),
                    reason: Self.decodeLimitReason
                )
            }
            LVLog.meetings.warning("finalize: skipped audio the decoder could not transcribe source=\(source.rawValue, privacy: .public) samples=\(skippedSamples, privacy: .public)")
        }
        return segments
    }

    /// The decoder budget may depend on where the audio is cut. Retry shorter slices at the
    /// quietest point in the middle half, keeping their word times relative to the parent chunk.
    private func transcribeChunk(
        _ samples: [Float], start: Int, source: CaptureSourceID, origin: HostTime, job: JobID,
        skipped: inout [Range<Int>], unheard: Bool? = nil
    ) async throws -> ASRResult {
        try Task.checkCancellation()
        guard !MeetingChunkLevel.isSilent(samples[...]) else { return .silence }
        let offset = Double(start) / CanonicalAudio.sampleRate
        let result: ASRResult? = try await Self.atStage(.transcribe(source, startSeconds: Int(offset))) {
            do {
                return try await scheduler.transcribe(
                    AudioSpan(samples: samples, start: origin.adding(seconds: offset)), job: job, priority: .meeting,
                    options: ASROptions(silenceRMSThreshold: 0)
                )
            } catch InferenceError.decodeLimitExceeded {
                return nil
            }
        }
        if let result {
            return QuietPieceTranscript.filter(result, unheard: unheard ?? QuietPieceAudio.heardNothing(samples[...]))
        }
        guard samples.count > Self.minimumRetrySamples else {
            skipped.append(start..<(start + samples.count))
            return .silence
        }

        var words: [TimedWord] = []
        for piece in ASRUnitPlanner.split(samples: samples) {
            let retry = try await transcribeChunk(Array(samples[piece]), start: start + piece.lowerBound,
                                                  source: source, origin: origin, job: job, skipped: &skipped)
            let offset = Double(piece.lowerBound) / CanonicalAudio.sampleRate
            words += retry.words.map {
                TimedWord(text: $0.text, start: $0.start + offset, end: $0.end + offset, confidence: $0.confidence)
            }
        }
        return ASRResult(text: words.map(\.text).joined(separator: " "), words: words, meanConfidence: 0)
    }

    static let decodeLimitReason = "speech decoder reached its safety limit"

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
            case .decodeLimitExceeded: reason = decodeLimitReason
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
