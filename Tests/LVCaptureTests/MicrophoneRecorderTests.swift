import LVCore
import LVTestSupport
import Testing
@testable import LVCapture

/// Device-free checks of the recorder's job fencing. Anything that starts `AVAudioEngine`
/// (prewarm/begin) needs a microphone and TCC and is covered by the manual test plan.
@Suite struct MicrophoneRecorderTests {
    @Test func finishWithoutBeginIsJobMismatch() async {
        let recorder = MicrophoneRecorder(config: CaptureConfig(), clock: ManualClock())
        await #expect(throws: CaptureError.jobMismatch) {
            _ = try await recorder.finish(JobID(), releasedAt: HostTime(nanos: 2_000_000_000))
        }
    }

    @Test func cancelAndMuteForUnknownJobAreNoOps() async {
        let recorder = MicrophoneRecorder(config: CaptureConfig(), clock: ManualClock())
        await recorder.setMuted(true, at: HostTime(nanos: 1), job: JobID())
        await recorder.cancel(JobID())
        #expect(recorder.currentLevel() == 0)
        #expect(await recorder.reachedMaximumDuration() == false)
    }

    @Test func levelMeterClampsAndRejectsNonFinite() {
        let meter = LevelMeter()
        meter.set(2)
        #expect(meter.value == 1)
        meter.set(.nan)
        #expect(meter.value == 0)
        meter.set(0.25)
        #expect(meter.value == 0.25)
    }
}
