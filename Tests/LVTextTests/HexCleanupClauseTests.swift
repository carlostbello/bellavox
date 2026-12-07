import LVText
import Testing

// Hex f27111b dictation/cleanup/v2/safety.rs, recovery from the plain-text candidate.
struct HexCleanupClauseTests {
    @Test(arguments: [
        ("When I mean best flight, I mean if we can", "When best flight, if we can", "When I mean best flight, if we can"),
        ("what I mean uh is this", "what is this", "what I mean is this"),
        ("I know what you mean, I mean it's hard", "I know what you mean, it's hard", "I know what you mean, it's hard"),
        ("it doesn't mean much, I mean really", "it doesn't mean much, really", "it doesn't mean much, really"),
        ("and that I mean was crazy", "and that was crazy", "and that was crazy"),
        ("when, I mean, we left", "when, we left", "when, we left"),
        ("It was, I mean, fine", "It was fine", "It was fine"),
        ("if I mean this, say what I mean here", "if this, say what here", "if I mean this, say what I mean here"),
        ("so I think, I think we should go", "so I think we should go", "so I think we should go"),
        ("then we went to the, to the store", "then we went to the store", "then we went to the store"),
        ("I was going to, I was going to say", "I was going to say", "I was going to say"),
    ])
    func preservesOnlyClauseWords(original: String, candidate: String, expected: String) {
        #expect(CleanupClauseSafety.preserveIMean(original: original, candidate: candidate) == expected)
    }
}
