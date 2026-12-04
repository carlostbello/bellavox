import Foundation
import LVCore

/// Decides when a recording may stop itself because its call ended, from positive browser
/// lifecycle signals only (`CallBridgeMessage`). Pure value: no clocks, no I/O; feed it
/// monotonic seconds.
///
/// What it will stop on (once, for the exact recording it is bound to):
/// - `.left`: the user activated the provider's Leave control and the in-call UI went away
///   (tab still open);
/// - `.tabClosed`: the bound call's tab (or its window) closed;
/// - `.navigatedAway`: the bound call's tab went to another meeting or off the provider's site.
///
/// What it never stops on: silence, mute, mic release, missing audio, timers, calendar end,
/// the browser or its helper processes quitting, a lost/silent bridge, the in-call UI
/// disappearing without a Leave action, a tab returning to the lobby, or any event for a call
/// session that isn't bound to the current recording. Those become `ambiguous` (a visible,
/// labelled Stop reminder) or are ignored.
///
/// Binding: auto-stop needs exactly one call session in `inCall` while the recording runs.
/// It binds at recording start if one call is already in progress, or to the first call that
/// enters `inCall` during the recording. Two or more simultaneous in-call sessions before a
/// binding make the recording manual-only (`conflict`) for its whole lifetime: we can't tell
/// which one is being recorded. Once bound, other calls are ignored.
///
/// Ordering: per call session, a `seq` at or below the last seen one is dropped (duplicates,
/// stale replays after a worker restart); per bridge process, a `hostSeq` at or below the last
/// is dropped. Bridges silent for `livenessTimeout` count as disconnected.
///
/// Freshness: every message carries the wall-clock time the extension observed it. An exit
/// observed before the current recording started can't stop it, even if it is delivered late
/// (e.g. the user left call A while idle, the notification was delayed, and recording B then
/// bound to the cached A), and a buffered replay after an app restart is equally inert.
///
/// Completeness: binding happens only on a full heartbeat snapshot from a bridge (the extension
/// sends one after every batch of phase changes), never on a lone phase delta, so a call that
/// was already in progress in another tab can't be missed and turn a conflict into a binding.
public struct CallExitBinder: Sendable, Equatable {
    public enum ConfirmedExit: String, Sendable, Equatable {
        case leftCall
        case tabClosed
        case navigatedAway

        init?(_ phase: CallBridgePhase) {
            switch phase {
            case .left: self = .leftCall
            case .tabClosed: self = .tabClosed
            case .navigatedAway: self = .navigatedAway
            case .lobby, .inCall, .uiGone: return nil
            }
        }
    }

    /// Exit evidence that is not strong enough to stop a recording.
    public enum AmbiguousReason: String, Sendable, Equatable {
        /// The in-call controls disappeared without a Leave action (reconnect? removed? ended?).
        case callUIGone
        /// The bound tab is back on the pre-join screen (reload or rejoin flow).
        case backInLobby
        /// The browser side closed the bridge (Chrome quit/crashed, extension disabled/reloaded).
        case bridgeDisconnected
        /// No heartbeat from the bridge for `livenessTimeout`.
        case bridgeSilent
        /// The extension stopped listing the bound call without reporting how it ended.
        case callNoLongerReported
    }

    public enum Status: Sendable, Equatable {
        /// The user hasn't opted in (`setEnabled(false)`).
        case disabled
        case notRecording
        /// Opted in, but no live bridge (extension not installed/allowed, Chrome not running,
        /// native host not registered, or policy blocks it). Manual stop only.
        case integrationUnavailable
        /// Bridge live; no call session in progress to bind to yet.
        case waitingForCall
        /// Bound to exactly one call session; a confirmed exit will stop this recording.
        case bound
        /// More than one call was in progress before binding: manual stop only.
        case conflict
        /// Bound, but the latest evidence is ambiguous: show a Stop reminder, keep recording.
        case ambiguous(AmbiguousReason)
        /// A confirmed exit has asked for this recording to stop.
        case stopping(ConfirmedExit)
    }

