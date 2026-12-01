import Foundation
import LVCore
import Synchronization
import os

/// Bounded, overflow-aware front end for a meeting's capture stream.
///
/// Audio is bounded, control is guaranteed:
/// - At most `capacity` *audio* chunks are buffered. When the consumer (the meeting session
///   writing tracks to disk) falls behind, the newest audio is dropped instead of growing memory
///   without bound.
/// - Control and terminal events (`.failed`, `.deviceChanged`, timeline `.gap`s from the source,
///   and the `.overflow` gaps this sink synthesizes) never count against the audio bound and are
///   never dropped, so a source failure or the final overflow gap reaches the consumer even when
///   the audio buffer is completely full. They are rare and small (at most one pending overflow
///   gap per source at a time), so this slot stays tiny.
/// - Dropped audio is never silent loss: each source remembers the host-time range it dropped
///   and emits it as an explicit `TimelineGap(reason: .overflow)` before that source's next
///   delivered event: the next audio chunk that fits, any control event, or `finish()`.
///
/// Everything goes through one FIFO, so per-source ordering is exactly yield order (an overflow
/// gap always precedes the event that flushed it).
///
/// The returned stream is pull-driven (`AsyncStream(unfolding:)`): each `next()` takes one event
/// from the FIFO, freeing its audio slot. Cancelling the consuming task ends the stream; later
/// yields are ignored. Thread-safe: producers on the capture queues and the engine actor may
/// yield concurrently; a single consumer iterates.
final class MeetingEventSink: Sendable {
    /// Default buffer: ~5 s of both sources at the 10 ms drain cadence (a few hundred KB), enough
    /// to ride out a slow `fsync` without bounding the meeting by RAM.
    static let defaultCapacity = 1024

    private struct SourceState {
        /// Host-time range of dropped audio not yet reported as a gap.
        var pending: (start: HostTime, end: HostTime)?
        /// Events dropped for this source over the stream's lifetime.
        var dropped = 0
    }

    private struct Entry {
        let event: SourcedCaptureEvent
        /// True for audio, which counts against `capacity`.
        let isAudio: Bool
    }

    private struct State {
        var queue: [Entry] = []
        var head = 0
        var audioQueued = 0
        var sources: [CaptureSourceID: SourceState] = [:]
        /// `finish()` was called: drain what is queued, then end.
        var finished = false
        /// The consumer went away: end now and ignore later yields.
        var terminated = false
        var waiter: CheckedContinuation<SourcedCaptureEvent?, Never>?

        var isEmpty: Bool { head >= queue.count }

        mutating func push(_ event: SourcedCaptureEvent, isAudio: Bool) {
            queue.append(Entry(event: event, isAudio: isAudio))
            if isAudio { audioQueued += 1 }
        }

        mutating func pop() -> SourcedCaptureEvent? {
            guard !isEmpty else { return nil }
            let entry = queue[head]
            head += 1
            if entry.isAudio { audioQueued -= 1 }
            // Compact occasionally so the consumed prefix does not grow without bound.
            if head == queue.count {
                queue.removeAll(keepingCapacity: true)
                head = 0
            } else if head >= 256, head * 2 >= queue.count {
                queue.removeFirst(head)
                head = 0
            }
            return entry.event
        }

        /// Hands the next event to a parked consumer, if both exist.
        mutating func takeHandoff() -> (CheckedContinuation<SourcedCaptureEvent?, Never>, SourcedCaptureEvent?)? {
            guard let waiter else { return nil }
            if let event = pop() {
                self.waiter = nil
                return (waiter, event)
            }
            if finished || terminated {
                self.waiter = nil
                return (waiter, nil)
            }
            return nil
        }
    }

    let capacity: Int
    private let state = Mutex(State())

    private init(capacity: Int) {
        self.capacity = capacity
    }

