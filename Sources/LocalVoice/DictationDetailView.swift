import AppKit
import LVCore
import LVStorage
import LVDictation
import LVText
import SwiftUI

// Hex src/rune_ui/history.rs and list_detail.rs.
struct DictationDetailView: View {
    let entry: DictationEntry
    let model: AppModel
    let copy: () -> Void
    let delete: () -> Void
    @ViewState private var compare = false
    @ViewState private var recordingURL: URL?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Dictation").font(.headline)
                Spacer()
                if entry.rawText != entry.finalText {
                    Button(compare ? "Hide Changes" : "Show Changes") { compare.toggle() }
                        .controlSize(.small)
                }
                Button(action: copy) { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Copy dictation")
                    .help("Copy dictation")
                Button(action: delete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Delete dictation")
                    .help("Delete dictation")
            }
            .padding(14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Group {
                        if compare {
                            DiffText(runs: WordDiff.diff(entry.rawText, entry.finalText))
                        } else {
                            Text(entry.finalText)
                        }
                    }
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                    metadata
                    if model.settings.retainDictationAudio, let recordingURL {
                        SavedDictationRecording(url: recordingURL, model: model)
                    }
                }
                .padding(14)
            }
        }
        .task(id: entry.id) { recordingURL = await model.services.historyStore.recordingURL(for: entry.id) }
        .background(.background, in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.separator.opacity(0.6)).allowsHitTesting(false) }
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
            row("Words", "\(DictationEntryFormat.words(entry))")
            if let wpm = DictationEntryFormat.wpm(entry) { row("Speed", "\(wpm) wpm") }
            row("Outcome", DictationEntryFormat.outcomeText(entry.outcome))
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

private struct SavedDictationRecording: View {
    let url: URL
    let model: AppModel
    @ViewState private var player: NSSound?
    @ViewState private var playing = false
    @ViewState private var transcribing = false
    @ViewState private var transcript: String?
    @ViewState private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Saved recording").font(.subheadline.weight(.semibold))
                Spacer()
                if model.settings.desktopLabs[.copyAudio] {
                    Button("Copy audio") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.writeObjects([url as NSURL])
                    }
                }
                Button(playing ? "Stop" : "Play") {
                    if playing { player?.stop() }
                    else {
                        player = NSSound(contentsOf: url, byReference: true)
                        if player?.play() != true { error = "Could not play: The recording is gone." }
                    }
                    playing = player?.isPlaying == true
                }
            }
            Button(transcribing ? "Transcribing with Parakeet…" : "Transcribe again") {
                transcribing = true
                error = nil
            }
            .disabled(transcribing || model.asrStatus != .ready)
            if let transcript {
                Text("Transcribed again with Parakeet").font(.subheadline.weight(.semibold))
                Text(transcript.isEmpty ? "No speech was found." : transcript).textSelection(.enabled)
                if !transcript.isEmpty {
                    Button("Copy") { Task { await model.copy(text: transcript) } }
                }
            }
            if let error { Text(error).foregroundStyle(.secondary) }
        }
        .controlSize(.small)
        .task(id: playing) {
            while playing && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                if player?.isPlaying != true { playing = false }
            }
        }
        .onDisappear { player?.stop() }
        .task(id: transcribing) {
            guard transcribing else { return }
            let scheduler = model.services.scheduler
            let job = JobID()
            do {
                transcript = try await withTaskCancellationHandler {
                    let span = try await Task.detached {
                        let samples = try CAFFormat.decode(AtomicFile.read(url))
                        return AudioSpan(samples: samples, start: HostTime(nanos: 0))
                    }.value
                    try Task.checkCancellation()
                    let result = try await scheduler.transcribe(span, job: job, priority: .dictation, options: ASROptions())
                    return result.text
                } onCancel: {
                    Task { await scheduler.cancel(job) }
                }
            } catch is CancellationError {
                // A different entry was opened.
            } catch {
                self.error = "Could not transcribe again."
            }
            transcribing = false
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
/// Per-entry display values. Aggregates come from `LVStorage.HistoryStats`, which uses the same
/// word count, so row counts always add up to the totals.
enum DictationEntryFormat {
    static func words(_ entry: DictationEntry) -> Int { HistoryStats.wordCount(entry.finalText) }

    static func wpm(_ entry: DictationEntry) -> Int? {
        guard entry.durationSeconds >= 1 else { return nil }
        return Int((Double(words(entry)) / (entry.durationSeconds / 60)).rounded())
    }

    static func outcomeText(_ outcome: String) -> String {
        if outcome == DictationOutcomeCode.pasted { return "Pasted" }
        if outcome == DictationOutcomeCode.copied { return "Copied to clipboard" }
        if outcome == DictationOutcomeCode.superseded { return "Kept (superseded)" }
        if outcome.hasPrefix("held.") {
            let reason = DeliveryHoldReason(rawValue: String(outcome.dropFirst(5)))
            return "Held (\(reason.map(HUDText.holdReason) ?? "not pasted"))"
        }
        return outcome
    }
}

