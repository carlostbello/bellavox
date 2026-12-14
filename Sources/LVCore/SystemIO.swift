import Foundation

// MARK: - Capture

/// Dictation microphone capture with pre-roll, mute excision and cancellation.
public protocol DictationRecording: Sendable {
    /// Start the input device and keep a rolling pre-roll ring. Requires microphone permission.
    func prewarm() async throws
    /// Release the input device when idle (privacy indicator off).
    func idle() async
    func begin(_ job: JobID, pressedAt: HostTime) async throws
    func begin(_ job: JobID, pressedAt: HostTime, provisional: Bool) async throws
    func markIntentional(_ job: JobID) async
    func recordingDeadline(_ job: JobID) async -> HostTime?
    /// Muted samples between `at(true)` and `at(false)` are dropped before any consumer.
    func setMuted(_ muted: Bool, at: HostTime, job: JobID) async
    /// Returns post-excision canonical audio for `[pressedAt - preRoll, releasedAt + tail]`.
    func finish(_ job: JobID, releasedAt: HostTime) async throws -> AudioSpan
    /// Recent contiguous, unmuted audio from the active job, excluding pre-roll.
    func recentAudio(_ job: JobID, maximumSamples: Int) async -> AudioSpan?
    /// Finish at an already captured boundary, with no adaptive release tail.
    func finishImmediately(_ job: JobID, at end: HostTime) async throws -> AudioSpan
    /// Discards all audio for the job. Never retained.
    func cancel(_ job: JobID) async
    /// Latest post-excision RMS (0...1) for the HUD meter. Cheap, lock-free read.
    func currentLevel() -> Float
}

public extension DictationRecording {
    func begin(_ job: JobID, pressedAt: HostTime, provisional: Bool) async throws {
        try await begin(job, pressedAt: pressedAt)
    }

    func markIntentional(_ job: JobID) async {}
    func recordingDeadline(_ job: JobID) async -> HostTime? { nil }

    func recentAudio(_ job: JobID, maximumSamples: Int) async -> AudioSpan? { nil }

    func finishImmediately(_ job: JobID, at end: HostTime) async throws -> AudioSpan {
        try await finish(job, releasedAt: end)
    }
}

/// Meeting capture: independent microphone and system-audio tracks on one host-time timeline.
public protocol MeetingCapturing: Sendable {
    /// Starts the requested sources. A source that fails to start yields `.failed` on the stream
    /// and the other source continues (e.g. mic-only when system audio permission is denied).
    func start(sources: Set<CaptureSourceID>) async throws -> AsyncStream<SourcedCaptureEvent>
    func stop() async
}

/// Optional capability of a `MeetingCapturing` implementation: mid-meeting microphone mute.
/// While muted, microphone samples are replaced by digital silence before any consumer (the
/// track timeline stays continuous) and the system-audio track keeps recording.
public protocol MeetingMicrophoneMuting: Sendable {
    func setMicMuted(_ muted: Bool) async
}

// MARK: - Input

public enum DictationMode: String, Sendable, Codable, Equatable {
    case pushToTalk
    case handsFree
}

/// High-level intents produced by the hotkey state machine (LVInput) for the dictation coordinator.
public enum PasteLastShortcutEvent: Sendable, Equatable {
    case pressed(at: HostTime)
    case released(held: Bool)
    case cancelled
}

public enum DictationIntent: Sendable, Equatable {
    /// Trigger pressed in idle: start capturing now (target identity is captured at this moment).
    case start(at: HostTime)
    /// Trigger released quickly: keep recording in hands-free mode until the next press.
    case continueHandsFree
    /// Finish capture and transcribe.
    case stop(at: HostTime)
    /// Cancel: discard audio, never paste. `discard` is true for accidental blips.
    case cancel(at: HostTime, discard: Bool)
    /// Hold-Space mute boundary (hands-free only).
    case mute(Bool, at: HostTime)
    /// First Esc during a long dictation when confirmation is on: nothing is cancelled yet; a
    /// second Esc within `HotkeyConfiguration.cancelConfirmWindowSeconds` cancels. UI hint only.
    case cancelArmed(at: HostTime)
    /// Option-Shift-V gesture edges owned by the picker, outside the dictation coordinator.
    case pasteLastShortcut(PasteLastShortcutEvent)
}

public struct HotkeyConfiguration: Sendable, Codable, Equatable {
    public enum Trigger: String, Sendable, Codable, CaseIterable {
        case rightOption, rightCommand, function, leftControlOption
    }
    public enum ShortcutSide: String, Sendable, Codable, CaseIterable {
        case left = "Left"
        case either = "Either"
        case right = "Right"
    }

