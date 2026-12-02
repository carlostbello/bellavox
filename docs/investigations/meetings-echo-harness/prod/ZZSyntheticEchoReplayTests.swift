import Foundation
import LVCore
import LVDSP
import LVTestSupport
import Testing
@testable import LVMeetings

/// Scripted ASR: per-source absolute words, served unit by unit in the order the finalizer asks
/// (microphone units first, then system units). Diarizer returns an empty result.
actor ScriptedASRScheduler: InferenceScheduling {
    let origin: HostTime
    let plan: [(source: CaptureSourceID, units: Int, words: [TimedWord])]
    var calls = 0
    init(origin: HostTime, plan: [(source: CaptureSourceID, units: Int, words: [TimedWord])]) { self.origin = origin; self.plan = plan }
    func transcribe(_ audio: AudioSpan, job: JobID, priority: InferencePriority, options: ASROptions) async throws -> ASRResult {
        var n = calls; calls += 1
        var entry = plan[0]
        for p in plan { if n < p.units { entry = p; break }; n -= p.units }
        let offset = audio.start.seconds(since: origin)
        let dur = Double(audio.samples.count) / 16_000
        let ws = entry.words.filter { $0.start >= offset - 1e-6 && $0.start < offset + dur }
            .map { TimedWord(text: $0.text, start: $0.start - offset, end: $0.end - offset, confidence: $0.confidence) }
        return ASRResult(text: ws.map(\.text).joined(separator: " "), words: ws, meanConfidence: 0.9)
    }
    func diarize(_ audio: AudioSpan, job: JobID, options: DiarizationOptions, progress: @escaping @Sendable (Double) -> Void) async throws -> DiarizationResult {
        DiarizationResult(turns: [], frameProbabilities: [], framePeriod: 0.08, speakerCount: 0, saturated: false)
    }
    func cancel(_ job: JobID) async {}
    func prewarm(_ kinds: Set<ModelKind>) async {}
    nonisolated func statusUpdates() -> AsyncStream<SchedulerStatus> { AsyncStream { $0.finish() } }
    func shutdown() async {}
    func unloadDiarizer() async {}
}

func timedWords(_ utts: [Utt]) -> [TimedWord] {
    utts.flatMap { u -> [TimedWord] in
        let toks = u.text.split(separator: " ").map(String.init)
        let d = (u.end - u.start) / Double(max(1, toks.count))
        return toks.enumerated().map { i, t in
            TimedWord(text: i == toks.count - 1 ? t + "." : t, start: u.start + Double(i) * d, end: u.start + Double(i) * d + d * 0.9, confidence: 0.9)
        }
    }
}

@Suite struct ZZSyntheticEchoReplayTests {
    @Test func productionFinalizerOnSyntheticCases() async throws {
        for c in Cases.all() {
            let store = MemoryMeetingStore()
            let header = MeetingFixtures.header(sources: [.microphone, .systemAudio])
            await store.seed(header: header, tracks: [.microphone: c.mic, .systemAudio: c.sys])
            let scheduler = ScriptedASRScheduler(origin: header.origin, plan: [
                (.microphone, ASRUnitPlanner.units(samples: c.mic).count, timedWords(c.micUtts)),
                (.systemAudio, ASRUnitPlanner.units(samples: c.sys).count, timedWords(c.sysUtts)),
            ])
            let finalizer = MeetingFinalizer(scheduler: scheduler, store: store,
                                             attribute: { words, _, source in words.map { _ in .unknown(source) } })
            let t = try await finalizer.finalize(header.id)
            let micKept = t.segments.filter { $0.source == .microphone }
            print("PROD \(c.id): \(c.title)")
            for u in c.micUtts {
                let kept = micKept.contains { abs($0.start - u.start) < 0.01 }
                print("PROD   [\(String(format: "%6.2f-%6.2f", u.start, u.end))] truth=\(u.truth.rawValue) -> \(kept ? "kept" : "DROPPED")  \"\(u.text)\"")
            }
            let sysDup = c.sysUtts.filter { $0.truth == .duplicateOnSystem }
            for u in sysDup {
                let kept = t.segments.contains { $0.source == .systemAudio && abs($0.start - u.start) < 0.01 }
                print("PROD   system duplicate [\(u.start)] -> \(kept ? "kept" : "DROPPED")")
            }
        }
    }
}
