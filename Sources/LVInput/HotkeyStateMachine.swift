import LVCore

/// Tag stamped into `eventSourceUserData` of every event Local Voice synthesizes, so the event
/// tap can ignore them. Duplicated in LVDelivery (`SyntheticEventTag`) because neither module
/// depends on the other; the two values MUST stay equal (asserted by both test targets).
public enum SyntheticEventTag {
    public static let value: Int64 = 0x4C56_4F49_4345 // "LVOICE"
}

/// Modifier state, independent of AppKit/CoreGraphics. Generic bits mirror `CGEventFlags`;
/// side-specific bits mirror the NX_DEVICE* masks carried in the low bits of `CGEventFlags`.
public struct KeyModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let shift = KeyModifiers(rawValue: 1 << 0)
    public static let control = KeyModifiers(rawValue: 1 << 1)
    public static let option = KeyModifiers(rawValue: 1 << 2)
    public static let command = KeyModifiers(rawValue: 1 << 3)
    public static let function = KeyModifiers(rawValue: 1 << 4)
    public static let leftControl = KeyModifiers(rawValue: 1 << 8)
    public static let rightControl = KeyModifiers(rawValue: 1 << 9)
    public static let leftOption = KeyModifiers(rawValue: 1 << 10)
    public static let rightOption = KeyModifiers(rawValue: 1 << 11)
    public static let leftCommand = KeyModifiers(rawValue: 1 << 12)
    public static let rightCommand = KeyModifiers(rawValue: 1 << 13)

    /// Modifiers that disqualify Hold-Space-to-mute (Space must be bare).
    public static let spaceBlocking: KeyModifiers = [.shift, .control, .option, .command, .function]

    /// Builds modifiers from raw `CGEventFlags` bits.
    public init(cgEventFlags raw: UInt64) {
        var m: KeyModifiers = []
        if raw & 0x0002_0000 != 0 { m.insert(.shift) }        // maskShift
        if raw & 0x0004_0000 != 0 { m.insert(.control) }      // maskControl
        if raw & 0x0008_0000 != 0 { m.insert(.option) }       // maskAlternate
        if raw & 0x0010_0000 != 0 { m.insert(.command) }      // maskCommand
        if raw & 0x0080_0000 != 0 { m.insert(.function) }     // maskSecondaryFn
        if raw & 0x0000_0001 != 0 { m.insert(.leftControl) }  // NX_DEVICELCTLKEYMASK
        if raw & 0x0000_2000 != 0 { m.insert(.rightControl) } // NX_DEVICERCTLKEYMASK
        if raw & 0x0000_0020 != 0 { m.insert(.leftOption) }   // NX_DEVICELALTKEYMASK
        if raw & 0x0000_0040 != 0 { m.insert(.rightOption) }  // NX_DEVICERALTKEYMASK
        if raw & 0x0000_0008 != 0 { m.insert(.leftCommand) }  // NX_DEVICELCMDKEYMASK
        if raw & 0x0000_0010 != 0 { m.insert(.rightCommand) } // NX_DEVICERCMDKEYMASK
        self = m
    }
}

/// Virtual key codes used by the state machine (HIToolbox `kVK_*`).
public enum KeyCode {
    public static let space: UInt16 = 49
    public static let escape: UInt16 = 53
    public static let rightCommand: UInt16 = 54
    public static let leftCommand: UInt16 = 55
    public static let leftOption: UInt16 = 58
    public static let leftControl: UInt16 = 59
    public static let rightOption: UInt16 = 61
    public static let function: UInt16 = 63
    public static let v: UInt16 = 9
}

/// One keyboard event as seen by the tap, reduced to plain values.
public struct HotkeyEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case keyDown, keyUp, flagsChanged, mouseDown, tapDisabled
    }

    public var kind: Kind
    public var keyCode: UInt16
    public var modifiers: KeyModifiers
    public var isAutorepeat: Bool
    public var time: HostTime
    /// `IsSecureEventInputEnabled()`; the monitor only evaluates it for Space key-downs.
    public var secureInputEnabled: Bool

    public init(kind: Kind, keyCode: UInt16 = 0, modifiers: KeyModifiers = [], isAutorepeat: Bool = false, time: HostTime, secureInputEnabled: Bool = false) {
        self.kind = kind
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.isAutorepeat = isAutorepeat
        self.time = time
        self.secureInputEnabled = secureInputEnabled
    }
}