    public enum ShortcutMode: String, Sendable, CaseIterable {
        case hold = "Hold"
        case tap = "Tap"
        case holdOrTap = "Hold or tap"
    }

    /// Dictations at least this long ask for a second Esc before discarding (when enabled).
    public static let longDictationSeconds: Double = 15
    /// How long the first Esc stays armed.
    public static let cancelConfirmWindowSeconds: Double = 3

    public var trigger: Trigger
    public var shortcutSide = ShortcutSide.right
    private var tapOnly = false
    public var shortcutMode: ShortcutMode {
        get { tapOnly ? .tap : tapTogglesHandsFree ? .holdOrTap : .hold }
        set {
            tapOnly = newValue == .tap
            tapTogglesHandsFree = newValue == .holdOrTap
        }
    }

    public var holdThresholdSeconds: Double
    public var tapTogglesHandsFree: Bool
    public var holdSpaceToMute: Bool
    public var escapeCancels: Bool
    /// Require a second Esc to discard a dictation longer than `longDictationSeconds`.
    public var confirmLongCancel: Bool
    /// Recognize Option-Shift-V system-wide to paste on tap or browse on hold.
    public var pasteLastPickerShortcut: Bool
    public init(trigger: Trigger = .rightOption, holdThresholdSeconds: Double = 0.25, tapTogglesHandsFree: Bool = true, holdSpaceToMute: Bool = true, escapeCancels: Bool = true, confirmLongCancel: Bool = true, pasteLastPickerShortcut: Bool = true) {
        self.trigger = trigger
        self.holdThresholdSeconds = holdThresholdSeconds
        self.tapTogglesHandsFree = tapTogglesHandsFree
        self.holdSpaceToMute = holdSpaceToMute
        self.escapeCancels = escapeCancels
        self.confirmLongCancel = confirmLongCancel
        self.pasteLastPickerShortcut = pasteLastPickerShortcut
    }

    private enum CodingKeys: String, CodingKey {
        case trigger, holdThresholdSeconds, tapTogglesHandsFree, holdSpaceToMute, escapeCancels
        case confirmLongCancel, pasteLastPickerShortcut, shortcutSide, tapOnly
    }

    /// Tolerant decoding: keys added after the first release take their defaults.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = HotkeyConfiguration()
        trigger = (try? c.decodeIfPresent(Trigger.self, forKey: .trigger)) ?? d.trigger
        shortcutSide = (try? c.decodeIfPresent(ShortcutSide.self, forKey: .shortcutSide)) ?? d.shortcutSide
        tapOnly = (try? c.decodeIfPresent(Bool.self, forKey: .tapOnly)) ?? d.tapOnly
        holdThresholdSeconds = try c.decodeIfPresent(Double.self, forKey: .holdThresholdSeconds) ?? d.holdThresholdSeconds
        tapTogglesHandsFree = try c.decodeIfPresent(Bool.self, forKey: .tapTogglesHandsFree) ?? d.tapTogglesHandsFree
        holdSpaceToMute = try c.decodeIfPresent(Bool.self, forKey: .holdSpaceToMute) ?? d.holdSpaceToMute
        escapeCancels = try c.decodeIfPresent(Bool.self, forKey: .escapeCancels) ?? d.escapeCancels
        confirmLongCancel = try c.decodeIfPresent(Bool.self, forKey: .confirmLongCancel) ?? d.confirmLongCancel
        pasteLastPickerShortcut = try c.decodeIfPresent(Bool.self, forKey: .pasteLastPickerShortcut) ?? d.pasteLastPickerShortcut
    }
}

public protocol HotkeyMonitoring: Sendable {
    /// Installs the event tap. Throws if Accessibility is not granted.
    func start(_ configuration: HotkeyConfiguration) throws -> AsyncStream<DictationIntent>
    func update(_ configuration: HotkeyConfiguration)
    /// The coordinator tells the monitor when a session ends for reasons other than a key
    /// (error, max length), so the state machine returns to idle.
    func sessionEnded()
    /// A transcription pipeline finished. Only leaves the finalizing state (where Escape cancels
    /// the in-flight job); never resets a session the user has already started again, so a rapid
    /// repeat that raced the previous pipeline keeps its push-to-talk / hands-free state.
    func finalizingEnded()
    func stop()
}

// MARK: - Copy-mode global shortcut (Carbon RegisterEventHotKey, no Accessibility needed)

