import AppKit
import LVCore
import LVMeetings
import SwiftUI

struct MeetingsView: View {
    let model: AppModel
    @ViewState private var headers: [MeetingHeader] = []
    @ViewState private var selection: MeetingID?

    var body: some View {
        NavigationSplitView {
            List(headers, id: \.id, selection: $selection) { header in
                VStack(alignment: .leading, spacing: 2) {
                    Text(header.title).lineLimit(1)
                    HStack(spacing: 6) {
                        Text(header.createdAt.formatted(date: .abbreviated, time: .shortened))
                        if header.endedAt == nil { Text("· recording or interrupted") }
                        if model.finalizeStates[header.id]?.running == true { Text("· finalizing") }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
            .overlay {
                if headers.isEmpty {
                    Text("No meetings yet. Start one from the menu bar, or import a recording.")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding()
                }
            }
            .safeAreaInset(edge: .bottom) { importBar }
        } detail: {
            if let selection {
                MeetingEditorView(model: model, meetingID: selection)
                    .id(selection)
            } else {
                Text("Select a meeting").foregroundStyle(.secondary)
            }
        }
        .task(id: model.meetingsRevision) {
            headers = await model.listMeetings()
            if let requested = model.meetingsSelectionRequest, headers.contains(where: { $0.id == requested }) {
                selection = requested
                model.meetingsSelectionRequest = nil
            }
            if selection == nil { selection = headers.first?.id }
        }
        .onChange(of: model.meetingsSelectionRequest) { _, requested in
            guard let requested, headers.contains(where: { $0.id == requested }) else { return }
            selection = requested
            model.meetingsSelectionRequest = nil
        }
    }

    /// "Import Audio/Video…": decodes a local file into a new meeting, then finalizes it.
    private var importBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider()
            HStack(spacing: 8) {
                Button {
                    model.importMeetingAudio()
                } label: {
                    Label("Import Audio/Video…", systemImage: "square.and.arrow.down")
                }
                .help("Transcribe a recording (WAV, AIFF, CAF, FLAC, MP3, AAC, M4A, MP4, MOV) on this Mac. The file is copied as a meeting track; nothing is uploaded.")
                if model.importingMeetingFiles > 0 {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.horizontal, 10)
            if let message = model.lastMeetingMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
            }
        }
        .padding(.bottom, 8)
        .background(.bar)
    }
}

struct MeetingEditorView: View {
    let model: AppModel
    let meetingID: MeetingID

    @ViewState private var document: MeetingDocumentModel?
    @ViewState private var loadFailed = false
    @ViewState private var drafts: [String: String] = [:]
    @ViewState private var nameDrafts: [SpeakerKey: String] = [:]
    @ViewState private var player = SegmentPlayer()
    @ViewState private var message: String?
    @FocusState private var focusedRow: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            toolbar
                .padding(12)
            Divider()
            banners
            if let header = document?.header {
                intelligence(header)
            }
            if let document {
                if document.hasTranscript {
                    HSplitView {
                        transcript(document)
                            .frame(minWidth: 420)
                        speakerPanel(document)
                            .frame(minWidth: 220, idealWidth: 260, maxWidth: 320)
                    }
                } else {
                    emptyState
                }
            } else if loadFailed {
                Text("This meeting could not be opened.").foregroundStyle(.secondary).padding()
            } else {
                ProgressView().padding()
            }
            Spacer(minLength: 0)
        }
        .task(id: model.meetingsRevision) { await reload() }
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

