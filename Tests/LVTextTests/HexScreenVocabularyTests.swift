import LVCore
import Testing
@testable import LVText

// Hex src/dictation/screen_vocabulary.rs.
struct HexScreenVocabularyTests {
    @Test(arguments: [
        ("We store vectors in Qdrant, not a quadrant. It is fast.", ["Qdrant"]),
        ("Qdrant is a vector database. The database stores vectors.", []),
        ("Loading\nQdrant", []),
        ("PostgreSQL and OpenCode ship gpt4o through the API for iPhone.", ["PostgreSQL", "OpenCode", "gpt4o", "API", "iPhone"]),
        ("Use AI in the UI with the API.", ["AI", "UI", "API"]),
        ("Open the Settings window and search Recent files. File Edit View Help. New Save Close Share More Today Home Sidebar.", []),
        ("Use INFO, DEBUG, ERROR, WARN, TODO, FIXME, NOTE, TRACE.", []),
        ("Use WARNING here. Then DEPRECATED and CHANGELOG follow.", []),
        ("Use NVIDIA with PostgreSQL.", ["NVIDIA", "PostgreSQL"]),
        ("Use Qdrant here. Then OpenCode calls Qdrant again.", ["Qdrant", "OpenCode"]),
        ("Use Qdrant. Later QDRANT and Qdrant stay.", ["Qdrant"]),
        ("在Cargo.toml和Node.js里修复OpenCode的PR，调用gpt-4o和tree-sitter以及Claude", ["Cargo.toml", "Node.js", "OpenCode", "PR", "gpt-4o", "tree-sitter", "Claude"]),
        ("We run Node.js and call gpt-4o, not my_variable.", ["Node.js", "gpt-4o"]),
        ("Install react-query, date-fns, and tree-sitter for the well-known, up-to-date real-time set-up.", ["react-query", "date-fns", "tree-sitter"]),
        ("Press Key or View Log in the Top Bar, then Run Set and Add New Job to the Map Box.", []),
        ("Check NaN handling in tsx, sql, ssh, jwt, mcp, cli, sdk, orm, dom, and ast.", ["NaN", "tsx", "sql", "ssh", "jwt", "mcp", "cli", "sdk", "orm", "dom", "ast"]),
        ("We call Supercalifragilisticexpialidociousxxxx now.", []),
    ] as [(String, [String])])
    func extractsTerms(text: String, expected: [String]) {
        #expect(ScreenVocabulary.extract(text: text) == expected)
    }

    @Test(arguments: ["353ad51d", "cafe2", "deadbeef2", "2nd", "10am", "5pm", "100ms", "3x", "1080p",
                      "v2", "v10", "abc123", "aB3xY9zQ7wE1rT5", "123456", "end-to-end", "long-term",
                      "high-level", "read-only", "follow-up", "twenty-five", "self-hosted", "non-blocking",
                      "client-side", "type-safe"])
    func rejectsNonNames(term: String) {
        #expect(ScreenVocabulary.extract(text: "Use \(term) here.").isEmpty)
    }

    @Test(arguments: ["gpt4o", "Qwen3", "ES2015", "GPT4"])
    func acceptsLetterDigitNames(term: String) {
        #expect(ScreenVocabulary.extract(text: "Use \(term) here.") == [term])
    }

    @Test func sanitizesDocumentNamesAndPrioritizesTheirTerms() {
        #expect(ScreenVocabulary.documentBasename("file:///workspace/project/src/QwenDecoder.tsx?line=12#top") == "QwenDecoder.tsx")
        #expect(ScreenVocabulary.documentBasename("/workspace/project/src/My%20Component.wgsl") == "My Component.wgsl")
        #expect(ScreenVocabulary.documentBasename("   ") == nil)
        #expect(ScreenVocabulary.documentBasename("12345") == nil)
        #expect(ScreenVocabulary.documentBasename("/a/%FF") == nil)
        #expect(ScreenVocabulary.extract(documents: ["QdrantStore.tsx", "Untitled.txt"], text: " Run the sql migration with ssh. ")
                == ["QdrantStore", "tsx", "sql", "ssh"])
    }

    @Test func savedTermsAndScreenCap() {
        let saved = ["git", "Jest", "OpenCode"].map { DictionaryEntry(spellAs: $0) }
        #expect(ScreenVocabulary.extract(text: "Run git status and OpenCode before the Jest suite.", known: saved) == ["Jest", "git"])
        #expect(ScreenVocabulary.extract(text: "Everything is clean today.", known: saved).isEmpty)
        let overflow = (0..<140).map { DictionaryEntry(spellAs: "SavedTerm\($0)") }
            + [DictionaryEntry(spellAs: "Abattoir", misheardAs: ["a bat war"])]
        #expect(ScreenVocabulary.extract(text: "Deploy Abattoir and Qdrant now.", known: overflow) == ["Qdrant"])
        let known = ["qdrant", "OPENCODE"].map { DictionaryEntry(spellAs: $0) }
        #expect(ScreenVocabulary.extract(text: "We use Qdrant and OpenCode, plus PostgreSQL.", known: known) == ["PostgreSQL"])
        let many = (0..<30).map { "uses Term\($0) here." }.joined(separator: " ")
        #expect(ScreenVocabulary.extract(text: many) == (0..<24).map { "Term\($0)" })
    }

    @Test func biasRetainsSavedPriorityAndOnlyUsesCorroboratedTerms() {
        let saved = (0..<127).map { "SavedTerm\($0)" } + ["Git"]
        #expect(ScreenVocabulary.biasTerms(saved: saved, screen: ["git", "Qdrant"]) == ["Git"])
        #expect(ScreenVocabulary.biasTerms(saved: ["Git", "git"], screen: ["git", "Qdrant"]) == ["Git", "Qdrant"])
    }

    @Test func textFallbackRestoresCasingAndOnlyMakesNearPhoneticMatches() {
        let bias = ScreenVocabulary.Bias(terms: ["Qdrant", "Node.js", "Jest"])
        #expect(bias.spelling(for: ["quadrant."][...]) == "Qdrant.")
        #expect(bias.spelling(for: ["node", "js"][...]) == "Node.js")
        #expect(bias.spelling(for: ["just"][...]) == nil)
        #expect(bias.spelling(for: ["unrelated"][...]) == nil)
    }
}
