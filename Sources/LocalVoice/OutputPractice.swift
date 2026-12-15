import LVCore
import LVText
import SwiftUI

/// Typed examples stay in view-local state and never enter the delivery coordinator.
struct OutputPractice: View {
    let model: AppModel
    @ViewState private var sample = "um please send the notes new line thank you"
    @ViewState private var target = ""

    var body: some View {
        DisclosureGroup("Try your output rules") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Preview formatting, vocabulary and signatures without recording, reading the clipboard or saving to history. Apple Intelligence is skipped.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("App bundle ID (optional)", text: $target)
                TextField("Example dictation", text: $sample, axis: .vertical)
                    .lineLimit(1...5)
                let context = RuleContext(dictionary: model.dictionary, targetBundleID: target.trimmingCharacters(in: .whitespacesAndNewlines),
                                          output: model.settings.output)
                let rule = OutputRules.resolve(context).rule
                Text(rule.map { "Using " + $0.name } ?? "Using default rules")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if sample.utf8.count <= 4096 {
                    let preview = DictationPipeline().process(sample, context: context)
                    Text(verbatim: preview.isEmpty ? "No output" : preview)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(.background, in: RoundedRectangle(cornerRadius: 6))
                } else {
                    Text("Use a shorter example to preview your rules.").foregroundStyle(.secondary)
                }
            }.padding(.top, 6)
        }
        .padding(16)
    }
}

/// Stage input locally so a partially typed replacement never becomes a deletion rule.
struct RuleVocabulary: View {
    @Binding var entries: [DictionaryEntry]
    @ViewState private var heard = ""
    @ViewState private var spelling = ""

    var body: some View {
        DisclosureGroup("App vocabulary (\(entries.count))") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(entries) { entry in
                    HStack {
                        Text(verbatim: entry.misheardAs.joined(separator: ", "))
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Text(verbatim: entry.spellAs.isEmpty ? "Remove phrase" : entry.spellAs)
                        Spacer()
                        Button { entries.removeAll { $0.id == entry.id } } label: {
                            Image(systemName: "minus.circle")
                        }.buttonStyle(.borderless).accessibilityLabel("Remove replacement")
                    }
                }
                HStack {
                    TextField("Misheard as", text: $heard)
                    TextField("Spell as", text: $spelling)
                    Button("Add") {
                        entries.append(DictionaryEntry(heard: phrase, replacement: term))
                        heard = ""
                        spelling = ""
                    }.disabled(phrase.isEmpty || term.isEmpty || duplicate)
                }
                if duplicate {
                    Text("This phrase already has a replacement in this rule.").font(.caption)
                }
            }.padding(.top, 6)
        }
    }

    private var phrase: String { heard.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var term: String { spelling.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var duplicate: Bool {
        !phrase.isEmpty && entries.contains { entry in
            entry.misheardAs.contains { $0.caseInsensitiveCompare(phrase) == .orderedSame }
        }
    }
}
