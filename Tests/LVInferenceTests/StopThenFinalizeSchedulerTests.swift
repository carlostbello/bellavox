import Foundation
import LVCore
import LVInference
import LVTestSupport
import Testing

/// The scheduler sequence of Stop on a meeting with live transcription: the rolling transcriber
/// cancels its in-flight meeting-priority ASR unit (task cancellation plus `cancel(job)`), then
/// finalize immediately submits one diarization per track and ~58 bounded ASR units per track
/// under a fresh job ID, while a dictation may arrive in between. None of that may surface
/// `queueFull`, `schedulerShutDown` or a cancellation to the finalize job.
@Suite("Scheduler: Stop with a live draft, then finalize", .serialized)
struct StopThenFinalizeSchedulerTests {
    @Test func finalizeJobIsUnaffectedByTheCancelledRollingUnit() async throws {
        // Rolling spans (13 s) are held at the gate until cancelled; finalize units pass.
        let rollingSamples = 16_000 * 13
        let (scheduler, log, _, _) = makeGated(blocking: rollingSamples)
        await scheduler.prewarm([.asr, .diarizer])

        // A rolling unit in flight, another queued behind it.
        let rollingJob = JobID()
        let rollingSpan = span(rollingSamples)
        let rolling = Task { try await scheduler.transcribe(rollingSpan, job: rollingJob, priority: .meeting, options: ASROptions(allowLongForm: false)) }
        let queuedRolling = Task { try await scheduler.transcribe(rollingSpan, job: rollingJob, priority: .meeting, options: ASROptions(allowLongForm: false)) }
        try await eventually { log.spanCounts.contains(rollingSamples) }

        // Stop: cancel the loop task (not awaited) and the job, then finalize right away.
        rolling.cancel()
        await scheduler.cancel(rollingJob)
        let finalizeJob = JobID()
        let unit = AudioSpan(samples: [Float](repeating: 0.1, count: 16_000 * 30), start: HostTime(nanos: 0))
        let track = AudioSpan(samples: [Float](repeating: 0.1, count: 16_000 * 60), start: HostTime(nanos: 0))
        let dictation = Task { try await scheduler.transcribe(unit, job: JobID(), priority: .dictation, options: ASROptions()) }
        for _ in 0..<2 {
            _ = try await scheduler.diarize(track, job: finalizeJob, options: DiarizationOptions(), progress: { _ in })
            for _ in 0..<58 {
                _ = try await scheduler.transcribe(unit, job: finalizeJob, priority: .meeting, options: ASROptions(allowLongForm: true))
            }
        }
        _ = try await dictation.value
        // Both rolling units were cancelled with their job; neither reports a result.
        await #expect(throws: CancellationError.self) { _ = try await rolling.value }
        await #expect(throws: CancellationError.self) { _ = try await queuedRolling.value }
        #expect(scheduler.snapshot().pendingJobs == 0)
        await scheduler.shutdown()
    }
}
