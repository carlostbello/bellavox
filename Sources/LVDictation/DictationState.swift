import Foundation
import LVCore

public struct DictationPresentation: Sendable {
    public let state: DictationState
    public let preview: String?
}

/// UI-facing dictation state. Carries no user content.
public enum DictationState: Sendable, Equatable {
    case idle
    case recording(mode: DictationMode, muted: Bool)
    case transcribing
    case cleaning
    case delivering
    /// The paste was posted; clipboard restoration and history can still be finishing.
    case delivered
    /// Delivery refused a guard; the text is available via Paste Last / Copy Last.
    case held(DeliveryHoldReason)
    /// Copy mode (no Accessibility needed): the result is on the clipboard for a manual ⌘V.
    case copied
    /// The clip was silence; nothing pasted.
    case noSpeech
    /// Non-sensitive error code, e.g. `capture.microphonePermissionDenied`.
    case failed(String)
    /// ASR model is not provisioned (or failed verification).
    case modelMissing

    public var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    public var isBusy: Bool {
        switch self {
        case .recording, .transcribing, .cleaning, .delivering, .delivered: return true
        default: return false
        }
    }
}

/// The latest completed dictation, kept in memory for Paste Last / Copy Last.
public struct DictationResultRecord: Sendable, Equatable {
    public let job: JobID
    public let rawText: String
    public let finalText: String
    public let cleanupApplied: Bool
    /// Outcome code, e.g. `pasted`, `held.focusChanged`, `superseded`.
    public let outcome: String
    public let createdAt: Date

    public init(job: JobID, rawText: String, finalText: String, cleanupApplied: Bool, outcome: String, createdAt: Date = Date()) {
        self.job = job
        self.rawText = rawText
        self.finalText = finalText
        self.cleanupApplied = cleanupApplied
        self.outcome = outcome
        self.createdAt = createdAt
    }
}

/// Outcome codes written to history. Non-sensitive.
public enum DictationOutcomeCode {
    public static let pasted = "pasted"
    public static let copied = "copied"
    public static let superseded = "superseded"
    public static func held(_ reason: DeliveryHoldReason) -> String { "held.\(reason.rawValue)" }
}