    public enum Decision: Sendable, Equatable {
        case stop(MeetingID, ConfirmedExit)
    }

    struct TrackedCall: Sendable, Equatable {
        var seq: Int
        var phase: CallBridgePhase
        var bridge: String
    }

    struct BridgeState: Sendable, Equatable {
        var lastHostSeq: Int
        var lastSeen: Double
        var connected: Bool
        /// A complete heartbeat snapshot has been received from this bridge process.
        var snapshotSeen = false
    }

    struct Binding: Sendable, Equatable {
        var call: String
    }

    public var livenessTimeout: Double
    public private(set) var enabled = false
    public private(set) var recording: MeetingID?
    /// Wall-clock start of the current recording (ms since 1970).
    public private(set) var recordingStartedAt: Double?
    private(set) var calls: [String: TrackedCall] = [:]
    private(set) var bridges: [String: BridgeState] = [:]
    private(set) var binding: Binding?
    private(set) var conflict = false
    private(set) var ambiguous: AmbiguousReason?
    private(set) var stopIssued: ConfirmedExit?
    /// Call sessions that already ended (terminal phase seen): never re-tracked, so a stale
    /// replay of an older non-terminal phase can't resurrect them.
    private(set) var ended: Set<String> = []

    public init(livenessTimeout: Double = 15) {
        self.livenessTimeout = livenessTimeout
    }

    // MARK: Status

    public var status: Status {
        guard enabled else { return .disabled }
        guard recording != nil else { return .notRecording }
        if let stopIssued { return .stopping(stopIssued) }
        if binding != nil { return ambiguous.map { .ambiguous($0) } ?? .bound }
        if conflict { return .conflict }
        return hasLiveBridge ? .waitingForCall : .integrationUnavailable
    }

    /// At least one bridge is connected and recently heard from (as of the last input).
    public var hasLiveBridge: Bool { bridges.values.contains { $0.connected } }

    // MARK: Inputs

