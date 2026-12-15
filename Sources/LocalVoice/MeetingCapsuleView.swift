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
    enum Mode: Equatable, Sendable {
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
        /// only when the detected call ended while recording; `warning` reports source loss.
        case finished(MeetingID, title: String, duration: TimeInterval, callEnded: Bool, warning: String?)
    }

    var mode: Mode = .hidden
    fileprivate(set) var expanded = false
    var anchor = CapsulePlacement.Anchor.topLeading
    var outline = CapsuleOutline(size: CGSize(width: 148, height: 36), expanded: false).pose
    /// Short confirmation after a copy ("Copied transcript").
    var flash: String?
}

/// Floating, non-activating meeting pill (`OverlayPanel`): recording dot, live `MM:SS` and level
/// bars; hover or click expands it to Mute Mic / Stop / Open in BellaVox plus the live copy
/// actions. Also hosts the "Call detected" offer, the calendar reminder and the finished card
/// (Open / Copy Agent Prompt / Copy Transcript). Requests exclusion from capture when enabled.
@MainActor
final class MeetingCapsuleController {
    let state = MeetingCapsuleState()
    private let model: AppModel
    private let presence = OverlayPresence()
    private let displayLink = OverlayDisplayLink()
    private var panel: OverlayPanel?
    private var dismissTask: Task<Void, Never>?
    private var flashTask: Task<Void, Never>?
    private var measuredMode: MeetingCapsuleState.Mode = .hidden
    private var sizes = (compact: CGSize.zero, expanded: CGSize.zero)
    private var outline = CapsuleOutline(size: CGSize(width: 148, height: 36), expanded: false)
    private var lastFrame: Double?
    private var positionSaved = false
    private var landOnMeasurement = false
    private var dragScreen: NSScreen?
    private var dragging = false
    private var wasOver = false
    private var release = CapsuleThrow()
    private var glide: CapsuleThrow.Glide?
    private var interruptedTarget: CGPoint?

    #if DEBUG
    var pointerLocationForQA: (() -> NSPoint)?
    var levelsForQA: [CaptureSourceID: Float] = [:]
    var panelForQA: NSWindow? { panel }
    var plateForQA: CGRect? {
        panel.map { state.anchor.plate(in: $0.frame, size: state.outline.size) }
    }
    #endif

    init(model: AppModel) {
        self.model = model
        displayLink.onFrame = { [weak self] now in self?.frame(at: now) }
    }

    func showRecording() {
        dismissTask?.cancel()
        guard state.mode != .recording || !presence.shown else { return }
        let wasRecording = state.mode == .recording
        show(.recording, expanded: wasRecording && state.expanded)
    }

    func expandRecording() {
        guard state.mode == .recording, presence.shown else { return }
        state.expanded = true
    }

    func showOffer(app: String, event: String? = nil) {
        show(.offer(app: app, event: event), expanded: true)
        scheduleDismiss(after: OverlayMotion.offerLifetime)
    }

    func showReminder(_ context: MeetingCalendarContext) {
        show(.reminder(context), expanded: true)
        scheduleDismiss(after: OverlayMotion.cardLifetime)
    }

    func showFinished(_ id: MeetingID, title: String, duration: TimeInterval, callEnded: Bool, warning: String? = nil) {
        show(.finished(id, title: title, duration: duration, callEnded: callEnded, warning: warning), expanded: true)
        scheduleDismiss(after: OverlayMotion.cardLifetime)
    }

    func withdrawOffer() {
        if case .offer = state.mode { hide() }
    }

    func hide() {
        dismissTask?.cancel()
        flashTask?.cancel()
        panel?.ignoresMouseEvents = true
        let reduced = OverlayPanel.reduceMotion
        presence.update(false, motion: reduced ? OverlayMotion.capsuleReduced : OverlayMotion.capsuleOut, reduced: reduced) { [weak self] in
            guard let self else { return }
            self.panel?.orderOut(nil)
            self.displayLink.stop()
            self.lastFrame = nil
            self.state.mode = .hidden
            self.state.expanded = false
            self.state.flash = nil
            self.presence.reset()
        }
    }

