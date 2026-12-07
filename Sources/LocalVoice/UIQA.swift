#if DEBUG
import AppKit
import LVCore
import LVDictation
import SwiftUI

/// Debug-only visual QA driver (compiled out of release builds).
///
/// `LV_UI_QA=<output dir>` (together with an isolated `LV_DATA_DIR`) seeds a long meeting list,
/// a long transcript and long history, then opens every app window and overlay, resizes the real
/// `NSWindow`s to their default / minimum / large sizes, scrolls their scroll views, renders each
/// window in-process to PNG and writes `report.json` with the measured frames. The app renders
/// its own windows (`cacheDisplay`), so no Screen Recording or Accessibility grant is needed;
/// resizing and dragging are programmatic AppKit calls and synthesized events, not physical input.
@MainActor
enum UIQA {
    static func runIfRequested(_ model: AppModel) {
        guard let dir = ProcessInfo.processInfo.environment["LV_UI_QA"], !dir.isEmpty else { return }
        guard ProcessInfo.processInfo.environment["LV_DATA_DIR"]?.isEmpty == false else {
            LVLog.app.error("LV_UI_QA requires an isolated LV_DATA_DIR")
            return
        }
        // LV_UI_QA_APPEARANCE=light|dark forces the app appearance for the pass.
        switch ProcessInfo.processInfo.environment["LV_UI_QA_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        Task { @MainActor in
            let runner = Runner(model: model, out: out)
            await runner.run()
            if ProcessInfo.processInfo.environment["LV_UI_QA_KEEP_OPEN"] != "1" { NSApp.terminate(nil) }
        }
    }

    // MARK: Seeding

    static let longTitle = "Quarterly planning sync with Platform, Design, Research and Customer Success: roadmap, hiring, budget and the very long list of follow-ups"

    static func chapter(_ c: Int) -> MeetingChapter {
        let start = Double(c) * 120
        let title = "Chapter \(c + 1): discussion of item \(c + 1) on the roadmap and who owns the follow-up"
        let summary = "Agreed next steps, owners, and dates for item \(c + 1); open risks noted for the next sync."
        return MeetingChapter(id: MeetingChapter.stableID(startSeconds: start), title: title, startSeconds: start, endSeconds: start + 119, summary: summary)
    }

    static func seed(_ model: AppModel) async {
        let store = model.services.meetingStore
        if let existing = try? await store.list(), !existing.isEmpty { return }
        let words = "so the main thing we need to decide today is whether the migration ships before the holiday freeze or whether we hold it until January and accept the risk on the old cluster".split(separator: " ").map(String.init)
        let asr = ModelDescriptor(kind: .asr, assetSetId: "qa", componentId: "asr", revision: "qa")
        let now = Date()
        for index in 0..<60 {
            let id = MeetingID()
            let long = index == 0
            let title = long ? longTitle : "Meeting \(index + 1): \(["Standup", "1:1", "Design review", "Customer call", "Retro"][index % 5])"
            let attendees = long ? (1...14).map { MeetingAttendee(name: "Attendee Number \($0) Withalongname", email: nil) } : []
            let chapters: [MeetingChapter]? = long ? (0..<30).map(Self.chapter) : nil
            let summary = long ? Array(repeating: "The team reviewed the roadmap, hiring plan and budget, agreed to ship the migration before the freeze, and assigned owners for each follow-up.", count: 8).joined(separator: " ") : ""
            let header = MeetingHeader(
                id: id, title: title,
                createdAt: now.addingTimeInterval(Double(-index) * 86_400),
                origin: HostTime(nanos: 0),
                sources: [.microphone, .systemAudio],
                endedAt: now.addingTimeInterval(Double(-index) * 86_400 + 3_600),
                calendar: long ? MeetingCalendarContext(eventIdentifier: "qa", title: title, attendees: attendees, start: now, end: now) : nil,
                notes: long ? MeetingNotes(title: "Planning: roadmap, hiring and budget", summary: summary, isProvisional: false) : nil,
                chapters: chapters
            )
            do {
                try await store.create(header)
                let count = long ? 400 : 6
                let segments: [TranscriptSegment] = (0..<count).map { s in
                    let source: CaptureSourceID = s % 2 == 0 ? .microphone : .systemAudio
                    let text = (0..<(s % 7 == 0 ? 90 : 18)).map { words[($0 + s) % words.count] }.joined(separator: " ")
                    return TranscriptSegment(id: "qa-\(s)", source: source, attribution: .speaker(SpeakerKey(source: source, slot: s % 4)), start: Double(s * 9), end: Double(s * 9 + 8), text: text, words: [])
                }
                try await store.publishDerived(DerivedTranscript(asrModel: asr, diarizerModel: nil, segments: segments, saturatedSources: long ? [.systemAudio] : []), for: id)
            } catch {
                LVLog.app.error("UIQA could not seed a synthetic meeting")
            }
        }
        let history = model.services.historyStore
        if (try? await history.recent(limit: 1))?.isEmpty ?? true {
            // Oldest first, so the long entry (appended last) is the newest and selected first.
            for index in 0..<150 {
                let text = index == 149
                    ? Array(repeating: "This is a deliberately long dictation used to check wrapping and scrolling in the history inspector.", count: 30).joined(separator: " ")
                    : "Dictation \(index + 1): please send the updated deck to the team before the review tomorrow morning."
                try? await history.append(DictationEntry(createdAt: now.addingTimeInterval(Double(index - 150) * 600), rawText: "um " + text, finalText: text, cleanupApplied: true, outcome: "pasted", durationSeconds: 12, targetBundleID: "com.apple.TextEdit"))
            }
        }
        model.meetingsRevision += 1
    }

