import AppKit
import LVCore
import LVDictation
import LVOverlay
import Observation
import SwiftUI

@MainActor
@Observable
final class HUDViewModel {
    var state: DictationState = .idle
    var preview: String?
    var doneAt = Date.distantPast
    /// Short instruction shown instead of the title (e.g. the long-dictation cancel confirmation).
    var hint: String?
    /// Enhanced (Accessibility) mode: hotkey + automatic paste. Otherwise copy mode: no Paste
    /// buttons and no hotkey hints.
    var enhanced = false
    /// Active copy-mode global shortcut label (e.g. `⌃⌥D`), or nil when disabled/unavailable.
    var copyShortcut: String?
}

enum HUDText {
    static func title(_ state: DictationState, enhanced: Bool = true, copyShortcut: String? = nil) -> String {
        switch state {
        case .idle: return ""
        case .recording(let mode, let muted):
            if muted { return "Muted" }
            guard enhanced else {
                if let copyShortcut, !copyShortcut.isEmpty {
                    return "Recording · press \(copyShortcut) to stop"
                }
                return "Recording · Stop Dictation in the menu bar"
            }
            return mode == .handsFree ? "Hands-free · Hold Space to mute" : "Recording"
        case .transcribing: return "Transcribing…"
        case .cleaning: return "Cleaning up…"
        case .delivering: return enhanced ? "Pasting…" : "Copying…"
        case .delivered: return "Pasted"
        case .copied: return "Copied — press ⌘V to paste"
        case .held(.copyFailed): return "Couldn't copy · use Copy Last in the menu"
        case .held(let reason):
            return enhanced ? "Held (\(holdReason(reason))): Paste Last available" : "Held (\(holdReason(reason))): Copy to paste it yourself"
        case .noSpeech: return "No speech"
        case .failed(let code): return failure(code)
        case .modelMissing: return "Model missing · open Setup to import"
        }
    }

    static func holdReason(_ reason: DeliveryHoldReason) -> String {
        switch reason {
        case .focusChanged: return "app changed"
        case .targetGone: return "app closed"
        case .secureInput: return "secure field"
        case .notEditable: return "not a text field"
        case .noAccessibility: return "needs Accessibility"
        case .clipboardContended: return "clipboard busy"
        case .emptyText: return "nothing to paste"
        case .copyFailed: return "clipboard unavailable"
        }
    }

    static func failure(_ code: String) -> String {
        if code.contains("microphonePermissionDenied") { return "Microphone access needed" }
        if code.contains("noInputDevice") { return "No microphone found" }
        return "Something went wrong (\(code))"
    }

    static func symbol(_ state: DictationState) -> String {
        switch state {
        case .recording(_, true): return "mic.slash.fill"
        case .recording: return "mic.fill"
        case .transcribing, .cleaning, .delivering: return "ellipsis"
        case .held: return "doc.on.clipboard"
        case .copied, .delivered: return "checkmark.circle.fill"
        case .noSpeech: return "speaker.slash"
        case .failed, .modelMissing: return "exclamationmark.triangle.fill"
        case .idle: return "waveform"
        }
    }
}

@MainActor
final class HUDController {
    private var panel: OverlayPanel
    private let viewModel = HUDViewModel()
    private let presence = OverlayPresence()
    private let displayLink = OverlayDisplayLink()
    private var rehome = HUDRehome()
    private var hintTask: Task<Void, Never>?
    private var terminalTask: Task<Void, Never>?
    private var placement = DictationHUDPosition.top
    private var userOrigin: NSPoint?
    private var hitSize: CGSize = .zero
    private var lastScreenOrigin: CGPoint?
    private var lastActivationPolicy = NSApp.activationPolicy()

    #if DEBUG
    var panelForQA: NSWindow { panel }
    var levelForQA: Float?
    #endif

    init(level: @escaping @Sendable () -> Float, model: AppModel) {
        panel = Self.makePanel()
        panel.hiddenFromCapture = model.hideOverlaysFromCapture
        panel.installCanvas(HUDView(
            viewModel: viewModel,
            presence: presence,
            level: { [weak self] in
                #if DEBUG
                if let sample = self?.levelForQA { return sample }
                #endif
                return level()
            },
            pasteLast: { Task { await model.pasteLast() } },
            copyLast: { Task { await model.copyLast() } },
            dismiss: { Task { await model.dismissHUD() } },
            moved: { [weak self] in self?.userOrigin = self?.panel.frame.origin },
            sizeChanged: { [weak self] size in self?.hitSize = size }
        ))
        displayLink.onFrame = { [weak self] now in self?.position(at: now) }
    }