    func applyPrivacy(_ hidden: Bool) {
        guard let panel else { return }
        self.panel = updateOverlaySharing(panel, hidden: hidden) {
            OverlayPanel(size: CapsulePlacement.canvas, acceptsKey: false, drawsPlate: true)
        }
    }

    func flash(_ text: String) {
        state.flash = text
        flashTask?.cancel()
        flashTask = Task { [weak self] in
            try? await Task.sleep(for: OverlayMotion.flashLifetime)
            if !Task.isCancelled { self?.state.flash = nil }
        }
    }

    private func scheduleDismiss(after delay: Duration) {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, let panel = self.panel, self.state.mode != .recording else { return }
            let plate = self.state.anchor.plate(in: panel.frame, size: self.state.outline.size)
            if !plate.contains(self.pointerLocation()) { self.hide() }
        }
    }

    private func show(_ mode: MeetingCapsuleState.Mode, expanded: Bool) {
        if state.mode != mode {
            measuredMode = .hidden
            sizes = (.zero, .zero)
            wasOver = false
            state.flash = nil
        }
        state.mode = mode
        state.expanded = expanded
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.hiddenFromCapture = model.hideOverlaysFromCapture
        if !panel.isVisible {
            let screens = NSScreen.screens
            let screen = screens.first { $0.frame.contains(pointerLocation()) } ?? NSScreen.main ?? screens.first
            landOnMeasurement = true
            let previousPlate = state.anchor.plate(in: panel.frame, size: state.outline.size)
            if let screen, !positionSaved || !screens.contains(where: { $0.frame.contains(previousPlate) }) {
                state.anchor = .topLeading
                panel.setFrameOrigin(CapsulePlacement.initialCanvas(in: screen.visibleFrame, plateWidth: state.outline.size.width))
                positionSaved = false
            }
            wasOver = false
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.orderFrontRegardless()
            displayLink.start(on: screen)
        }
        let reduced = OverlayPanel.reduceMotion
        presence.update(true, motion: reduced ? OverlayMotion.capsuleReduced : OverlayMotion.capsuleIn, reduced: reduced)
    }

    private func makePanel() -> OverlayPanel {
        let panel = OverlayPanel(size: CapsulePlacement.canvas, acceptsKey: false, drawsPlate: true)
        panel.isMovableByWindowBackground = false
        panel.ignoresMouseEvents = true
        panel.installCanvas(MeetingCapsuleView(model: model, state: state, controller: self, presence: presence))
        return panel
    }

    fileprivate func measured(_ size: CGSize, compact: Bool, mode: MeetingCapsuleState.Mode) {
        guard mode == state.mode, size.width > 0, size.height > 0 else { return }
        if compact { sizes.compact = size } else { sizes.expanded = size }
        measuredMode = mode
    }

    private func frame(at now: Double) {
        guard let panel else { return }
        let dt = lastFrame.map { now - $0 } ?? 0
        lastFrame = now
        let reduced = OverlayPanel.reduceMotion

        if let glide {
            let position = reduced ? nil : glide.position(at: now)
            panel.setFrameOrigin(position ?? glide.target)
            if position == nil { self.glide = nil }
        }

        if measuredMode == state.mode {
            let size = state.mode == .recording && !state.expanded ? sizes.compact : sizes.expanded
            if size.width > 0 {
                if landOnMeasurement {
                    landOnMeasurement = false
                    outline = CapsuleOutline(size: size, expanded: state.expanded)
                    if !positionSaved, let screen = panel.screen {
                        panel.setFrameOrigin(CapsulePlacement.initialCanvas(in: screen.visibleFrame, plateWidth: size.width))
                    }
                } else {
                    outline.advance(to: size, expanded: state.expanded, elapsed: dt, reduced: reduced)
                }
                let pose = outline.pose
                if pose != state.outline { state.outline = pose }
            }
        }

        let plate = state.anchor.plate(in: panel.frame, size: state.outline.size)
        let over = plate.contains(pointerLocation())
        let buttonsDown = NSEvent.pressedMouseButtons != 0
        let preservePress = buttonsDown && !panel.ignoresMouseEvents
        let ignoresMouse = !(presence.shown && (over || dragging || preservePress))
        if panel.ignoresMouseEvents != ignoresMouse { panel.ignoresMouseEvents = ignoresMouse }
        guard presence.shown, state.mode == .recording, !dragging, glide == nil, !buttonsDown else { return }
        if over != wasOver {
            state.expanded = over
            wasOver = over
        }
    }

    fileprivate func meterPeak(_ source: CaptureSourceID) -> Float {
        #if DEBUG
        if let level = levelsForQA[source] { return level }
        #endif
        return model.services.meetingSession.meterPeak(for: source)
    }

    private func pointerLocation() -> NSPoint {
        #if DEBUG
        if let qa = pointerLocationForQA { return qa() }
        #endif
        return NSEvent.mouseLocation
    }

    fileprivate var dragRegion: PanelDragRegion {
        PanelDragRegion(
            onClick: { [weak self] in
                guard let self else { return }
                if let target = self.interruptedTarget, let panel = self.panel {
                    self.glide = CapsuleThrow.Glide(start: panel.frame.origin, target: target, velocity: .zero,
                                                    beganAt: ProcessInfo.processInfo.systemUptime)
                    self.interruptedTarget = nil
                }
                if self.state.mode == .recording { self.state.expanded.toggle() }
            },
            onDragBegan: { [weak self] in
                self?.interruptedTarget = nil
                self?.dragging = true
            },
            onPress: { [weak self] time in
                guard let self, let panel = self.panel else { return }
                self.interruptedTarget = self.glide?.target
                self.glide = nil
                self.dragScreen = panel.screen
                self.release = CapsuleThrow()
                self.release.record(panel.frame.origin, at: time)
            },
            onDragSample: { [weak self] point, time in self?.release.record(point, at: time) },
            onRelease: { [weak self] point, time in self?.finishDrag(pointer: point, at: time) }
        )
    }

    private func finishDrag(pointer: NSPoint, at time: Double) {
        dragging = false
        guard let panel else { return }
        release.record(panel.frame.origin, at: time)
        let velocity = release.velocity(at: time)
        let screens = NSScreen.screens
        let source = screens.firstIndex { $0 == dragScreen }
        guard let index = CapsulePlacement.destinationScreen(pointer: pointer, screens: screens.map(\.frame), source: source) else { return }
        let screen = screens[index].visibleFrame
        let plate = state.anchor.plate(in: panel.frame, size: state.outline.size)
        let projectedCenter = CapsuleThrow.coast(CGPoint(x: plate.midX, y: plate.midY), velocity: velocity)
        let anchor = CapsulePlacement.nearestCorner(to: projectedCenter, in: screen)
        let start = anchor.canvasOrigin(holding: plate)
        let target = anchor.restingCanvas(in: screen)
        state.anchor = anchor
        positionSaved = true
        if OverlayPanel.reduceMotion || (source != nil && source != index) {
            panel.setFrameOrigin(target)
        } else {
            panel.setFrameOrigin(start)
            glide = CapsuleThrow.Glide(start: start, target: target, velocity: velocity, beganAt: ProcessInfo.processInfo.systemUptime)
        }
    }
}