/// What to do with an event: swallow it (return nil from the tap) and which intents to emit.
public struct HotkeyDecision: Sendable, Equatable {
    public var swallow: Bool
    public var intents: [DictationIntent]
    public init(swallow: Bool = false, intents: [DictationIntent] = []) {
        self.swallow = swallow
        self.intents = intents
    }
    public static let pass = HotkeyDecision()
}

/// Pure push-to-talk / hands-free / cancel / hold-Space-to-mute state machine
/// (neon.md §1, `HotkeyConfiguration`). No AppKit, no clocks: time comes from events.
///
/// - Trigger press in idle (or finalizing) -> `.start`.
/// - Release after >= holdThreshold -> `.stop` (push-to-talk).
/// - Quick release -> `.continueHandsFree` if `tapTogglesHandsFree`, else `.cancel(discard: true)`.
/// - Next trigger press in hands-free -> `.stop`.
/// - Esc in any active state -> `.cancel(discard: false)`, swallowed (down, repeats and up).
///   With `confirmLongCancel`, a session older than `longDictationSeconds` first emits
///   `.cancelArmed` and only a second Esc within `cancelConfirmWindowSeconds` cancels.
/// - Option-Shift-V (no Command/Control) drives Paste Last tap/hold and is swallowed. Inside the
///   trigger's chord window it also cancels the blip like any other chord.
/// - Space in hands-free, bare, no secure input -> swallowed; `.mute(true)` on down,
///   `.mute(false)` on up. Any exit while muted emits `.mute(false)` first.
/// - A non-modifier key pressed while the trigger is held but before the hold threshold is a
///   chord (e.g. Option+letter): `.cancel(discard: true)` and the key passes through.
/// - Trigger modifier events themselves are never swallowed (no stuck modifiers in apps).
public struct HotkeyStateMachine: Sendable {
    public enum State: Sendable, Equatable {
        case idle
        /// Trigger held; push-to-talk vs tap is decided on release.
        case pressed(since: HostTime)
        case handsFree
        case handsFreeMuted(since: HostTime)
        /// Capture stopped; transcription/delivery in flight. Esc still cancels.
        case finalizing(since: HostTime)
        /// A chord was detected; ignore the trigger until it is released.
        case chordSuppressed
    }

    /// `finalizing` expires on its own so a coordinator that never calls `finalizingEnded()`
    /// cannot leave Esc swallowed system-wide.
    public static let finalizingTimeoutSeconds: Double = 30

    public private(set) var configuration: HotkeyConfiguration
    public private(set) var state: State = .idle
    public private(set) var triggerDown = false
    private var swallowEscapeUntilUp = false
    private var swallowSpaceUntilUp = false
    private var swallowPickerKeyUntilUp = false
    private var pickerPressedAt: HostTime?
    public static let pickerHoldSeconds = 0.2
    public var pickerVisible = false
    /// When the current session started (trigger press from idle/finalizing).
    private var sessionStart: HostTime?
    /// First Esc of a long-dictation cancel confirmation.
    private var cancelArmedAt: HostTime?

    public init(configuration: HotkeyConfiguration = HotkeyConfiguration()) {
        self.configuration = configuration
    }

    public var isMuted: Bool {
        if case .handsFreeMuted = state { return true }
        return false
    }

    public var isActive: Bool {
        switch state {
        case .idle, .chordSuppressed: return false
        case .pressed, .handsFree, .handsFreeMuted, .finalizing: return true
        }
    }

    public mutating func update(_ configuration: HotkeyConfiguration) {
        if configuration.trigger != self.configuration.trigger || configuration.shortcutSide != self.configuration.shortcutSide {
            triggerDown = false
            if case .chordSuppressed = state { state = .idle }
        }
        self.configuration = configuration
    }

