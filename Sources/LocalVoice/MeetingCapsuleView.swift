import AppKit
import LVCore
import LVMeetings
import Observation
import SwiftUI

/// What the floating meeting capsule shows.
@MainActor
@Observable
final class MeetingCapsuleState {
    enum Mode: Equatable {
        case hidden
        /// A call app started using the microphone: offer to record it. `event` describes the
        /// matched calendar event, when there is one.
        case offer(app: String, event: String?)
        /// A calendar meeting with a call link starts soon (Calendar already granted). Nothing
        /// records until the user clicks Join & Record or Record.
        case reminder(MeetingCalendarContext)
        /// A meeting is recording (or stopping).
        case recording
        /// The meeting just ended; quick open/copy actions until dismissed. `callEnded` is true
        /// only when a confirmed call exit (Meet bridge) stopped it; `warning` reports source loss.
        case finished(MeetingID, title: String, duration: TimeInterval, callEnded: Bool, warning: String?)
    }

    var mode: Mode = .hidden
    var expanded = false
    /// Short confirmation after a copy ("Copied transcript").
    var flash: String?
}

/// Floating, non-activating meeting pill (`OverlayPanel`): recording dot, live `MM:SS` and level
/// bars; hover or click expands it to Mute Mic / Stop / Open in BellaVox plus the live copy
/// actions. Also hosts the "Call detected" offer, the calendar reminder and the finished card
/// (Open / Copy Agent Prompt / Copy Transcript). Hidden from screen sharing while the overlay
/// privacy setting is on.
@MainActor
final class MeetingCapsuleController {
    let state = MeetingCapsuleState()
    private let model: AppModel
    private var panel: OverlayPanel?
    private var anchor: NSPoint?
    private var dismissTask: Task<Void, Never>?

    init(model: AppModel) {
        self.model = model
    }

    #if DEBUG
    var panelForQA: NSWindow? { panel }
    #endif

    func showRecording() {
        dismissTask?.cancel()
        if state.mode != .recording { state.expanded = false }
        state.mode = .recording
        present()
    }

    func showOffer(app: String, event: String? = nil) {
        dismissTask?.cancel()
        state.mode = .offer(app: app, event: event)
        state.expanded = true
        present()
        // An unanswered offer goes away on its own.
        scheduleDismiss(after: .seconds(45))
    }

    /// Calendar reminder; goes away on its own after 90 s (never under the pointer).
    func showReminder(_ context: MeetingCalendarContext) {
        dismissTask?.cancel()
        state.mode = .reminder(context)
        state.expanded = true
        present()
        scheduleDismiss(after: .seconds(90))
    }

    func showFinished(_ id: MeetingID, title: String, duration: TimeInterval, callEnded: Bool, warning: String? = nil) {
        state.mode = .finished(id, title: title, duration: duration, callEnded: callEnded, warning: warning)
        state.expanded = true
        present()
        scheduleDismiss(after: .seconds(90))
    }

    /// Hides an offer (e.g. the call ended before the user answered). Other modes are kept.
    func withdrawOffer() {
        if case .offer = state.mode { hide() }
    }

    func hide() {
        dismissTask?.cancel()
        state.mode = .hidden
        state.expanded = false
        state.flash = nil
        panel?.orderOut(nil)
    }

    func applyPrivacy(_ hidden: Bool) {
        panel?.hiddenFromCapture = hidden
    }

    func flash(_ text: String) {
        state.flash = text
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            if self?.state.flash == text { self?.state.flash = nil }
        }
    }

    private func scheduleDismiss(after delay: Duration) {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            // Never dismiss under the pointer or while recording.
            if self.state.expanded, self.panel?.frame.contains(NSEvent.mouseLocation) == true { return }
            if self.state.mode != .recording { self.hide() }
        }
    }

    private func present() {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.hiddenFromCapture = model.settings.hideOverlaysFromScreenSharing
        if anchor == nil {
            // First show: top centre of the active screen, before SwiftUI reports its size.
            resize(to: panel.frame.size)
        }
        panel.orderFrontRegardless()
    }

    /// Records where the user dropped the capsule so later hover resizes and timer/level
    /// updates grow it from there instead of snapping it back.
    fileprivate func capsuleDragEnded() {
        guard let panel else { return }
        anchor = NSPoint(x: panel.frame.midX, y: panel.frame.maxY)
    }

    private func makePanel() -> OverlayPanel {
        let panel = OverlayPanel(size: NSSize(width: 220, height: 40), acceptsKey: false)
        // The SwiftUI hosting view swallows background mouse-downs, so window-background
        // dragging never fires; the recording header has its own native drag region instead.
        panel.isMovableByWindowBackground = false
        let view = MeetingCapsuleView(model: model, state: state, controller: self) { [weak self] size in
            self?.resize(to: size)
        }
        panel.contentView = NSHostingView(rootView: view)
        return panel
    }

    /// Keeps the capsule's top edge and horizontal centre fixed while it grows or shrinks.
    private func resize(to size: CGSize) {
        guard let panel, size.width > 0, size.height > 0 else { return }
        if let anchor {
            // Follow the user if they dragged the capsule.
            let current = NSPoint(x: panel.frame.midX, y: panel.frame.maxY)
            if abs(current.x - anchor.x) > 1 || abs(current.y - anchor.y) > 1 { self.anchor = current }
        }
        if anchor == nil, let screen = NSScreen.main ?? NSScreen.screens.first {
            anchor = NSPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY - 10)
        }
        guard let anchor else { return }
        let frame = NSRect(x: anchor.x - size.width / 2, y: anchor.y - size.height, width: size.width, height: size.height)
        panel.setFrame(frame, display: true)
        self.anchor = NSPoint(x: frame.midX, y: frame.maxY)
    }
}