    private var toolbar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(document?.header.title ?? "Meeting").font(.title3.weight(.semibold))
                if let header = document?.header {
                    Text(sourceSummary(header)).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let state = finalizeState, state.running {
                ProgressView(value: state.progress?.fraction ?? 0)
                    .frame(width: 140)
                Text(stageText(state.progress)).font(.caption).foregroundStyle(.secondary)
                Button("Cancel") { model.cancelFinalize(meetingID) }
            } else {
                Button(document?.hasTranscript == true ? "Reprocess" : "Finalize") {
                    model.finalize(meetingID)
                }
                .disabled(model.asrStatus != .ready || isCurrentlyRecording || document == nil)
                .help("Transcribe each track and label speakers on this Mac. The recording is never modified.")
            }
            Button {
                copyAgentPrompt()
            } label: {
                Label("Copy Agent Prompt", systemImage: "sparkles")
            }
            .help("Copy the transcript wrapped in a summarize / decisions / action-items prompt for an AI assistant. Nothing is sent anywhere.")
            .disabled(document?.hasTranscript != true)
            Menu("Export") {
                Button("Copy Transcript") { copyTranscript() }
                Divider()
                ForEach(TranscriptExportFormat.allCases) { format in
                    Button(format.displayName) { export(format) }
                }
            }
            .fixedSize()
            .disabled(document?.hasTranscript != true)
        }
    }

    // MARK: Banners

    @ViewBuilder private var banners: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.diarizerStatus != .ready {
                Banner(symbol: "person.2.slash", text: "Speaker labels unavailable: diarizer not provisioned. Transcripts are produced without speaker labels; import the speaker model in Setup, then finalize again to add them.")
            }
            if let error = finalizeState?.errorMessage {
                Banner(symbol: "exclamationmark.triangle", text: error)
            }
            if let document, !document.saturatedSources.isEmpty {
                let names = document.saturatedSources.map(MeetingDocumentModel.sourceBadge).joined(separator: " and ")
                Banner(symbol: "person.3", text: "The \(names) track used all 4 speaker slots. More people may have spoken than can be separated, so some may share a label.")
            }
            if let document, document.deletedSegmentCount > 0 {
                HStack {
                    Banner(symbol: "trash", text: "\(document.deletedSegmentCount) deleted segment(s) are hidden from the transcript and exports.")
                    Button("Restore All") { apply(.restoreAllSegments) }
                }
            }
            if let document, document.orphanedEditCount > 0 {
                Banner(symbol: "pencil.slash", text: "\(document.orphanedEditCount) earlier edit(s) refer to segments that changed after reprocessing; they are kept but not shown.")
            }
            if let message {
                Banner(symbol: "info.circle", text: message)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// Generated notes and chapters, read from the meeting header (the same fields search and
    /// MCP read).
    @ViewBuilder private func intelligence(_ header: MeetingHeader) -> some View {
        let chapters = (header.chapters ?? []).sorted { $0.startSeconds < $1.startSeconds }
        let summary = header.notes?.summary.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !summary.isEmpty || !chapters.isEmpty || !(header.calendar?.attendees.isEmpty ?? true) {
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
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(TranscriptExporter.clock(chapter.startSeconds))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(chapter.title).font(.callout)
                            if let detail = chapter.summary, !detail.isEmpty {
                                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Not finalized yet").font(.headline)
            Text(isCurrentlyRecording
                 ? "This meeting is still recording."
                 : "Finalize transcribes each track and labels speakers. It runs on this Mac and leaves the recording untouched.")
                .foregroundStyle(.secondary)
        }
        .padding()
    }

    // MARK: Transcript

    private func transcript(_ document: MeetingDocumentModel) -> some View {
        List(document.rows) { row in
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    speakerMenu(row, document: document)
                    Text(row.sourceBadge)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(row.source == .microphone ? Color.blue.opacity(0.15) : Color.purple.opacity(0.15)))
                    Text(TranscriptExporter.clock(row.start))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button {
                        player.toggle(segmentID: row.id, url: document.trackURLs[row.source], start: row.start, end: row.end)
                    } label: {
                        Image(systemName: player.playingSegmentID == row.id ? "stop.fill" : "play.fill")
                    }
                    .buttonStyle(.borderless)
                    .disabled(document.trackURLs[row.source] == nil)
                    .accessibilityLabel(player.playingSegmentID == row.id ? "Stop" : "Play segment")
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
                TextField("Text", text: draftBinding(row), axis: .vertical)
                    .textFieldStyle(.plain)
                    .focused($focusedRow, equals: row.id)
                    .onSubmit { commitText(row.id) }
            }
            .padding(.vertical, 4)
            .contextMenu {
                Button("Copy Text") { Task { await model.copy(text: drafts[row.id] ?? row.text) } }
                Button("Delete Segment", role: .destructive) { deleteSegment(row) }
            }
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
            Text(row.speakerLabel).font(.callout.weight(.semibold))
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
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

    private func reload() async {
        do {
            document = try await model.loadDocument(meetingID)
            drafts = [:]
            nameDrafts = [:]
            loadFailed = false
        } catch {
            loadFailed = true
        }
    }

    private func apply(_ operation: MeetingEditOperation) {
        Task {
            do {
                document = try await model.applyEdit(operation, to: meetingID)
            } catch {
                message = "That change could not be saved."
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

    private func copyAgentPrompt() {
        guard let document, document.hasTranscript else { return }
        Task { await model.copy(text: TranscriptExporter.agentPrompt(document)) }
        message = "Agent prompt copied. Paste it into your AI assistant."
    }

    private func copyTranscript() {
        guard let document, document.hasTranscript else { return }
        Task { await model.copy(text: TranscriptExporter.plainText(document)) }
        message = "Transcript copied."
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