    // MARK: Runner

    @MainActor
    final class Runner {
        let model: AppModel
        let out: URL
        var report: [[String: Any]] = []

        init(model: AppModel, out: URL) {
            self.model = model
            self.out = out
        }

        func pump(_ seconds: Double = 0.6) async {
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
        }

        func run() async {
            if ProcessInfo.processInfo.environment["LV_UI_QA_ONLY"] == "window-sharing" {
                await checkSetupAndDemoMode()
                let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                try? data?.write(to: out.appendingPathComponent("report.json"))
                return
            }
            await UIQA.seed(model)
            await model.reloadHistory()
            await pump(1)
            // Close the automatically opened setup assistant; it is captured explicitly below.
            model.windows.close(id: AppModel.onboardingWindowID)
            await pump()

            if ProcessInfo.processInfo.environment["LV_UI_QA_ONLY"] == "capsule" {
                await checkCapsuleStability()
                let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                try? data?.write(to: out.appendingPathComponent("report.json"))
                return
            }
            await checkNoAccessibilityMode()

            await checkDesktop()
            await checkOnboarding()
            model.windows.close(id: WindowManager.mainID)
            await pump()
            await checkOverlays()
            await checkCapsuleStability()

            let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            try? data?.write(to: out.appendingPathComponent("report.json"))
            LVLog.app.info("UIQA report written")
        }

        // MARK: Windows

        func checkSetupAndDemoMode() async {
            await pump()
            let setupID = AppModel.onboardingWindowID
            model.windows.close(id: setupID)
            model.openSettings()
            model.openOnboarding()
            await pump()
            let setup = model.windows.window(id: setupID)
            let settings = model.windows.window(id: WindowManager.mainID)
            let openedInFront = NSApp.orderedWindows.first { $0 === setup || $0 === settings } === setup
            settings?.makeKeyAndOrderFront(nil)
            model.openOnboarding()
            await pump()
            let reopenedInFront = NSApp.orderedWindows.first { $0 === setup || $0 === settings } === setup

            model.capsule?.showRecording()
            model.hud?.update(.recording(mode: .handsFree, muted: false))
            model.openPasteLastPicker()
            await pump()
            func windows() -> [NSWindow] {
                [model.capsule?.panelForQA, model.hud?.panelForQA, model.pasteLastPicker?.panelForQA].compactMap { $0 }
            }
            let overlays = windows()
            let hiddenByDefault = overlays.allSatisfy { $0.sharingType == .none }
            let frames = overlays.map(\.frame)
            model.setDemoMode(true)
            await pump(0.1)
            let shareableDuringDemo = windows().allSatisfy { $0.isVisible && $0.sharingType == .readOnly }
            let framesUnchanged = windows().map(\.frame) == frames
            model.setDemoMode(false)
            report.append([
                "check": "window-sharing",
                "setupOpenedInFront": setup != nil && openedInFront,
                "setupReopenedInFront": setup != nil && reopenedInFront,
                "overlaysChecked": overlays.count,
                "hiddenByDefault": hiddenByDefault,
                "shareableDuringDemo": shareableDuringDemo,
                "framesUnchanged": framesUnchanged,
                "hiddenAfterDemo": windows().allSatisfy { $0.isVisible && $0.sharingType == .none },
                "savedHidePreferenceUnchanged": model.settings.hideOverlaysFromScreenSharing,
            ])
            model.pasteLastPicker?.close()
            model.capsule?.hide()
            model.hud?.update(.idle)
            model.windows.close(id: setupID)
            model.windows.close(id: WindowManager.mainID)
        }

        func checkDesktop() async {
            await checkWindow(WindowManager.mainID, name: "desktop-meetings", open: { self.model.openMeetings() })
            guard let window = model.windows.window(id: WindowManager.mainID) else { return }
            window.setContentSize(NSSize(width: 1160, height: 720))
            window.center()
            for pane in DesktopPane.allCases where pane != .meetings {
                model.openDesktop(pane)
                await pump(0.35)
                snapshot(window, "desktop-\(pane.rawValue.lowercased().replacingOccurrences(of: " ", with: "-"))")
            }

            for (sheet, name) in [(DesktopSheet.vocabulary, "vocabulary"), (.appRules, "app-rules"), (.meetingSettings, "meeting-settings"), (.search, "settings-search")] {
                model.windows.navigation.sheet = sheet
                await pump(0.35)
                if let modal = window.attachedSheet { snapshot(modal, "desktop-\(name)") }
                model.windows.navigation.sheet = nil
                await pump(0.35)
            }

            model.windows.close(id: WindowManager.mainID)
            await pump(0.2)
            let closed = !window.isVisible
            model.reopenDesktop()
            await pump(0.3)
            report.append([
                "check": "desktop-reopen",
                "closed": closed,
                "sameWindow": model.windows.window(id: WindowManager.mainID) === window,
                "visibleAfterReopen": window.isVisible,
                "preservedPane": model.windows.navigation.pane.rawValue,
                "titleHidden": window.titleVisibility == .hidden,
            ])
        }