struct MeetingCapsuleView: View {
    let model: AppModel
    let state: MeetingCapsuleState
    let controller: MeetingCapsuleController
    let sizeChanged: (CGSize) -> Void

    var body: some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: state.expanded ? 14 : 20))
            .overlay(RoundedRectangle(cornerRadius: state.expanded ? 14 : 20).strokeBorder(Color.primary.opacity(0.08)))
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { sizeChanged($0) }
            .onHover { hovering in
                if state.mode == .recording { withAnimation(.snappy) { state.expanded = hovering } }
            }
            .animation(.snappy, value: state.expanded)
            .controlSize(.small)
    }

    @ViewBuilder private var content: some View {
        switch state.mode {
        case .hidden:
            EmptyView()
        case .recording:
            recording
        case .offer(let app, let event):
            offer(app, event: event)
        case .reminder(let context):
            reminder(context)
        case .finished(let id, let title, let duration, let callEnded, let warning):
            finished(id, title: title, duration: duration, callEnded: callEnded, warning: warning)
        }
    }

    // MARK: Recording

    private var meetingID: MeetingID? {
        switch model.meetingState {
        case .recording(let id, _, _), .stopping(let id): return id
        case .idle: return nil
        }
    }

    private var recording: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                RecordingDot(active: model.isMeetingRecording && !model.meetingMicMuted)
                Text(model.isMeetingStopping ? "Stopping…" : ElapsedFormat.string(model.meetingElapsed))
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                if model.meetingMicMuted {
                    Image(systemName: "mic.slash.fill").foregroundStyle(.orange)
                        .accessibilityLabel("Microphone muted")
                }
                CapsuleLevelBars(level: model.meetingLevels.map(\.peak).max() ?? 0)
                    .frame(width: 34, height: 14)
                SourceHealthIndicator(source: .microphone, health: model.sourceHealth(.microphone))
                SourceHealthIndicator(source: .systemAudio, health: model.sourceHealth(.systemAudio))
                if model.captureHealthWarning != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Recording warning")
                }
            }
            .contentShape(Rectangle())
            // Native drag region over the whole header: drag moves the panel, a plain click
            // still toggles the controls. The buttons below sit outside it.
            .overlay {
                PanelDragRegion(
                    onClick: { withAnimation(.snappy) { state.expanded.toggle() } },
                    onDragEnded: { controller.capsuleDragEnded() }
                )
            }
            .help("Drag to move")
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Meeting recording, \(ElapsedFormat.string(model.meetingElapsed))")

            if let warning = model.captureHealthWarning {
                // Always visible (not only when expanded): the other side may be going unrecorded.
                Label(warning, systemImage: "speaker.slash.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.15)))
            }
            if let banner = model.callExitStatus.banner, banner.isReminder {
                // Ambiguous end-of-call evidence: always visible and labelled as unconfirmed.
                // Recording continues until the user stops it.
                Label(banner.text, systemImage: "questionmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(width: 320, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if state.expanded {
                if let banner = model.callExitStatus.banner, !banner.isReminder {
                    Text(banner.text).font(.caption).foregroundStyle(.secondary)
                        .frame(width: 320, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.callEndedWhileRecording {
                    Text("Unconfirmed: the call app stopped using the microphone. That also happens on mute or device changes, so BellaVox keeps recording. Stop if the meeting is over.")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(width: 320, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.settings.liveRollingTranscription {
                    liveTranscriptStatus
                }
                HStack(spacing: 6) {
                    Button {
                        Task { await model.toggleMeetingMute() }
                    } label: {
                        Label(model.meetingMicMuted ? "Unmute Mic" : "Mute Mic", systemImage: model.meetingMicMuted ? "mic.fill" : "mic.slash")
                    }
                    Button(role: .destructive) {
                        Task { await model.stopMeeting(finalizeAfter: true) }
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .disabled(model.isMeetingStopping)
                    Button("Open in BellaVox") { model.openMeetings(selecting: meetingID) }
                }
                // The pointer prompt works from the first second; the transcript once the live
                // draft has settled speech.
                HStack(spacing: 6) {
                    Button {
                        guard let id = meetingID else { return }
                        Task {
                            if await model.copyMeetingAgentPrompt(id) { controller.flash("Copied agent prompt") }
                        }
                    } label: {
                        Label("Copy Agent Prompt", systemImage: "sparkles")
                    }
                    .help("Copy a short prompt that points your AI assistant at this meeting through BellaVox's local MCP server or lvtool. The transcript itself is not copied.")
                    Button {
                        guard let id = meetingID else { return }
                        Task {
                            if await model.copyMeetingTranscript(id) {
                                controller.flash("Copied transcript so far")
                            } else {
                                controller.flash("No transcript yet")
                            }
                        }
                    } label: {
                        Label("Copy Transcript", systemImage: "doc.on.doc")
                    }
                }
                if let flash = state.flash {
                    Text(flash).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// "Live transcript · 01:12" (settled coverage), or the content-free paused/catching-up
    /// status in amber.
    @ViewBuilder private var liveTranscriptStatus: some View {
        if let error = model.liveRollingError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .frame(width: 320, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        } else if model.rollingTranscriber != nil {
            Label(
                model.liveRollingCoveredSeconds > 0
                    ? "Live transcript · \(ElapsedFormat.string(model.liveRollingCoveredSeconds))"
                    : "Live transcript · listening…",
                systemImage: "text.bubble"
            )
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    // MARK: Reminder

    private func reminder(_ context: MeetingCalendarContext) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "calendar").foregroundStyle(.red).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(context.title.isEmpty ? "Calendar meeting" : context.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .frame(maxWidth: 320, alignment: .leading)
                    TimelineView(.periodic(from: .now, by: 15)) { timeline in
                        Text(Self.relativeStart(context.start, now: timeline.date))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
                .overlay { PanelDragRegion(onDragEnded: { controller.capsuleDragEnded() }) }
                Spacer(minLength: 8)
                Button { model.dismissCalendarReminder() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
            }
            HStack(spacing: 6) {
                if context.joinURL != nil {
                    Button {
                        Task { await model.startMeetingFromReminder(joinFirst: true) }
                    } label: {
                        Label("Join & Record", systemImage: "video")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(model.meetingLifecycleBusy)
                }
                Button {
                    Task { await model.startMeetingFromReminder(joinFirst: false) }
                } label: {
                    Label("Record", systemImage: "record.circle")
                }
                .disabled(model.meetingLifecycleBusy)
                Button("Dismiss") { model.dismissCalendarReminder() }
            }
        }
    }

    /// "Starts in 2 min", "Starting now", "Started 1 min ago".
    static func relativeStart(_ start: Date, now: Date) -> String {
        let delta = start.timeIntervalSince(now)
        if delta > 30 {
            let minutes = max(1, Int((delta / 60).rounded(.up)))
            return "Starts in \(minutes) min"
        }
        if delta >= -30 { return "Starting now" }
        let minutes = max(1, Int((-delta / 60).rounded()))
        return "Started \(minutes) min ago"
    }

    // MARK: Offer

    private func offer(_ app: String, event: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(nsImage: Brand.mark).foregroundStyle(.green).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Call detected").font(.system(size: 13, weight: .semibold))
                    Text("\(app) is using the microphone").font(.caption).foregroundStyle(.secondary)
                    if let event {
                        Label(event, systemImage: "calendar")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            .frame(maxWidth: 320, alignment: .leading)
                    }
                }
            }
            .contentShape(Rectangle())
            .overlay { PanelDragRegion(onDragEnded: { controller.capsuleDragEnded() }) }
            HStack(spacing: 6) {
                Button {
                    Task { await model.startMeetingFromOffer() }
                } label: {
                    Label("Start Recording", systemImage: "record.circle")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(model.meetingLifecycleBusy)
                Button("Dismiss") { model.dismissCallOffer() }
            }
        }
    }

    // MARK: Finished

    private func finished(_ id: MeetingID, title: String, duration: TimeInterval, callEnded: Bool, warning: String?) -> some View {
        let finalize = model.finalizeStates[id]
        let transcriptReady = finalize == nil && model.readyTranscripts.contains(id)
        // A live draft can be copied while finalize runs; the final one replaces it after.
        let canCopyTranscript = transcriptReady || model.draftTranscripts.contains(id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 1) {
                    Text(callEnded ? "Call ended" : "Meeting saved").font(.system(size: 13, weight: .semibold))
                    Text("\(title) · \(ElapsedFormat.string(duration))")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .frame(maxWidth: 320, alignment: .leading)
                }
                .contentShape(Rectangle())
                .overlay { PanelDragRegion(onDragEnded: { controller.capsuleDragEnded() }) }
                Spacer(minLength: 8)
                Button { controller.hide() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
            }
            if let stopNote = model.callExitStopDescription(id) {
                Text(stopNote).font(.caption).foregroundStyle(.secondary)
                    .frame(width: 320, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    // A definite width: under the capsule's `.fixedSize()` a max-only width is
                    // measured as one line but drawn wrapped, clipping the buttons below.
                    .frame(width: 320, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let finalize, finalize.running {
                HStack(spacing: 6) {
                    ProgressView(value: finalize.progress?.fraction ?? 0).frame(width: 120)
                    Text("Transcribing…").font(.caption).foregroundStyle(.secondary)
                }
            } else if let error = finalize?.errorMessage {
                Text(error).font(.caption).foregroundStyle(.secondary)
                    .frame(width: 320, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Button("Open in BellaVox") {
                    model.openMeetings(selecting: id)
                    controller.hide()
                }
                // The pointer prompt is valid right away, even while finalizing.
                Button("Copy Agent Prompt") {
                    Task {
                        if await model.copyMeetingAgentPrompt(id) { controller.flash("Copied agent prompt") }
                    }
                }
                .help("Copy a short prompt that points your AI assistant at this meeting through BellaVox's local MCP server or lvtool. The transcript itself is not copied.")
                if canCopyTranscript {
                    Button("Copy Transcript") {
                        Task {
                            if await model.copyMeetingTranscript(id) {
                                controller.flash(transcriptReady ? "Copied transcript" : "Copied live draft")
                            }
                        }
                    }
                }
            }
            if let flash = state.flash {
                Text(flash).font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: finalize?.running) { await model.refreshTranscriptReadiness(id) }
    }
}

/// Mic / System indicator: green when audio flows, orange when digitally silent, red slash
/// when the source failed, grey slash when muted. Hidden for a source not in this meeting.
private struct SourceHealthIndicator: View {
    let source: CaptureSourceID
    let health: SourceHealth?

    var body: some View {
        if let health {
            Image(systemName: symbol(health))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color(health))
                .help(helpText(health))
                .accessibilityLabel(helpText(health))
        }
    }

    private var name: String { source == .microphone ? "Microphone" : "System audio" }

    private func symbol(_ health: SourceHealth) -> String {
        switch (source, health) {
        case (.microphone, .failed), (.microphone, .muted): return "mic.slash.fill"
        case (.microphone, _): return "mic.fill"
        case (.systemAudio, .failed), (.systemAudio, .muted): return "speaker.slash.fill"
        case (.systemAudio, _): return "speaker.wave.2.fill"
        }
    }

    private func color(_ health: SourceHealth) -> Color {
        switch health {
        case .ok: return .green
        case .silent: return .orange
        case .failed: return .red
        case .muted: return .secondary
        }
    }

    private func helpText(_ health: SourceHealth) -> String {
        switch health {
        case .ok: return "\(name): recording"
        case .silent: return "\(name): no sound for a while"
        case .failed: return "\(name): stopped"
        case .muted: return "\(name): muted"
        }
    }
}

private struct RecordingDot: View {
    let active: Bool
    @ViewState private var pulse = false

    var body: some View {
        Circle()
            .fill(active ? Color.red : Color.secondary)
            .frame(width: 9, height: 9)
            .opacity(active && pulse ? 0.35 : 1)
            .animation(active ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : .default, value: pulse)
            .onAppear { pulse = true }
    }
}

/// Five bars driven by the loudest meeting source.
struct CapsuleLevelBars: View {
    let level: Float
    private static let profile: [CGFloat] = [0.45, 0.75, 1, 0.75, 0.45]

    var body: some View {
        GeometryReader { proxy in
            HStack(alignment: .center, spacing: 2) {
                ForEach(Self.profile.indices, id: \.self) { index in
                    let scaled = CGFloat(min(max(level * 3, 0.06), 1)) * Self.profile[index]
                    Capsule()
                        .fill(Color.red.opacity(0.8))
                        .frame(height: max(2, proxy.size.height * scaled))
                }
            }
            .frame(maxHeight: .infinity)
            .animation(.linear(duration: 0.15), value: level)
        }
        .accessibilityHidden(true)
    }
}