    /// A new sink and the bounded stream it feeds.
    static func make(capacity: Int = MeetingEventSink.defaultCapacity) -> (AsyncStream<SourcedCaptureEvent>, MeetingEventSink) {
        let sink = MeetingEventSink(capacity: max(1, capacity))
        let stream = AsyncStream<SourcedCaptureEvent>(unfolding: { await sink.next() }, onCancel: { sink.terminate() })
        return (stream, sink)
    }

    func yield(_ event: SourcedCaptureEvent) {
        let source = event.source
        let handoff = state.withLock { st -> (CheckedContinuation<SourcedCaptureEvent?, Never>, SourcedCaptureEvent?)? in
            guard !st.finished, !st.terminated else { return nil }
            if case .audio = event.event {
                guard st.audioQueued < capacity else {
                    Self.recordDrop(event.event, into: &st.sources[source, default: SourceState()])
                    return nil
                }
                Self.flushPending(source, into: &st)
                st.push(event, isAudio: true)
            } else {
                // Control / terminal / timeline events bypass the audio bound; earlier overflow
                // for this source is reported first so ordering is preserved.
                Self.flushPending(source, into: &st)
                st.push(event, isAudio: false)
            }
            return st.takeHandoff()
        }
        if let (waiter, value) = handoff { waiter.resume(returning: value) }
    }

    /// Events dropped for `source` since the stream started (diagnostics and tests).
    func droppedCount(for source: CaptureSourceID) -> Int {
        state.withLock { $0.sources[source]?.dropped ?? 0 }
    }

    /// Reports every still-pending overflow gap (regardless of how full the audio buffer is),
    /// then finishes the stream: the consumer drains everything queued, then sees the end.
    func finish() {
        let handoff = state.withLock { st -> (CheckedContinuation<SourcedCaptureEvent?, Never>, SourcedCaptureEvent?)? in
            guard !st.finished, !st.terminated else { return nil }
            for source in CaptureSourceID.allCases {
                Self.flushPending(source, into: &st)
            }
            st.finished = true
            return st.takeHandoff()
        }
        if let (waiter, value) = handoff { waiter.resume(returning: value) }
    }

    /// The consumer stopped iterating (task cancelled): end the stream now.
    private func terminate() {
        let waiter = state.withLock { st -> CheckedContinuation<SourcedCaptureEvent?, Never>? in
            st.terminated = true
            st.queue.removeAll()
            st.head = 0
            st.audioQueued = 0
            defer { st.waiter = nil }
            return st.waiter
        }
        waiter?.resume(returning: nil)
    }

    /// Next event for the single consumer; nil once finished and drained, or when cancelled.
    private func next() async -> SourcedCaptureEvent? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<SourcedCaptureEvent?, Never>) in
                let ready = state.withLock { st -> SourcedCaptureEvent?? in
                    if st.terminated { return .some(nil) }
                    if let event = st.pop() { return .some(event) }
                    if st.finished { return .some(nil) }
                    st.waiter = continuation
                    return .none
                }
                if case .some(let value) = ready { continuation.resume(returning: value) }
            }
        } onCancel: {
            terminate()
        }
    }

    private static func flushPending(_ source: CaptureSourceID, into st: inout State) {
        guard let pending = st.sources[source]?.pending else { return }
        st.sources[source]?.pending = nil
        let gap = TimelineGap(start: pending.start, end: pending.end, reason: .overflow)
        st.push(SourcedCaptureEvent(source: source, event: .gap(gap)), isAudio: false)
        LVLog.capture.error("meeting capture overflow source=\(source.rawValue, privacy: .public) seconds=\(pending.end.seconds(since: pending.start), privacy: .public)")
    }

    private static func recordDrop(_ event: CaptureEvent, into s: inout SourceState) {
        guard case .audio(let chunk) = event else { return }
        s.dropped += 1
        let range = (start: chunk.start, end: chunk.start.adding(seconds: chunk.duration))
        if let pending = s.pending {
            s.pending = (min(pending.start, range.start), max(pending.end, range.end))
        } else {
            s.pending = range
        }
    }
}
