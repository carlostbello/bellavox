import CoreAudio
import Foundation
import LVCore
import Testing
@testable import LVCapture

@Suite struct MeetingEventSinkTests {
    static let origin = HostTime(nanos: 1_000_000_000)

    /// 10 ms canonical chunk number `index` on the meeting timeline.
    static func chunk(_ index: Int, source: CaptureSourceID = .microphone) -> SourcedCaptureEvent {
        SourcedCaptureEvent(source: source, event: .audio(PCMChunk(
            samples: [Float](repeating: 0.1, count: 160),
            start: origin.adding(seconds: Double(index) * 0.01)
        )))
    }

    static func next(_ iterator: inout AsyncStream<SourcedCaptureEvent>.AsyncIterator) async -> SourcedCaptureEvent? {
        await iterator.next()
    }

    @Test func overflowDropsNewestAndReportsAGapBeforeTheNextChunk() async throws {
        let (stream, sink) = MeetingEventSink.make(capacity: 4)
        for i in 0..<7 { sink.yield(Self.chunk(i)) }      // 0...3 buffered, 4...6 dropped
        #expect(sink.droppedCount(for: .microphone) == 3)
        #expect(sink.droppedCount(for: .systemAudio) == 0)

        var iterator = stream.makeAsyncIterator()
        var starts: [HostTime] = []
        for _ in 0..<4 {
            guard case .audio(let chunk)? = await Self.next(&iterator)?.event else {
                Issue.record("expected buffered audio")
                return
            }
            starts.append(chunk.start)
        }
        #expect(starts == (0..<4).map { Self.origin.adding(seconds: Double($0) * 0.01) })

        sink.yield(Self.chunk(7))                          // consumer caught up
        let gapEvent = try #require(await Self.next(&iterator))
        guard case .gap(let gap) = gapEvent.event else {
            Issue.record("expected an overflow gap, got \(gapEvent.event)")
            return
        }
        #expect(gapEvent.source == .microphone)
        #expect(gap.reason == .overflow)
        #expect(gap.start == Self.origin.adding(seconds: 0.04))
        #expect(gap.end == Self.origin.adding(seconds: 0.07))
        guard case .audio(let resumed)? = await Self.next(&iterator)?.event else {
            Issue.record("expected audio after the gap")
            return
        }
        #expect(resumed.start == Self.origin.adding(seconds: 0.07))
        sink.finish()
        let end = await Self.next(&iterator)
        #expect(end == nil)
    }

    @Test func dropsKeepExtendingTheGapUntilItCanBeQueued() async throws {
        let (stream, sink) = MeetingEventSink.make(capacity: 2)
        for i in 0..<6 { sink.yield(Self.chunk(i)) }      // 0, 1 buffered; 2...5 dropped (gap can't fit either)
        #expect(sink.droppedCount(for: .microphone) == 4)

        var iterator = stream.makeAsyncIterator()
        _ = await Self.next(&iterator)
        _ = await Self.next(&iterator)
        sink.yield(Self.chunk(6))
        guard case .gap(let gap)? = await Self.next(&iterator)?.event else {
            Issue.record("expected an overflow gap")
            return
        }
        #expect(gap.start == Self.origin.adding(seconds: 0.02))
        #expect(gap.end == Self.origin.adding(seconds: 0.06))
        guard case .audio(let chunk)? = await Self.next(&iterator)?.event else {
            Issue.record("expected audio after the gap")
            return
        }
        #expect(chunk.start == Self.origin.adding(seconds: 0.06))
    }