    private static func makePanel() -> OverlayPanel {
        let panel = OverlayPanel(size: HUDPlacement.canvas, acceptsKey: false, drawsPlate: true)
        panel.ignoresMouseEvents = true
        return panel
    }

    func applyPrivacy(_ hidden: Bool) {
        panel = updateOverlaySharing(panel, hidden: hidden, makePanel: Self.makePanel)
    }

    func showHint(_ text: String) {
        guard viewModel.state.isRecording else { return }
        viewModel.hint = text
        hintTask?.cancel()
        hintTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(HotkeyConfiguration.cancelConfirmWindowSeconds))
            guard !Task.isCancelled else { return }
            self?.viewModel.hint = nil
        }
    }

    func setEnhanced(_ enhanced: Bool) { viewModel.enhanced = enhanced }
    func setCopyShortcut(_ shortcut: String?) { viewModel.copyShortcut = shortcut }
    func setPreview(_ text: String?) { viewModel.preview = text }

    func setPlacement(_ placement: DictationHUDPosition, state: DictationState) {
        guard self.placement != placement else { return }
        self.placement = placement
        userOrigin = nil
        update(state)
    }

    func update(_ state: DictationState) {
        if placement == .off {
            terminalTask?.cancel()
            terminalTask = nil
            hide()
            return
        }
        // Keep the outgoing contents while fading, including a terminal beat already in flight.
        if state == .idle {
            if terminalTask == nil { hide() }
            return
        }
        terminalTask?.cancel()
        terminalTask = nil
        if !state.isRecording {
            hintTask?.cancel()
            viewModel.hint = nil
        }
        viewModel.state = state
        if state == .delivered { viewModel.doneAt = .now }
        position(at: ProcessInfo.processInfo.systemUptime)
        if !panel.isVisible {
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.orderFrontRegardless()
            displayLink.start(on: NSScreen.main ?? NSScreen.screens.first)
        }
        let reduced = OverlayPanel.reduceMotion
        presence.update(true, motion: reduced ? OverlayMotion.hudReduced : OverlayMotion.hudIn, reduced: reduced)

        switch state {
        case .delivered: hold(for: OverlayMotion.doneHold)
        case .failed: hold(for: OverlayMotion.failedHold)
        default: break
        }
    }

    private func hold(for seconds: Double) {
        terminalTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            self.terminalTask = nil
            self.hide()
        }
    }

    private func hide() {
        panel.ignoresMouseEvents = true
        let reduced = OverlayPanel.reduceMotion
        presence.update(false, motion: reduced ? OverlayMotion.hudReduced : OverlayMotion.hudOut, reduced: reduced) { [weak self] in
            guard let self, !self.presence.shown else { return }
            self.panel.orderOut(nil)
            self.displayLink.stop()
            self.rehome = HUDRehome()
            self.viewModel.state = .idle
            self.presence.reset()
        }
    }

    private func position(at now: Double) {
        let screens = NSScreen.screens
        let pointer = NSEvent.mouseLocation
        let frames = screens.map(\.frame)
        let fallback = screens.firstIndex { $0 == NSScreen.main }
        let isDragging = !panel.ignoresMouseEvents && NSEvent.pressedMouseButtons != 0
        if !isDragging, let index = HUDPlacement.screenIndex(pointer: pointer, screens: frames, fallback: fallback) {
            let screen = screens[index]
            if let userOrigin, frames.contains(where: { $0.contains(CGPoint(x: userOrigin.x + HUDPlacement.canvas.width / 2, y: userOrigin.y + HUDPlacement.canvas.height / 2)) }) {
                if panel.frame.origin != userOrigin { panel.setFrameOrigin(userOrigin) }
            } else {
                userOrigin = nil
                let top = HUDPlacement.origin(screen: screen.frame, visible: screen.visibleFrame, safeTop: screen.safeAreaInsets.top)
                let origin = placement == .top ? top : CGPoint(
                    x: top.x,
                    y: screen.visibleFrame.minY + HUDPlacement.menuBarGap - (HUDPlacement.canvas.height - HUDPlacement.plateHeight) / 2
                )
                if lastScreenOrigin != origin || !panel.isVisible {
                    panel.setFrameOrigin(origin)
                    lastScreenOrigin = origin
                }
            }
        }
        let policy = NSApp.activationPolicy()
        if lastActivationPolicy != policy {
            lastActivationPolicy = policy
            rehome.reassert(at: now, visible: panel.isVisible)
            if panel.isVisible {
                panel.repairActiveSpace()
            } else {
                panel.collectionBehavior = []
                panel.collectionBehavior = OverlayPanel.passiveSpaceBehavior
            }
        } else if rehome.shouldRehome(at: now, visible: panel.isVisible, onActiveSpace: panel.isOnActiveSpace) {
            panel.repairActiveSpace()
        }
        let ignoresMouse: Bool
        if case .held = viewModel.state, presence.shown {
            let top = panel.frame.midY + HUDPlacement.plateHeight / 2
            let hit = CGRect(x: panel.frame.midX - hitSize.width / 2, y: top - hitSize.height, width: hitSize.width, height: hitSize.height)
            ignoresMouse = !isDragging && !hit.contains(pointer)
        } else {
            ignoresMouse = true
        }
        if panel.ignoresMouseEvents != ignoresMouse { panel.ignoresMouseEvents = ignoresMouse }
    }
}

