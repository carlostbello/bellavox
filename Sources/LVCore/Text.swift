import Foundation

/// One vocabulary entry: "Spell as" (`replacement`) plus zero or more "Misheard as" phrases
/// (`heard` and `aliases`). Dictation keeps the recognizer’s casing when it already
/// produced the vocabulary term.
///
/// Decoding is backwards compatible: files written before `aliases` existed decode with `[]`.
public struct DictionaryEntry: Sendable, Codable, Hashable, Identifiable {
    public var id: UUID
    /// Phrase as the model tends to produce it (matched case-insensitively on word boundaries).
    /// Empty means no primary misheard phrase.
    public var heard: String
    /// Replacement text ("Spell as").
    public var replacement: String
    /// Additional "Misheard as" phrases, matched like `heard`.
    public var aliases: [String]

    public init(id: UUID = UUID(), heard: String, replacement: String, aliases: [String] = []) {
        self.id = id
        self.heard = heard
        self.replacement = replacement
        self.aliases = aliases
    }

    /// Vocabulary-style initializer: `misheardAs[0]` becomes `heard`, the rest `aliases`.
    public init(id: UUID = UUID(), spellAs: String, misheardAs: [String] = []) {
        self.init(id: id, heard: misheardAs.first ?? "", replacement: spellAs, aliases: Array(misheardAs.dropFirst()))
    }

    /// "Spell as": the text written to the output.
    public var spellAs: String {
        get { replacement }
        set { replacement = newValue }
    }

    /// Every non-blank "Misheard as" phrase (`heard` first, then `aliases`), trimmed.
    public var misheardAs: [String] {
        ([heard] + aliases)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    enum CodingKeys: String, CodingKey {
        case id, heard, replacement, aliases
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        heard = try c.decodeIfPresent(String.self, forKey: .heard) ?? ""
        replacement = try c.decode(String.self, forKey: .replacement)
        aliases = try c.decodeIfPresent([String].self, forKey: .aliases) ?? []
    }
}

/// How much a dictation is rewritten before delivery.
public enum DictationStyle: String, Sendable, Codable, CaseIterable, Hashable {
    /// Recognizer punctuation with English casing repair and opt-in speech formatting.
    case polished
    /// Relaxed capitalization and no trailing period.
    case casual
    /// Polished, then one concise bullet per sentence.
    case notes
    /// The raw transcript; only vocabulary (when enabled) and explicit output transforms.
    case verbatim
}

/// Per-app / per-site output override. Matches the frontmost app's bundle identifier
/// (exact, case-insensitive; a trailing `*` matches a prefix) and/or a browser domain substring.
/// A rule with neither matcher never matches. Every field decodes with a default.
public struct AppOutputRule: Sendable, Codable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    public var bundleIdentifier: String?
    public var domainContains: String?
    /// Overrides `DictationOutputSettings.defaultStyle` when set.
    public var style: DictationStyle?
    /// Rule-specific replacements, applied with (and taking precedence over) the dictionary.
    public var replacements: [DictionaryEntry]
    /// Appended on its own paragraph after the dictation when non-blank.
    public var signatureLine: String?
    /// Never run optional model cleanup for this target.
    public var skipAICleanup: Bool
    /// Overrides `DictationOutputSettings.stopPhrase` when set (an empty string disables it).
    public var stopPhrase: String?
    public var removeFillerWords: Bool?
    public var spokenFormatting: Bool?
    public var spokenNumbers: Bool?

    public init(
        id: UUID = UUID(),
        name: String = "",
        isEnabled: Bool = true,
        bundleIdentifier: String? = nil,
        domainContains: String? = nil,
        style: DictationStyle? = nil,
        replacements: [DictionaryEntry] = [],
        signatureLine: String? = nil,
        skipAICleanup: Bool = false,
        stopPhrase: String? = nil,
        removeFillerWords: Bool? = nil,
        spokenFormatting: Bool? = nil,
        spokenNumbers: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.bundleIdentifier = bundleIdentifier
        self.domainContains = domainContains
        self.style = style
        self.replacements = replacements
        self.signatureLine = signatureLine
        self.skipAICleanup = skipAICleanup
        self.stopPhrase = stopPhrase
        self.removeFillerWords = removeFillerWords
        self.spokenFormatting = spokenFormatting
        self.spokenNumbers = spokenNumbers
    }

    enum CodingKeys: String, CodingKey {
        case id, name, isEnabled, bundleIdentifier, domainContains, style, replacements, signatureLine, skipAICleanup, stopPhrase
        case removeFillerWords, spokenFormatting, spokenNumbers
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        bundleIdentifier = try c.decodeIfPresent(String.self, forKey: .bundleIdentifier)
        domainContains = try c.decodeIfPresent(String.self, forKey: .domainContains)
        // An unknown style (e.g. written by a newer build) falls back to "no override".
        style = (try? c.decodeIfPresent(DictationStyle.self, forKey: .style)) ?? nil
        replacements = try c.decodeIfPresent([DictionaryEntry].self, forKey: .replacements) ?? []
        signatureLine = try c.decodeIfPresent(String.self, forKey: .signatureLine)
        skipAICleanup = try c.decodeIfPresent(Bool.self, forKey: .skipAICleanup) ?? false
        stopPhrase = try c.decodeIfPresent(String.self, forKey: .stopPhrase)
        removeFillerWords = try c.decodeIfPresent(Bool.self, forKey: .removeFillerWords)
        spokenFormatting = try c.decodeIfPresent(Bool.self, forKey: .spokenFormatting)
        spokenNumbers = try c.decodeIfPresent(Bool.self, forKey: .spokenNumbers)
    }
}

