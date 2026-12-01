import Foundation
import LVCore
import Synchronization
import os

/// Bounded, overflow-aware front end for a meeting's capture stream.
///
/// The stream buffers at most `capacity` events (`.bufferingOldest`): when the consumer (the
/// meeting session writing tracks to disk) falls behind, the newest events are dropped instead of
/// growing memory without bound. Dropped audio is never silent loss: each source remembers the
/// host-time range it dropped and, on its next successful yield, emits that range as an explicit
/// `TimelineGap(reason: .overflow)` *before* any later event, so the header and track record the
/// discontinuity (the track writer zero-fills it when the next chunk arrives).
///
/// Thread-safe: producers on the capture queues and the engine actor may yield concurrently.
/// Per-source state and the yield happen under one lock, so a source's overflow gap is always
/// ordered before that source's next delivered event.
final class MeetingEventSink: Sendable {
    /// Default buffer: ~5 s of both sources at the 10 ms drain cadence (a few hundred KB), enough
    /// to ride out a slow `fsync` without bounding the meeting by RAM.
    static let defaultCapacity = 1024

    private struct SourceState {
        /// Host-time range of dropped events not yet reported as a gap.
        var pending: (start: HostTime, end: HostTime)?
        /// Events dropped for this source over the stream's lifetime.
        var dropped = 0
    }

    let capacity: Int
    private let continuation: AsyncStream<SourcedCaptureEvent>.Continuation
    private let state = Mutex<[CaptureSourceID: SourceState]>([:])

    private init(capacity: Int, continuation: AsyncStream<SourcedCaptureEvent>.Continuation) {
        self.capacity = capacity
        self.continuation = continuation
    }

    /// A new sink and the bounded stream it feeds.
    static func make(capacity: Int = MeetingEventSink.defaultCapacity) -> (AsyncStream<SourcedCaptureEvent>, MeetingEventSink) {
        let bounded = max(1, capacity)
        let (stream, continuation) = AsyncStream<SourcedCaptureEvent>.makeStream(bufferingPolicy: .bufferingOldest(bounded))
        return (stream, MeetingEventSink(capacity: bounded, continuation: continuation))
    }

    func yield(_ event: SourcedCaptureEvent) {
        let source = event.source
        state.withLock { all in
            var s = all[source] ?? SourceState()
            defer { all[source] = s }
            // Report earlier overflow first; while even the gap cannot be queued, keep dropping
            // (and extending the gap) so nothing is delivered out of order.
            if let pending = s.pending {
                let gap = SourcedCaptureEvent(source: source, event: .gap(TimelineGap(start: pending.start, end: pending.end, reason: .overflow)))
                switch continuation.yield(gap) {
                case .dropped:
                    Self.recordDrop(event.event, into: &s)
                    return
                case .enqueued:
                    s.pending = nil
                    LVLog.capture.error("meeting capture overflow source=\(source.rawValue, privacy: .public) seconds=\(pending.end.seconds(since: pending.start), privacy: .public)")
                case .terminated:
                    return
                @unknown default:
                    return
                }
            }
            if case .dropped = continuation.yield(event) {
                Self.recordDrop(event.event, into: &s)
            }
        }
    }

    /// Events dropped for `source` since the stream started (diagnostics and tests).
    func droppedCount(for source: CaptureSourceID) -> Int {
        state.withLock { $0[source]?.dropped ?? 0 }
    }

    /// Attempts to report every still-pending overflow gap, then finishes the stream.
    func finish() {
        state.withLock { all in
            for (source, s) in all {
                guard let pending = s.pending else { continue }
                let gap = SourcedCaptureEvent(source: source, event: .gap(TimelineGap(start: pending.start, end: pending.end, reason: .overflow)))
                if case .enqueued = continuation.yield(gap) { all[source]?.pending = nil }
            }
        }
        continuation.finish()
    }

    private static func recordDrop(_ event: CaptureEvent, into s: inout SourceState) {
        s.dropped += 1
        let range: (start: HostTime, end: HostTime)
        switch event {
        case .audio(let chunk):
            range = (chunk.start, chunk.start.adding(seconds: chunk.duration))
        case .gap(let gap):
            range = (gap.start, gap.end)
        case .deviceChanged, .failed:
            // Not representable on the timeline; the surrounding audio gap covers the loss.
            LVLog.capture.error("meeting capture dropped a control event under overflow")
            return
        }
        if let pending = s.pending {
            s.pending = (min(pending.start, range.start), max(pending.end, range.end))
        } else {
            s.pending = range
        }
    }
}