    @Test func overflowIsTrackedPerSource() async throws {
        let (stream, sink) = MeetingEventSink.make(capacity: 2)
        sink.yield(Self.chunk(0, source: .microphone))
        sink.yield(Self.chunk(0, source: .systemAudio))
        sink.yield(Self.chunk(1, source: .systemAudio))    // dropped
        #expect(sink.droppedCount(for: .microphone) == 0)
        #expect(sink.droppedCount(for: .systemAudio) == 1)

        var iterator = stream.makeAsyncIterator()
        _ = await Self.next(&iterator)
        _ = await Self.next(&iterator)
        sink.yield(Self.chunk(1, source: .microphone))     // microphone has nothing pending
        let event = try #require(await Self.next(&iterator))
        #expect(event.source == .microphone)
        guard case .audio = event.event else {
            Issue.record("microphone must not receive the system track's gap")
            return
        }
    }

    @Test func finishFlushesAPendingGapWhenThereIsRoom() async throws {
        let (stream, sink) = MeetingEventSink.make(capacity: 1)
        sink.yield(Self.chunk(0))
        sink.yield(Self.chunk(1))                          // dropped
        var iterator = stream.makeAsyncIterator()
        _ = await Self.next(&iterator)
        sink.finish()
        guard case .gap(let gap)? = await Self.next(&iterator)?.event else {
            Issue.record("expected the pending gap before the stream ends")
            return
        }
        #expect(gap.reason == .overflow)
        let end = await Self.next(&iterator)
        #expect(end == nil)
    }

    @Test func finishDeliversPendingGapsWhileTheAudioBufferIsCompletelyFull() async throws {
        let (stream, sink) = MeetingEventSink.make(capacity: 2)
        for i in 0..<5 { sink.yield(Self.chunk(i)) }                       // 0, 1 buffered; 2...4 dropped
        for i in 0..<3 { sink.yield(Self.chunk(i, source: .systemAudio)) } // all dropped
        #expect(sink.droppedCount(for: .microphone) == 3)
        #expect(sink.droppedCount(for: .systemAudio) == 3)
        sink.finish()                                                      // no slot was ever freed

        var iterator = stream.makeAsyncIterator()
        var events: [SourcedCaptureEvent] = []
        while let event = await Self.next(&iterator) { events.append(event) }
        #expect(events.count == 4)
        guard events.count == 4 else { return }
        guard case .audio = events[0].event, case .audio = events[1].event else {
            Issue.record("buffered audio must come first")
            return
        }
        guard case .gap(let micGap) = events[2].event, case .gap(let systemGap) = events[3].event else {
            Issue.record("expected both overflow gaps before the end, got \(events)")
            return
        }
        #expect(events[2].source == .microphone)
        #expect(micGap.reason == .overflow)
        #expect(micGap.start == Self.origin.adding(seconds: 0.02))
        #expect(micGap.end == Self.origin.adding(seconds: 0.05))
        #expect(events[3].source == .systemAudio)
        #expect(systemGap.reason == .overflow)
        #expect(systemGap.start == Self.origin)
        #expect(systemGap.end == Self.origin.adding(seconds: 0.03))
    }

    @Test func failedIsDeliveredWhileTheAudioBufferIsCompletelyFull() async throws {
        let (stream, sink) = MeetingEventSink.make(capacity: 2)
        for i in 0..<4 { sink.yield(Self.chunk(i, source: .systemAudio)) }  // 0, 1 buffered; 2, 3 dropped
        sink.yield(SourcedCaptureEvent(source: .systemAudio, event: .failed(.tapCreationFailed(status: -1))))
        sink.yield(SourcedCaptureEvent(source: .microphone, event: .deviceChanged))
        sink.yield(Self.chunk(9))                                           // still full: dropped
        #expect(sink.droppedCount(for: .systemAudio) == 2)
        #expect(sink.droppedCount(for: .microphone) == 1)

        var iterator = stream.makeAsyncIterator()
        _ = await Self.next(&iterator)
        _ = await Self.next(&iterator)
        // The system overflow gap is reported before the failure, then the failure itself.
        let gapEvent = try #require(await Self.next(&iterator))
        guard case .gap(let gap) = gapEvent.event else {
            Issue.record("expected the overflow gap before .failed, got \(gapEvent.event)")
            return
        }
        #expect(gapEvent.source == .systemAudio)
        #expect(gap.reason == .overflow)
        #expect(gap.start == Self.origin.adding(seconds: 0.02))
        #expect(gap.end == Self.origin.adding(seconds: 0.04))
        let failed = try #require(await Self.next(&iterator))
        #expect(failed.source == .systemAudio)
        guard case .failed(let error) = failed.event else {
            Issue.record("expected .failed, got \(failed.event)")
            return
        }
        #expect(error == .tapCreationFailed(status: -1))
        let changed = try #require(await Self.next(&iterator))
        #expect(changed.source == .microphone)
        guard case .deviceChanged = changed.event else {
            Issue.record("expected .deviceChanged, got \(changed.event)")
            return
        }

        sink.finish()
        guard case .gap(let micGap)? = await Self.next(&iterator)?.event else {
            Issue.record("expected the microphone's overflow gap at finish")
            return
        }
        #expect(micGap.start == Self.origin.adding(seconds: 0.09))
        let end = await Self.next(&iterator)
        #expect(end == nil)
    }

