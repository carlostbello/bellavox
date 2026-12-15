import LVText
import Testing

struct CorrectionEvidenceTests {
    @Test func requiresSamePairAndTwoIndependentObservations() {
        var evidence = LearnedVocabulary.Evidence()
        evidence.observe(baseline: "Tell Jonn.", inserted: "Tell Jonn.", edited: "Tell John.", known: [])
        evidence.observe(baseline: "Tell Jon.", inserted: "Tell Jon.", edited: "Tell John.", known: [])
        #expect(evidence.suggestions.isEmpty)

        evidence.observe(baseline: "Then call Jonn.", inserted: "Then call Jonn.", edited: "Then call John.", known: [])
        #expect(evidence.suggestions == ["John"])
        evidence.dismiss("John")
        #expect(evidence.suggestions.isEmpty)
    }

    @Test(arguments: [
        ("Tell Jonn. Tell Jonn.", "Tell Jonn.", "Tell Jonn. Tell John."),
        ("Before: Tell Jonn.", "Tell Jonn.", "After: Tell John."),
        ("Tell Jonn7.", "Tell Jonn7.", "Tell John7."),
        ("Tell Jonn@example.net.", "Tell Jonn@example.net.", "Tell John@example.net."),
        ("Tell Jonn soon.", "Tell Jonn soon.", "Tell John now."),
        ("Tell January.", "Tell January.", "Tell Joanna."),
        ("Tell Jonn.", "Tell Jonn.", "Tell John!")
    ])
    func rejectsAmbiguousOrSensitiveEdits(baseline: String, inserted: String, edited: String) {
        var evidence = LearnedVocabulary.Evidence()
        for _ in 0..<2 {
            evidence.observe(baseline: baseline, inserted: inserted, edited: edited, known: [])
        }
        #expect(evidence.suggestions.isEmpty)
    }
}
