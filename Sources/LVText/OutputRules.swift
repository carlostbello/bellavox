import Foundation
import LVCore

extension AppOutputRule {
    /// How specifically this rule matches the target, or `nil` when it does not.
    /// A domain match scores 2 and a bundle match 1; a rule must satisfy every matcher it sets.
    public func matchScore(bundleID: String?, domain: String?) -> Int? {
        guard isEnabled else { return nil }
        let wantedBundle = (bundleIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wantedDomain = (domainContains ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wantedBundle.isEmpty || !wantedDomain.isEmpty else { return nil }
        var score = 0
        if !wantedBundle.isEmpty {
            guard let bundle = bundleID?.lowercased(), !bundle.isEmpty else { return nil }
            if wantedBundle.hasSuffix("*") {
                guard bundle.hasPrefix(String(wantedBundle.dropLast())) else { return nil }
            } else {
                guard bundle == wantedBundle else { return nil }
            }
            score += 1
        }
        if !wantedDomain.isEmpty {
            guard let host = domain?.lowercased(), host.contains(wantedDomain) else { return nil }
            score += 2
        }
        return score
    }

    public func matches(bundleID: String?, domain: String?) -> Bool {
        matchScore(bundleID: bundleID, domain: domain) != nil
    }
}

/// The effective output configuration for one dictation.
public struct ResolvedOutput: Sendable, Equatable {
    public var style: DictationStyle
    /// The winning per-app rule, if any.
    public var rule: AppOutputRule?
    /// Rule replacements first (they take precedence), then the global dictionary.
    public var replacements: [DictionaryEntry]
    public var signatureLine: String?
    public var stopPhrase: String
    public var clipboardPhrase: String
    public var removeFillerWords: Bool
    public var spokenFormatting: Bool
    public var spokenNumbers: Bool
    public var vocabularyInVerbatim: Bool
    /// The rule asked to skip optional model cleanup.
    public var skipAICleanup: Bool

    /// Optional model cleanup may run: not skipped by the rule, and the style is `.polished`
    /// (`.casual`, `.notes`, and `.verbatim` output is shaped deterministically without model rewrite).
    public var allowsAICleanup: Bool {
        !skipAICleanup && style == .polished
    }
}

public enum OutputRules {
    /// The most specific enabled rule for the target (ties: first in the list).
    public static func matchingRule(in rules: [AppOutputRule], bundleID: String?, domain: String?) -> AppOutputRule? {
        var best: (score: Int, rule: AppOutputRule)?
        for rule in rules {
            guard let score = rule.matchScore(bundleID: bundleID, domain: domain) else { continue }
            if best == nil || score > best!.score { best = (score, rule) }
        }
        return best?.rule
    }

    public static func resolve(_ context: RuleContext) -> ResolvedOutput {
        let settings = context.output
        let rule = matchingRule(in: settings.appRules, bundleID: context.targetBundleID, domain: context.targetDomain)
        return ResolvedOutput(
            style: rule?.style ?? settings.defaultStyle,
            rule: rule,
            replacements: (rule?.replacements ?? []) + context.dictionary,
            signatureLine: rule?.signatureLine,
            stopPhrase: rule?.stopPhrase ?? settings.stopPhrase,
            clipboardPhrase: settings.clipboardPhrase,
            removeFillerWords: rule?.removeFillerWords ?? settings.removeFillerWords,
            spokenFormatting: rule?.spokenFormatting ?? settings.spokenFormatting,
            spokenNumbers: rule?.spokenNumbers ?? settings.spokenNumbers,
            vocabularyInVerbatim: settings.vocabularyInVerbatim,
            skipAICleanup: rule?.skipAICleanup ?? false
        )
    }
}
