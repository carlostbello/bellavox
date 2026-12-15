import AppKit
import LVCore
import LVMeetings
import SwiftUI

enum MeetingNotesFileAction: CaseIterable, Sendable {
    case createAndOpen, open, reveal

    var label: String {
        switch self {
        case .createAndOpen: "Create and Open Notes File"
        case .open: "Open Notes File"
        case .reveal: "Reveal Notes File in Finder"
        }
    }
}

// Hex src/rune_ui/meetings.rs and list_detail.rs.
struct MeetingsView: View {
    let model: AppModel
    @ViewState private var headers: [MeetingHeader] = []
    @ViewState private var selection: MeetingID?
    @ViewState private var searchText = ""
    @ViewState private var tagFilter: String?
    @ViewState private var tagging: MeetingHeader?
    @ViewState private var tagDraft = ""
    /// BM25 matches for `searchText`; nil when not searching.
    @ViewState private var searchMatches: [MeetingSearchMatch]?
    @ViewState private var pendingDelete: MeetingHeader?
    @ViewState private var renaming: MeetingHeader?
    @ViewState private var renameDraft = ""
    @ViewState private var notesFileMessage: String?
    @FocusState private var listFocused: Bool

    /// Headers shown in the sidebar: all meetings, or search matches in rank order.
    private var visibleHeaders: [MeetingHeader] {
        let ranked: [MeetingHeader]
        if let searchMatches {
            let byID = Dictionary(headers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            ranked = searchMatches.compactMap { byID[$0.meetingID] }
        } else {
            ranked = headers
        }
        guard let tagFilter else { return ranked }
        return ranked.filter { header in
            header.tags?.contains { MeetingHeader.tagKey($0) == tagFilter } == true
        }
    }

    private var availableTags: [(key: String, label: String)] {
        var seen: Set<String> = []
        return headers.flatMap { $0.tags ?? [] }.compactMap { label in
            let key = MeetingHeader.tagKey(label)
            return seen.insert(key).inserted ? (key, label) : nil
        }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader("Meetings") {
                Button("Import Audio/Video…") { model.importMeetingAudio() }
                if model.importingMeetingFiles > 0 { ProgressView().controlSize(.small) }
                Button {
                    model.windows.navigation.sheet = .meetingSettings
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Meeting Settings")
                .help("Meeting Settings")
            }
            if let pendingDelete {
                InlineDeletePrompt(title: "Delete “\(pendingDelete.title)”?", cancel: { self.pendingDelete = nil }) {
                    delete(pendingDelete)
                }
            }
            if let message = model.lastMeetingMessage, selection == nil {
                Banner(symbol: "info.circle", text: message).padding(10)
            }
            if headers.isEmpty {
                ContentUnavailableView("No meetings yet", systemImage: "person.2", description: Text("Record a meeting or import an audio or video file."))
            } else {
                HStack(spacing: 0) {
                    VStack(spacing: 8) {
                        HistorySearchField(prompt: "Search meetings", query: $searchText)
                            .padding(.horizontal, 12)
                        if !availableTags.isEmpty {
                            Picker("Filter by tag", selection: $tagFilter) {
                                Text("All tags").tag(nil as String?)
                                ForEach(availableTags, id: \.key) { tag in
                                    Text(tag.label).tag(Optional(tag.key))
                                }
                            }
                            .pickerStyle(.menu)
                            .padding(.horizontal, 12)
                        }
                        sidebarList
                    }
                    .padding(.top, 12)
                    .frame(width: 254)
                    Divider()
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task(id: model.meetingsRevision) {
            let updated = await model.listMeetings()
            guard !Task.isCancelled else { return }
            headers = updated
            if let requested = model.meetingsSelectionRequest, updated.contains(where: { $0.id == requested }) {
                tagFilter = nil
                searchText = ""
                searchMatches = nil
                selection = requested
                model.meetingsSelectionRequest = nil
            } else if let tagFilter, !availableTags.contains(where: { $0.key == tagFilter }) {
                self.tagFilter = nil
            }
            await runSearch()
        }
        .task(id: searchText) {
            // Debounce typing; `.task(id:)` cancels the previous run.
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            await runSearch()
        }
        .onChange(of: model.meetingsSelectionRequest) { _, requested in
            guard let requested, headers.contains(where: { $0.id == requested }) else { return }
            searchText = ""
            tagFilter = nil
            searchMatches = nil
            selection = requested
            model.meetingsSelectionRequest = nil
        }
        .onChange(of: tagFilter) { _, _ in selectVisibleMeeting() }
        .alert("Meeting Notes File", isPresented: Binding(
            get: { notesFileMessage != nil }, set: { if !$0 { notesFileMessage = nil } }
        )) {
            Button("OK", role: .cancel) { notesFileMessage = nil }
        } message: {
            Text(notesFileMessage ?? "")
        }
        .alert("Rename Meeting", isPresented: renameAlertShown, presenting: renaming) { header in
            TextField("Title", text: $renameDraft)
            Button("Rename") { commitRename(header) }
                .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .alert("Edit Meeting Tags", isPresented: Binding(
            get: { tagging != nil }, set: { if !$0 { tagging = nil } }
        ), presenting: tagging) { header in
            TextField("Comma-separated tags", text: $tagDraft)
            Button("Save") {
                let tags = tagDraft.components(separatedBy: ",")
                tagging = nil
                Task { await model.setMeetingTags(header.id, tags: tags) }
            }
            Button("Cancel", role: .cancel) { tagging = nil }
        } message: { _ in
            Text("Enter up to \(MeetingHeader.maximumTags) comma-separated tags, each up to \(MeetingHeader.maximumTagLength) characters. Clear the field to remove all tags.")
        }
    }

    private var sidebarList: some View {
        let calendar = Calendar.current
        let groups = Dictionary(grouping: visibleHeaders) { calendar.startOfDay(for: $0.createdAt) }
        let days = groups.keys.sorted(by: >)
        let order = days.flatMap { groups[$0] ?? [] }
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(days, id: \.self) { day in
                        Text(calendar.isDateInToday(day) ? "Today" : calendar.isDateInYesterday(day) ? "Yesterday" : day.formatted(date: .abbreviated, time: .omitted))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                            .padding(.horizontal, 6)
                            .padding(.top, 6)
                        ForEach(groups[day] ?? [], id: \.id) { header in
                            meetingRow(header)
                                .padding(.horizontal, 6)
                                .background(selection == header.id ? Color.accentColor.opacity(0.14) : .clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                                .onTapGesture { chooseMeeting(header.id) }
                                .accessibilityAddTraits(selection == header.id ? [.isButton, .isSelected] : .isButton)
                                .accessibilityAction { chooseMeeting(header.id) }
                                .id(header.id)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .focusable()
            .focusEffectDisabled()
            .focused($listFocused)
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                guard !order.isEmpty else { return .ignored }
                let direction = press.key == .upArrow ? -1 : 1
                let index = order.firstIndex { $0.id == selection } ?? (direction > 0 ? -1 : order.count)
                let next = min(max(index + direction, 0), order.count - 1)
                selection = order[next].id
                return .handled
            }
            .onChange(of: selection) { _, id in
                if let id { proxy.scrollTo(id) }
            }
            .onDeleteCommand {
                if let selection, let header = headers.first(where: { $0.id == selection }), canDelete(selection) {
                    pendingDelete = header
                }
            }
            .overlay {
                if visibleHeaders.isEmpty {
                    ContentUnavailableView("No matches", systemImage: "magnifyingglass", description: Text("Try a different search or tag."))
                }
            }
        }
    }

    private func chooseMeeting(_ id: MeetingID) {
        selection = id
        listFocused = true
    }

    private func meetingRow(_ header: MeetingHeader) -> some View {
        let status: (icon: String, label: String)?
        if model.isRecordingMeeting(header.id) {
            status = ("record.circle", "Recording")
        } else if model.finalizeStates[header.id]?.running == true {
            status = ("waveform", "Transcribing")
        } else if header.endedAt == nil {
            status = ("exclamationmark.circle", "Interrupted")
        } else {
            status = nil
        }
        let canCopy = header.endedAt != nil || model.draftTranscripts.contains(header.id) || model.readyTranscripts.contains(header.id)
        let snippet = searchMatches?.first { $0.meetingID == header.id }?.snippet
        let tags = header.tags?.joined(separator: ", ")
        return CompactHistoryRow(title: header.title, date: header.createdAt,
                                 symbol: status?.icon, subtitle: status?.label ?? tags, canCopy: canCopy) {
            Task { _ = await model.copyMeetingTranscript(header.id) }
        }
        .accessibilityHint(status?.label ?? "")
        .help(snippet.flatMap { $0.isEmpty ? nil : $0 } ?? header.title)
        .contextMenu {
            Button("Copy Transcript") { Task { _ = await model.copyMeetingTranscript(header.id) } }
                .disabled(!canCopy)
            Menu("Notes File") {
                notesFileButtons { handleNotesFile($0, for: header) }
            }
            Button("Rename…") { beginRename(header) }
                .disabled(!model.canModifyMeeting(header.id))
            Button("Edit Tags…") { beginTagging(header) }
                .disabled(!canDelete(header.id))
            Button("Delete…", role: .destructive) { pendingDelete = header }
                .disabled(!canDelete(header.id))
        }
    }

    @ViewBuilder private var detail: some View {
        if let selection {
            MeetingEditorView(
                model: model,
                meetingID: selection,
                onRename: { header in beginRename(header) },
                onEditTags: { header in beginTagging(header) },
                onDelete: { header in pendingDelete = header },
                onNotesFile: { action, header in handleNotesFile(action, for: header) }
            )
            .id(selection)
        } else {
            ContentUnavailableView("Select a meeting", systemImage: "text.document", description: Text("Choose a row to see its transcript."))
        }
    }

    private func handleNotesFile(_ action: MeetingNotesFileAction, for header: MeetingHeader) {
        guard let path = model.settings.autoExportFolderPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else {
            notesFileMessage = "Choose a Markdown export folder in Settings before using a meeting notes file."
            return
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let meetingsDirectory = model.services.retention.paths.meetingsDirectory
        let resolvedPath = directory.resolvingSymlinksInPath().pathComponents
        if action == .createAndOpen,
           resolvedPath.starts(with: meetingsDirectory.resolvingSymlinksInPath().pathComponents) {
            notesFileMessage = "Choose an export folder outside BellaVox’s meeting storage to keep notes after deletion."
            return
        }
        Task {
            do {
                let url = try await Task.detached(priority: .utility) { () throws -> URL? in
                    switch action {
                    case .createAndOpen:
                        return try MarkdownAutoExporter.createUserNotes(for: header, in: directory)
                    case .open, .reveal:
                        return try MarkdownAutoExporter.userNotesURL(for: header.id, in: directory)
                    }
                }.value
                guard let url else {
                    notesFileMessage = "This meeting has no notes file in the configured folder. Use Create and Open Notes File to start one."
                    return
                }
                if action == .reveal {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else if !NSWorkspace.shared.open(url) {
                    notesFileMessage = "The notes file could not be opened. You can reveal it in Finder."
                }
            } catch {
                notesFileMessage = "The notes file could not be accessed. Check the configured Markdown export folder."
            }
        }
    }

    private var renameAlertShown: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }

    private func canDelete(_ id: MeetingID) -> Bool {
        model.canModifyMeeting(id) && model.finalizeStates[id]?.running != true
    }

    private func runSearch() async {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            searchMatches = nil
            selectVisibleMeeting()
            return
        }
        let matches = await model.searchMeetings(query, in: headers)
        // The query may have changed while the index was built.
        guard !Task.isCancelled, query == searchText.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        searchMatches = matches
        selectVisibleMeeting()
    }

    private func selectVisibleMeeting() {
        let visible = visibleHeaders
        if !visible.contains(where: { $0.id == selection }) { selection = visible.first?.id }
    }

    private func beginTagging(_ header: MeetingHeader) {
        tagDraft = header.tags?.joined(separator: ", ") ?? ""
        tagging = header
    }

    private func beginRename(_ header: MeetingHeader) {
        renameDraft = header.title
        renaming = header
    }

    private func commitRename(_ header: MeetingHeader) {
        let title = renameDraft
        renaming = nil
        Task { await model.renameMeeting(header.id, to: title) }
    }

    private func delete(_ header: MeetingHeader) {
        pendingDelete = nil
        Task {
            if await model.deleteMeeting(header.id), selection == header.id {
                selection = nil
            }
        }
    }


}

/// Runs async work one item at a time, in enqueue order, on the main actor. The editor routes
/// every edit and reload through one queue so rapid edits never overwrite each other and a
/// reload never lands between an optimistic edit and its save.
@MainActor
final class SerialTaskQueue {
    private var tail: Task<Void, Never>?
    /// Items enqueued and not yet finished (including the one running).
    private(set) var pending = 0

    func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = tail
        pending += 1
        tail = Task { @MainActor in
            await previous?.value
            await work()
            self.pending -= 1
        }
    }
}

@MainActor @ViewBuilder
private func notesFileButtons(perform: @escaping @MainActor (MeetingNotesFileAction) -> Void) -> some View {
    ForEach(MeetingNotesFileAction.allCases, id: \.self) { action in
        Button(action.label) { perform(action) }
    }
}

struct MeetingEditorView: View {
    let model: AppModel
    let meetingID: MeetingID
    var onRename: (MeetingHeader) -> Void = { _ in }
    var onEditTags: ((MeetingHeader) -> Void)?
    var onDelete: (MeetingHeader) -> Void = { _ in }
    var onNotesFile: ((MeetingNotesFileAction, MeetingHeader) -> Void)?

    @ViewState private var document: MeetingDocumentModel?
    @ViewState private var loadFailed = false
    @ViewState private var drafts: [String: String] = [:]
    @ViewState private var nameDrafts: [SpeakerKey: String] = [:]
    @ViewState private var player = SegmentPlayer()
    @ViewState private var message: String?
    @ViewState private var restorableRun: UUID?
    @ViewState private var editQueue = SerialTaskQueue()
    @FocusState private var focusedRow: String?
    /// Natural height of the banners + notes/chapters block, measured inside its scroll view.
    @ViewState private var detailsHeight: CGFloat = 0
    @ViewState private var transcriptPinned = true
    @ViewState private var transcriptUserScrolling = false

    var body: some View {
        GeometryReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                toolbar(width: proxy.size.width)
                    .padding(12)
                Divider()
                // Banners, notes and chapters grow with the meeting: keep them in their own
                // scroll area, capped to part of the window, so the transcript keeps the rest
                // and the window can always be shrunk.
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        banners
                        if let header = document?.header {
                            intelligence(header)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { detailsHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.visible)
                .frame(height: min(detailsHeight, max(96, proxy.size.height * 0.35)))
                if detailsHeight > 1 { Divider() }
                if let document {
                    if document.isLiveDraft || (isCurrentlyRecording && model.settings.liveRollingTranscription) {
                        // Provisional and read-only: speaker labels and editing unlock after the
                        // final transcript exists (edits anchor to finalized segments only).
                        transcript(document)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if document.hasTranscript {
                        if proxy.size.width < 500 {
                            VSplitView {
                                transcript(document).frame(minHeight: 120, maxHeight: .infinity)
                                speakerPanel(document).frame(minHeight: 75, idealHeight: 110, maxHeight: 160)
                            }
                        } else {
                            HSplitView {
                                transcript(document)
                                    .frame(minWidth: 300, maxHeight: .infinity)
                                speakerPanel(document)
                                    .frame(minWidth: 180, idealWidth: 240, maxWidth: 320, maxHeight: .infinity)
                            }
                        }
                    } else {
                        ScrollView { emptyState.frame(maxWidth: .infinity, alignment: .leading) }
                    }
                } else if loadFailed {
                    Text("This meeting could not be opened.").foregroundStyle(.secondary).padding()
                } else {
                    ProgressView().padding()
                }
                Spacer(minLength: 0)
            }
        }
        // Only this meeting's revision: another meeting finishing must not reload (or disturb)
        // the one being edited.
        .task(id: model.meetingRevisions[meetingID] ?? 0) {
            editQueue.enqueue { await reload() }
        }
        .onChange(of: model.liveRollingUpdate) { _, update in
            if let update { document?.applyRollingUpdate(update) }
        }
        .onChange(of: model.liveIntelligenceHeader) { _, header in
            if let header { document?.applyLiveIntelligence(header) }
        }
        .onChange(of: focusedRow) { old, _ in
            if let old { commitText(old) }
        }
        .onDisappear { player.stop() }
    }

    // MARK: Toolbar

    private var finalizeState: FinalizeUIState? { model.finalizeStates[meetingID] }
    private var isCurrentlyRecording: Bool {
        if case .recording(let id, _, _) = model.meetingState { return id == meetingID }
        return false
    }

    private func toolbar(width: CGFloat) -> some View {
        let compact = width < 640
        let stacked = width < 400 || (width < 540 && finalizeState?.running == true)
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                             : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(document?.header.title ?? "Meeting").font(.title3.weight(.semibold))
                    .lineLimit(2)
                    .help(document?.header.title ?? "")
                if let header = document?.header {
                    Text(sourceSummary(header)).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2)
                    if let tags = header.tags, !tags.isEmpty {
                        Label(tags.joined(separator: ", "), systemImage: "tag")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .help(tags.joined(separator: ", "))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(-1)
            HStack(spacing: compact ? 7 : 12) {
                toolbarActions(compact: compact)
            }
        }
    }

    @ViewBuilder private func toolbarActions(compact: Bool) -> some View {
        if finalizeState?.running == true, !model.canCancelFinalize(meetingID) {
            ProgressView().controlSize(.small)
            Text("Restoring transcript…").font(.caption)
        } else if let state = finalizeState, state.running {
            ProgressView(value: state.progress?.fraction ?? 0)
                .frame(width: 100)
            if !compact {
                Text(stageText(state.progress)).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Button("Cancel") { model.cancelFinalize(meetingID) }
                .fixedSize()
        } else if let run = document?.derived?.runID {
            Menu("Reprocess") {
                Button("Reprocess Transcript") { model.finalize(meetingID) }
                    .disabled(model.asrStatus != .ready)
                Button("Restore Previous Transcript") {
                    for id in Array(drafts.keys) { commitText(id) }
                    editQueue.enqueue { await model.restorePreviousTranscript(meetingID, current: run) }
                }
                .disabled(restorableRun != run)
            }
            .fixedSize()
            .disabled(isCurrentlyRecording)
            .task(id: run) {
                let available = await model.canRestorePreviousTranscript(meetingID, current: run)
                if !Task.isCancelled { restorableRun = available ? run : nil }
            }
        } else {
            Button("Finalize") {
                model.finalize(meetingID)
            }
            .fixedSize()
            .disabled(model.asrStatus != .ready || isCurrentlyRecording || document == nil)
            .help("Transcribe each track and label speakers on this Mac. The recording is never modified.")
        }
        Button {
            copyAgentPrompt()
        } label: {
            if compact {
                Image(systemName: "sparkles")
            } else {
                Label("Copy Agent Prompt", systemImage: "sparkles")
            }
        }
        .fixedSize()
        .accessibilityLabel("Copy Agent Prompt")
        .help("Copy a short prompt that points your AI assistant at this meeting through BellaVox's local MCP server or lvtool (works while recording, too). The transcript itself is not copied and nothing is sent anywhere.")
        .disabled(document == nil)
        Menu("Export") {
            Button("Copy Transcript") { copyTranscript() }
                .disabled(document?.hasAnyTranscript != true)
            Button("Copy Full Transcript Prompt") { copyFullTranscriptPrompt() }
                .disabled(document?.hasAnyTranscript != true)
                .help("Copy the whole transcript wrapped in a summarize / decisions / action-items prompt.")
            Divider()
            ForEach(TranscriptExportFormat.allCases) { format in
                Button(format.displayName) { export(format) }
                    .disabled(document?.hasTranscript != true)
            }
        }
        .fixedSize()
        .disabled(document?.hasAnyTranscript != true)
        Menu {
            if let header = document?.header, let onNotesFile {
                Menu("Notes File") {
                    notesFileButtons { onNotesFile($0, header) }
                }
            }
            Button("Rename Meeting…") {
                if let header = document?.header { onRename(header) }
            }
            .disabled(isCurrentlyRecording || document == nil)
            if let onEditTags {
                Button("Edit Tags…") {
                    if let header = document?.header { onEditTags(header) }
                }
                .disabled(!model.canModifyMeeting(meetingID) || finalizeState?.running == true || document == nil)
            }
            Divider()
            Button("Delete Meeting…", role: .destructive) {
                if let header = document?.header { onDelete(header) }
            }
            .disabled(isCurrentlyRecording || finalizeState?.running == true || document == nil)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More actions")
    }

    // MARK: Banners

    @ViewBuilder private var banners: some View {
        let notices = meetingNotices
        if let first = notices.first {
            HStack(spacing: 8) {
                Banner(symbol: first.symbol, text: first.text)
                if let document, document.deletedSegmentCount > 0 {
                    Button("Restore All") { apply(.restoreAllSegments) }.fixedSize()
                }
                if notices.count > 1 {
                    Menu {
                        ForEach(Array(notices.dropFirst().enumerated()), id: \.offset) { _, notice in
                            Text(notice.text)
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("More meeting notices")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    private var meetingNotices: [(symbol: String, text: String)] {
        var notices: [(String, String)] = []
        if let message { notices.append(("info.circle", message)) }
        if let error = finalizeState?.errorMessage ?? document?.rollingError {
            notices.append(("exclamationmark.triangle", error))
        }
        if isCurrentlyRecording, let warning = model.captureHealthWarning {
            notices.append(("exclamationmark.triangle", warning))
        }
        if let message = model.lastMeetingMessage { notices.append(("info.circle", message)) }
        if let document, document.isLiveDraft { notices.append(("waveform", liveDraftText(document))) }
        if let document, document.deletedSegmentCount > 0 {
            notices.append(("trash", "\(document.deletedSegmentCount) deleted segments are hidden from transcripts and exports."))
        }
        if let document, document.orphanedEditCount > 0 {
            notices.append(("pencil.slash", "\(document.orphanedEditCount) earlier edits refer to segments that changed after reprocessing."))
        }
        if let document, !document.saturatedSources.isEmpty {
            let names = document.saturatedSources.map(MeetingDocumentModel.sourceBadge).joined(separator: " and ")
            notices.append(("person.3", "The \(names) track used all four speaker slots. Some speakers may share a label."))
        }
        if model.diarizerStatus != .ready {
            notices.append(("person.2.slash", "Download Sortformer in Speech Models for speaker labels."))
        }
        return notices
    }

    /// Generated notes and chapters, read from the meeting header (the same fields search and
    /// MCP read).
    @ViewBuilder private func intelligence(_ header: MeetingHeader) -> some View {
        // After a transcript edit the old notes may quote deleted text: hide them until they
        // have been regenerated from the edited transcript.
        let stale = model.intelligencePending.contains(meetingID)
        let chapters = stale ? [] : (header.chapters ?? []).sorted { $0.startSeconds < $1.startSeconds }
        let summary = stale ? "" : (header.notes?.summary.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        if stale {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Updating notes and chapters for your edit…").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        } else if !summary.isEmpty || !chapters.isEmpty || !(header.calendar?.attendees.isEmpty ?? true) {
            VStack(alignment: .leading, spacing: 6) {
                if let notes = header.notes, !summary.isEmpty {
                    if notes.title != header.title {
                        Text(notes.title).font(.headline)
                    }
                    Text(summary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if let attendees = header.calendar?.attendees.compactMap(\.displayName), !attendees.isEmpty {
                    Label(attendees.joined(separator: ", "), systemImage: "person.2")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if !chapters.isEmpty {
                    Text("Chapters").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(chapters) { chapter in
                        // Time, then title with its summary below: wraps cleanly at any width.
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(TranscriptExporter.clock(chapter.startSeconds))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .fixedSize()
                            VStack(alignment: .leading, spacing: 1) {
                                Text(chapter.title).font(.callout)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let detail = chapter.summary, !detail.isEmpty {
                                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Button {
                                copySection(chapter)
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("Copy this chapter's transcript as Markdown.")
                            .accessibilityLabel("Copy section \(chapter.title)")
                            .disabled(document?.hasAnyTranscript != true)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Not finalized yet").font(.headline)
            Text(emptyStateDetail)
                .foregroundStyle(.secondary)
        }
        .padding()
    }

    private var emptyStateDetail: String {
        guard isCurrentlyRecording else {
            return "Finalize transcribes each track and labels speakers. It runs on this Mac and leaves the recording untouched."
        }
        if model.settings.liveRollingTranscription {
            return "This meeting is still recording. A provisional live transcript appears here as people speak; the final transcript with speaker labels is made after Stop."
        }
        return "This meeting is still recording."
    }

    /// "Live draft (provisional) · covered through 00:12:04 — …".
    private func liveDraftText(_ document: MeetingDocumentModel) -> String {
        let covered = document.coveredSeconds.map { " · covered through \(TranscriptExporter.clock($0))" } ?? ""
        if isCurrentlyRecording || document.isRecordingActive {
            return "Live draft (provisional)\(covered) — speaker labels and editing unlock after Stop."
        }
        if finalizeState?.running == true {
            return "Live draft (provisional)\(covered). The final transcript with speaker labels replaces it when finalizing finishes."
        }
        if document.header.endedAt == nil {
            return "Draft from an interrupted recording (provisional)\(covered). Finalize to transcribe the full recording with speaker labels and unlock editing."
        }
        return "Live draft (provisional)\(covered). Finalize to transcribe the full recording with speaker labels and unlock editing."
    }

    // MARK: Transcript

    // Hex src/rune_ui/meetings/detail.rs and meetings_host.rs: one header per turn and a
    // listening row during recording. Only a reader already at the bottom follows new text.
    private func transcript(_ document: MeetingDocumentModel) -> some View {
        let rows = document.rows
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let recording = isCurrentlyRecording
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(MeetingDocumentModel.turns(from: rows)) { turn in
                        let sentences = turn.segmentIDs.compactMap { byID[$0] }
                        if let first = sentences.first {
                            transcriptTurn(turn, first: first, sentences: sentences, document: document)
                            Divider()
                        }
                    }
                    if recording {
                        Text("Listening…").foregroundStyle(.secondary)
                    }
                    Color.clear.frame(height: 1).id("transcript-bottom")
                }
                .padding(12)
            }
            .onScrollGeometryChange(for: Bool.self, of: Self.isTranscriptPinned) { _, pinned in
                if transcriptUserScrolling { transcriptPinned = pinned }
            }
            .onScrollPhaseChange { oldPhase, phase, context in
                let wasUserScrolling = oldPhase.isScrolling && oldPhase != .animating
                transcriptUserScrolling = phase.isScrolling && phase != .animating
                if wasUserScrolling || transcriptUserScrolling {
                    transcriptPinned = Self.isTranscriptPinned(context.geometry)
                }
            }
            .onChange(of: document.rolling?.revision, initial: true) {
                guard recording, transcriptPinned, !transcriptUserScrolling else { return }
                proxy.scrollTo("transcript-bottom", anchor: .bottom)
            }
        }
    }

    private static func isTranscriptPinned(_ geometry: ScrollGeometry) -> Bool {
        geometry.contentSize.height + geometry.contentInsets.bottom - geometry.visibleRect.maxY <= 24
    }

    @ViewBuilder
    private func transcriptTurn(_ turn: TranscriptTurn, first: MeetingRow, sentences: [MeetingRow], document: MeetingDocumentModel) -> some View {
        let live = document.isLiveDraft || isCurrentlyRecording
        // A one-sentence finalized turn edits in place: its controls share the turn header.
        let inlineEditor = !isCurrentlyRecording && !live && sentences.count == 1
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(turn.speakerLabel).font(.callout.weight(.semibold))
                sourceBadge(first)
                Text(TranscriptExporter.clock(turn.start))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if inlineEditor {
                    rowControls(first, document: document, showTime: false)
                } else {
                    // The header plays the whole turn, so playback never needs the sentences expanded.
                    if !isCurrentlyRecording { turnPlayButton(turn, first: first, document: document) }
                    Spacer()
                }
            }
            if inlineEditor {
                rowEditor(first, document: document)
            } else if isCurrentlyRecording || sentences.count == 1 {
                transcriptTurnText(turn)
            } else {
                DisclosureGroup {
                    ForEach(sentences) { row in
                        if live {
                            HStack {
                                Text(row.text).textSelection(.enabled)
                                playButton(row, document: document)
                            }
                        } else {
                            editableRow(row, document: document, showTime: true)
                        }
                    }
                } label: {
                    transcriptTurnText(turn)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func transcriptTurnText(_ turn: TranscriptTurn) -> some View {
        Text(turn.text)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contextMenu {
                Button("Copy Text") { Task { await model.copy(text: turn.text) } }
            }
    }

    private func sourceBadge(_ row: MeetingRow) -> some View {
        Text(row.sourceBadge)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(row.source == .microphone ? Color.blue.opacity(0.15) : Color.purple.opacity(0.15)))
    }

    /// Plays a turn end to end from its source track (every sentence in it, gaps included).
    private func turnPlayButton(_ turn: TranscriptTurn, first: MeetingRow, document: MeetingDocumentModel) -> some View {
        let id = "turn:\(turn.id)"
        let playing = player.playingSegmentID == id
        return Button {
            player.toggle(segmentID: id, url: document.trackURLs[first.source], start: turn.start, end: turn.end)
        } label: {
            Image(systemName: playing ? "stop.fill" : "play.fill")
        }
        .buttonStyle(.borderless)
        .disabled(document.trackURLs[first.source] == nil)
        .help(playing ? "Stop" : "Play this turn")
        .accessibilityLabel(playing ? "Stop" : "Play turn")
    }

    private func playButton(_ row: MeetingRow, document: MeetingDocumentModel) -> some View {
        Button {
            player.toggle(segmentID: row.id, url: document.trackURLs[row.source], start: row.start, end: row.end)
        } label: {
            Image(systemName: player.playingSegmentID == row.id ? "stop.fill" : "play.fill")
        }
        .buttonStyle(.borderless)
        .disabled(document.trackURLs[row.source] == nil)
        .accessibilityLabel(player.playingSegmentID == row.id ? "Stop" : "Play segment")
    }

    private func editableRow(_ row: MeetingRow, document: MeetingDocumentModel, showTime: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) { rowControls(row, document: document, showTime: showTime) }
            rowEditor(row, document: document)
        }
        .padding(.vertical, 4)
    }

    /// Speaker, time, playback, edited marker and delete for one segment (ends with a Spacer).
    @ViewBuilder
    private func rowControls(_ row: MeetingRow, document: MeetingDocumentModel, showTime: Bool) -> some View {
        if row.source == .systemAudio { speakerMenu(row, document: document) }
        if showTime {
            Text(TranscriptExporter.clock(row.start))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        playButton(row, document: document)
        if row.isTextEdited {
            Text("edited").font(.caption2).foregroundStyle(.secondary)
        }
        Spacer()
        Button {
            deleteSegment(row)
        } label: {
            Image(systemName: "trash")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help("Delete this segment from the transcript. The recording is not changed; Restore All brings it back.")
        .accessibilityLabel("Delete segment")
    }

    private func rowEditor(_ row: MeetingRow, document: MeetingDocumentModel) -> some View {
        TextField("Text", text: draftBinding(row), axis: .vertical)
            .textFieldStyle(.plain)
            .focused($focusedRow, equals: row.id)
            .onSubmit { commitText(row.id) }
            .contextMenu {
                Button("Copy Text") { Task { await model.copy(text: drafts[row.id] ?? row.text) } }
                Button("Delete Segment", role: .destructive) { deleteSegment(row) }
            }
    }

    private func speakerMenu(_ row: MeetingRow, document: MeetingDocumentModel) -> some View {
        Menu {
            Section("Assign to") {
                ForEach(document.speakers) { speaker in
                    Button("\(speaker.label) (\(speaker.sourceBadge))") {
                        apply(.reassignSegment(segmentID: row.id, to: speaker.key))
                    }
                }
            }
            if row.isReassigned {
                Button("Restore model speaker") { apply(.reassignSegment(segmentID: row.id, to: nil)) }
            }
        } label: {
            Image(systemName: "person.crop.circle")
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .accessibilityLabel("Assign segment speaker")
        .fixedSize()
    }

    // MARK: Speakers

    private func speakerPanel(_ document: MeetingDocumentModel) -> some View {
        List {
            Section("Speakers") {
                ForEach(document.speakers) { speaker in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            TextField(speaker.defaultLabel, text: nameBinding(speaker))
                                .onSubmit { commitName(speaker) }
                            Text(speaker.sourceBadge).font(.caption2).foregroundStyle(.secondary)
                        }
                        HStack {
                            Text("\(speaker.segmentCount) segment(s)").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Menu("Merge into…") {
                                ForEach(document.speakers.filter { $0.key != speaker.key }) { other in
                                    Button("\(other.label) (\(other.sourceBadge))") {
                                        apply(.mergeSpeaker(speaker.key, into: other.key))
                                    }
                                }
                            }
                            .menuStyle(.button)
        .buttonStyle(.borderless)
                            .fixedSize()
                            .disabled(document.speakers.count < 2)
                        }
                        ForEach(speaker.mergedFrom, id: \.self) { merged in
                            HStack {
                                Text("Includes \(document.defaultLabel(for: merged)) (\(MeetingDocumentModel.sourceBadge(merged.source)))")
                                    .font(.caption)
                                Spacer()
                                Button("Unmerge") { apply(.unmergeSpeaker(merged)) }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            Section {
                Text("Speaker labels are estimates from a local model, numbered in order of appearance. Names you enter are never inferred from voices.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Actions

    /// Reloads this meeting (runs on `editQueue`, so never between an edit and its save).
    /// Unsaved drafts that still differ from the reloaded text are kept, not wiped.
    private func reload() async {
        do {
            var loaded = try await model.loadDocument(meetingID)
            if let update = model.liveRollingUpdate { loaded.applyRollingUpdate(update) }
            if let header = model.liveIntelligenceHeader { loaded.applyLiveIntelligence(header) }
            document = loaded
            drafts = loaded.unsavedTextDrafts(drafts)
            nameDrafts = loaded.unsavedNameDrafts(nameDrafts)
            loadFailed = false
        } catch {
            loadFailed = true
        }
    }

    /// Applies the edit to the visible document immediately (optimistic), then saves it through
    /// the serial queue. The saved model replaces the optimistic one only when no later edit is
    /// still queued, so the screen never flickers back to an older state.
    private func apply(_ operation: MeetingEditOperation) {
        document?.apply(operation)
        let queue = editQueue
        queue.enqueue {
            do {
                let saved = try await model.applyEdit(operation, to: meetingID)
                if queue.pending == 1 { document = saved }
            } catch {
                message = "That change could not be saved."
                await reload()
            }
        }
    }

    private func draftBinding(_ row: MeetingRow) -> Binding<String> {
        Binding(
            get: { drafts[row.id] ?? row.text },
            set: { drafts[row.id] = $0 }
        )
    }

    private func commitText(_ id: String) {
        guard let draft = drafts[id] else { return }
        drafts[id] = nil
        guard let row = document?.rows.first(where: { $0.id == id }), row.text != draft else { return }
        apply(.editText(segmentID: id, text: draft))
    }

    private func nameBinding(_ speaker: SpeakerSummary) -> Binding<String> {
        Binding(
            get: { nameDrafts[speaker.key] ?? (speaker.isRenamed ? speaker.label : "") },
            set: { nameDrafts[speaker.key] = $0 }
        )
    }

    private func commitName(_ speaker: SpeakerSummary) {
        guard let draft = nameDrafts[speaker.key] else { return }
        nameDrafts[speaker.key] = nil
        apply(.renameSpeaker(speaker.key, name: draft))
    }

    private func deleteSegment(_ row: MeetingRow) {
        drafts[row.id] = nil
        if player.playingSegmentID == row.id { player.stop() }
        apply(.deleteSegment(segmentID: row.id))
        message = "Segment deleted. Use Restore All to bring it back."
    }

    /// Pointer prompt (meeting id, MCP/CLI access, security line); works live and final.
    private func copyAgentPrompt() {
        guard document != nil else { return }
        Task {
            if await model.copyMeetingAgentPrompt(meetingID) {
                message = "Agent prompt copied. Paste it into your AI assistant; it reads the transcript through BellaVox's local tools."
            }
        }
    }

    private func copyTranscript() {
        guard let document, document.hasAnyTranscript else { return }
        let live = document.isLiveDraft
        Task {
            if await model.copyMeetingTranscript(meetingID) {
                message = live ? "Live draft copied (provisional)." : "Transcript copied."
            }
        }
    }

    private func copyFullTranscriptPrompt() {
        guard let document, document.hasAnyTranscript else { return }
        Task {
            if await model.copyMeetingFullTranscriptPrompt(meetingID) {
                message = "Full transcript prompt copied. Paste it into your AI assistant."
            }
        }
    }

    private func copySection(_ chapter: MeetingChapter) {
        Task {
            if await model.copyMeetingSection(meetingID, chapter: chapter) {
                message = "Copied \u{201C}\(chapter.title)\u{201D}."
            }
        }
    }

    private func export(_ format: TranscriptExportFormat) {
        guard let document else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = Self.fileName(document.header.title) + "." + format.fileExtension
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try TranscriptExporter.export(document, as: format)
            try data.write(to: url, options: .atomic)
            message = "Exported \(format.displayName)."
        } catch {
            message = "Export failed."
        }
    }

    static func fileName(_ title: String) -> String {
        let allowed = title.map { ch -> Character in
            ch.isLetter || ch.isNumber || ch == " " || ch == "-" || ch == "_" ? ch : "-"
        }
        let name = String(allowed).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "Meeting" : name
    }

    private func sourceSummary(_ header: MeetingHeader) -> String {
        let sources = header.sources.map(MeetingDocumentModel.sourceBadge).joined(separator: " + ")
        let tracks = sources.isEmpty ? "No tracks" : "Tracks: \(sources)"
        if header.sources == [.microphone] { return tracks + " (system audio not recorded)" }
        return tracks
    }

    private func stageText(_ progress: FinalizeProgress?) -> String {
        guard let progress else { return "Starting…" }
        let source = progress.source.map { " \(MeetingDocumentModel.sourceBadge($0))" } ?? ""
        switch progress.stage {
        case .reading: return "Reading\(source)…"
        case .diarizing: return "Finding speakers\(source)…"
        case .transcribing: return "Transcribing\(source)…"
        case .aligning: return "Aligning\(source)…"
        case .publishing: return "Saving…"
        case .done: return "Done"
        }
    }
}

private struct Banner: View {
    let symbol: String
    let text: String

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
        }
        .font(.callout)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.yellow.opacity(0.15)))
    }
}