/// Modifier flags for a Carbon `RegisterEventHotKey` binding. Encodes as a deterministic array of
/// readable modifier names (`["control", "option"]`).
public struct CopyShortcutModifiers: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue & Self.allValidMask
    }

    public static let control = CopyShortcutModifiers(rawValue: 1 << 0)
    public static let option = CopyShortcutModifiers(rawValue: 1 << 1)
    public static let shift = CopyShortcutModifiers(rawValue: 1 << 2)
    public static let command = CopyShortcutModifiers(rawValue: 1 << 3)

    private static let allValidMask: UInt8 = 0b0000_1111
    private static let namedOrder: [(CopyShortcutModifiers, name: String, symbol: String, spoken: String)] = [
        (.control, "control", "⌃", "Control"),
        (.option, "option", "⌥", "Option"),
        (.shift, "shift", "⇧", "Shift"),
        (.command, "command", "⌘", "Command"),
    ]

    public var symbols: String {
        Self.namedOrder.compactMap { contains($0.0) ? $0.symbol : nil }.joined()
    }

    public var spokenNames: [String] {
        Self.namedOrder.compactMap { contains($0.0) ? $0.spoken : nil }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.unkeyedContainer()
        for entry in Self.namedOrder where contains(entry.0) {
            try container.encode(entry.name)
        }
    }

    public init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var result: CopyShortcutModifiers = []
        while !container.isAtEnd {
            if let name = try? container.decode(String.self) {
                switch name {
                case "control": result.insert(.control)
                case "option": result.insert(.option)
                case "shift": result.insert(.shift)
                case "command": result.insert(.command)
                default: break
                }
            } else {
                _ = try? container.decode(JSONValue.self)
            }
        }
        self = result
    }
}

/// HIToolbox virtual key codes (`kVK_*`) supported by the copy-mode global shortcut.
public enum CopyShortcutKeyCatalog {
    /// Display label for a virtual key code on a standard macOS keyboard, or nil when unsupported.
    public static func label(for keyCode: UInt16) -> String? {
        labels[keyCode]
    }

    /// True for physical modifier keys (`⌘`, `⌥`, `⌃`, `⇧`, `Caps Lock`, `Fn`). Modifier-only
    /// triggers are reserved for Enhanced Mode's event tap, not `RegisterEventHotKey`.
    public static func isModifierKey(_ keyCode: UInt16) -> Bool {
        switch keyCode {
        case 0x36, 0x37, 0x38, 0x39, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x3F:
            return true
        default:
            return false
        }
    }

    public static func isFunctionKey(_ keyCode: UInt16) -> Bool {
        functionKeys.contains(keyCode)
    }

    private static let functionKeys: Set<UInt16> = [
        0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D,
        0x67, 0x6F, 0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A,
    ]

    private static let labels: [UInt16: String] = [
        // Letters (kVK_ANSI_*)
        0x00: "A", 0x01: "S", 0x02: "D", 0x03: "F", 0x04: "H", 0x05: "G",
        0x06: "Z", 0x07: "X", 0x08: "C", 0x09: "V", 0x0B: "B", 0x0C: "Q",
        0x0D: "W", 0x0E: "E", 0x0F: "R", 0x10: "Y", 0x11: "T", 0x1F: "O",
        0x20: "U", 0x22: "I", 0x23: "P", 0x25: "L", 0x26: "J", 0x28: "K",
        0x2D: "N", 0x2E: "M",
        // Digits and ANSI punctuation
        0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x17: "5",
        0x16: "6", 0x1A: "7", 0x1C: "8", 0x19: "9", 0x1D: "0",
        0x18: "=", 0x1B: "-", 0x1E: "]", 0x21: "[", 0x27: "'",
        0x29: ";", 0x2A: "\\", 0x2B: ",", 0x2C: "/", 0x2F: ".", 0x32: "`",
        0x0A: "§",
        // Layout-independent editing and navigation keys
        0x24: "↩", 0x30: "⇥", 0x31: "Space", 0x33: "⌫", 0x35: "⎋", 0x75: "⌦",
        0x7B: "←", 0x7C: "→", 0x7D: "↓", 0x7E: "↑",
        0x73: "↖", 0x77: "↘", 0x74: "⇞", 0x79: "⇟",
        // Function keys F1-F20
        0x7A: "F1", 0x78: "F2", 0x63: "F3", 0x76: "F4", 0x60: "F5",
        0x61: "F6", 0x62: "F7", 0x64: "F8", 0x65: "F9", 0x6D: "F10",
        0x67: "F11", 0x6F: "F12", 0x69: "F13", 0x6B: "F14", 0x71: "F15",
        0x6A: "F16", 0x40: "F17", 0x4F: "F18", 0x50: "F19", 0x5A: "F20",
        // Keypad
        0x41: "Keypad .", 0x43: "Keypad *", 0x45: "Keypad +", 0x47: "Clear",
        0x4B: "Keypad /", 0x4C: "⌤", 0x4E: "Keypad -", 0x51: "Keypad =",
        0x52: "Keypad 0", 0x53: "Keypad 1", 0x54: "Keypad 2", 0x55: "Keypad 3",
        0x56: "Keypad 4", 0x57: "Keypad 5", 0x58: "Keypad 6", 0x59: "Keypad 7",
        0x5B: "Keypad 8", 0x5C: "Keypad 9",
        // JIS
        0x5D: "¥", 0x5E: "_", 0x5F: "Keypad ,",
    ]
}

