import LVCore

/// Carbon `kEventHotKeyPressed` / `kEventHotKeyReleased` reduced to plain values for pure testing.
public struct CopyShortcutEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case pressed
        case released
    }

    public var kind: Kind
    public var signature: UInt32
    public var registrationID: UInt32
    public var time: HostTime

    public init(kind: Kind, signature: UInt32, registrationID: UInt32, time: HostTime) {
        self.kind = kind
        self.signature = signature
        self.registrationID = registrationID
        self.time = time
    }
}

public enum CopyShortcutEventDisposition: Sendable, Equatable {
    /// Foreign signature or stale/inactive registration ID: pass `eventNotHandledErr` onward.
    case notOurs
    /// Matched our active registration, but suppressed (release, key repeat while held, or bounce).
    case ignored
    /// Matched our active registration as a distinct press: toggle dictation once.
    case toggle
}

/// Pure press/release/repeat/rapid-toggle state machine for a Carbon shortcut.
///
/// Guarantees:
/// - Only events matching the configured signature and current `activeRegistrationID` are owned.
/// - `released` clears `isChordHeld` and never toggles dictation (no hold-to-talk stop on release).
/// - Repeated `pressed` events while `isChordHeld` is true are suppressed; each repeat refreshes
///   `lastPressedAt` so holding the chord arbitrarily long never re-triggers.
/// - If the OS ever drops `kEventHotKeyReleased` (e.g. a system permission dialog took focus), a
///   fresh press after `lostReleaseRecoverySeconds` of silence recovers cleanly instead of wedging.
/// - Separate presses closer than `minimumToggleIntervalSeconds` are debounced so switch bounce or
///   an accidental double-tap does not start and immediately stop dictation.
public struct CopyShortcutStateMachine: Sendable {
    public static let signature: UInt32 = 0x4256_4F58 // 'BVOX'
    public static let defaultMinimumToggleIntervalSeconds: Double = 0.25
    public static let defaultLostReleaseRecoverySeconds: Double = 2.5

    public var minimumToggleIntervalSeconds: Double
    public var lostReleaseRecoverySeconds: Double
    let eventSignature: UInt32

    public private(set) var activeRegistrationID: UInt32?
    public private(set) var isChordHeld = false
    private var lastPressedAt: HostTime?
    private var lastTriggeredAt: HostTime?

    public init(
        minimumToggleIntervalSeconds: Double = CopyShortcutStateMachine.defaultMinimumToggleIntervalSeconds,
        lostReleaseRecoverySeconds: Double = CopyShortcutStateMachine.defaultLostReleaseRecoverySeconds,
        eventSignature: UInt32 = CopyShortcutStateMachine.signature
    ) {
        self.minimumToggleIntervalSeconds = minimumToggleIntervalSeconds
        self.lostReleaseRecoverySeconds = lostReleaseRecoverySeconds
        self.eventSignature = eventSignature
    }

    public mutating func activate(registrationID: UInt32) {
        activeRegistrationID = registrationID
        isChordHeld = false
        lastPressedAt = nil
    }

    public mutating func deactivate() {
        activeRegistrationID = nil
        isChordHeld = false
        lastPressedAt = nil
    }

    public mutating func handle(_ event: CopyShortcutEvent) -> CopyShortcutEventDisposition {
        guard let expectedID = activeRegistrationID,
              event.signature == eventSignature,
              event.registrationID == expectedID else {
            return .notOurs
        }

        switch event.kind {
        case .released:
            isChordHeld = false
            return .ignored

        case .pressed:
            if isChordHeld {
                if let previousPress = lastPressedAt,
                   event.time.seconds(since: previousPress) < lostReleaseRecoverySeconds {
                    lastPressedAt = event.time
                    return .ignored
                }
                // Silence exceeded `lostReleaseRecoverySeconds`: `released` was dropped by the OS.
            }
            isChordHeld = true
            lastPressedAt = event.time

            if let lastTrigger = lastTriggeredAt,
               event.time.seconds(since: lastTrigger) < minimumToggleIntervalSeconds {
                return .ignored
            }
            lastTriggeredAt = event.time
            return .toggle
        }
    }
}