    public mutating func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        enabled = value
        // Turning it off mid-recording drops the binding (manual only); turning it on
        // mid-recording binds only to what is unambiguous from here on.
        resetRecordingScope()
        if value { _ = tryBind() }
    }

    /// A new recording started at wall-clock `startedAt` (ms since 1970). Any previous binding,
    /// conflict or stop request is discarded.
    @discardableResult
    public mutating func recordingStarted(_ id: MeetingID, at startedAt: Double) -> [Decision] {
        recording = id
        recordingStartedAt = startedAt
        resetRecordingScope()
        _ = tryBind()
        return []
    }

    /// The recording is stopping or stopped (by any path). Later events can't stop anything.
    public mutating func recordingEnded() {
        recording = nil
        recordingStartedAt = nil
        resetRecordingScope()
    }

    public mutating func receive(_ envelope: CallBridgeEnvelope, at now: Double) -> [Decision] {
        _ = expireSilentBridges(now: now)
        if let state = bridges[envelope.bridge], envelope.hostSeq <= state.lastHostSeq { return [] }
        let snapshotSeen = bridges[envelope.bridge]?.snapshotSeen ?? false
        switch envelope.body {
        case .disconnected:
            bridges[envelope.bridge] = BridgeState(lastHostSeq: envelope.hostSeq, lastSeen: now, connected: false, snapshotSeen: snapshotSeen)
            bridgeWentAway(envelope.bridge, reason: .bridgeDisconnected)
            return []
        case .message(let message):
            bridges[envelope.bridge] = BridgeState(lastHostSeq: envelope.hostSeq, lastSeen: now, connected: true, snapshotSeen: snapshotSeen)
            switch message {
            case .call(let id, let seq, let phase, _, let at):
                // Deltas never bind: the heartbeat that follows carries the complete picture.
                return apply(call: id, seq: seq, phase: phase, bridge: envelope.bridge, observedAt: at, bind: false)
            case .heartbeat(_, let snapshots, let at):
                bridges[envelope.bridge]?.snapshotSeen = true
                var decisions: [Decision] = []
                let listed = Set(snapshots.map(\.id))
                // Apply the whole snapshot before binding, so two in-call sessions listed together
                // are a conflict rather than a binding to whichever came first.
                for snapshot in snapshots {
                    decisions += apply(call: snapshot.id, seq: snapshot.seq, phase: snapshot.phase, bridge: envelope.bridge, observedAt: at, bind: false)
                }
                // Unlisted calls from this bridge: unbound ones are forgotten (keeps stale
                // entries from causing false conflicts); a bound one becomes ambiguous.
                for (id, call) in calls where call.bridge == envelope.bridge && !listed.contains(id) {
                    if binding?.call == id {
                        if stopIssued == nil { ambiguous = .callNoLongerReported }
                    } else {
                        calls[id] = nil
                    }
                }
                _ = tryBind()
                return decisions
            }
        }
    }

    /// Liveness check; call periodically (e.g. once a second while recording).
    public mutating func tick(now: Double) {
        _ = expireSilentBridges(now: now)
    }

    // MARK: Internals

    private mutating func resetRecordingScope() {
        binding = nil
        conflict = false
        ambiguous = nil
        stopIssued = nil
    }

    private mutating func apply(call id: String, seq: Int, phase: CallBridgePhase, bridge: String, observedAt: Double, bind: Bool) -> [Decision] {
        if ended.contains(id) { return [] }
        if let existing = calls[id] {
            if seq < existing.seq { return [] }
            if seq == existing.seq {
                // A repeat (heartbeat after a worker/bridge restart). A different phase under the
                // same seq is contradictory: drop it. The same phase refreshes which bridge carries
                // the call and clears bridge-loss ambiguity, but never stops anything.
                guard phase == existing.phase else { return [] }
                calls[id]?.bridge = bridge
                if binding?.call == id, stopIssued == nil {
                    switch phase {
                    case .inCall: ambiguous = nil
                    case .lobby: ambiguous = .backInLobby
                    case .uiGone: ambiguous = .callUIGone
                    case .left, .tabClosed, .navigatedAway: break
                    }
                }
                return []
            }
        }

        if phase.isConfirmedExit {
            let wasTracked = calls[id] != nil
            calls[id] = nil
            ended.insert(id)
            trimEnded()
            guard wasTracked, binding?.call == id, let recording, stopIssued == nil, enabled,
                  let exit = ConfirmedExit(phase) else { return [] }
            // Observed before this recording started: it ended an earlier stretch of the call,
            // not this recording. Drop the binding (that call is over) and keep recording.
            if let startedAt = recordingStartedAt, observedAt < startedAt {
                binding = nil
                return []
            }
            stopIssued = exit
            ambiguous = nil
            return [.stop(recording, exit)]
        }

        calls[id] = TrackedCall(seq: seq, phase: phase, bridge: bridge)
        if binding?.call == id {
            guard stopIssued == nil else { return [] }
            switch phase {
            case .inCall: ambiguous = nil
            case .lobby: ambiguous = .backInLobby
            case .uiGone: ambiguous = .callUIGone
            case .left, .tabClosed, .navigatedAway: break
            }
            return []
        }
        if bind { _ = tryBind() }
        return []
    }

    /// Binds when exactly one live call is in progress; two or more is a sticky conflict.
    private mutating func tryBind() -> Bool {
        guard enabled, recording != nil, binding == nil, !conflict, stopIssued == nil else { return false }
        // Only from bridges that have delivered a complete snapshot, and only when every live
        // bridge has: otherwise an in-progress call elsewhere could still be unknown.
        let live = bridges.filter { $0.value.connected }
        guard live.values.allSatisfy(\.snapshotSeen) else { return false }
        let inCall = calls.filter { $0.value.phase == .inCall && live[$0.value.bridge] != nil }
        if inCall.count == 1, let id = inCall.keys.first {
            binding = Binding(call: id)
            ambiguous = nil
            return true
        }
        if inCall.count > 1 { conflict = true }
        return false
    }

    private mutating func bridgeWentAway(_ bridge: String, reason: AmbiguousReason) {
        for (id, call) in calls where call.bridge == bridge {
            if binding?.call == id {
                if stopIssued == nil { ambiguous = reason }
            } else {
                calls[id] = nil
            }
        }
    }

    private mutating func expireSilentBridges(now: Double) -> Bool {
        var changed = false
        for (id, state) in bridges where state.connected {
            // Time going backwards (or a huge jump) is not evidence either way: rebase.
            if now < state.lastSeen {
                bridges[id]?.lastSeen = now
                continue
            }
            if now - state.lastSeen > livenessTimeout {
                bridges[id]?.connected = false
                bridgeWentAway(id, reason: .bridgeSilent)
                changed = true
            }
        }
        return changed
    }

    private mutating func trimEnded() {
        // Bounded memory; ids are random so a forgotten one won't be reused.
        if ended.count > 512 { ended.removeAll(keepingCapacity: true) }
    }
}