        func checkOnboarding() async {
            model.openOnboarding()
            guard let window = model.windows.window(id: AppModel.onboardingWindowID) else { return }
            for step in OnboardingStep.allCases {
                model.onboarding.step = step
                await pump(0.35)
                snapshot(window, "onboarding-\(step.title.lowercased().replacingOccurrences(of: " ", with: "-"))")
            }
            model.onboarding.step = .setup
            await pump(0.25)
            // Check the transition timing against known permission and verification state.
            let originalMic = model.microphonePermission
            let originalASR = model.asrStatus
            let originalVerification = model.modelVerification[.asr]
            model.microphonePermission = .granted
            model.asrStatus = .ready
            model.modelVerification[.asr] = .verified
            model.onboarding.copyModeAccepted = true
            await pump(0.4)
            let waited = model.onboarding.step == .setup
            await pump(0.45)
            let advancedToPractice = model.onboarding.step == .practice
            model.onboarding.practiceResult = true
            await pump(0.82)
            report.append([
                "check": "onboarding-advance",
                "heldSetupFor700ms": waited && advancedToPractice,
                "advancedAfterPractice": model.onboarding.step == .done,
            ])
            model.windows.close(id: AppModel.onboardingWindowID)
            model.microphonePermission = originalMic
            model.asrStatus = originalASR
            model.modelVerification[.asr] = originalVerification
        }

        func checkWindow(_ id: String, name: String, open: () -> Void) async {
            open()
            await pump(1.2)
            guard let window = model.windows.window(id: id) else {
                report.append(["window": id, "error": "not open"])
                return
            }
            var entry: [String: Any] = [
                "window": id,
                "title": window.title,
                "styleMask.resizable": window.styleMask.contains(.resizable),
                "styleMask.titled": window.styleMask.contains(.titled),
                "isMovable": window.isMovable,
                "contentMinSize": sizeDict(window.contentMinSize),
                "enforcedMinSize": sizeDict(model.windows.minimumSize(id: id) ?? .zero),
            ]
            let minimum = model.windows.minimumSize(id: id) ?? window.contentMinSize
            entry["default"] = frameDict(window)
            snapshot(window, "\(name)-1-default")

            // What a user drag toward 200x150 would be clamped to (the delegate's resize hook).
            let clamped = window.delegate?.windowWillResize?(window, to: window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 200, height: 150)).size) ?? .zero
            entry["userResizeTo200x150ClampedFrame"] = sizeDict(clamped)
            window.setContentSize(minimum)
            window.layoutIfNeeded()
            await pump()
            entry["min"] = frameDict(window)
            snapshot(window, "\(name)-2-min")
            scrollAll(window, toBottom: true)
            await pump()
            snapshot(window, "\(name)-3-min-scrolled")

            // Narrow-but-tall and wide-but-short variants.
            window.setContentSize(NSSize(width: minimum.width, height: 760))
            await pump()
            snapshot(window, "\(name)-4-narrow-tall")
            window.setContentSize(NSSize(width: 1200, height: minimum.height))
            await pump()
            snapshot(window, "\(name)-5-wide-short")

            if let screen = window.screen ?? NSScreen.main {
                let visible = screen.visibleFrame
                window.setFrame(NSRect(x: visible.minX + 20, y: visible.minY + 20, width: min(1600, visible.width - 40), height: min(1000, visible.height - 40)), display: true)
            }
            await pump()
            scrollAll(window, toBottom: false)
            await pump()
            entry["large"] = frameDict(window)
            snapshot(window, "\(name)-6-large")
            scrollAll(window, toBottom: true)
            await pump()
            snapshot(window, "\(name)-7-large-scrolled")