    /// The coordinator ended the session for a non-key reason (error, max length, delivered).
    public mutating func sessionEnded() {
        state = triggerDown ? .chordSuppressed : .idle
        cancelArmedAt = nil
    }

    /// True while a first Esc is waiting for its confirming second press.
    public func isCancelArmed(at time: HostTime) -> Bool {
        guard let armed = cancelArmedAt else { return false }
        return time.seconds(since: armed) <= HotkeyConfiguration.cancelConfirmWindowSeconds
    }

    /// The pipeline of the last stopped job finished: leave `.finalizing` only. Any other state
    /// belongs to a newer session (rapid repeat) and is kept (Neon re-review #3).
    public mutating func finalizingEnded() {
        if case .finalizing = state { state = .idle }
    }

    public mutating func handle(_ event: HotkeyEvent) -> HotkeyDecision {
        let pickerEdge = finishPickerGesture(on: event)
        var decision = handleDictation(event)
        if let pickerEdge { decision.intents.insert(.pasteLastShortcut(pickerEdge), at: 0) }
        return decision
    }

    private mutating func handleDictation(_ event: HotkeyEvent) -> HotkeyDecision {
        expireFinalizing(at: event.time)
        switch event.kind {
        case .tapDisabled:
            return handleTapDisabled(event)
        case .mouseDown:
            return .pass
        case .flagsChanged:
            return handleFlagsChanged(event)
        case .keyDown:
            return handleKeyDown(event)
        case .keyUp:
            return handleKeyUp(event)
        }
    }

    // MARK: - Events

    private mutating func handleTapDisabled(_ event: HotkeyEvent) -> HotkeyDecision {
        // Key-ups may have been lost while disabled: close mute, stop swallowing.
        swallowSpaceUntilUp = false
        swallowEscapeUntilUp = false
        swallowPickerKeyUntilUp = false
        if case .handsFreeMuted = state {
            state = .handsFree
            return HotkeyDecision(intents: [.mute(false, at: event.time)])
        }
        return .pass
    }

    private mutating func handleFlagsChanged(_ event: HotkeyEvent) -> HotkeyDecision {
        guard let down = triggerIsDown(event), down != triggerDown else { return .pass }
        triggerDown = down
        return down ? triggerPressed(at: event.time) : triggerReleased(at: event.time)
    }

    private mutating func triggerPressed(at time: HostTime) -> HotkeyDecision {
        switch state {
        case .idle, .finalizing:
            if pickerVisible {
                state = .chordSuppressed
                return .pass
            }
            state = .pressed(since: time)
            sessionStart = time
            cancelArmedAt = nil
            return HotkeyDecision(intents: [.start(at: time)])
        case .handsFree:
            state = .finalizing(since: time)
            return HotkeyDecision(intents: [.stop(at: time)])
        case .handsFreeMuted:
            state = .finalizing(since: time)
            return HotkeyDecision(intents: [.mute(false, at: time), .stop(at: time)])
        case .pressed, .chordSuppressed:
            return .pass
        }
    }

    private mutating func triggerReleased(at time: HostTime) -> HotkeyDecision {
        switch state {
        case .pressed(let since):
            if configuration.shortcutMode != .tap, time.seconds(since: since) >= configuration.holdThresholdSeconds {
                state = .finalizing(since: time)
                return HotkeyDecision(intents: [.stop(at: time)])
            }
            if configuration.shortcutMode != .hold {
                state = .handsFree
                return HotkeyDecision(intents: [.continueHandsFree])
            }
            state = .idle
            return HotkeyDecision(intents: [.cancel(at: time, discard: true)])
        case .chordSuppressed:
            state = .idle
            return .pass
        case .idle, .handsFree, .handsFreeMuted, .finalizing:
            return .pass
        }
    }

