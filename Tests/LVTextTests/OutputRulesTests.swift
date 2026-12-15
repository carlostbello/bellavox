import Foundation
import LVCore
import Testing
@testable import LVText

@Suite struct OutputRulesTests {
    @Test func bundleMatchingIsExactCaseInsensitiveWithPrefixWildcard() {
        let rule = AppOutputRule(bundleIdentifier: "com.apple.Mail")
        #expect(rule.matches(bundleID: "com.apple.mail", domain: nil))
        #expect(!rule.matches(bundleID: "com.apple.mailx", domain: nil))
        #expect(!rule.matches(bundleID: nil, domain: nil))
        let wildcard = AppOutputRule(bundleIdentifier: "com.jetbrains.*")
        #expect(wildcard.matches(bundleID: "com.jetbrains.intellij", domain: nil))
        #expect(!wildcard.matches(bundleID: "com.apple.dt.Xcode", domain: nil))
    }

    @Test func domainMatchingIsSubstring() {
        let rule = AppOutputRule(domainContains: "mail.google")
        #expect(rule.matches(bundleID: "com.google.Chrome", domain: "https://mail.google.com/u/0"))
        #expect(!rule.matches(bundleID: "com.google.Chrome", domain: "docs.google.com"))
        #expect(!rule.matches(bundleID: "com.google.Chrome", domain: nil))
    }

    @Test func ruleMustSatisfyEveryMatcherAndNeedsOne() {
        let both = AppOutputRule(bundleIdentifier: "com.apple.Safari", domainContains: "github.com")
        #expect(both.matches(bundleID: "com.apple.Safari", domain: "github.com"))
        #expect(!both.matches(bundleID: "com.google.Chrome", domain: "github.com"))
        #expect(!AppOutputRule().matches(bundleID: "com.apple.Safari", domain: "github.com"))
        #expect(!AppOutputRule(isEnabled: false, bundleIdentifier: "a").matches(bundleID: "a", domain: nil))
    }

    @Test func mostSpecificRuleWinsThenFirst() {
        let safari = AppOutputRule(name: "safari", bundleIdentifier: "com.apple.Safari", style: .casual)
        let github = AppOutputRule(name: "github", domainContains: "github.com", style: .verbatim)
        let safari2 = AppOutputRule(name: "safari2", bundleIdentifier: "com.apple.Safari", style: .notes)
        let rules = [safari, safari2, github]
        #expect(OutputRules.matchingRule(in: rules, bundleID: "com.apple.Safari", domain: "github.com/x")?.name == "github")
        #expect(OutputRules.matchingRule(in: rules, bundleID: "com.apple.Safari", domain: "apple.com")?.name == "safari")
        #expect(OutputRules.matchingRule(in: rules, bundleID: "com.other", domain: nil) == nil)
    }

    @Test func resolveMergesRuleOverGlobalSettings() {
        let rule = AppOutputRule(
            bundleIdentifier: "com.tinyspeck.slackmacgap", style: .casual,
            replacements: [DictionaryEntry(heard: "lgtm", replacement: "LGTM :shipit:")],
            signatureLine: "sent by voice", skipAICleanup: true, stopPhrase: "end message"
        )
        let output = DictationOutputSettings(defaultStyle: .polished, appRules: [rule])
        let dict = [DictionaryEntry(heard: "lgtm", replacement: "looks good to me")]
        let resolved = OutputRules.resolve(RuleContext(dictionary: dict, targetBundleID: "com.tinyspeck.slackmacgap", output: output))
        #expect(resolved.style == .casual)
        #expect(resolved.rule?.id == rule.id)
        #expect(resolved.replacements.first?.replacement == "LGTM :shipit:")
        #expect(resolved.replacements.count == 2)
        #expect(resolved.signatureLine == "sent by voice")
        #expect(resolved.stopPhrase == "end message")
        #expect(resolved.skipAICleanup)
        #expect(!resolved.allowsAICleanup)

        let fallback = OutputRules.resolve(RuleContext(dictionary: dict, targetBundleID: "com.apple.TextEdit", output: output))
        #expect(fallback.style == .polished)
        #expect(fallback.rule == nil)
        #expect(fallback.stopPhrase == DictationOutputSettings.defaultStopPhrase)
        #expect(fallback.signatureLine == nil)
        #expect(fallback.allowsAICleanup)
    }

    @Test func aiCleanupAllowedOnlyForRewritableStyles() {
        for style in DictationStyle.allCases {
            let resolved = OutputRules.resolve(RuleContext(output: DictationOutputSettings(defaultStyle: style)))
            #expect(resolved.allowsAICleanup == (style == .polished))
        }
    }

    @Test func ruleStopPhraseEmptyDisablesGlobal() {
        let rule = AppOutputRule(bundleIdentifier: "x", stopPhrase: "")
        let resolved = OutputRules.resolve(RuleContext(targetBundleID: "x", output: DictationOutputSettings(appRules: [rule])))
        #expect(resolved.stopPhrase == "")
    }

    @Test func profileOverridesRoundTripAndApplyOnlyToMatchingApps() throws {
        let legacy = try JSONDecoder().decode(AppOutputRule.self, from: Data(#"{"bundleIdentifier":"com.example.app"}"#.utf8))
        #expect(legacy.removeFillerWords == nil)
        #expect(legacy.spokenFormatting == nil)
        #expect(legacy.spokenNumbers == nil)
        var profile = legacy
        profile.removeFillerWords = false
        profile.spokenFormatting = true
        let decoded = try JSONDecoder().decode(AppOutputRule.self, from: JSONEncoder().encode(profile))
        #expect(decoded == profile)

        let settings = DictationOutputSettings(removeFillerWords: true, spokenNumbers: true, appRules: [decoded])
        let matched = OutputRules.resolve(RuleContext(targetBundleID: "com.example.app", output: settings))
        #expect(!matched.removeFillerWords)
        #expect(matched.spokenFormatting)
        #expect(matched.spokenNumbers)
        let fallback = OutputRules.resolve(RuleContext(targetBundleID: "com.example.other", output: settings))
        #expect(fallback.removeFillerWords)
        #expect(!fallback.spokenFormatting)
        #expect(fallback.spokenNumbers)
    }
}