            // Move: the title bar drag is AppKit's; check the window accepts a new origin.
            let before = window.frame.origin
            window.setFrameOrigin(NSPoint(x: before.x + 37, y: before.y + 23))
            entry["moved"] = abs(window.frame.origin.x - before.x - 37) < 1 && abs(window.frame.origin.y - before.y - 23) < 1
            entry["scrollViews"] = scrollViews(in: window.contentView).map { sv in
                ["frame": rectDict(sv.frame), "documentHeight": sv.documentView?.frame.height ?? 0]
            }
            report.append(entry)
        }

        func contentSize(_ window: NSWindow) -> NSSize {
            window.contentRect(forFrameRect: window.frame).size
        }

        // MARK: Overlays

        // MARK: No-Accessibility (copy) mode

        /// Real app, isolated profile, whatever Accessibility state this host gives the debug
        /// build (normally not trusted): the default mode must not prompt, poll or start the
        /// hotkey, and dictation results must reach the real clipboard through the copy path.
        func checkNoAccessibilityMode() async {
            let actualTrust = model.services.permissions.accessibility()
            await model.refreshPermissions()
            var entry: [String: Any] = [
                "processAccessibilityTrusted": actualTrust == .granted,
                "check": "no-accessibility-mode",
                "accessibilityTrusted": model.accessibilityPermission == .granted,
                "enhancedModeSetting": model.settings.accessibilityEnhancedMode,
                "enhancedModeActive": model.enhancedModeActive,
                "hotkeyActive": model.hotkeyActive,
                "copyShortcut": model.settings.copyShortcut.displayString,
                "copyShortcutEnabledSetting": model.settings.copyShortcut.isEnabled,
                "copyShortcutActive": model.copyShortcutActive,
                "copyShortcutStatus": "\(model.copyShortcutStatus)",
                "accessibilityPromptsSoFar": model.accessibilityPromptCount,
                "statusLine": model.statusLine,
            ]
            // Real clipboard round trip through the production copy path (the host's previous
            // plain-text clipboard is restored afterwards).
            let pasteboard = NSPasteboard.general
            let previous = pasteboard.string(forType: .string)
            let probe = "BellaVox QA copy probe \(UUID().uuidString.prefix(8))"
            await model.copy(text: probe)
            await pump(0.3)
            entry["clipboardHoldsProbe"] = pasteboard.string(forType: .string) == probe
            entry["stateAfterCopy"] = "\(model.dictationState)"
            entry["statusAfterCopy"] = model.statusLine
            if let hud = model.hud { snapshot(hud.panelForQA, "overlay-hud-copied") }
            entry["hudIgnoresMouseWhenCopied"] = model.hud?.panelForQA.ignoresMouseEvents ?? false
            await model.dismissHUD()
            if !model.enhancedModeActive {
                await model.pasteLast()
                await pump(0.3)
                entry["pasteLastStateInCopyMode"] = "\(model.dictationState)"
                await model.dismissHUD()
            }
            await model.cancelDictation()      // idle: must be a harmless no-op
            entry["stateAfterIdleCancel"] = "\(model.dictationState)"
            if let previous {
                pasteboard.clearContents()
                pasteboard.setString(previous, forType: .string)
            }
            // HUD wording in copy mode for a held result.
            model.hud?.update(.held(.copyFailed))
            await pump()
            if let hud = model.hud { snapshot(hud.panelForQA, "overlay-hud-copy-failed") }
            model.hud?.update(.idle)

            // Setup assistant on its Permissions step, then Settings: no prompt may fire.
            model.openOnboarding()
            model.onboarding.step = .setup
            await pump(1.2)
            if let window = model.windows.window(id: AppModel.onboardingWindowID) {
                snapshot(window, "onboarding-permissions-copy-mode")
                scrollAll(window, toBottom: true)
                await pump()
                snapshot(window, "onboarding-permissions-copy-mode-scrolled")
            }
            model.windows.close(id: AppModel.onboardingWindowID)
            model.openSettings()
            await pump(1.2)
            if let window = model.windows.window(id: WindowManager.mainID) {
                snapshot(window, "settings-copy-mode")

                // Exercise shortcut recorder validation, rebind, conflict/unavailable and disable
                // against the real Carbon backend, then restore the default ⌃⌥D binding.
                model.beginRecordingCopyShortcut()
                await pump(0.2)
                entry["statusWhileRecordingShortcut"] = "\(model.copyShortcutStatus)"
                // Bare ⌘V must be rejected so paste keeps working.
                _ = model.handleCapturedCopyShortcutKey(keyCode: 0x09, modifiers: [.command])
                entry["rejectedCmdVMessage"] = model.copyShortcutValidationMessage ?? ""
                entry["shortcutAfterRejectedCmdV"] = model.settings.copyShortcut.displayString
                // Rebind to ⌃⌥⇧F19 (obscure chord guaranteed free), then test disabled & reset.
                _ = model.handleCapturedCopyShortcutKey(keyCode: 0x50, modifiers: [.control, .option, .shift])
                await pump(0.3)
                entry["reboundShortcut"] = model.settings.copyShortcut.displayString
                entry["reboundShortcutActive"] = model.copyShortcutActive
                snapshot(window, "settings-copy-mode-rebound")

                model.settings.copyShortcut.isEnabled = false
                model.persistSettings()
                await pump(0.45)
                entry["disabledShortcutStatus"] = "\(model.copyShortcutStatus)"
                snapshot(window, "settings-copy-mode-disabled")

                model.resetCopyShortcutToDefault()
                await pump(0.3)
                entry["restoredDefaultShortcut"] = model.settings.copyShortcut.displayString
                entry["restoredDefaultActive"] = model.copyShortcutActive
            }
            model.windows.close(id: WindowManager.mainID)
            await pump()
            entry["accessibilityPromptsAfterSetupAndSettings"] = model.accessibilityPromptCount
            entry["hotkeyActiveAfter"] = model.hotkeyActive
            entry["copyShortcutActiveAfter"] = model.copyShortcutActive
            report.append(entry)
        }

        func checkOverlays() async {
            guard let capsule = model.capsule else { return }
            capsule.showRecording()
            await pump()
            await overlay("capsule-recording", window: capsule.panelForQA, dragClick: true)
            capsule.state.expanded = true
            await pump()
            await overlay("capsule-recording-expanded", window: capsule.panelForQA, dragClick: false)
            capsule.showOffer(app: "Zoom", event: "Quarterly planning sync with a very long calendar event title that keeps going")
            await pump()
            await overlay("capsule-offer", window: capsule.panelForQA, dragClick: false)
            if let first = try? await model.services.meetingStore.list().first {
                capsule.showFinished(first.id, title: UIQA.longTitle, duration: 3_725, callEnded: true, warning: "System audio stopped for 2 minutes; the other side may be missing from the transcript.")
                await pump()
                await overlay("capsule-finished", window: capsule.panelForQA, dragClick: false)
            }
            capsule.hide()

            model.openPasteLastPicker()
            await pump(1.2)
            let picker = model.pasteLastPicker?.panelForQA
            await overlay("paste-last-picker", window: picker, dragClick: false)
            if let picker {
                let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
                if let visible = screen?.visibleFrame {
                    report.append(["check": "picker-center", "centeredOnPointerDisplay": abs(visible.midX - picker.frame.midX) < 1 && abs(visible.midY - picker.frame.midY) < 1])
                }
            }
            model.pasteLastPicker?.close()

            model.hud?.update(.held(.focusChanged))
            await pump()
            await overlay("hud-held", window: model.hud?.panelForQA, dragClick: false)
            model.hud?.update(.recording(mode: .handsFree, muted: false))
            await pump()
            var hudEntry: [String: Any] = ["overlay": "hud-recording"]
            hudEntry["ignoresMouseEvents"] = model.hud?.panelForQA.ignoresMouseEvents ?? false
            hudEntry["canBecomeKey"] = model.hud?.panelForQA.canBecomeKey ?? true
            if let panel = model.hud?.panelForQA { snapshot(panel, "overlay-hud-recording") }
            report.append(hudEntry)
            model.hud?.update(.idle)
        }

        /// Capsule stability under code-driven input (synthesized NSEvents through the real
        /// window and drag view; NOT physical pointer input). Measures the capsule's top-centre
        /// drift across hover-style expand/collapse cycles, how far the grab point slips from
        /// under the cursor while the capsule resizes mid-drag (hover toggles, timer width
        /// change), and whether a drop outside every screen stays reachable.
        func checkCapsuleStability() async {
            guard let capsule = model.capsule else { return }
            capsule.showRecording()
            capsule.state.expanded = false
            model.meetingElapsed = 3_590
            await pump()
            guard let window = capsule.panelForQA else { return }
            var entry: [String: Any] = ["overlay": "capsule-stability"]
            // The header's position: the top-leading corner of the panel.
            func topCentre() -> NSPoint { NSPoint(x: window.frame.minX, y: window.frame.maxY) }
            func drift(_ from: NSPoint) -> Double { Double(hypot(window.frame.minX - from.x, window.frame.maxY - from.y)) }

            entry["contentMinSize"] = sizeDict(window.contentMinSize)
            entry["contentMaxSize"] = sizeDict(window.contentMaxSize)
            // Samples the frame every ~4 ms for `seconds`; returns the largest top-centre
            // deviation from `reference` seen at any instant (catches transient jumps) and the
            // number of distinct frames observed.
            func sample(_ seconds: Double, from reference: NSPoint) async -> (Double, Int) {
                var worst = 0.0
                var frames = Set<String>()
                let end = ProcessInfo.processInfo.systemUptime + seconds
                while ProcessInfo.processInfo.systemUptime < end {
                    worst = max(worst, drift(reference))
                    frames.insert(NSStringFromRect(window.frame))
                    try? await Task.sleep(for: .milliseconds(4))
                }
                return (worst, frames.count)
            }

            // 0. Where does the content sit while the window resizes? Snapshots mid-animation.
            for (label, expand) in [("expand", true), ("collapse", false)] {
                withAnimation(.snappy) { capsule.state.expanded = expand }
                for ms in [0, 40, 100, 200, 400] {
                    if ms > 0 { try? await Task.sleep(for: .milliseconds(ms == 40 ? 40 : ms - [0, 40, 100, 200, 400][[0, 40, 100, 200, 400].firstIndex(of: ms)! - 1])) }
                    snapshot(window, "capsule-anim-\(label)-\(ms)ms")
                }
            }
            await pump(0.4)
            if ProcessInfo.processInfo.environment["LV_UI_QA_ANIM_ONLY"] == "1" {
                report.append(entry)
                capsule.hide()
                return
            }

            // 1. Expand/collapse cycles in place.
            let start = topCentre()
            var cycleDrift: [Double] = []
            var transient = 0.0
            var distinctFrames = 0
            for _ in 0..<12 {
                capsule.state.expanded = true
                let (a, fa) = await sample(0.35, from: start)
                capsule.state.expanded = false
                let (b, fb) = await sample(0.35, from: start)
                transient = max(transient, a, b)
                distinctFrames = max(distinctFrames, fa, fb)
                cycleDrift.append(drift(start))
            }
            entry["cycleDriftMax"] = cycleDrift.max() ?? 0
            entry["cycleDriftLast"] = cycleDrift.last ?? 0
            entry["cycleTransientMax"] = transient
            entry["cycleDistinctFramesPerHalfCycleMax"] = distinctFrames

            // 2. Drag with resizes mid-drag: grab point must stay under the cursor.
            guard let region = dragViews(in: window.contentView).first else {
                entry["error"] = "no drag region"
                report.append(entry)
                return
            }
            var cursor = window.convertPoint(toScreen: region.convert(NSPoint(x: 12, y: region.bounds.midY), to: nil))
            // Slip of the grab point relative to the header (top-leading corner).
            let grab = NSPoint(x: cursor.x - window.frame.minX, y: cursor.y - window.frame.maxY)
            send(.leftMouseDown, cursor, window)
            var slip: [Double] = []
            for step in 0..<24 {
                cursor.x -= 9
                cursor.y -= 6
                send(.leftMouseDragged, cursor, window)
                if step == 4 || step == 14 { capsule.state.expanded.toggle() }
                if step == 9 { model.meetingElapsed = 3_600 } // MM:SS -> H:MM:SS widens the pill
                if step % 3 == 0 {
                    // Let animations and layout run mid-drag, sampling the grab-point slip.
                    let end = ProcessInfo.processInfo.systemUptime + 0.12
                    while ProcessInfo.processInfo.systemUptime < end {
                        slip.append(Double(hypot(cursor.x - window.frame.minX - grab.x, cursor.y - window.frame.maxY - grab.y)))
                        try? await Task.sleep(for: .milliseconds(4))
                    }
                }
                slip.append(Double(hypot(cursor.x - window.frame.minX - grab.x, cursor.y - window.frame.maxY - grab.y)))
            }
            send(.leftMouseUp, cursor, window)
            await pump(0.5)
            entry["dragSlipMax"] = slip.max() ?? 0
            entry["dragSlipFinal"] = slip.last ?? 0
            let dropped = topCentre()

            // 3. After the drop: timer ticks and expand/collapse must not move it.
            var afterDrop: [Double] = []
            for i in 0..<8 {
                model.meetingElapsed = 3_601 + Double(i)
                capsule.state.expanded.toggle()
                await pump(0.35)
                afterDrop.append(drift(dropped))
            }
            capsule.state.expanded = false
            await pump(0.4)
            afterDrop.append(drift(dropped))
            entry["afterDropDriftMax"] = afterDrop.max() ?? 0

            // 4. Drop far outside every screen: the capsule must end up on a visible screen.
            let union = NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
            cursor = window.convertPoint(toScreen: region.convert(NSPoint(x: 12, y: region.bounds.midY), to: nil))
            send(.leftMouseDown, cursor, window)
            for _ in 0..<6 {
                cursor.x += union.width / 4
                cursor.y += union.height / 4
                send(.leftMouseDragged, cursor, window)
            }
            send(.leftMouseUp, cursor, window)
            await pump(0.5)
            capsule.state.expanded = true
            await pump(0.4)
            let onScreen = NSScreen.screens.contains { $0.visibleFrame.insetBy(dx: -1, dy: -1).contains(window.frame) }
            entry["offscreenDropVisible"] = onScreen
            entry["finalFrame"] = rectDict(window.frame)
            entry["screens"] = NSScreen.screens.map { rectDict($0.visibleFrame) }
            capsule.state.expanded = false
            await pump(0.4)
            // 5. Hover through the controller with a QA pointer (the real cursor can't be moved
            //    here): spurious exits while inside, entry from every edge, drag during the
            //    hover animation, release inside vs outside.
            var pointer = NSPoint.zero
            var buttons = 0
            capsule.pointerLocationForQA = { pointer }
            capsule.mouseButtonsForQA = { buttons }
            defer {
                capsule.pointerLocationForQA = nil
                capsule.mouseButtonsForQA = nil
            }
            // Drags the capsule's header to put its top-leading corner at `target`.
            func dragHeader(to target: NSPoint) async {
                guard let r = dragViews(in: window.contentView).first else { return }
                var c = window.convertPoint(toScreen: r.convert(NSPoint(x: 12, y: r.bounds.midY), to: nil))
                let offset = NSPoint(x: c.x - window.frame.minX, y: c.y - window.frame.maxY)
                let goal = NSPoint(x: target.x + offset.x, y: target.y + offset.y)
                send(.leftMouseDown, c, window)
                for i in 1...10 {
                    let t = CGFloat(i) / 10
                    send(.leftMouseDragged, NSPoint(x: c.x + (goal.x - c.x) * t, y: c.y + (goal.y - c.y) * t), window)
                }
                c = goal
                send(.leftMouseUp, c, window)
                await pump(0.6)
            }
            capsule.state.expanded = false
            await pump(0.6)
            let mainVisible = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
            await dragHeader(to: NSPoint(x: mainVisible.midX - 60, y: mainVisible.midY + 100))
            entry["hoverTestsStartFrame"] = rectDict(window.frame)
            var flips = 0
            var last = capsule.state.expanded
            func watch(_ seconds: Double) async {
                let end = ProcessInfo.processInfo.systemUptime + seconds
                while ProcessInfo.processInfo.systemUptime < end {
                    if capsule.state.expanded != last { flips += 1; last = capsule.state.expanded }
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            var edgeResults: [String: Any] = [:]
            for (edge, inset) in [("left", NSPoint(x: 1, y: -16)), ("right", NSPoint(x: -1, y: -16)), ("top", NSPoint(x: 40, y: -1)), ("bottom", NSPoint(x: 40, y: -31))] {
                capsule.state.expanded = false
                await pump(0.6)
                let small = window.frame
                pointer = NSPoint(x: (inset.x > 0 || edge == "top" || edge == "bottom" ? small.minX : small.maxX) + inset.x, y: small.maxY + inset.y)
                flips = 0; last = capsule.state.expanded
                capsule.hoverChanged(true)
                await watch(0.05)
                // Spurious exit/enter churn while the panel resizes under a still pointer.
                for _ in 0..<5 { capsule.hoverChanged(false); await watch(0.03); capsule.hoverChanged(true); await watch(0.03) }
                capsule.hoverChanged(false)
                await watch(1.0)
                let big = window.frame
                edgeResults[edge] = [
                    "flipsWhileInside": flips,
                    "expandedAfter": capsule.state.expanded,
                    "pointerInsideExpanded": big.contains(pointer),
                    "headerMoved": Double(hypot(big.minX - small.minX, big.maxY - small.maxY)),
                ]
                // Leave for real: exactly one collapse.
                pointer = NSPoint(x: big.maxX + 40, y: big.minY - 40)
                flips = 0
                capsule.hoverChanged(false)
                await watch(1.0)
                (edgeResults[edge] as? [String: Any]).map { var e = $0; e["flipsAfterLeaving"] = flips; e["collapsedAfterLeaving"] = !capsule.state.expanded; edgeResults[edge] = e }
            }
            entry["hoverEdges"] = edgeResults

            // Drag starting while the hover expand animates; hover events during the drag
            // are ignored; release outside -> collapses only after the grace period.
            capsule.state.expanded = false
            await pump(0.6)
            let region2 = dragViews(in: window.contentView).first
            if let region2 {
                var c = window.convertPoint(toScreen: region2.convert(NSPoint(x: 12, y: region2.bounds.midY), to: nil))
                pointer = c
                capsule.hoverChanged(true)
                buttons = 1
                send(.leftMouseDown, c, window)
                let grab2 = NSPoint(x: c.x - window.frame.minX, y: c.y - window.frame.maxY)
                var slip2 = 0.0
                flips = 0; last = capsule.state.expanded
                for step in 0..<20 {
                    c.x += 7; c.y -= 5
                    pointer = c
                    send(.leftMouseDragged, c, window)
                    if step % 4 == 0 { capsule.hoverChanged(false) } // ignored while dragging
                    if step == 10 { model.meetingElapsed += 1 }
                    await watch(0.03)
                    slip2 = max(slip2, Double(hypot(c.x - window.frame.minX - grab2.x, c.y - window.frame.maxY - grab2.y)))
                }
                buttons = 0
                send(.leftMouseUp, c, window)
                entry["dragDuringHoverSlipMax"] = slip2
                entry["dragDuringHoverFlips"] = flips
                // Release inside: stays expanded.
                await watch(1.0)
                entry["releaseInsideStaysExpanded"] = capsule.state.expanded
                // Pointer leaves: collapses once.
                flips = 0
                pointer = NSPoint(x: window.frame.maxX + 50, y: window.frame.minY - 50)
                capsule.hoverChanged(false)
                await watch(1.0)
                entry["leaveAfterDragCollapsed"] = !capsule.state.expanded
                entry["leaveAfterDragFlips"] = flips

                // Release with the pointer outside the panel (fast flick): stays expanded during
                // the post-drop grace, then collapses once.
                capsule.hoverChanged(true)
                await pump(0.5)
                var c2 = window.convertPoint(toScreen: region2.convert(NSPoint(x: 12, y: region2.bounds.midY), to: nil))
                pointer = c2
                buttons = 1
                send(.leftMouseDown, c2, window)
                for _ in 0..<5 { c2.x -= 10; send(.leftMouseDragged, c2, window) }
                pointer = NSPoint(x: window.frame.maxX + 80, y: window.frame.minY - 80)
                buttons = 0
                send(.leftMouseUp, c2, window)
                flips = 0; last = capsule.state.expanded
                await watch(0.2)
                entry["releaseOutsideExpandedDuringGrace"] = capsule.state.expanded
                await watch(1.2)
                entry["releaseOutsideCollapsed"] = !capsule.state.expanded
                entry["releaseOutsideFlips"] = flips
            }

            // Controls are outside the drag region: hit-test the lower rows of the expanded capsule.
            capsule.state.expanded = true
            await pump(0.6)
            if let content = window.contentView {
                var controlHits: [String] = []
                for fy in [0.45, 0.65, 0.85] {
                    for fx in [0.15, 0.5, 0.85] {
                        let p = NSPoint(x: content.bounds.width * fx, y: content.bounds.height * (1 - fy))
                        let hit = content.hitTest(p)
                        controlHits.append(hit is PanelDragRegion.DragView ? "drag" : "other")
                    }
                }
                entry["lowerRowsHitDragRegion"] = controlHits.filter { $0 == "drag" }.count
                let headerHit = content.hitTest(NSPoint(x: 20, y: content.bounds.height - 14))
                entry["headerIsDragRegion"] = headerHit is PanelDragRegion.DragView
                snapshot(window, "capsule-expanded-final")
            }
            capsule.state.expanded = false
            await pump(0.6)
            entry["isKeyAfter"] = window.isKeyWindow
            entry["appActive"] = NSApp.isActive
            entry["visibleAfter"] = window.isVisible
            report.append(entry)
            capsule.hide()
        }

        func overlay(_ name: String, window: NSWindow?, dragClick: Bool) async {
            guard let window else {
                report.append(["overlay": name, "error": "not shown"])
                return
            }
            var entry: [String: Any] = [
                "overlay": name,
                "frame": rectDict(window.frame),
                "sharingTypeNone": window.sharingType == .none,
                "canBecomeKey": window.canBecomeKey,
                "appActiveBefore": NSApp.isActive,
            ]
            snapshot(window, "overlay-\(name)")
            let regions = dragViews(in: window.contentView)
            entry["dragRegions"] = regions.count
            if let region = regions.first {
                let before = window.frame
                let point = region.convert(NSPoint(x: region.bounds.midX, y: region.bounds.midY), to: nil)
                var screen = window.convertPoint(toScreen: point)
                send(.leftMouseDown, screen, window)
                for _ in 0..<8 {
                    screen.x -= 25
                    screen.y -= 15
                    send(.leftMouseDragged, screen, window)
                }
                send(.leftMouseUp, screen, window)
                await pump()
                entry["dragDelta"] = ["dx": window.frame.minX - before.minX, "dy": window.frame.maxY - before.maxY]
                if name.hasPrefix("capsule-recording") {
                    // The dropped position must survive a hover expand/collapse.
                    model.capsule?.state.expanded.toggle()
                    await pump()
                    model.capsule?.state.expanded.toggle()
                    await pump()
                    entry["afterResizeDelta"] = ["dx": window.frame.minX - before.minX, "dy": window.frame.maxY - before.maxY]
                }
                snapshot(window, "overlay-\(name)-dragged")
            }
            entry["isKeyAfterDrag"] = window.isKeyWindow
            report.append(entry)
        }

        func send(_ type: NSEvent.EventType, _ screen: NSPoint, _ window: NSWindow) {
            let local = window.convertPoint(fromScreen: screen)
            guard let event = NSEvent.mouseEvent(with: type, location: local, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { return }
            window.sendEvent(event)
        }

        // MARK: Helpers

        func snapshot(_ window: NSWindow, _ name: String) {
            window.displayIfNeeded()
            guard let view = window.contentView?.superview ?? window.contentView else { return }
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("\(name).png"))
        }

        func scrollViews(in view: NSView?) -> [NSScrollView] {
            guard let view else { return [] }
            var result: [NSScrollView] = []
            if let sv = view as? NSScrollView { result.append(sv) }
            for sub in view.subviews { result += scrollViews(in: sub) }
            return result
        }

        func dragViews(in view: NSView?) -> [PanelDragRegion.DragView] {
            guard let view else { return [] }
            var result: [PanelDragRegion.DragView] = []
            if let d = view as? PanelDragRegion.DragView { result.append(d) }
            for sub in view.subviews { result += dragViews(in: sub) }
            return result
        }

        func scrollAll(_ window: NSWindow, toBottom: Bool) {
            for sv in scrollViews(in: window.contentView) {
                guard let doc = sv.documentView else { continue }
                let y = toBottom ? (doc.isFlipped ? max(0, doc.frame.height - sv.contentView.bounds.height) : 0)
                                 : (doc.isFlipped ? 0 : max(0, doc.frame.height - sv.contentView.bounds.height))
                sv.contentView.scroll(to: NSPoint(x: sv.contentView.bounds.minX, y: y))
                sv.reflectScrolledClipView(sv.contentView)
            }
        }

        func sizeDict(_ s: NSSize) -> [String: Double] { ["w": s.width, "h": s.height] }
        func rectDict(_ r: NSRect) -> [String: Double] { ["x": r.minX, "y": r.minY, "w": r.width, "h": r.height] }
        func frameDict(_ w: NSWindow) -> [String: Any] {
            ["frame": rectDict(w.frame), "content": sizeDict(contentSize(w))]
        }
    }
}
#endif