/// Global dictation output configuration. Every field decodes with a default.
public struct DictationOutputSettings: Sendable, Codable, Hashable {
    public var defaultStyle: DictationStyle
    public var removeFillerWords: Bool
    public var spokenFormatting: Bool
    public var spokenNumbers: Bool
    /// Apply the dictionary even in `.verbatim` style.
    public var vocabularyInVerbatim: Bool
    /// Spoken trigger replaced by the clipboard text (blank disables).
    public var clipboardPhrase: String
    /// Trailing phrase trimmed from the end of a dictation (blank disables).
    public var stopPhrase: String
    public var appRules: [AppOutputRule]

    public static let defaultClipboardPhrase = "paste clipboard"
    public static let defaultStopPhrase = "over and out"

    // Defaults follow the opt-in gates in Hex’s src/labs/gates.rs.
    public init(
        defaultStyle: DictationStyle = .polished,
        removeFillerWords: Bool = false,
        spokenFormatting: Bool = false,
        spokenNumbers: Bool = false,
        vocabularyInVerbatim: Bool = true,
        clipboardPhrase: String = DictationOutputSettings.defaultClipboardPhrase,
        stopPhrase: String = DictationOutputSettings.defaultStopPhrase,
        appRules: [AppOutputRule] = []
    ) {
        self.defaultStyle = defaultStyle
        self.removeFillerWords = removeFillerWords
        self.spokenFormatting = spokenFormatting
        self.spokenNumbers = spokenNumbers
        self.vocabularyInVerbatim = vocabularyInVerbatim
        self.clipboardPhrase = clipboardPhrase
        self.stopPhrase = stopPhrase
        self.appRules = appRules
    }

    enum CodingKeys: String, CodingKey {
        case defaultStyle, removeFillerWords, spokenFormatting, spokenNumbers, vocabularyInVerbatim, clipboardPhrase, stopPhrase, appRules
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = DictationOutputSettings()
        defaultStyle = (try? c.decodeIfPresent(DictationStyle.self, forKey: .defaultStyle)) ?? d.defaultStyle
        removeFillerWords = try c.decodeIfPresent(Bool.self, forKey: .removeFillerWords) ?? d.removeFillerWords
        spokenFormatting = try c.decodeIfPresent(Bool.self, forKey: .spokenFormatting) ?? d.spokenFormatting
        spokenNumbers = try c.decodeIfPresent(Bool.self, forKey: .spokenNumbers) ?? d.spokenNumbers
        vocabularyInVerbatim = try c.decodeIfPresent(Bool.self, forKey: .vocabularyInVerbatim) ?? d.vocabularyInVerbatim
        clipboardPhrase = try c.decodeIfPresent(String.self, forKey: .clipboardPhrase) ?? d.clipboardPhrase
        stopPhrase = try c.decodeIfPresent(String.self, forKey: .stopPhrase) ?? d.stopPhrase
        appRules = try c.decodeIfPresent([AppOutputRule].self, forKey: .appRules) ?? []
    }
}

public struct RuleContext: Sendable, Equatable {
    public var dictionary: [DictionaryEntry]
    public var targetBundleID: String?
    /// Browser domain of the frontmost tab, when known (matched by `AppOutputRule.domainContains`).
    public var targetDomain: String?
    public var output: DictationOutputSettings
    /// Clipboard text for the clipboard phrase. Only fetched when the phrase was spoken.
    public var clipboardText: String?
    /// Legacy opt-in toggle for `DeterministicRules` (default false; `DictationPipeline` reads `output.removeFillerWords`).
    public var removeFillers: Bool
    /// Legacy opt-in toggle for `DeterministicRules` (default false; `DictationPipeline` reads `output.spokenFormatting`).
    public var spokenFormatting: Bool

    public var style: DictationStyle {
        get { output.defaultStyle }
        set { output.defaultStyle = newValue }
    }

    public init(
        dictionary: [DictionaryEntry] = [],
        targetBundleID: String? = nil,
        targetDomain: String? = nil,
        output: DictationOutputSettings = DictationOutputSettings(),
        clipboardText: String? = nil
    ) {
        self.dictionary = dictionary
        self.targetBundleID = targetBundleID
        self.targetDomain = targetDomain
        self.output = output
        self.clipboardText = clipboardText
        self.removeFillers = false
        self.spokenFormatting = false
    }

    public init(
        dictionary: [DictionaryEntry] = [],
        targetBundleID: String? = nil,
        style: DictationStyle,
        removeFillers: Bool = false,
        spokenFormatting: Bool = false
    ) {
        self.dictionary = dictionary
        self.targetBundleID = targetBundleID
        self.targetDomain = nil
        self.output = DictationOutputSettings(
            defaultStyle: style,
            removeFillerWords: removeFillers,
            spokenFormatting: spokenFormatting
        )
        self.clipboardText = nil
        self.removeFillers = removeFillers
        self.spokenFormatting = spokenFormatting
    }
}

/// Deterministic, pure, total text rules. Always applied before optional cleanup.
public protocol TextRuleApplying: Sendable {
    func apply(_ raw: String, context: RuleContext) -> String
    /// Runs after optional cleanup (e.g. appends a signature line the model must not see).
    func finalize(_ text: String, context: RuleContext) -> String
}

extension TextRuleApplying {
    public func finalize(_ text: String, context: RuleContext) -> String { text }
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