/// One stop per recording, whichever path asks first (manual Stop, confirmed call exit, total
/// source loss). The losers do nothing, so a recording is drained and finalized exactly once.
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

// MARK: - User-facing text

extension CallExitBinder.ConfirmedExit {
    /// Shown on the finished card after an automatic stop.
    public var stopDescription: String {
        switch self {
        case .leftCall: return "Stopped automatically: you left the Google Meet call."
        case .tabClosed: return "Stopped automatically: the Google Meet tab was closed."
        case .navigatedAway: return "Stopped automatically: the Google Meet tab left the call page."
        }
    }
}

extension CallExitBinder.Status {
    public struct Banner: Sendable, Equatable {
        public var text: String
        /// Needs the user's attention (ambiguous end evidence): keep visible with a Stop button.
        public var isReminder: Bool
    }

    /// Capsule line while recording; nil when auto-stop is off or not recording.
    public var banner: Banner? {
        switch self {
        case .disabled, .notRecording:
            return nil
        case .integrationUnavailable:
            return Banner(text: "Manual stop: no Google Meet call reported by the BellaVox Chrome extension.", isReminder: false)
        case .waitingForCall:
            return Banner(text: "Auto-stop will follow the Google Meet call you join in Chrome.", isReminder: false)
        case .bound:
            return Banner(text: "Auto-stop on: recording stops when you leave this Google Meet call.", isReminder: false)
        case .conflict:
            return Banner(text: "Manual stop: more than one Google Meet call is open, so BellaVox can't tell which one this is.", isReminder: false)
        case .stopping(let exit):
            switch exit {
            case .leftCall: return Banner(text: "You left the Google Meet call. Stopping…", isReminder: false)
            case .tabClosed: return Banner(text: "The Google Meet tab closed. Stopping…", isReminder: false)
            case .navigatedAway: return Banner(text: "The Google Meet tab left the call. Stopping…", isReminder: false)
            }
        case .ambiguous(let reason):
            let detail: String
            switch reason {
            case .callUIGone: detail = "Google Meet's call controls disappeared without Leave"
            case .backInLobby: detail = "The Google Meet tab is back on the join screen"
            case .bridgeDisconnected: detail = "Chrome stopped reporting (quit, crashed, or the extension was turned off)"
            case .bridgeSilent: detail = "Chrome hasn't reported for a while"
            case .callNoLongerReported: detail = "The extension no longer reports this call"
            }
            return Banner(text: "Unconfirmed: the call may have ended. \(detail). Still recording — Stop if the meeting is over.", isReminder: true)
        }
    }
}
