import Synchronization
import LVCore

public final class DictationExclusion: Sendable {
    private struct State {
        var jobs: Set<JobID> = []
        weak var gate: MeetingMuteGate?
    }

    private let state = Mutex(State())

    public init() {}

    func newMeeting(at time: HostTime) -> MeetingMuteGate {
        state.withLock { current in
            let gate = MeetingMuteGate()
            if !current.jobs.isEmpty { gate.setMuted(true, at: time) }
            current.gate = gate
            return gate
        }
    }

    public func begin(_ job: JobID, at time: HostTime) {
        state.withLock { current in
            if current.jobs.insert(job).inserted { current.gate?.setMuted(true, at: time) }
        }
    }

    public func end(_ job: JobID, at time: HostTime) {
        state.withLock { current in
            if current.jobs.remove(job) != nil && current.jobs.isEmpty {
                current.gate?.setMuted(false, at: time)
            }
        }
    }
}

/// Mid-meeting microphone mute.
///
/// Meeting tracks are placed by host time (track time = meeting time), so muted microphone audio
/// is replaced by digital silence in place rather than excised: every sample whose timestamp falls
/// in a mute interval is zeroed before it reaches any consumer, and the timeline (and the system
/// track) is untouched. Boundaries are sample-accurate host times, so audio captured after
/// `setMuted(true)` returns is never emitted, even if the resampler had not yet drained it.
///
/// Thread-safe: the actor sets the state, the capture consumer queue applies it.
public final class MeetingMuteGate: Sendable {
    private struct State {
        var intervals: [MuteInterval] = []
    }

    private let state = Mutex(State())

    public init() {}

    /// Mutes or unmutes at `clock.now()`, read inside the lock so no chunk drained after this
    /// call returns can carry post-mute audio. Returns false when the state did not change.
    @discardableResult
    public func setMuted(_ muted: Bool, clock: any HostClock) -> Bool {
        state.withLock { Self.apply(muted, at: clock.now(), to: &$0.intervals) }
    }

    /// Mutes or unmutes at an explicit host time. Only samples not yet emitted are affected.
    @discardableResult
    public func setMuted(_ muted: Bool, at time: HostTime) -> Bool {
        state.withLock { Self.apply(muted, at: time, to: &$0.intervals) }
    }

    public var isMuted: Bool {
        state.withLock { $0.intervals.last?.isOpen ?? false }
    }

    /// Every mute interval so far (the last may be open). Metadata only.
    public var intervals: [MuteInterval] {
        state.withLock { $0.intervals }
    }

    /// Closed mute ranges (an open interval is closed at `now`).
    public func ranges(closingAt now: HostTime) -> [MuteRange] {
        state.withLock { intervals in
            intervals.intervals.map { interval in
                let closed = interval.closed(at: now)
                return MuteRange(start: closed.start, end: closed.end ?? now)
            }
        }
    }

    /// Forgets every interval (a new meeting starts unmuted).
    public func reset() {
        state.withLock { $0.intervals.removeAll() }
    }

    /// Zeroes the muted part of a canonical chunk; returns it unchanged when nothing overlaps.
    public func apply(_ samples: [Float], start: HostTime, sampleRate: Int = CanonicalAudio.sampleRateInt) -> [Float] {
        let snapshot = state.withLock { $0.intervals }
        return Self.silence(samples, start: start, sampleRate: sampleRate, intervals: snapshot)
    }

    /// Pure: zeroes every sample of `samples` whose host time lies in an interval.
    public static func silence(_ samples: [Float], start: HostTime, sampleRate: Int = CanonicalAudio.sampleRateInt, intervals: [MuteInterval]) -> [Float] {
        let muted = MuteExcisor.mutedIndexRanges(count: samples.count, start: start, sampleRate: sampleRate, intervals: intervals)
        guard !muted.isEmpty else { return samples }
        var out = samples
        out.withUnsafeMutableBufferPointer { buffer in
            for range in muted {
                for index in range { buffer[index] = 0 }
            }
        }
        return out
    }

    static func apply(_ muted: Bool, at time: HostTime, to intervals: inout [MuteInterval]) -> Bool {
        let isOpen = intervals.last?.isOpen ?? false
        if muted {
            guard !isOpen else { return false }
            intervals.append(MuteInterval(start: time, end: nil))
            return true
        }
        guard isOpen, let last = intervals.popLast() else { return false }
        intervals.append(last.closed(at: time))
        return true
    }
}
