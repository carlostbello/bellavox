import LVCore
import LVDictation
import LVText
import SwiftUI

/// Shared inspector for one dictation: final text, raw-vs-cleaned word diff and metadata.
/// Used by the History window and the Paste Last picker.
struct DictationDetailView: View {
    let entry: DictationEntry

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(entry.finalText)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if entry.rawText != entry.finalText {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Raw → final").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        DiffText(runs: WordDiff.diff(entry.rawText, entry.finalText))
                            .font(.callout)
                            .textSelection(.enabled)
                        Text("Raw transcript").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.top, 4)
                        Text(entry.rawText)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                Divider()
                metadata
            }
            .padding(14)
        }
    }

    private var metadata: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            row("Date", entry.createdAt.formatted(date: .abbreviated, time: .standard))
            if let name = AppDisplay.name(for: entry.targetBundleID) {
                GridRow {
                    Text("App").foregroundStyle(.secondary)
                    AppBadge(bundleID: entry.targetBundleID).accessibilityLabel(name)
                }
            }
            row("Duration", String(format: "%.1f s", entry.durationSeconds))
            row("Words", "\(DictationStats.words(entry))")
            if let wpm = DictationStats.wpm(entry) { row("Speed", "\(wpm) wpm") }
            row("Outcome", DictationStats.outcomeText(entry.outcome))
            row("Cleanup", entry.cleanupApplied ? "Apple Intelligence" : "Text rules only")
        }
        .font(.caption)
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value)
        }
    }
}

/// Inline diff: removed words struck through in red, added words highlighted in green.
struct DiffText: View {
    let runs: [WordDiff.Run]

    var body: some View {
        Text(attributed)
    }

    private var attributed: AttributedString {
        var out = AttributedString()
        for (index, run) in runs.enumerated() {
            if index > 0 { out += AttributedString(" ") }
            var piece = AttributedString(run.text)
            switch run.kind {
            case .same:
                break
            case .removed:
                piece.foregroundColor = .red
                piece.strikethroughStyle = .single
            case .added:
                piece.foregroundColor = .green
                piece.backgroundColor = Color.green.opacity(0.12)
            }
            out += piece
        }
        return out
    }
}

/// Derived numbers for history rows and the stats strip.
enum DictationStats {
    static func words(_ entry: DictationEntry) -> Int { WordDiff.wordCount(entry.finalText) }

    static func wpm(_ entry: DictationEntry) -> Int? {
        guard entry.durationSeconds >= 1 else { return nil }
        return Int((Double(words(entry)) / (entry.durationSeconds / 60)).rounded())
    }

    struct Summary: Equatable {
        var count = 0
        var words = 0
        var averageWPM: Int?
    }

    /// Average WPM is total words over total speaking time (entries shorter than 1 s excluded).
    static func summary(_ entries: [DictationEntry]) -> Summary {
        var summary = Summary()
        var timedWords = 0
        var seconds = 0.0
        for entry in entries {
            let count = words(entry)
            summary.count += 1
            summary.words += count
            if entry.durationSeconds >= 1 {
                timedWords += count
                seconds += entry.durationSeconds
            }
        }
        if seconds > 0 { summary.averageWPM = Int((Double(timedWords) / (seconds / 60)).rounded()) }
        return summary
    }

    static func outcomeText(_ outcome: String) -> String {
        if outcome == DictationOutcomeCode.pasted { return "Pasted" }
        if outcome == DictationOutcomeCode.superseded { return "Kept (superseded)" }
        if outcome.hasPrefix("held.") {
            let reason = DeliveryHoldReason(rawValue: String(outcome.dropFirst(5)))
            return "Held (\(reason.map(HUDText.holdReason) ?? "not pasted"))"
        }
        return outcome
    }
}

