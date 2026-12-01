import Foundation

/// One vocabulary entry. In the UI `replacement` is "Spell as" and `heard` is "Misheard as
/// (optional)". With `heard` empty the entry only fixes the spelling/casing of `replacement`
/// itself (e.g. "iphone" -> "iPhone").
public struct DictionaryEntry: Sendable, Codable, Hashable, Identifiable {
    public var id: UUID
    /// Phrase as the model tends to produce it (matched case-insensitively on word boundaries).
    /// Empty means "match `replacement` case-insensitively".
    public var heard: String
    /// Replacement text (the exact spelling to produce).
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
    public var style: DictationStyle
    /// Remove standalone hesitation fillers. Off by default at this level; the app passes the
    /// user's setting (ignored for `.verbatim`).
    public var removeFillers: Bool
    /// Turn spoken "new line" / "new paragraph" into line breaks (ignored for `.verbatim`).
    public var spokenFormatting: Bool
    public init(dictionary: [DictionaryEntry] = [], targetBundleID: String? = nil, style: DictationStyle = .polished, removeFillers: Bool = false, spokenFormatting: Bool = false) {
        self.dictionary = dictionary
        self.targetBundleID = targetBundleID
        self.style = style
        self.removeFillers = removeFillers
        self.spokenFormatting = spokenFormatting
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
