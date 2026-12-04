import AppKit
import LVCore
import LVMeetings
import LVOverlay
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
    /// Sole owner of the panel frame (the hosting view doesn't size the window).
    private var placement = CapsulePlacement()
    private var dismissTask: Task<Void, Never>?
    /// Latest content size reported by SwiftUI.
    private var contentSize: CGSize = .zero
    private var pendingShrink: Task<Void, Never>?
    private var hoverCollapse: Task<Void, Never>?
    private var dragEndedAt: Double?
    #if DEBUG
    /// QA hook: the harness can't move the real cursor (no event-posting permission).
    var pointerLocationForQA: (() -> NSPoint)?
    var mouseButtonsForQA: (() -> Int)?
    #endif

    init(model: AppModel) {
        self.model = model
    }

    #if DEBUG
    var panelForQA: NSWindow? { panel }
    #endif

    func showRecording() {
        dismissTask?.cancel()
        // Called on every recording-state update (levels, issues): only the first call changes
        // anything, so an active capsule is never collapsed, reordered or moved by it.
        guard state.mode != .recording || panel?.isVisible != true else { return }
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
        hoverCollapse?.cancel()
        pendingShrink?.cancel()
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
        if placement.anchor == nil {
            // First show: top centre of the active screen, before SwiftUI reports its size.
            apply(size: contentSize.width > 0 ? contentSize : panel.frame.size, immediately: true)
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    // MARK: Drag

    fileprivate func capsuleDragBegan() {
        placement.beginDrag()
        hoverCollapse?.cancel()
        pendingShrink?.cancel()
    }

    /// Commits where the user dropped the capsule (clamped onto a visible screen), so later
    /// hover resizes and timer/level updates grow it from there instead of snapping it back.
    fileprivate func capsuleDragEnded() {
        guard let panel else { return }
        let frame = placement.endDrag(frame: panel.frame, screens: Self.visibleScreens())
        if frame != panel.frame { panel.setFrame(frame, display: true) }
        dragEndedAt = ProcessInfo.processInfo.systemUptime
        // The latest content size may have been deferred or changed during the drag.
        apply(size: contentSize, immediately: false)
        // Re-evaluate hover once the pointer has settled.
        if state.mode == .recording, state.expanded { scheduleHoverCollapse() }
    }

    // MARK: Hover

    /// SwiftUI hover events are triggers only. Expanding is immediate; collapsing waits and then
    /// checks the pointer against the panel's real frame, so a resize that moves the hover
    /// target under a stationary pointer (or a spurious exit) can't make it oscillate.
    func hoverChanged(_ hovering: Bool) {
        guard state.mode == .recording, !placement.dragging else { return }
        if hovering {
            hoverCollapse?.cancel()
            hoverCollapse = nil
            if !state.expanded { withAnimation(.snappy) { state.expanded = true } }
        } else if state.expanded {
            scheduleHoverCollapse()
        }
    }

    private func scheduleHoverCollapse() {
        hoverCollapse?.cancel()
        hoverCollapse = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(CapsuleHoverPolicy.collapseDelay))
                guard !Task.isCancelled, let self else { return }
                guard self.state.mode == .recording, self.state.expanded, let panel = self.panel else { return }
                let since = self.dragEndedAt.map { ProcessInfo.processInfo.systemUptime - $0 }
                if CapsuleHoverPolicy.shouldCollapse(
                    pointerInPanel: panel.frame.contains(self.pointerLocation()),
                    dragging: self.placement.dragging,
                    mouseButtonsDown: self.mouseButtons() != 0,
                    secondsSinceDragEnded: since
                ) {
                    withAnimation(.snappy) { self.state.expanded = false }
                    self.hoverCollapse = nil
                    return
                }
                // Still inside (or busy): keep watching until the pointer really leaves.
            }
        }
    }

    private func pointerLocation() -> NSPoint {
        #if DEBUG
        if let qa = pointerLocationForQA { return qa() }
        #endif
        return NSEvent.mouseLocation
    }

    private func mouseButtons() -> Int {
        #if DEBUG
        if let qa = mouseButtonsForQA { return qa() }
        #endif
        return NSEvent.pressedMouseButtons
    }

    private func makePanel() -> OverlayPanel {
        let panel = OverlayPanel(size: NSSize(width: 220, height: 40), acceptsKey: false)
        // The SwiftUI hosting view swallows background mouse-downs, so window-background
        // dragging never fires; the recording header has its own native drag region instead.
        panel.isMovableByWindowBackground = false
        let view = MeetingCapsuleView(model: model, state: state, controller: self) { [weak self] size in
            self?.contentSizeChanged(size)
        }
        let hosting = NSHostingView(rootView: view)
        // The controller is the only writer of the panel frame. As the window's content view,
        // NSHostingView is a second writer: it pins the content min/max size to its intrinsic
        // size and animates the window size itself on layout (`updateAnimatedWindowSize`),
        // growing from the bottom-left origin while the controller places the frame from the
        // anchor — the source of the jumping. Hosted inside a plain container it only fills
        // the bounds it is given.
        //
        // The hosting view also never changes size: if its bounds grow while the expand
        // animation runs, it animates its root from the centre of the new bounds (the header
        // visibly slid down and sideways on every hover). It sits at a fixed size pinned to the
        // container's top-leading corner, and the panel — the clip — grows and shrinks around it.
        hosting.sizingOptions = []
        let container = NSView(frame: NSRect(origin: .zero, size: panel.frame.size))
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        let canvas = Self.hostingCanvas
        hosting.frame = NSRect(x: 0, y: container.bounds.height - canvas.height, width: canvas.width, height: canvas.height)
        hosting.autoresizingMask = [.minYMargin, .maxXMargin] // keep the top-leading corner pinned
        container.addSubview(hosting)
        panel.contentView = container
        return panel
    }

    /// Fixed SwiftUI canvas, larger than any capsule mode (cards are at most ~360 pt wide).
    private static let hostingCanvas = CGSize(width: 1200, height: 900)

    private func contentSizeChanged(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        contentSize = size
        // Next main-queue turn: never resize the window from inside SwiftUI's update pass.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.contentSize == size else { return }
            self.apply(size: size, immediately: false)
        }
    }

    /// Places the panel for `size` at the committed top-leading anchor. Grows apply at once
    /// (content is pinned top-leading, so nothing moves); shrinks wait for the collapse
    /// animation so the content isn't clipped. Unchanged frames are not re-applied, so timer
    /// and meter updates never touch the window.
    private func apply(size: CGSize, immediately: Bool) {
        guard let panel, size.width > 0, size.height > 0 else { return }
        let plan = immediately ? (now: size, later: nil) : CapsuleHoverPolicy.resizePlan(current: panel.frame.size, target: size, dragging: placement.dragging)
        pendingShrink?.cancel()
        pendingShrink = nil
        setFrame(for: plan.now)
        if let later = plan.later {
            pendingShrink = Task { [weak self] in
                try? await Task.sleep(for: .seconds(CapsuleHoverPolicy.shrinkDelay))
                guard !Task.isCancelled, let self else { return }
                self.pendingShrink = nil
                self.setFrame(for: later)
            }
        }
    }

    private func setFrame(for size: CGSize) {
        guard let panel else { return }
        let preferred = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
        guard let frame = placement.frame(for: size, current: panel.frame, screens: Self.visibleScreens(), preferred: preferred) else { return }
        if frame != panel.frame { panel.setFrame(frame, display: true) }
    }

    private static func visibleScreens() -> [CGRect] {
        NSScreen.screens.map(\.visibleFrame)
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
            .onHover { controller.hoverChanged($0) }
            .animation(.snappy, value: state.expanded)
            .controlSize(.small)
            // Pinned to the panel's top-leading corner (the anchor): while the panel grows
            // ahead of the expand animation, or stays large until a collapse finishes, the
            // header stays exactly where it was instead of being centred in the window.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
                    onDragBegan: { controller.capsuleDragBegan() },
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
                .overlay { PanelDragRegion(onDragBegan: { controller.capsuleDragBegan() }, onDragEnded: { controller.capsuleDragEnded() }) }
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
            .overlay { PanelDragRegion(onDragBegan: { controller.capsuleDragBegan() }, onDragEnded: { controller.capsuleDragEnded() }) }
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
                .overlay { PanelDragRegion(onDragBegan: { controller.capsuleDragBegan() }, onDragEnded: { controller.capsuleDragEnded() }) }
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
