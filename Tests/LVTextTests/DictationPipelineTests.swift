import Foundation
import LVCore
import Testing
@testable import LVText

@Suite struct DictationPipelineTests {
    let pipeline = DictationPipeline()

    func run(
        _ raw: String,
        style: DictationStyle = .polished,
        dictionary: [DictionaryEntry] = [],
        bundleID: String? = nil,
        domain: String? = nil,
        rules: [AppOutputRule] = [],
        clipboard: String? = nil,
        configure: (inout DictationOutputSettings) -> Void = { _ in }
    ) -> String {
        var output = DictationOutputSettings(defaultStyle: style, appRules: rules)
        configure(&output)
        let context = RuleContext(dictionary: dictionary, targetBundleID: bundleID, targetDomain: domain, output: output, clipboardText: clipboard)
        return pipeline.process(raw, context: context)
    }

    // MARK: Styles

    @Test func defaultKeepsTheRecognizerTextAndAllThreeLabsOff() {
        let raw = "um so I think we should, you know, ship twenty five units at three thirty pm new line thanks"
        #expect(run(raw) == raw)
        #expect(run("hello there. how are you") == "hello there. How are you")
        #expect(run("i think i'm right and i'll go") == "I think I'm right and I'll go")
        #expect(run("already done.") == "already done.")
    }

