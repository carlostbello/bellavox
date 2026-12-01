import Foundation
import LVCore
import Testing
@testable import LVText

/// Codable backwards compatibility for the extended LVCore types.
@Suite struct CompatibilityTests {
    let decoder = JSONDecoder()

    @Test func legacyDictionaryEntryDecodes() throws {
        let id = UUID()
        let json = #"{"id":"\#(id.uuidString)","heard":"open ai","replacement":"OpenAI"}"#
        let entry = try decoder.decode(DictionaryEntry.self, from: Data(json.utf8))
        #expect(entry.id == id)
        #expect(entry.heard == "open ai")
        #expect(entry.aliases.isEmpty)
        #expect(entry.spellAs == "OpenAI")
        #expect(entry.misheardAs == ["open ai"])
    }

    @Test func dictionaryEntryRoundTripsAliases() throws {
        let entry = DictionaryEntry(heard: "kube", replacement: "Kubernetes", aliases: ["k8s", "  "])
        let decoded = try decoder.decode(DictionaryEntry.self, from: JSONEncoder().encode(entry))
        #expect(decoded == entry)
        #expect(decoded.misheardAs == ["kube", "k8s"])
    }

    @Test func minimalDictionaryEntryDecodes() throws {
        let entry = try decoder.decode(DictionaryEntry.self, from: Data(#"{"replacement":"Anthropic"}"#.utf8))
        #expect(entry.heard == "")
        #expect(entry.misheardAs.isEmpty)
    }

    @Test func spellAsInitializer() {
        let e = DictionaryEntry(spellAs: "OpenAI", misheardAs: ["open ai", "open eye"])
        #expect(e.heard == "open ai")
        #expect(e.aliases == ["open eye"])
        var m = e
        m.spellAs = "Open AI"
        #expect(m.replacement == "Open AI")
    }

    @Test func legacyAppSettingsDecodeWithOutputDefaults() throws {
        let legacy = AppSettings(appleIntelligenceCleanup: true, historyRetentionDays: 7)
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as! [String: Any]
        object.removeValue(forKey: "output")
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try decoder.decode(AppSettings.self, from: data)
        #expect(decoded.appleIntelligenceCleanup)
        #expect(decoded.historyRetentionDays == 7)
        #expect(decoded.output == DictationOutputSettings())
    }

    @Test func partialAppSettingsFallBackPerField() throws {
        let decoded = try decoder.decode(AppSettings.self, from: Data(#"{"restoreClipboard":false}"#.utf8))
        #expect(decoded.restoreClipboard == false)
        #expect(decoded.pasteSettleMilliseconds == AppSettings().pasteSettleMilliseconds)
    }

    @Test func outputSettingsRoundTripAndDefaults() throws {
        let rule = AppOutputRule(name: "Mail", bundleIdentifier: "com.apple.mail", style: .notes, signatureLine: "S", skipAICleanup: true)
        let settings = DictationOutputSettings(defaultStyle: .casual, removeFillerWords: false, appRules: [rule])
        let decoded = try decoder.decode(DictationOutputSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded == settings)

        let empty = try decoder.decode(DictationOutputSettings.self, from: Data("{}".utf8))
        #expect(empty == DictationOutputSettings())
        #expect(empty.defaultStyle == .polished)
        #expect(empty.clipboardPhrase == "paste clipboard")
        #expect(empty.stopPhrase == "over and out")
    }

    @Test func unknownStylesFallBack() throws {
        let settings = try decoder.decode(DictationOutputSettings.self, from: Data(#"{"defaultStyle":"shouting"}"#.utf8))
        #expect(settings.defaultStyle == .polished)
        let rule = try decoder.decode(AppOutputRule.self, from: Data(#"{"bundleIdentifier":"x","style":"shouting"}"#.utf8))
        #expect(rule.style == nil)
        #expect(rule.isEnabled)
        #expect(rule.replacements.isEmpty)
    }

    @Test func ruleContextDefaultsKeepLegacyInitializer() {
        let context = RuleContext(dictionary: [], targetBundleID: "x")
        #expect(context.output == DictationOutputSettings())
        #expect(context.clipboardText == nil)
        #expect(context.targetDomain == nil)
    }
}
