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