public enum CopyShortcutValidationIssue: String, Sendable, Equatable {
    /// Physical modifier key without a regular key (e.g. Right Option alone).
    case modifierOnlyKey
    /// Key code is not a supported keyboard shortcut key.
    case unsupportedKey
    /// Missing Control (⌃) and Command (⌘): macOS 15.2+ ignores Option/Shift-only Carbon hotkeys,
    /// and bare/Shift/Option chords would interfere with normal typing.
    case missingPrimaryModifier
    /// Command (⌘) alone on a non-function key would swallow standard shortcuts such as ⌘V or ⌘Q.
    case reservedCommandShortcut

    public var userMessage: String {
        switch self {
        case .modifierOnlyKey:
            return "Modifier-only keys are not available here; combine Control (⌃) or Command (⌘) with a letter, number or function key."
        case .unsupportedKey:
            return "That key cannot be used as a global shortcut."
        case .missingPrimaryModifier:
            return "Include Control (⌃) or Command (⌘); Option or Shift alone cannot register as a global shortcut on macOS."
        case .reservedCommandShortcut:
            return "Add Control (⌃), Option (⌥) or Shift (⇧) so standard ⌘ shortcuts like ⌘V keep working."
        }
    }
}

/// Configurable Carbon global shortcut for the default no-Accessibility copy mode (`⌃⌥D`).
public struct CopyShortcutConfiguration: Sendable, Codable, Equatable {
    public static let defaultKeyCode: UInt16 = 0x02 // kVK_ANSI_D
    public static let defaultModifiers: CopyShortcutModifiers = [.control, .option]

    public var isEnabled: Bool
    public var keyCode: UInt16
    public var modifiers: CopyShortcutModifiers

    public init(
        isEnabled: Bool = true,
        keyCode: UInt16 = CopyShortcutConfiguration.defaultKeyCode,
        modifiers: CopyShortcutModifiers = CopyShortcutConfiguration.defaultModifiers
    ) {
        self.isEnabled = isEnabled
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, keyCode, modifiers
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CopyShortcutConfiguration()
        isEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? d.isEnabled
        keyCode = (try? c.decodeIfPresent(UInt16.self, forKey: .keyCode)) ?? d.keyCode
        modifiers = (try? c.decodeIfPresent(CopyShortcutModifiers.self, forKey: .modifiers)) ?? d.modifiers
    }

    public var validationIssue: CopyShortcutValidationIssue? {
        if CopyShortcutKeyCatalog.isModifierKey(keyCode) {
            return .modifierOnlyKey
        }
        guard CopyShortcutKeyCatalog.label(for: keyCode) != nil else {
            return .unsupportedKey
        }
        guard modifiers.contains(.control) || modifiers.contains(.command) else {
            return .missingPrimaryModifier
        }
        if !modifiers.contains(.control),
           modifiers.contains(.command),
           modifiers.isDisjoint(with: [.option, .shift]),
           !CopyShortcutKeyCatalog.isFunctionKey(keyCode) {
            return .reservedCommandShortcut
        }
        return nil
    }

    public var isValid: Bool { validationIssue == nil }

    /// Compact macOS menu-style display string, e.g. `⌃⌥D`.
    public var displayString: String {
        let keyLabel = CopyShortcutKeyCatalog.label(for: keyCode) ?? "Key \(keyCode)"
        return "\(modifiers.symbols)\(keyLabel)"
    }

    /// Accessible / prose form, e.g. `Control–Option–D`.
    public var spokenDescription: String {
        let keyLabel = CopyShortcutKeyCatalog.label(for: keyCode) ?? "Key \(keyCode)"
        return (modifiers.spokenNames + [keyLabel]).joined(separator: "–")
    }
}