struct MeetingCapsuleView: View {
    let model: AppModel
    let state: MeetingCapsuleState
    let controller: MeetingCapsuleController
    let presence: OverlayPresence

    private let horizontalInset: CGFloat = 12
    private let verticalInset: CGFloat = 8

    var body: some View {
        let mode = state.mode
        MeetingCapsuleSurface(state: state, presence: presence) {
            switch mode {
            case .recording: recording
            default:
                content
                    .padding(.horizontal, horizontalInset)
                    .padding(.vertical, verticalInset)
                    .fixedSize()
                    .onGeometryChange(for: CardMeasurement.self) { proxy in
                        CardMeasurement(mode: mode, size: proxy.size)
                    } action: { change in
                        controller.measured(change.size, compact: false, mode: change.mode)
                    }
            }
        }
        .controlSize(.small)
        .environment(\.colorScheme, .dark)
    }

    private struct CardMeasurement: Equatable {
        let mode: MeetingCapsuleState.Mode
        let size: CGSize
    }

    @ViewBuilder private var content: some View {
        switch state.mode {
        case .hidden:
            EmptyView()
        case .recording:
            EmptyView()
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

    /// Hex panel.rs: in a right corner the column hugs the right edge (`items_end`), so the
    /// compact header stays inside the plate and details open away from the screen edge.
    private var column: HorizontalAlignment { state.anchor.right ? .trailing : .leading }

    private var recording: some View {
        VStack(alignment: column, spacing: 8) {
            recordingSummary
                .onGeometryChange(for: CGSize.self) { proxy in
                    CGSize(width: proxy.size.width + 2 * horizontalInset, height: proxy.size.height + 2 * verticalInset)
                } action: { size in
                    controller.measured(size, compact: true, mode: .recording)
                }
            recordingDetails
                .allowsHitTesting(state.expanded && presence.shown)
                .accessibilityHidden(!state.expanded || !presence.shown)
        }
        .padding(.horizontal, horizontalInset)
        .padding(.vertical, verticalInset)
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            controller.measured(size, compact: false, mode: .recording)
        }
    }

    private var recordingSummary: some View {
        VStack(alignment: column, spacing: 8) {
            HStack(spacing: 8) {
                OverlayRecordingDot(active: !model.isMeetingStopping && !model.meetingMicMuted && presence.shown)
                Text(model.isMeetingStopping ? "Stopping…" : ElapsedFormat.string(model.meetingElapsed))
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                ForEach(CaptureSourceID.allCases, id: \.self) { source in
                    if let health = model.sourceHealth(source) {
                        SourceHealthIndicator(source: source, health: health)
                        if health == .ok || health == .silent {
                            CapsuleLevelBars(active: presence.shown) { controller.meterPeak(source) }
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .overlay { controller.dragRegion }
            .help("Drag to move")
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Meeting recording, \(ElapsedFormat.string(model.meetingElapsed))")

            if let warning = model.captureHealthWarning {
                Label(warning, systemImage: "speaker.slash.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(width: 320, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .fixedSize()
    }

    private var recordingDetails: some View {
        VStack(alignment: column, spacing: 8) {
            Group {
                if model.callEndedWhileRecording {
                    Text("Unconfirmed: the call app stopped using the microphone. That also happens on mute or device changes, so BellaVox keeps recording. Stop if the meeting is over.")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(width: 320, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.settings.liveRollingTranscription { liveTranscriptStatus }
            }
            .modifier(CapsuleDetailPresence(visible: state.expanded, index: 0))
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
            .modifier(CapsuleDetailPresence(visible: state.expanded, index: 1))
            // The agent prompt is ready from the first second. Copy Transcript needs a settled draft.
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
            .modifier(CapsuleDetailPresence(visible: state.expanded, index: 2))
            if let flash = state.flash {
                Text(flash).font(.caption).foregroundStyle(.secondary)
                    .modifier(CapsuleDetailPresence(visible: state.expanded, index: 3))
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
                .overlay { controller.dragRegion }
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
                if context.joinURL != nil {
                    Button("Join") { model.joinCalendarMeeting(context) }
                }
                TimelineView(.periodic(from: .now, by: 15)) { timeline in
                    if context.start > timeline.date {
                        Button { model.snoozeCalendarReminder() } label: { Image(systemName: "clock.arrow.circlepath") }
                            .help("Remind me again in five minutes or at the start, whichever comes first")
                            .accessibilityLabel("Snooze reminder")
                    }
                }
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
            .overlay { controller.dragRegion }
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
                .overlay { controller.dragRegion }
                Spacer(minLength: 8)
                Button { controller.hide() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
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

private struct MeetingCapsuleSurface<Content: View>: View {
    let state: MeetingCapsuleState
    let presence: OverlayPresence
    @ViewBuilder let content: () -> Content
    @Environment(\.overlayReduceMotion) private var reduced

    var body: some View {
        let pose = state.outline
        let shape = RoundedRectangle(cornerRadius: pose.radius)
        let corner: Alignment = switch state.anchor {
        case .topLeading: .topLeading
        case .topTrailing: .topTrailing
        case .bottomLeading: .bottomLeading
        case .bottomTrailing: .bottomTrailing
        }
        let side: Alignment = state.anchor.right ? .topTrailing : .topLeading
        content()
            .frame(width: pose.size.width, height: pose.size.height, alignment: side)
            .mask { shape }
            .mask {
                // Hex meeting_capsules/stage.rs: moving edges fade what they uncover.
                LinearGradient(
                    stops: [.init(color: .white, location: 0), .init(color: .white, location: 1 - pose.veil.width / max(1, pose.size.width)),
                            .init(color: pose.veil.width > 0 ? .clear : .white, location: 1)],
                    startPoint: state.anchor.right ? .trailing : .leading,
                    endPoint: state.anchor.right ? .leading : .trailing
                )
            }
            .mask {
                LinearGradient(
                    stops: [.init(color: .white, location: 0), .init(color: .white, location: 1 - pose.veil.height / max(1, pose.size.height)),
                            .init(color: pose.veil.height > 0 ? .clear : .white, location: 1)],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .background { OverlayPlate(shape: shape) }
            .scaleEffect(reduced ? 1 : OverlayMotion.capsuleHiddenScale + (1 - OverlayMotion.capsuleHiddenScale) * presence.scaleProgress)
            .blur(radius: reduced ? 0 : OverlayMotion.blur * presence.softness)
            .opacity(presence.opacity)
            .padding(CapsulePlacement.padding)
            .frame(width: CapsulePlacement.canvas.width, height: CapsulePlacement.canvas.height, alignment: corner)
    }
}

private struct CapsuleDetailPresence: ViewModifier {
    let visible: Bool
    let index: Int
    @Environment(\.overlayReduceMotion) private var reduced

    func body(content: Content) -> some View {
        let motion: Animation = if reduced {
            .easeInOut(duration: visible ? OverlayMotion.capsuleReduced.duration : 0)
        } else if visible {
            OverlayMotion.capsuleIn.animation.delay(Double(index) * OverlayMotion.stagger)
        } else {
            OverlayMotion.capsuleOut.animation
        }
        content
            .opacity(visible ? 1 : 0)
            .scaleEffect(reduced || visible ? 1 : OverlayMotion.capsuleHiddenScale)
            .blur(radius: reduced || visible ? 0 : OverlayMotion.blur)
            .animation(motion, value: visible)
    }
}

private struct CapsuleLevelBars: View {
    let active: Bool
    let level: () -> Float
    @ViewState private var meter = Meter()

    private final class Meter {
        var at: Date?
        var bars = CapsuleBarFollower()

        func sample(_ peak: Float, at time: Date) -> CapsuleBarFollower {
            let elapsed = at.map { time.timeIntervalSince($0) } ?? 0
            at = time
            bars.advance(peak: peak, elapsed: elapsed)
            return bars
        }
    }

    var body: some View {
        TimelineView(.animation(paused: !active)) { tick in
            let bars = meter.sample(active ? level() : 0, at: tick.date)
            Canvas { context, size in
                for index in CapsuleBarFollower.weights.indices {
                    let height = bars.height(for: index)
                    let rect = CGRect(x: Double(index) * 4, y: ((size.height - height) / 2).rounded(), width: 2, height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(.white.opacity(bars.opacity)))
                }
            }
            .frame(width: 10, height: 14)
        }
        .accessibilityHidden(true)
    }
}