    @Test func optInStagesKeepTheRecognizedPunctuationAndDiscourseWords() {
        let raw = "Um, so I think we should, you know, ship twenty five units at three thirty pm new line thanks"
        #expect(run(raw) {
            $0.removeFillerWords = true
            $0.spokenFormatting = true
            $0.spokenNumbers = true
        } == "So I think we should, you know, ship 25 units at 3:30 PM\nThanks")
    }

    @Test func casualIsLight() {
        let raw = "um it was, like, kind of huge. twenty dollars."
        #expect(run(raw, style: .casual) { $0.removeFillerWords = true; $0.spokenNumbers = true } ==
                "it was, like, kind of huge. $20")
        #expect(run("Sounds good!", style: .casual) == "Sounds good!")
        #expect(run("ok see you at three thirty", style: .casual) { $0.spokenNumbers = true } == "ok see you at 3:30")
    }

    @Test func notesMakesOneBulletPerSentence() {
        let raw = "Um, buy milk. Call the bank about the twenty dollars fee. Is the meeting at ten thirty?"
        #expect(run(raw, style: .notes) { $0.removeFillerWords = true; $0.spokenNumbers = true } ==
                "- Buy milk\n- Call the bank about the $20 fee\n- Is the meeting at 10:30?")
    }

    @Test func notesKeepsSpokenBulletsAndCollapsesParagraphs() {
        let raw = "groceries colon bullet point milk bullet point eggs new paragraph done"
        #expect(run(raw, style: .notes) { $0.spokenFormatting = true } == "- Groceries\n- Milk\n- Eggs\n- Done")
    }

    @Test func verbatimKeepsTheTranscript() {
        let raw = "um so like twenty five new line period"
        #expect(run(raw, style: .verbatim) == raw)
        #expect(run("  spaced   out ", style: .verbatim) == "spaced out")
    }

    @Test func verbatimAppliesVocabularyOnlyWhenEnabled() {
        let dict = [DictionaryEntry(heard: "open ai", replacement: "OpenAI")]
        #expect(run("um open ai rocks", style: .verbatim, dictionary: dict) == "um OpenAI rocks")
        #expect(run("um open ai rocks", style: .verbatim, dictionary: dict) { $0.vocabularyInVerbatim = false } == "um open ai rocks")
    }

    @Test func stageTogglesAreHonored() {
        let raw = "um twenty five comma done"
        #expect(run(raw) { $0.spokenNumbers = true; $0.spokenFormatting = true } == "um 25, done")
        #expect(run(raw) { $0.removeFillerWords = true; $0.spokenFormatting = true } == "twenty five, done")
        #expect(run(raw) { $0.removeFillerWords = true; $0.spokenNumbers = true } == "25 comma done")
    }

    // MARK: Vocabulary

    @Test func vocabularyIsProtectedFromLaterStages() {
        let dict = [
            DictionaryEntry(spellAs: "Take Five", misheardAs: ["take fife"]),
            DictionaryEntry(spellAs: "iOS", misheardAs: ["i o s"]),
        ]
        #expect(run("we played take fife", dictionary: dict) == "we played Take Five")
        #expect(run("i o s is great", dictionary: dict) == "iOS is great")
    }

    @Test func protectsExistingTermsAndOnlyCorrectsDistinctMishearings() {
        let dict = [
            DictionaryEntry(spellAs: "Slack", misheardAs: ["slack"]),
            DictionaryEntry(spellAs: "Next.js", misheardAs: ["next"]),
            DictionaryEntry(spellAs: "Open Code Hub", misheardAs: ["open code"]),
            DictionaryEntry(spellAs: "OpenAI")
        ]
        #expect(run("give me slack; message Slack about next.js and Next.js", dictionary: dict) ==
                "give me slack; message Slack about next.js and Next.js")
        #expect(run("open code hub uses openai and open code", dictionary: dict) ==
                "open code hub uses openai and Open Code Hub")
    }

    @Test func aliasesMatchLikeHeard() {
        let dict = [DictionaryEntry(heard: "kube", replacement: "Kubernetes", aliases: ["cube ernetes", "kubernetes"])]
        #expect(run("deploy cube ernetes to kube", dictionary: dict) == "deploy Kubernetes to Kubernetes")
    }

    @Test func emptyReplacementDeletes() {
        let dict = [DictionaryEntry(heard: "beep", replacement: "")]
        #expect(run("hello beep world", dictionary: dict) == "hello world")
    }

    // MARK: Per-app rules

    @Test func appRuleOverridesStyleReplacementsAndSignature() {
        let rule = AppOutputRule(
            bundleIdentifier: "com.apple.mail", style: .polished,
            replacements: [DictionaryEntry(heard: "acme", replacement: "ACME Corp")],
            signatureLine: "Best,\nCarlos"
        )
        let out = run("hi team acme shipped", style: .verbatim, bundleID: "com.apple.mail", rules: [rule])
        #expect(out == "hi team ACME Corp shipped\n\nBest,\nCarlos")
        // Another app: global verbatim, no signature.
        #expect(run("hi team acme shipped", style: .verbatim, bundleID: "com.apple.TextEdit", rules: [rule]) == "hi team acme shipped")
    }

    @Test func domainRuleBeatsBundleRule() {
        let browser = AppOutputRule(bundleIdentifier: "com.google.Chrome", style: .polished)
        let docs = AppOutputRule(domainContains: "github.com", style: .verbatim)
        #expect(run("um fix twenty bugs", bundleID: "com.google.Chrome", domain: "github.com", rules: [browser, docs]) == "um fix twenty bugs")
        #expect(run("um fix twenty bugs", bundleID: "com.google.Chrome", domain: "example.com", rules: [browser, docs]) == "um fix twenty bugs")
    }

    @Test func ruleStopPhrase() {
        let rule = AppOutputRule(bundleIdentifier: "chat", stopPhrase: "send it")
        #expect(run("see you soon send it", bundleID: "chat", rules: [rule]) == "see you soon")
        // The global stop phrase is replaced by the rule's.
        #expect(run("see you soon over and out", bundleID: "chat", rules: [rule]) == "see you soon over and out")
    }

    // MARK: Output transforms

    @Test func globalStopPhraseIsTrimmed() {
        #expect(run("Ship it on Friday. Over and out.") == "Ship it on Friday.")
        #expect(run("Over and out.") == "")
        #expect(run("ship it over and out", style: .verbatim) == "ship it")
    }

    @Test func clipboardTextIsInsertedVerbatim() {
        let clip = "um twenty five new line Ref#42"
        #expect(run("the code is paste clipboard", clipboard: clip) == "the code is \(clip)")
        #expect(run("Paste clipboard. Thanks", clipboard: "a b") == "a b. Thanks")
        #expect(run("the code is paste clipboard", clipboard: nil) == "the code is paste clipboard")
        #expect(run("the code is paste clipboard", style: .verbatim, clipboard: "X") == "the code is X")
    }

    @Test func applyLeavesSignatureForFinalize() {
        let rule = AppOutputRule(bundleIdentifier: "mail", signatureLine: "Sig")
        let context = RuleContext(targetBundleID: "mail", output: DictationOutputSettings(appRules: [rule]))
        let applied = pipeline.apply("hello", context: context)
        #expect(applied == "hello")
        #expect(pipeline.finalize(applied, context: context) == "hello\n\nSig")
        #expect(pipeline.finalize("", context: context) == "")
    }

    // MARK: Totality

    @Test func emptyAndFillerOnlyInputs() {
        for style in DictationStyle.allCases {
            #expect(run("", style: style) == "")
            #expect(run("   ", style: style) == "")
        }
        #expect(run("um uh") { $0.removeFillerWords = true } == "")
        #expect(run("Um.", style: .notes) { $0.removeFillerWords = true } == "")
        #expect(run("new line new paragraph") { $0.spokenFormatting = true } == "")
    }

    @Test func isDeterministic() {
        let raw = "um so twenty five comma like you know new line done"
        #expect(run(raw) == run(raw))
    }

    @Test func defaultDeterministicRulesUnchangedByOutputSettings() {
        // The legacy rules ignore styles: existing behavior is preserved.
        let rules = DeterministicRules()
        let context = RuleContext(output: DictationOutputSettings(defaultStyle: .notes))
        #expect(rules.apply("um twenty five", context: context) == "Um twenty five")
        #expect(rules.finalize("x", context: context) == "x")
    }
}