    /// `finish()` never discards: a slow consumer still receives every queued chunk, the overflow
    /// gap and the failure, however long it takes. Only cancelling the consumer drops the queue.
    @Test func finishKeepsEverythingQueuedForASlowConsumer() async throws {
        let (stream, sink) = MeetingEventSink.make(capacity: 64)
        for i in 0..<70 { sink.yield(Self.chunk(i)) }                       // 64 queued, 6 dropped
        sink.yield(SourcedCaptureEvent(source: .systemAudio, event: .failed(.tapCreationFailed(status: -1))))
        sink.finish()
        var audio = 0, gaps = 0, failures = 0
        for await event in stream {
            switch event.event {
            case .audio: audio += 1
            case .gap(let gap) where gap.reason == .overflow: gaps += 1
            case .failed: failures += 1
            default: break
            }
            if audio % 16 == 0 { try await Task.sleep(for: .milliseconds(2)) }   // slow writer
        }
        #expect(audio == 64)
        #expect(gaps == 1)
        #expect(failures == 1)
    }

    @Test func aParkedConsumerIsWokenByLaterEvents() async throws {
        let (stream, sink) = MeetingEventSink.make(capacity: 4)
        let consumer = Task {
            var count = 0
            for await _ in stream { count += 1 }
            return count
        }
        try await Task.sleep(for: .milliseconds(20))     // let the consumer park on an empty queue
        for i in 0..<3 { sink.yield(Self.chunk(i)) }
        sink.finish()
        #expect(await consumer.value == 3)
        sink.yield(Self.chunk(3))                         // after finish: ignored
    }

    @Test func cancellingTheConsumerEndsTheStream() async throws {
        let (stream, sink) = MeetingEventSink.make(capacity: 4)
        let consumer = Task {
            var count = 0
            for await _ in stream { count += 1 }
            return count
        }
        sink.yield(Self.chunk(0))
        try await Task.sleep(for: .milliseconds(20))
        consumer.cancel()
        let count = await consumer.value
        #expect(count <= 1)
        sink.yield(Self.chunk(1))                         // after termination: ignored, not counted as a drop
        #expect(sink.droppedCount(for: .microphone) == 0)
    }

    @Test func engineUsesABoundedBufferByDefault() async {
        #expect(MeetingCaptureEngine.defaultEventBufferCapacity == MeetingEventSink.defaultCapacity)
        #expect(MeetingCaptureEngine.defaultEventBufferCapacity > 0)
        let engine = MeetingCaptureEngine(systemAudioScope: .everything, eventBufferCapacity: 0)
        #expect(engine.eventBufferCapacity == 1)
        #expect(await engine.droppedEventCount(for: .microphone) == 0)
    }
}