    private mutating func handleKeyDown(_ event: HotkeyEvent) -> HotkeyDecision {
        if event.keyCode == KeyCode.escape {
            if swallowEscapeUntilUp { return HotkeyDecision(swallow: true) }
            if configuration.escapeCancels && isActive && !event.isAutorepeat {
                if needsCancelConfirmation(at: event.time) {
                    cancelArmedAt = event.time
                    swallowEscapeUntilUp = true
                    return HotkeyDecision(swallow: true, intents: [.cancelArmed(at: event.time)])
                }
                cancelArmedAt = nil
                var intents: [DictationIntent] = []
                if isMuted { intents.append(.mute(false, at: event.time)) }
                intents.append(.cancel(at: event.time, discard: false))
                state = triggerDown ? .chordSuppressed : .idle
                swallowEscapeUntilUp = true
                return HotkeyDecision(swallow: true, intents: intents)
            }
            return .pass
        }

        if event.keyCode == KeyCode.v {
            if swallowPickerKeyUntilUp { return HotkeyDecision(swallow: true) }
            if isPickerShortcut(event) {
                var intents: [DictationIntent] = []
                if case .pressed(let since) = state,
                   configuration.shortcutMode == .tap || event.time.seconds(since: since) < configuration.holdThresholdSeconds {
                    // The trigger was the Option half of the chord: drop the blip.
                    state = .chordSuppressed
                    intents.append(.cancel(at: event.time, discard: true))
                }
                if state == .idle || state == .chordSuppressed {
                    swallowPickerKeyUntilUp = true
                    pickerPressedAt = event.time
                    intents.append(.pasteLastShortcut(.pressed(at: event.time)))
                    return HotkeyDecision(swallow: true, intents: intents)
                }
            }
        }

        if event.keyCode == KeyCode.space {
            if swallowSpaceUntilUp { return HotkeyDecision(swallow: true) }
            if case .handsFree = state,
               configuration.holdSpaceToMute,
               !event.isAutorepeat,
               event.modifiers.isDisjoint(with: .spaceBlocking),
               !event.secureInputEnabled {
                state = .handsFreeMuted(since: event.time)
                swallowSpaceUntilUp = true
                return HotkeyDecision(swallow: true, intents: [.mute(true, at: event.time)])
            }
            // Space here is a normal key; fall through to chord detection.
        }

        if case .pressed(let since) = state, !event.isAutorepeat,
           configuration.shortcutMode == .tap || event.time.seconds(since: since) < configuration.holdThresholdSeconds {
            // Trigger + another key before the hold threshold: the user is typing a chord.
            state = .chordSuppressed
            return HotkeyDecision(intents: [.cancel(at: event.time, discard: true)])
        }
        return .pass
    }

    private mutating func handleKeyUp(_ event: HotkeyEvent) -> HotkeyDecision {
        if event.keyCode == KeyCode.escape, swallowEscapeUntilUp {
            swallowEscapeUntilUp = false
            return HotkeyDecision(swallow: true)
        }
        if event.keyCode == KeyCode.v, swallowPickerKeyUntilUp {
            swallowPickerKeyUntilUp = false
            return HotkeyDecision(swallow: true)
        }
        if event.keyCode == KeyCode.space, swallowSpaceUntilUp {
            swallowSpaceUntilUp = false
            if case .handsFreeMuted = state {
                state = .handsFree
                return HotkeyDecision(swallow: true, intents: [.mute(false, at: event.time)])
            }
            return HotkeyDecision(swallow: true)
        }
        return .pass
    }

    // MARK: - Helpers

    // Hex src/paste/gesture.rs. Judge tap/hold from the event timestamps and finish when
    // either chord modifier is released. Still swallow the V key-up if it comes later.
    private mutating func finishPickerGesture(on event: HotkeyEvent) -> PasteLastShortcutEvent? {
        guard let pressed = pickerPressedAt else { return nil }
        let released: Bool
        switch event.kind {
        case .mouseDown, .tapDisabled:
            pickerPressedAt = nil
            return .cancelled
        case .keyDown:
            guard event.keyCode != KeyCode.v && !event.isAutorepeat else { return nil }
            pickerPressedAt = nil
            return .cancelled
        case .keyUp:
            released = event.keyCode == KeyCode.v
        case .flagsChanged:
            if !event.modifiers.isDisjoint(with: [.command, .control]) {
                pickerPressedAt = nil
                return .cancelled
            }
            released = !event.modifiers.contains([.option, .shift])
        }
        guard released else { return nil }
        pickerPressedAt = nil
        return .released(held: event.time.seconds(since: pressed) >= Self.pickerHoldSeconds)
    }