struct HUDView: View {
    let viewModel: HUDViewModel
    let presence: OverlayPresence
    let level: () -> Float
    let pasteLast: () -> Void
    let copyLast: () -> Void
    let dismiss: () -> Void
    let moved: () -> Void
    let sizeChanged: (CGSize) -> Void
    @Environment(\.overlayReduceMotion) private var reduced

    private var state: DictationState { viewModel.state }
    private var title: String {
        viewModel.hint ?? HUDText.title(state, enhanced: viewModel.enhanced, copyShortcut: viewModel.copyShortcut)
    }

    private var width: CGFloat {
        guard presence.shown || reduced else { return HUDPlacement.startWidth }
        switch state {
        case .recording: return HUDPlacement.recordingWidth
        case .transcribing, .cleaning, .delivering, .delivered: return HUDPlacement.processingWidth
        default: return HUDPlacement.startWidth
        }
    }

    private var tint: Color {
        if case .failed = state { return Color(red: 1, green: 0.38, blue: 0.31) }
        return .white
    }

    var body: some View {
        VStack(spacing: 4) {
            switch state {
            case .held:
                recovery
            case .copied, .noSpeech, .modelMissing, .failed:
                notice
            default:
                indicator
                if state.isRecording, viewModel.hint == nil, let preview = viewModel.preview, !preview.isEmpty {
                    Text(preview)
                        .font(.system(size: 11))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .truncationMode(.head)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .frame(maxWidth: 288)
                        .background { OverlayPlate(shape: RoundedRectangle(cornerRadius: 9)) }
                } else if state.isRecording, viewModel.hint != nil || title != "Recording" {
                    Text(title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(viewModel.hint == nil ? Color.white : Color.orange)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background { OverlayPlate(shape: Capsule()) }
                }
            }
        }
        .padding(.top, (HUDPlacement.canvas.height - HUDPlacement.plateHeight) / 2)
        .frame(width: HUDPlacement.canvas.width, height: HUDPlacement.canvas.height, alignment: .top)
        .scaleEffect(reduced ? 1 : OverlayMotion.hudHiddenScale + (1 - OverlayMotion.hudHiddenScale) * presence.scaleProgress,
                     anchor: .center)
        .opacity(presence.opacity)
        .blur(radius: reduced ? 0 : OverlayMotion.blur * presence.softness)
        .environment(\.colorScheme, .dark)
    }

    private var indicator: some View {
        ZStack {
            switch state {
            case .recording(_, false):
                HStack(spacing: 4) {
                    OverlayRecordingDot(active: presence.shown)
                    HUDLevelMeter(level: level, active: presence.shown)
                        .frame(width: 69, height: 14)
                }
            case .transcribing, .cleaning, .delivering:
                HUDSpinner(active: presence.shown)
            case .delivered:
                HUDDone(started: viewModel.doneAt)
            default:
                Image(systemName: HUDText.symbol(state)).font(.system(size: 11, weight: .semibold))
            }
        }
        .foregroundStyle(.white)
        .animation(reduced || state == .delivered ? nil : OverlayMotion.morph.withoutBounce.animation, value: state)
        .frame(width: width, height: HUDPlacement.plateHeight)
        .clipped()
        .background { OverlayPlate(shape: Capsule()) }
        .animation(reduced ? nil : OverlayMotion.morph.animation, value: width)
        .accessibilityLabel(title)
    }

    private var notice: some View {
        HStack(spacing: 6) {
            Image(systemName: HUDText.symbol(state)).accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                Text(title).lineLimit(1).fixedSize()
                Text(title).lineLimit(2).frame(width: 234, alignment: .leading)
            }
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minHeight: HUDPlacement.plateHeight)
        .frame(maxWidth: 276)
        .background { OverlayPlate(shape: Capsule()) }
        .animation(reduced ? nil : OverlayMotion.morph.withoutBounce.animation, value: tint)
    }

