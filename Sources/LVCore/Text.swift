import Foundation

public struct DictionaryEntry: Sendable, Codable, Hashable, Identifiable {
    public var id: UUID
    /// Phrase as the model tends to produce it (matched case-insensitively on word boundaries).
    public var heard: String
    /// Replacement text.
    public var replacement: String
    public init(id: UUID = UUID(), heard: String, replacement: String) {
        self.id = id
        self.heard = heard
        self.replacement = replacement
    }
}

public struct RuleContext: Sendable, Equatable {
    public var dictionary: [DictionaryEntry]
    public var targetBundleID: String?
    public init(dictionary: [DictionaryEntry] = [], targetBundleID: String? = nil) {
        self.dictionary = dictionary
        self.targetBundleID = targetBundleID
    }
}

/// Deterministic, pure, total text rules. Always applied before optional cleanup.
public protocol TextRuleApplying: Sendable {
    func apply(_ raw: String, context: RuleContext) -> String
}

public enum CleanupAvailability: Sendable, Equatable {
    case available
    case disabledByUser
    case unavailable(reason: String)
}

public enum CleanupSkipReason: String, Sendable, Codable, Equatable {
    case disabled, unavailable, tooShort, tooLong, timeout, generationError, validationFailed, cancelled
}

public enum CleanupOutcome: Sendable, Equatable {
    case cleaned(String)
    case unchanged(CleanupSkipReason)
}

public protocol TextCleaning: Sendable {
    func availability() async -> CleanupAvailability
    /// Never throws; any failure returns `.unchanged(reason)` and the caller keeps its input.
    func clean(_ text: String, context: RuleContext, deadline: ContinuousClock.Instant) async -> CleanupOutcome
}
