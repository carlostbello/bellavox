import LVCore

/// One stop per recording, whichever path asks first (manual Stop, quit, total source loss).
/// The losers don't stop again, so a recording is drained and finalized exactly once.
public struct MeetingStopGate: Sendable, Equatable {
    public private(set) var inFlight: MeetingID?
    private var finished: [MeetingID] = []

    public init() {}

    /// True if the caller owns the stop for `id`.
    public mutating func begin(_ id: MeetingID) -> Bool {
        guard inFlight != id, !finished.contains(id) else { return false }
        inFlight = id
        return true
    }

    public mutating func end(_ id: MeetingID) {
        if inFlight == id { inFlight = nil }
        finished.append(id)
        if finished.count > 16 { finished.removeFirst(finished.count - 16) }
    }

    /// The stop for `id` failed before it took effect; allow a retry.
    public mutating func abandon(_ id: MeetingID) {
        if inFlight == id { inFlight = nil }
    }
}
