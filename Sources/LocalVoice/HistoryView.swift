import LVCore
import SwiftUI

/// Dictation history: search, stats strip, multi-select delete and a detail inspector showing
/// raw vs. final text and the target app.
struct HistoryView: View {
    let model: AppModel
    @ViewState private var query = ""
    @ViewState private var selection: Set<UUID> = []
    @ViewState private var confirmDelete = false
    @ViewState private var confirmDeleteAll = false

    private var filtered: [DictationEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return model.history }
        return model.history.filter { entry in
            entry.finalText.localizedCaseInsensitiveContains(trimmed)
                || entry.rawText.localizedCaseInsensitiveContains(trimmed)
                || (AppDisplay.name(for: entry.targetBundleID)?.localizedCaseInsensitiveContains(trimmed) ?? false)
        }
    }

    private var selectedEntries: [DictationEntry] {
        model.history.filter { selection.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            StatsStrip(summary: DictationStats.summary(model.history), showing: query.isEmpty ? nil : filtered.count)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            Divider()
            HSplitView {
                list
                    .frame(minWidth: 320, idealWidth: 380)
                inspector
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .onChange(of: model.history) { _, history in
            let ids = Set(history.map(\.id))
            selection = selection.intersection(ids)
        }
        .confirmationDialog(deleteTitle, isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                let ids = selection
                selection = []
                Task { await model.deleteHistoryEntries(ids) }
            }
        } message: {
            Text("This cannot be undone.")
        }
        .confirmationDialog("Delete all dictation history?", isPresented: $confirmDeleteAll) {
            Button("Delete All", role: .destructive) {
                selection = []
                Task { await model.deleteAllHistory() }
            }
        } message: {
            Text("This cannot be undone.")
        }
    }

    private var deleteTitle: String {
        selection.count == 1 ? "Delete this dictation?" : "Delete \(selection.count) dictations?"
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search dictations, raw text or app", text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.1)))

            Button(selection.count > 1 ? "Delete \(selection.count)…" : "Delete…", role: .destructive) {
                confirmDelete = true
            }
            .disabled(selection.isEmpty)
            .keyboardShortcut(.delete, modifiers: .command)
            Menu {
                Button("Select All") { selection = Set(filtered.map(\.id)) }
                Button("Delete All History…", role: .destructive) { confirmDeleteAll = true }
                    .disabled(model.history.isEmpty)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("More")
        }
    }

    private var list: some View {
        List(filtered, selection: $selection) { entry in
            HistoryRow(entry: entry).tag(entry.id)
        }
        .overlay {
            if filtered.isEmpty {
                Text(model.history.isEmpty ? "No dictations yet." : "No matches.")
                    .foregroundStyle(.secondary)
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            Button("Copy") {
                let text = model.history.filter { ids.contains($0.id) }.map(\.finalText).joined(separator: "\n\n")
                Task { await model.copy(text: text) }
            }
            Button("Delete…", role: .destructive) {
                selection = ids
                confirmDelete = true
            }
        }
    }

    @ViewBuilder private var inspector: some View {
        let entries = selectedEntries
        if entries.count == 1, let entry = entries.first {
            VStack(spacing: 0) {
                DictationDetailView(entry: entry)
                Divider()
                HStack {
                    Spacer()
                    Button("Copy") { Task { await model.copy(text: entry.finalText) } }
                    Button("Copy Raw") { Task { await model.copy(text: entry.rawText) } }
                        .disabled(entry.rawText == entry.finalText)
                }
                .controlSize(.small)
                .padding(10)
            }
        } else if entries.count > 1 {
            let summary = DictationStats.summary(entries)
            VStack(spacing: 6) {
                Text("\(entries.count) dictations selected").font(.headline)
                Text("\(summary.words) words").foregroundStyle(.secondary)
            }
        } else {
            Text("Select a dictation").foregroundStyle(.secondary)
        }
    }
}

private struct HistoryRow: View {
    let entry: DictationEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(entry.finalText).lineLimit(2)
            HStack(spacing: 6) {
                Text(entry.createdAt.formatted(date: .abbreviated, time: .shortened))
                AppBadge(bundleID: entry.targetBundleID)
                Text("· \(DictationStats.words(entry)) words")
                if !entry.outcome.hasPrefix("pasted") {
                    Text("· \(DictationStats.outcomeText(entry.outcome))")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

/// Compact totals across all of history.
private struct StatsStrip: View {
    let summary: DictationStats.Summary
    let showing: Int?

    var body: some View {
        HStack(spacing: 18) {
            stat("Dictations", "\(summary.count)")
            stat("Words", summary.words.formatted())
            stat("Avg speed", summary.averageWPM.map { "\($0) wpm" } ?? "—")
            Spacer()
            if let showing {
                Text("\(showing) shown").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(.headline.monospacedDigit())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