    private func isPickerShortcut(_ event: HotkeyEvent) -> Bool {
        configuration.pasteLastPickerShortcut
            && !event.isAutorepeat
            && event.modifiers.contains(.option)
            && event.modifiers.contains(.shift)
            && event.modifiers.isDisjoint(with: [.command, .control])
    }

    /// A long session asks for a second Esc; the second Esc inside the window cancels.
    private func needsCancelConfirmation(at time: HostTime) -> Bool {
        guard configuration.confirmLongCancel, let start = sessionStart else { return false }
        guard time.seconds(since: start) >= HotkeyConfiguration.longDictationSeconds else { return false }
        return !isCancelArmed(at: time)
    }

    private mutating func expireFinalizing(at time: HostTime) {
        if case .finalizing(let since) = state, time.seconds(since: since) > Self.finalizingTimeoutSeconds {
            state = .idle
        }
    }

    /// Whether the configured trigger is held according to this flagsChanged event, or nil when
    /// the event says nothing about it.
    func triggerIsDown(_ event: HotkeyEvent) -> Bool? {
        let m = event.modifiers
        switch configuration.trigger {
        case .rightOption:
            return triggerSide(m, generic: .option, left: .leftOption, right: .rightOption, keyCode: event.keyCode,
                               leftKey: KeyCode.leftOption, rightKey: KeyCode.rightOption)
        case .rightCommand:
            return triggerSide(m, generic: .command, left: .leftCommand, right: .rightCommand, keyCode: event.keyCode,
                               leftKey: KeyCode.leftCommand, rightKey: KeyCode.rightCommand)
        case .function:
            return m.contains(.function)
        case .leftControlOption:
            let control = sided(m, generic: .control, left: .rightControl, right: .leftControl, keyCode: event.keyCode, triggerKey: KeyCode.leftControl)
            let option = sided(m, generic: .option, left: .rightOption, right: .leftOption, keyCode: event.keyCode, triggerKey: KeyCode.leftOption)
            switch (control, option) {
            case (let c?, let o?): return c && o
            // One half unknown (no device bits): a released half breaks the combo; otherwise
            // the event says nothing new.
            case (let c?, nil): return c ? nil : false
            case (nil, let o?): return o ? nil : false
            case (nil, nil): return nil
            }
        }
    }

    private func triggerSide(_ modifiers: KeyModifiers, generic: KeyModifiers, left: KeyModifiers, right: KeyModifiers,
                             keyCode: UInt16, leftKey: UInt16, rightKey: UInt16) -> Bool? {
        switch configuration.shortcutSide {
        case .left:
            sided(modifiers, generic: generic, left: right, right: left, keyCode: keyCode, triggerKey: leftKey)
        case .either:
            !modifiers.isDisjoint(with: [generic, left, right])
        case .right:
            sided(modifiers, generic: generic, left: left, right: right, keyCode: keyCode, triggerKey: rightKey)
        }
    }

    /// Side-specific modifier state. `right` is the side that counts as the trigger and `left`
    /// the other side. Uses device bits when present; without them (synthetic events) only an
    /// event for the trigger key itself is trusted.
    private func sided(_ m: KeyModifiers, generic: KeyModifiers, left: KeyModifiers, right: KeyModifiers, keyCode: UInt16, triggerKey: UInt16) -> Bool? {
        if m.contains(right) { return true }
        if m.contains(left) || !m.contains(generic) { return false }
        // Generic flag without device bits.
        return keyCode == triggerKey ? true : nil
    }
}