@Suite struct SampleRateChangeLatchTests {
    @Test func onlyARealChangeCounts() {
        #expect(SampleRateChangeLatch.isChange(from: 48_000, to: 16_000))
        #expect(SampleRateChangeLatch.isChange(from: 44_100, to: 48_000))
        #expect(!SampleRateChangeLatch.isChange(from: 48_000, to: 48_000))
        #expect(!SampleRateChangeLatch.isChange(from: 48_000, to: 48_000.2))
        #expect(!SampleRateChangeLatch.isChange(from: 48_000, to: nil))      // device gone / read failed
        #expect(!SampleRateChangeLatch.isChange(from: 48_000, to: 0))
        #expect(!SampleRateChangeLatch.isChange(from: 48_000, to: .nan))
    }

    @Test func firesOnceAndNeverAfterInvalidation() {
        let latch = SampleRateChangeLatch(initialRate: 48_000)
        #expect(!latch.observe(48_000))                // HAL notified a no-op write
        #expect(latch.observe(16_000))                 // A2DP -> HFP
        #expect(!latch.observe(24_000))                // the tap is already being rebuilt

        let stopped = SampleRateChangeLatch(initialRate: 48_000)
        stopped.invalidate()                           // listener removed by teardown
        #expect(!stopped.observe(16_000))
    }

    @Test func tokenInvalidationSilencesItsBlock() {
        let token = SampleRateListenerToken(device: unknownAudioObject, initialRate: 48_000, queue: .main) {
            Issue.record("an invalidated listener must not fire")
        }
        token.invalidate()
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        token.block(1, &address)                       // the unknown device reads as no rate anyway
        #expect(token.initialRate == 48_000)
    }
}

@Suite struct SystemRestartBackoffTests {
    struct Transient: Error {}

    /// Records requested sleeps instead of sleeping.
    final class Sleeps: @unchecked Sendable {
        var requested: [Duration] = []
    }

    @Test func defaultScheduleIsThreeRetries() {
        #expect(SystemRestartBackoff.systemAudio.delays == [.milliseconds(250), .milliseconds(500), .milliseconds(1000)])
        #expect(SystemRestartBackoff.systemAudio.maxAttempts == 4)
    }

    @Test func transientFailuresAreRetriedUntilSuccess() async {
        let sleeps = Sleeps()
        var calls = 0
        let outcome = await SystemRestartBackoff.systemAudio.run(
            sleep: { sleeps.requested.append($0) },
            attempt: { () throws -> String in
                calls += 1
                if calls < 3 { throw Transient() }
                return "tap"
            }
        )
        guard case .succeeded(let value, let attempts) = outcome else {
            Issue.record("expected success, got \(outcome)")
            return
        }
        #expect(value == "tap")
        #expect(attempts == 3)
        #expect(sleeps.requested == [.milliseconds(250), .milliseconds(500)])
    }

    @Test func persistentFailureGivesUpAfterEveryRetryWithTheLastError() async {
        let sleeps = Sleeps()
        var calls = 0
        let outcome = await SystemRestartBackoff.systemAudio.run(
            sleep: { sleeps.requested.append($0) },
            attempt: { () throws -> Int in
                calls += 1
                throw CaptureError.tapCreationFailed(status: OSStatus(calls))
            }
        )
        guard case .failed(let error, let attempts) = outcome else {
            Issue.record("expected failure, got \(outcome)")
            return
        }
        #expect(attempts == 4)
        #expect(calls == 4)
        #expect(error as? CaptureError == .tapCreationFailed(status: 4))
        #expect(sleeps.requested == [.milliseconds(250), .milliseconds(500), .milliseconds(1000)])
    }

    @Test func stopsRetryingOnceSuperseded() async {
        var calls = 0
        let outcome = await SystemRestartBackoff(delays: [.zero, .zero, .zero]).run(
            shouldContinue: { calls < 2 },
            sleep: { _ in },
            attempt: { () throws -> Int in
                calls += 1
                throw Transient()
            }
        )
        guard case .abandoned(let attempts) = outcome else {
            Issue.record("expected abandonment, got \(outcome)")
            return
        }
        #expect(attempts == 2)
        #expect(calls == 2)
    }
}