    private var recovery: some View {
        VStack(spacing: 5) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .overlay { PanelDragRegion(onDragEnded: moved) }
            HStack {
                if viewModel.enhanced { Button("Paste Last", action: pasteLast) }
                Button("Copy", action: copyLast)
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: 276)
        .background { OverlayPlate(shape: RoundedRectangle(cornerRadius: 14)) }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { sizeChanged($0) }
    }
}

private struct HUDLevelMeter: View {
    let level: () -> Float
    let active: Bool
    @ViewState private var meter = Meter()

    private final class Meter {
        var at: Date?
        var follower = LevelFollower()

        func sample(_ rms: Float, at time: Date) -> Double {
            let elapsed = at.map { time.timeIntervalSince($0) } ?? 0
            at = time
            follower.advance(rms: rms, elapsed: elapsed)
            return follower.level
        }
    }

    var body: some View {
        TimelineView(.animation(paused: !active)) { tick in
            let voice = meter.sample(active ? level() : 0, at: tick.date)
            Canvas { context, size in
                let count = 17
                let pitch = size.width / Double(count)
                for index in 0..<count {
                    let x = (Double(index) + 0.5) * pitch
                    let envelope = sin(.pi * x / size.width)
                    let lift = envelope * voice * (index.isMultiple(of: 2) ? 1 : 0.52)
                    let height = max(2, size.height * lift)
                    let bar = CGRect(x: x - 0.9, y: (size.height - height) / 2, width: 1.8, height: height)
                    context.fill(Path(roundedRect: bar, cornerRadius: 1), with: .color(Color(red: 0.98, green: 0.96, blue: 0.92).opacity(0.27 + lift * 0.73)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private struct HUDSpinner: View {
    let active: Bool
    @Environment(\.overlayReduceMotion) private var reduced
    @ViewState private var start = Date.now

    var body: some View {
        TimelineView(.animation(paused: reduced || !active)) { tick in
            Canvas { context, size in
                let elapsed = reduced ? 0 : tick.date.timeIntervalSince(start)
                for dot in 0..<OverlayMotion.spinnerCount {
                    let angle = Double(dot) / Double(OverlayMotion.spinnerCount) * 2 * .pi
                    let rect = CGRect(x: size.width / 2 + cos(angle) * 6 - 1,
                                      y: size.height / 2 + sin(angle) * 6 - 1, width: 2, height: 2)
                    context.fill(Path(ellipseIn: rect), with: .color(Color(red: 0.92, green: 0.95, blue: 1).opacity(OverlayMotion.spinnerOpacity(dot: dot, elapsed: elapsed))))
                }
            }
            .frame(width: 18, height: 18)
        }
        .accessibilityHidden(true)
    }
}

private struct HUDDone: View {
    let started: Date
    @Environment(\.overlayReduceMotion) private var reduced

    var body: some View {
        TimelineView(.animation(paused: reduced)) { tick in
            let cleared = reduced ? 0 : OverlayMotion.wipeFraction(at: tick.date.timeIntervalSince(started))
            ZStack {
                if !reduced, cleared < 1 {
                    Canvas { context, size in
                        let center = size.width / 2
                        let front = (center + 8) * cleared
                        for index in -8...8 where abs(index) > 2 {
                            let offset = Double(index) * 3
                            let distance = abs(offset)
                            let opacity = OverlayMotion.wipeLight(distance: distance, front: front)
                            let rect = CGRect(x: center + offset - 1, y: (size.height - 2) / 2, width: 2, height: 2)
                            context.fill(Path(ellipseIn: rect), with: .color(.white.opacity(opacity)))
                        }
                    }
                    .frame(width: 58, height: 18)
                }
                Image(systemName: "checkmark")
                    .font(.system(size: 12, weight: .semibold))
                    .opacity(1 - cleared)
            }
        }
        .accessibilityHidden(true)
    }
}