public enum CopyShortcutConflictReason: Sendable, Equatable {
    /// Matches an enabled macOS symbolic hotkey (Spotlight, Screenshots, Mission Control, etc.).
    case systemShortcut
    /// `RegisterEventHotKey` returned `eventHotKeyExistsErr` (owned by another app or the system).
    case alreadyInUse
}

public enum CopyShortcutUnavailableReason: Sendable, Equatable {
    case invalidShortcut(CopyShortcutValidationIssue)
    case registrationFailed(status: Int32)
}

public enum CopyShortcutRegistrationResult: Sendable, Equatable {
    case registered
    case conflict(CopyShortcutConflictReason)
    case unavailable(CopyShortcutUnavailableReason)
}

public enum CopyShortcutStatus: Sendable, Equatable {
    case enabled(CopyShortcutConfiguration)
    case disabled
    case pausedForEnhancedMode
    case recording
    case conflict(CopyShortcutConfiguration, CopyShortcutConflictReason)
    case unavailable(CopyShortcutConfiguration, CopyShortcutUnavailableReason)

    public var isActive: Bool {
        if case .enabled = self { return true }
        return false
    }

    public var hasWarning: Bool {
        switch self {
        case .conflict, .unavailable: return true
        case .enabled, .disabled, .pausedForEnhancedMode, .recording: return false
        }
    }

    public var canRetry: Bool {
        switch self {
        case .conflict, .unavailable(_, .registrationFailed): return true
        default: return false
        }
    }
}

@MainActor
public protocol CopyShortcutMonitoring: AnyObject, Sendable {
    var registeredShortcut: CopyShortcutConfiguration? { get }
    var activeRegistrationID: UInt32? { get }
    func setTriggerHandler(_ handler: (@MainActor @Sendable () -> Void)?)
    func register(_ shortcut: CopyShortcutConfiguration) -> CopyShortcutRegistrationResult
    func unregister()
    func shutdown()
}

// MARK: - Delivery

public struct DeliveryTarget: Sendable, Equatable {
    public let pid: Int32
    public let bundleID: String?
    public let launchDate: Date?
    public init(pid: Int32, bundleID: String?, launchDate: Date?) {
        self.pid = pid
        self.bundleID = bundleID
        self.launchDate = launchDate
    }
}

public enum DeliveryHoldReason: String, Sendable, Codable, Equatable {
    case focusChanged
    case targetGone
    case secureInput
    case notEditable
    case noAccessibility
    case clipboardContended
    case emptyText
    /// Copy mode: writing the result to the clipboard failed (it stays in history / Copy Last).
    case copyFailed
}

public enum DeliveryOutcome: Sendable, Equatable {
    case pasted
    case held(DeliveryHoldReason)
    case cancelled
}

public protocol DeliveryTargetProbing: Sendable {
    @MainActor func currentTarget() -> DeliveryTarget?
}

public protocol TextDelivering: Sendable {
    /// Guarded paste. `isCurrent` is re-checked immediately before the paste keystroke.
    func deliver(_ text: String, job: JobID, to target: DeliveryTarget, isCurrent: @escaping @Sendable () async -> Bool) async -> DeliveryOutcome
    /// Reports the paste keystroke before waiting for clipboard restoration.
    func deliver(_ text: String, job: JobID, to target: DeliveryTarget,
                 allowCorrectionLearning: Bool,
                 isCurrent: @escaping @Sendable () async -> Bool,
                 onPastePosted: @escaping @Sendable () async -> Void) async -> DeliveryOutcome
    /// Explicit user action (or copy mode): copy without transient markers. Returns false when
    /// the clipboard did not end up holding `text`.
    @discardableResult
    func copyForRecovery(_ text: String) async -> Bool
    /// Explicit user action: paste into the current frontmost app after the same safety gates.
    func pasteLast(_ text: String) async -> DeliveryOutcome
}

extension TextDelivering {
    public func deliver(_ text: String, job: JobID, to target: DeliveryTarget,
                        allowCorrectionLearning: Bool,
                        isCurrent: @escaping @Sendable () async -> Bool,
                        onPastePosted: @escaping @Sendable () async -> Void) async -> DeliveryOutcome {
        let outcome = await deliver(text, job: job, to: target, isCurrent: isCurrent)
        if outcome == .pasted { await onPastePosted() }
        return outcome
    }
}

// MARK: - Permissions

public enum PermissionState: String, Sendable, Equatable {
    case granted, denied, notDetermined, unknown
}

public protocol PermissionChecking: Sendable {
    func microphone() async -> PermissionState
    func requestMicrophone() async -> PermissionState
    func accessibility() -> PermissionState
    func promptAccessibility()
}
