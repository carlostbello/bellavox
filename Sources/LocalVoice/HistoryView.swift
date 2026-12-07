import LVCore
import LVStorage
import SwiftUI

// Hex src/rune_ui/history.rs and list_detail.rs.
struct HistoryView: View {
    let model: AppModel
    @ViewState private var query = ""
    @ViewState private var selection: Set<UUID> = []
    @ViewState private var pendingDelete: Set<UUID>?
    @ViewState private var pendingRetention: Int?
    @ViewState private var deleteAll = false

    private var filtered: [DictationEntry] { model.searchHistory(query) }
    private var selectedEntries: [DictationEntry] { model.history.filter { selection.contains($0.id) } }

    var body: some View {
        let entries = filtered
        VStack(spacing: 0) {
            PaneHeader("History") {
                RetentionMenu(days: model.settings.historyRetentionDays, choose: chooseRetention)
                    .accessibilityLabel("Dictation history retention")
                Menu {
                    Button("Select All") { selection = Set(entries.map(\.id)) }.disabled(entries.isEmpty)
                    Button("Delete Selected…", role: .destructive) { pendingDelete = selection }.disabled(selection.isEmpty)
                    Button("Delete All History…", role: .destructive) { deleteAll = true }.disabled(model.history.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("History actions")
            }

            if !model.history.isEmpty {
                StatsStrip(stats: HistoryStats.compute(model.history), showing: query.isEmpty ? nil : entries.count)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                Divider()
            }
            if let pendingDelete {
                InlineDeletePrompt(title: pendingDelete.count == 1 ? "Delete this dictation?" : "Delete \(pendingDelete.count) dictations?") {
                    self.pendingDelete = nil
                } confirm: {
                    self.pendingDelete = nil
                    selection.subtract(pendingDelete)
                    Task { await model.deleteHistoryEntries(pendingDelete) }
                }
            } else if deleteAll {
                InlineDeletePrompt(title: "Delete all dictation history?", confirmTitle: "Delete All") {
                    deleteAll = false
                } confirm: {
                    deleteAll = false
                    selection = []
                    Task { await model.deleteAllHistory() }
                }
            } else if let pendingRetention {
                InlineDeletePrompt(title: "Delete dictations older than \(pendingRetention) days?", confirmTitle: "Apply Retention") {
                    self.pendingRetention = nil
                } confirm: {
                    self.pendingRetention = nil
                    applyRetention(pendingRetention)
                }
            }
            if model.history.isEmpty {
                ContentUnavailableView("No dictations yet", systemImage: "waveform", description: Text("Dictate something and it will appear here."))
            } else {
                HStack(spacing: 0) {
                    VStack(spacing: 8) {
                        HistorySearchField(prompt: "Search dictations", query: $query)
                            .padding(.horizontal, 12)
                        list(entries)
                    }
                    .padding(.top, 12)
                    .frame(width: 306)
                    Divider()
                    inspector.frame(maxWidth: .infinity, maxHeight: .infinity).padding(16)
                }
            }
        }
        .onChange(of: model.history, initial: true) { _, history in
            selection.formIntersection(history.map(\.id))
            if selection.isEmpty, let latest = history.first { selection = [latest.id] }
        }
    }

    private func chooseRetention(_ days: Int) {
        let old = model.settings.historyRetentionDays
        if days > 0, old == 0 || days < old, !model.history.isEmpty {
            pendingRetention = days
        } else {
            pendingRetention = nil
            applyRetention(days)
        }
    }

    private func applyRetention(_ days: Int) {
        model.settings.historyRetentionDays = days
        model.persistSettings()
        Task {
            await model.flushSettingsWrites()
            await model.runRetention()
            await model.reloadHistory()
        }
    }

    private func list(_ entries: [DictationEntry]) -> some View {
        List(entries, selection: $selection) { entry in
            CompactHistoryRow(title: entry.finalText, date: entry.createdAt) {
                Task { await model.copy(text: entry.finalText) }
            }
            .tag(entry.id)
        }
        .listStyle(.plain)
        .overlay {
            if entries.isEmpty {
                ContentUnavailableView("No matches", systemImage: "magnifyingglass", description: Text("Try a different search."))
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            if !ids.isEmpty {
                Button("Copy") {
                    let text = model.history.filter { ids.contains($0.id) }.map(\.finalText).joined(separator: "\n\n")
                    Task { await model.copy(text: text) }
                }
                Button("Delete…", role: .destructive) { pendingDelete = ids }
            }
        }
        .onDeleteCommand { if !selection.isEmpty { pendingDelete = selection } }
    }

    @ViewBuilder private var inspector: some View {
        let selected = selectedEntries
        if selected.count == 1, let entry = selected.first {
            DictationDetailView(entry: entry) {
                Task { await model.copy(text: entry.finalText) }
            } delete: {
                pendingDelete = [entry.id]
            }
            .id(entry.id)
        } else if selected.count > 1 {
            ContentUnavailableView("\(selected.count) dictations selected", systemImage: "text.document", description: Text("\(HistoryStats.compute(selected).totalWords) words"))
        } else {
            ContentUnavailableView("Select a dictation", systemImage: "text.document", description: Text("Choose a row to see its transcript."))
        }
    }
}

struct HistorySearchField: View {
    let prompt: String
    @Binding var query: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $query).textFieldStyle(.plain)
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct CompactHistoryRow: View {
    let title: String
    let date: Date
    var symbol: String?
    var subtitle: String?
    var canCopy = true
    let copy: () -> Void
    @ViewState private var hovered = false

    private static let relativeTime: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    var body: some View {
        HStack(spacing: 7) {
            if let symbol { Image(systemName: symbol).font(.caption).help(subtitle ?? "") }
            Text(title).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            ZStack(alignment: .trailing) {
                Text(Self.relativeTime.localizedString(for: date, relativeTo: Date()))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .opacity(hovered && canCopy ? 0 : 1)
                    .accessibilityHidden(hovered && canCopy)
                if hovered && canCopy {
                    Button(action: copy) {
                        Image(systemName: "doc.on.doc").frame(width: 22, height: 22)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Copy")
                    .help("Copy")
                }
            }
            .frame(width: 55, alignment: .trailing)
        }
        .frame(minHeight: 27)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .help(title)
        .accessibilityAction(named: "Copy") { if canCopy { copy() } }
    }
}

struct InlineDeletePrompt: View {
    let title: String
    var confirmTitle = "Delete"
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle")
            Text(title)
            Spacer()
            Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
            Button(confirmTitle, role: .destructive, action: confirm)
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
        .onExitCommand(perform: cancel)
    }
}

/// Compact totals across all of history.
private struct StatsStrip: View {
    let stats: HistoryStats
    let showing: Int?

    var body: some View {
        HStack(spacing: 18) {
            stat("Dictations", "\(stats.totalDictations)")
            stat("Words", stats.totalWords.formatted())
            stat("Avg speed", stats.averageWordsPerMinute > 0 ? "\(Int(stats.averageWordsPerMinute.rounded())) wpm" : "—")
            stat("Streak", stats.currentStreakDays > 0 ? "\(stats.currentStreakDays) day\(stats.currentStreakDays == 1 ? "" : "s")" : "—")
            if let top = stats.topApps.first(where: { $0.bundleID != HistoryStats.unknownApp }), let name = AppDisplay.name(for: top.bundleID) {
                stat("Top app", name)
            }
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
