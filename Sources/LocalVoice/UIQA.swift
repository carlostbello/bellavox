#if DEBUG
import AppKit
import LVCore
import LVDictation
import LVModelAssets
import LVOverlay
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
    static func runIfRequested(_ model: AppModel, captureMenu: @escaping (URL) -> Void) {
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
            let runner = Runner(model: model, out: out, captureMenu: captureMenu)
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
        let captureMenu: (URL) -> Void
        var report: [[String: Any]] = []

        init(model: AppModel, out: URL, captureMenu: @escaping (URL) -> Void) {
            self.model = model
            self.out = out
            self.captureMenu = captureMenu
        }

        func pump(_ seconds: Double = 0.6) async {
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
        }

        func run() async {
            if ProcessInfo.processInfo.environment["LV_UI_QA_ONLY"] == "status-menu" {
                model.openSettings()
                await pump(1.2)
                captureMenu(out.appendingPathComponent("status-menu.png"))
                return
            }
            if ProcessInfo.processInfo.environment["LV_UI_QA_ONLY"] == "window-sharing" {
                await checkSetupAndDemoMode()
                let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                try? data?.write(to: out.appendingPathComponent("report.json"))
                return
            }
            if ProcessInfo.processInfo.environment["LV_UI_QA_ONLY"] == "audio-settings" {
                await checkAudioSettings()
                return
            }
            if ProcessInfo.processInfo.environment["LV_UI_QA_ONLY"] == "model-downloads" {
                await checkModelDownloads()
                return
            }
            await UIQA.seed(model)
            await model.reloadHistory()
            await pump(1)
            // Close the automatically opened setup assistant; it is captured explicitly below.
            model.windows.close(id: AppModel.onboardingWindowID)
            await pump()

            if ProcessInfo.processInfo.environment["LV_UI_QA_ONLY"] == "capsule" {
                await checkHUDMotion()
                await checkCapsuleStability()
            await checkCapsuleRightCorner()
                await checkCapsuleRightCorner()
                let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                try? data?.write(to: out.appendingPathComponent("report.json"))
                return
            }
            await checkNoAccessibilityMode()

            await checkDesktop()
            await checkOnboarding()
            await checkModelDownloads()
            model.windows.close(id: WindowManager.mainID)
            await pump()
            await checkOverlays()
            await checkHUDMotion()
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

        func checkAudioSettings() async {
            await pump(1)
            model.windows.close(id: AppModel.onboardingWindowID)
            model.openSettings()
            await pump()
            guard let window = model.windows.window(id: WindowManager.mainID) else { return }
            window.setContentSize(NSSize(width: 1160, height: 720))
            window.center()
            model.windows.navigation.select(.general, anchor: "Microphone input")
            await pump(0.35)
            snapshot(window, "settings-microphone-ready")

            let original = model.settings
            model.settings.releaseMicrophoneWhileIdle = true
            model.settings.microphoneUID = "uiqa-disconnected"
            model.settings.microphoneName = "Studio Display Microphone"
            await pump(0.35)
            snapshot(window, "settings-microphone-released")

            model.settings.soundEffects = false
            model.settings.soundTheme = .soft
            model.windows.navigation.select(.general, anchor: "Sound effects")
            await pump(0.35)
            snapshot(window, "settings-sounds")

            let realDevices = model.microphoneDevices
            model.settings = original
            model.setMicrophoneDevicesForQA(.bluetoothFixture)
            model.windows.navigation.select(.general, anchor: "Microphone input")
            await pump(0.35)
            snapshot(window, "settings-microphone-bluetooth")
            model.setMicrophoneDevicesForQA(realDevices)
            await model.flushSettingsWrites()
        }

        func checkDesktop() async {
            await checkWindow(WindowManager.mainID, name: "desktop-meetings", open: { self.model.openMeetings() })
            guard let window = model.windows.window(id: WindowManager.mainID) else { return }
            window.setContentSize(NSSize(width: 980, height: 760))
            window.center()
            for pane in DesktopPane.allCases where pane != .meetings {
                model.openDesktop(pane)
                await pump(0.35)
                snapshot(window, "desktop-\(pane.rawValue.lowercased().replacingOccurrences(of: " ", with: "-"))")
            }

            model.openSettings()
            model.windows.navigation.settingsAnchor = "Words on screen"
            await pump(0.35)
            snapshot(window, "desktop-general-dictation-vocabulary")
            model.windows.navigation.settingsAnchor = nil

            await pump(0.25)
            captureMenu(out.appendingPathComponent("status-menu.png"))
            model.windows.navigation.searchOpen = true
            await pump(0.35)
            snapshot(window, "desktop-settings-search")
            model.windows.navigation.searchOpen = false

            if let scroll = scrollViews(in: window.contentView).first, let document = scroll.documentView {
                let travel = max(0, document.frame.height - scroll.contentView.bounds.height)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: travel / 2))
                scroll.reflectScrolledClipView(scroll.contentView)
                await pump(0.25)
                snapshot(window, "desktop-general-scrolled")
                scrollAll(window, toBottom: true)
                await pump(0.25)
                snapshot(window, "desktop-general-bottom")
                scrollAll(window, toBottom: false)
            }

            for (sheet, name) in [(DesktopSheet.vocabulary, "vocabulary"), (.appRules, "app-rules"), (.meetingSettings, "meeting-settings"), (.shortcutMode, "shortcut-mode"), (.models, "speech-models")] {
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
            // Drive a successful check without racing the real permission poll.
            model.onboarding.setupReadyForQA = true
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
            model.onboarding.setupReadyForQA = nil
        }

        func checkModelDownloads() async {
            await pump()
            model.onboarding.setupReadyForQA = false
            let installed = SpeechModelState.installed(model.modelSize(.asr))
            let asrBytes: Int64 = 464_413_247
            let allBytes: Int64 = 719_663_541
            let transferring = ModelDownloader.Progress(
                kind: .asr, stage: .downloading, bytes: 173_400_000, total: asrBytes,
                overallBytes: 173_400_000, overallTotal: allBytes
            )
            let scenarios: [(String, SpeechModelState, SpeechModelState)] = [
                ("available", .missing, .missing),
                ("downloading", .downloading(transferring), .queued),
                ("verifying", .verifying, .queued),
                ("error", .error("Could not reach the model server. Check your connection, then retry. Download progress is kept."), .missing),
                ("installed", installed, .installed(model.modelSize(.diarizer))),
            ]
            model.openOnboarding()
            model.onboarding.step = .setup
            for (name, asr, diarizer) in scenarios {
                model.modelStatesForQA = [.asr: asr, .diarizer: diarizer]
                await pump(0.35)
                if let window = model.windows.window(id: AppModel.onboardingWindowID) {
                    snapshot(window, "onboarding-model-\(name)")
                }
            }
            model.windows.close(id: AppModel.onboardingWindowID)
            model.openSpeechModels()
            for (name, asr, diarizer) in scenarios {
                model.modelStatesForQA = [.asr: asr, .diarizer: diarizer]
                await pump(0.35)
                if let sheet = model.windows.window(id: WindowManager.mainID)?.attachedSheet {
                    snapshot(sheet, "speech-models-\(name)")
                }
            }
            model.windows.navigation.sheet = nil
            model.onboarding.setupReadyForQA = nil
            model.modelStatesForQA = nil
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
            capsule.showOffer(app: "Zoom", event: "Quarterly planning sync with a very long calendar event title that keeps going")
            await pump()
            await overlay("capsule-offer", window: capsule.panelForQA)
            if let first = try? await model.services.meetingStore.list().first {
                capsule.showFinished(first.id, title: UIQA.longTitle, duration: 3_725, callEnded: true, warning: "System audio stopped for 2 minutes; the other side may be missing from the transcript.")
                await pump()
                await overlay("capsule-finished", window: capsule.panelForQA)
            }
            capsule.hide()

            model.openPasteLastPicker()
            await pump(1.2)
            let picker = model.pasteLastPicker?.panelForQA
            await overlay("paste-last-picker", window: picker)
            if let picker {
                let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
                if let visible = screen?.visibleFrame {
                    report.append(["check": "picker-center", "centeredOnPointerDisplay": abs(visible.midX - picker.frame.midX) < 1 && abs(visible.midY - picker.frame.midY) < 1])
                }
            }
            model.pasteLastPicker?.close()

            model.hud?.update(.held(.focusChanged))
            await pump()
            await overlay("hud-held", window: model.hud?.panelForQA)
            model.hud?.update(.idle)
        }

        func checkHUDMotion() async {
            guard let hud = model.hud else { return }
            let window = hud.panelForQA
            defer {
                hud.levelForQA = nil
                hud.update(.idle)
            }
            hud.setEnhanced(true)
            defer { hud.setEnhanced(model.enhancedModeActive) }
            hud.levelForQA = 0
            hud.update(.recording(mode: .pushToTalk, muted: false))
            await pump(0.04)
            snapshot(window, "hud-enter-40ms")
            await pump(0.06)
            snapshot(window, "hud-enter-100ms")
            await pump()
            let initialFrame = window.frame
            for (label, level): (String, Float) in [("quiet", 0), ("soft", 0.015), ("loud", 0.1)] {
                hud.levelForQA = level
                await pump(0.2)
                snapshot(window, "hud-recording-\(label)")
            }
            hud.update(.transcribing)
            await pump(0.35)
            snapshot(window, "hud-processing")
            hud.update(.delivered)
            await pump(0.035)
            snapshot(window, "hud-done")
            await pump(OverlayMotion.doneHold)
            let orderedDuringExit = window.isVisible
            snapshot(window, "hud-done-wipe")
            await pump()
            let orderedAfterDone = window.isVisible

            hud.update(.failed("capture.microphonePermissionDenied"))
            await pump(0.35)
            snapshot(window, "hud-failed")
            let stayedForFailure = window.isVisible
            await pump()
            let orderedAfterFailure = window.isVisible

            hud.update(.recording(mode: .pushToTalk, muted: false))
            await pump(0.35)
            hud.update(.idle)
            await pump(0.055)
            hud.update(.transcribing)
            await pump()
            report.append([
                "overlay": "hud-motion",
                "frame": rectDict(window.frame),
                "fixedSize": window.frame.size == HUDPlacement.canvas && window.frame.size == initialFrame.size,
                "orderedDuringExit": orderedDuringExit,
                "orderedAfterDone": orderedAfterDone,
                "stayedForFailure": stayedForFailure,
                "orderedAfterFailure": orderedAfterFailure,
                "reentryVisible": window.isVisible,
                "ignoresMouseEvents": window.ignoresMouseEvents,
                "canBecomeKey": window.canBecomeKey,
            ])
        }

        /// Runs hover with a synthetic pointer and drags through the real window and native
        /// region. The transparent canvas is fixed, so hit tests use the visible plate bounds.
        /// Right corners mirror the column (Hex panel.rs `items_end`): the compact header must
        /// sit inside the plate, and expanding must keep it at the same right edge.
        func checkCapsuleRightCorner() async {
            guard let capsule = model.capsule else { return }
            let previousMeeting = model.meetingState
            defer {
                capsule.pointerLocationForQA = nil
                capsule.levelsForQA = [:]
                capsule.hide()
                model.meetingState = previousMeeting
            }
            var pointer = NSPoint(x: -20_000, y: -20_000)
            capsule.pointerLocationForQA = { pointer }
            capsule.levelsForQA = [.microphone: 0.3, .systemAudio: 0.12]
            model.meetingState = .recording(MeetingID(), activeSources: [.microphone, .systemAudio], issues: [])
            model.meetingElapsed = 754
            capsule.showRecording()
            await pump()
            guard let window = capsule.panelForQA, let screen = window.screen ?? NSScreen.main else { return }
            capsule.state.anchor = .topTrailing
            window.setFrameOrigin(CapsulePlacement.Anchor.topTrailing.restingCanvas(in: screen.visibleFrame))
            await pump()
            guard let compact = capsule.plateForQA else { return }
            snapshot(window, "capsule-right-collapsed")
            pointer = CGPoint(x: compact.midX, y: compact.midY)
            for ms in [40, 100, 200] {
                await pump(ms == 40 ? 0.04 : 0.06)
                snapshot(window, "capsule-right-expand-\(ms)ms")
            }
            await pump(0.4)
            snapshot(window, "capsule-right-expanded")
            let expanded = capsule.plateForQA
            report.append([
                "overlay": "capsule-right-corner",
                "rightEdgeStayedPut": expanded?.maxX == compact.maxX,
                "expanded": capsule.state.expanded,
            ])
        }

        func checkCapsuleStability() async {
            guard let capsule = model.capsule else { return }
            let previousMeeting = model.meetingState
            let previousElapsed = model.meetingElapsed
            defer {
                capsule.pointerLocationForQA = nil
                capsule.levelsForQA = [:]
                capsule.hide()
                model.meetingState = previousMeeting
                model.meetingElapsed = previousElapsed
            }
            var pointer = NSPoint(x: -20_000, y: -20_000)
            capsule.pointerLocationForQA = { pointer }
            capsule.levelsForQA = [.microphone: 0.3, .systemAudio: 0.12]
            model.meetingState = .recording(MeetingID(), activeSources: [.microphone, .systemAudio], issues: [])
            model.meetingElapsed = 3_590
            capsule.showRecording()
            await pump()
            guard let window = capsule.panelForQA, let compact = capsule.plateForQA else { return }
            let canvas = window.frame
            var entry: [String: Any] = ["overlay": "capsule-stability"]
            snapshot(window, "capsule-hover-collapsed")
            var measuredFrames = Set<CGRect>()
            for (label, hovering) in [("expand", true), ("collapse", false)] {
                pointer = hovering ? CGPoint(x: compact.midX, y: compact.midY) : CGPoint(x: canvas.maxX + 40, y: canvas.maxY + 40)
                var last = 0
                for ms in [0, 40, 100, 200, 400] {
                    if ms > last { await pump(Double(ms - last) / 1_000) }
                    last = ms
                    measuredFrames.insert(window.frame)
                    snapshot(window, "capsule-anim-\(label)-\(ms)ms")
                }
                if hovering, let expanded = capsule.plateForQA {
                    entry["expandedOnHover"] = capsule.state.expanded && expanded.size.width > compact.size.width
                    entry["initialHeaderStayedPut"] = expanded.minX == compact.minX && expanded.maxY == compact.maxY
                    entry["expandedPlateContainsPointer"] = expanded.contains(pointer)
                    snapshot(window, "capsule-hover-expanded")
                }
            }
            await pump(0.25)
            let resting = capsule.plateForQA
            entry["collapsedOnExit"] = !capsule.state.expanded && resting == compact
            entry["compactPlate"] = rectDict(compact)
            if let resting { entry["restingAfterExit"] = rectDict(resting) }
            entry["fixedFrameCountDuringHover"] = measuredFrames.count

            if ProcessInfo.processInfo.environment["LV_UI_QA_ANIM_ONLY"] != "1",
               let region = dragViews(in: window.contentView).first {
                var cursor = window.convertPoint(toScreen: region.convert(NSPoint(x: 12, y: region.bounds.midY), to: nil))
                pointer = cursor
                await pump(0.35)
                let grab = NSPoint(x: cursor.x - window.frame.minX, y: cursor.y - window.frame.maxY)
                send(.leftMouseDown, cursor, window)
                var slip = 0.0
                for step in 0..<16 {
                    cursor.x -= 12
                    cursor.y -= 6
                    pointer = cursor
                    send(.leftMouseDragged, cursor, window)
                    if step == 8 { model.meetingElapsed = 3_600 }
                    await pump(0.018)
                    slip = max(slip, hypot(cursor.x - window.frame.minX - grab.x, cursor.y - window.frame.maxY - grab.y))
                }
                let released = capsule.plateForQA
                send(.leftMouseUp, cursor, window)
                let immediate = capsule.plateForQA
                await pump(0.75)
                let landed = capsule.plateForQA
                entry["dragSlipMax"] = slip
                entry["releaseMotionMatchedSetting"] = OverlayPanel.reduceMotion ? released != immediate : released == immediate
                entry["landedAtVisibleCorner"] = landed != released && landed.map { plate in
                    NSScreen.screens.contains { screen in
                        let bounds = screen.visibleFrame
                        let horizontal = min(plate.minX - bounds.minX, bounds.maxX - plate.maxX)
                        let vertical = min(plate.minY - bounds.minY, bounds.maxY - plate.maxY)
                        return bounds.contains(plate) && horizontal == CapsulePlacement.cornerMargin && vertical == CapsulePlacement.cornerMargin
                    }
                } == true
                entry["canvasRemainedFixedSize"] = window.frame.size == CapsulePlacement.canvas
                snapshot(window, "capsule-drag-landed")
            }

            capsule.hide()
            await pump(0.04)
            entry["orderedDuringExit"] = window.isVisible
            capsule.showRecording()
            await pump(0.45)
            entry["reentryVisible"] = window.isVisible
            entry["isKeyAfter"] = window.isKeyWindow
            capsule.hide()
            await pump()
            entry["orderedAfterExit"] = window.isVisible
            report.append(entry)
        }

        func overlay(_ name: String, window: NSWindow?) async {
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
