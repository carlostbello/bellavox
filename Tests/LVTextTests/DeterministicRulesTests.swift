import Foundation
import LVCore
import Testing
@testable import LVText

@Suite struct DeterministicRulesTests {
    let rules = DeterministicRules()

    func apply(_ text: String, _ dictionary: [DictionaryEntry] = []) -> String {
        rules.apply(text, context: RuleContext(dictionary: dictionary))
    }

    @Test func emptyAndWhitespaceOnly() {
        #expect(apply("") == "")
        #expect(apply("   \n\t  ") == "")
    }

    @Test func trimsAndCollapsesWhitespace() {
        #expect(apply("  hello    there\n\nworld  ") == "Hello there world")
    }

    @Test func capitalizesFirstLetterOnly() {
        #expect(apply("hello world. this stays") == "Hello world. this stays")
    }

    @Test func neverInventsPunctuation() {
        let out = apply("send it tomorrow")
        #expect(out == "Send it tomorrow")
        #expect(!out.hasSuffix("."))
    }

    @Test func leavesMixedCaseAndNumericStartsAlone() {
        #expect(apply("iPhone sales rose") == "iPhone sales rose")
        #expect(apply("3 apples") == "3 apples")
    }

    @Test func dictionaryIsCaseInsensitiveOnWordBoundaries() {
        let dict = [DictionaryEntry(heard: "rain", replacement: "Rayne")]
        #expect(apply("the RAIN in spain", dict) == "The Rayne in spain")
        #expect(apply("the train left", dict) == "The train left")
        #expect(apply("rainy days", dict) == "Rainy days")
    }

    @Test func dictionaryLongestFirstAndNoReReplacement() {
        let dict = [
            DictionaryEntry(heard: "ai", replacement: "AI tools"),
            DictionaryEntry(heard: "open ai", replacement: "OpenAI"),
            DictionaryEntry(heard: "voice", replacement: "Voice"),
            DictionaryEntry(heard: "local voice", replacement: "Local Voice app"),
        ]
        #expect(apply("we use open ai and ai in local voice", dict) == "We use OpenAI and AI tools in Local Voice app")
    }

    @Test func dictionaryAtStartKeepsReplacementCasing() {
        let dict = [DictionaryEntry(heard: "eye phone", replacement: "iPhone")]
        #expect(apply("eye phone is here", dict) == "iPhone is here")
    }

    @Test func dictionaryNormalizesHeardWhitespaceAndSkipsEmpty() {
        let dict = [
            DictionaryEntry(heard: "  ", replacement: "X"),
            DictionaryEntry(heard: "gnu   york", replacement: "New York"),
        ]
        #expect(apply("i love gnu york", dict) == "I love New York")
    }

    @Test func dictionaryHandlesRegexMetacharacters() {
        let dict = [DictionaryEntry(heard: "c++", replacement: "C++17"), DictionaryEntry(heard: "a.b", replacement: "abbreviation")]
        #expect(apply("i write c++ daily", dict) == "I write C++17 daily")
        #expect(apply("axb stays", dict) == "Axb stays")
    }

    @Test func duplicateHeardFirstWins() {
        let dict = [DictionaryEntry(heard: "kube", replacement: "Kubernetes"), DictionaryEntry(heard: "KUBE", replacement: "k8s")]
        #expect(apply("deploy to kube", dict) == "Deploy to Kubernetes")
    }

    @Test func isPure() {
        let dict = [DictionaryEntry(heard: "foo", replacement: "Foo")]
        let a = apply("  foo bar ", dict)
        let b = apply("  foo bar ", dict)
        #expect(a == b)
    }
}
