import Foundation

// MARK: - Capture

/// Dictation microphone capture with pre-roll, mute excision and cancellation.
public protocol DictationRecording: Sendable {
    /// Start the input device and keep a rolling pre-roll ring. Requires microphone permission.
    func prewarm() async throws
    /// Release the input device when idle (privacy indicator off).
    func idle() async
    func begin(_ job: JobID, pressedAt: HostTime) async throws
    /// Muted samples between `at(true)` and `at(false)` are dropped before any consumer.
    func setMuted(_ muted: Bool, at: HostTime, job: JobID) async
    /// Returns post-excision canonical audio for `[pressedAt - preRoll, releasedAt + tail]`.
    func finish(_ job: JobID, releasedAt: HostTime) async throws -> AudioSpan
    /// Discards all audio for the job. Never retained.
    func cancel(_ job: JobID) async
    /// Latest post-excision RMS (0...1) for the HUD meter. Cheap, lock-free read.
    func currentLevel() -> Float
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
    /// The global Paste Last picker shortcut (Option-Shift-V) was pressed. UI signal only; the
    /// dictation coordinator ignores it.
    case openPasteLastPicker
}

public struct HotkeyConfiguration: Sendable, Codable, Equatable {
    public enum Trigger: String, Sendable, Codable, CaseIterable {
        case rightOption, rightCommand, function, leftControlOption
    }
    /// Dictations at least this long ask for a second Esc before discarding (when enabled).
    public static let longDictationSeconds: Double = 15
    /// How long the first Esc stays armed.
    public static let cancelConfirmWindowSeconds: Double = 3

    public var trigger: Trigger
    public var holdThresholdSeconds: Double
    public var tapTogglesHandsFree: Bool
    public var holdSpaceToMute: Bool
    public var escapeCancels: Bool
    /// Require a second Esc to discard a dictation longer than `longDictationSeconds`.
    public var confirmLongCancel: Bool
    /// Recognize Option-Shift-V system-wide to open the Paste Last picker.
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
        case confirmLongCancel, pasteLastPickerShortcut
    }

    /// Tolerant decoding: keys added after the first release take their defaults.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = HotkeyConfiguration()
        trigger = (try? c.decodeIfPresent(Trigger.self, forKey: .trigger)) ?? d.trigger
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
    /// Explicit user action (or copy mode): copy without transient markers. Returns false when
    /// the clipboard did not end up holding `text`.
    @discardableResult
    func copyForRecovery(_ text: String) async -> Bool
    /// Explicit user action: paste into the current frontmost app after the same safety gates.
    func pasteLast(_ text: String) async -> DeliveryOutcome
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
