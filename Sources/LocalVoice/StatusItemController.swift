import AppKit
import LVCapture
import LVCore
import LVAppUI
import LVStorage
import Observation

// Hex src/macos_rune/status_item.rs and status_item/vocabulary_menu.rs.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let model: AppModel
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu(title: Brand.name)
    private let models = NSMenu(title: "Speech Model")
    private let recent = NSMenu(title: "Copy Recent Dictation")
    private let vocabulary = NSMenu(title: "Vocabulary")
    private let sections = NSMenu(title: "Copy Section")
    private let annotationItem = NSMenuItem(title: "Annotate Screenshot…", action: #selector(openAnnotation), keyEquivalent: "")
    private var items: [StatusMenu.Row: NSMenuItem] = [:]
    private var displayed: [StatusMenu.Row: StatusMenu.Item] = [:]
    private var actions: [ObjectIdentifier: () -> Void] = [:]
    private var meeting: MeetingHeader?
    private var lastTranscript: MeetingID?
    private var events: [MeetingCalendarContext]?
    private var lastAudio: URL?
    private var chapters: [MeetingChapter] = []
    private var timer: Timer?
    private var refresh: Task<Void, Never>?
    private var tracking = false
    private var icon: BrandMenuState?
    private var modelItem: NSMenuItem?
    private var noModels: NSMenuItem?
    private var preparingModel: NSMenuItem?
    private var cancelPreparation: NSMenuItem?
    private var preparationError: NSMenuItem?
    private var shownTerms: [String]?
    private var shownChapters: (id: MeetingID, chapters: [MeetingChapter])?

    init(model: AppModel) {
        self.model = model
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        for (index, row) in StatusMenu.order.enumerated() {
            let item = row.isDivider ? NSMenuItem.separator() : NSMenuItem(title: "", action: #selector(select(_:)), keyEquivalent: "")
            if !row.isDivider { item.target = self }
            item.tag = index
            menu.addItem(item)
            items[row] = item
        }
        for (row, submenu) in [(StatusMenu.Row.speechModel, models), (.copyRecent, recent), (.vocabulary, vocabulary), (.copySection, sections)] {
            submenu.autoenablesItems = false
            items[row]?.submenu = submenu
        }
        annotationItem.target = self
        if let settings = items[.settings] {
            menu.insertItem(annotationItem, at: menu.index(of: settings))
        }
        statusItem.menu = menu
        updateIcon()
        updateRows()
        observeMenuSources()
        buildModelRows()
        observeRows()
    }

    var isAvailable: Bool { statusItem.button != nil && statusItem.isVisible }

    private func updateIcon() {
        let state: BrandMenuState = model.startingMeeting || model.isMeetingRecording || model.isMeetingStopping
            ? .recording : .ready
        guard state != icon else { return }
        icon = state
        statusItem.button?.image = Brand.menuImages[state] ?? Brand.mark
        statusItem.button?.setAccessibilityLabel(state == .recording ? "BellaVox is recording a meeting" : Brand.name)
    }

    private var meetingStatus: StatusMenu.Meeting {
        if model.isMeetingStopping { return .stopping }
        if model.startingMeeting { return .starting }
        guard case .recording(let id, let sources, _) = model.meetingState else {
            return model.menuTranscribingMeeting == nil ? .idle : .transcribing
        }
        let title = meeting?.id == id ? meeting?.title ?? "Meeting" : "Meeting"
        let elapsed = model.meetingStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        return .recording(title: title, elapsed: ElapsedFormat.string(elapsed), muted: model.meetingMicMuted,
                          silent: model.sourceHealth(.microphone) == .silent,
                          canMute: sources.contains(.microphone), hasSections: meeting?.id == id && !chapters.isEmpty)
    }

    private func updateRows() {
        var state = StatusMenu()
        let now = Date()
        state.events = events?.map { event in
            let format = Date.FormatStyle(date: .omitted, time: .shortened)
            let range = "\(event.start.formatted(format))–\(event.end.formatted(format))"
            let day: String
            if Calendar.current.isDateInToday(event.start) {
                day = ""
            } else if Calendar.current.isDateInTomorrow(event.start) {
                day = "Tomorrow "
            } else {
                day = event.start.formatted(.dateTime.weekday(.abbreviated)) + " "
            }
            let prefix = event.start <= now ? "Now · " : day
            return StatusMenu.Event("\(prefix)\(range)  \(event.title)", canJoin: event.joinURL.map(AppModel.isOpenableJoinURL) ?? false)
        }
        state.meeting = meetingStatus
        state.dictation = model.isDictating ? .recording : model.dictationState.isBusy ? .processing : .idle
        state.listenerRunning = model.asrStatus == .ready && model.microphonePermission == .granted
            && !model.removingModels.contains(.asr) && !model.shortcutsPaused
        state.pasteLastBound = model.settings.hotkey.pasteLastPickerShortcut
        state.hasHistory = !recentDictations.isEmpty
        state.audioCopyEnabled = model.settings.retainDictationAudio && model.settings.desktopLabs[.copyAudio]
        state.hasAudio = lastAudio != nil
        state.labs = model.settings.desktopLabs
        annotationItem.isHidden = !model.settings.desktopLabs[.annotate]
        state.paused = model.shortcutsPaused
        for row in StatusMenu.order {
            apply(state[row], to: row)
            guard let item = items[row], !row.isDivider else { continue }
            let key = state.keyEquivalent(for: row) ?? ""
            if item.keyEquivalent != key {
                item.keyEquivalent = key
                item.keyEquivalentModifierMask = row == .pasteLast ? [.option, .shift] : [.command]
            }
        }
        if statusItem.isVisible != state.iconShown {
            statusItem.isVisible = state.iconShown
            model.windows.statusItemAvailable = statusItem.isVisible
            model.windows.applyActivationPolicy()
        }
        updateIcon()
        updateTimerTitle()
    }

    private func updateTimerTitle() {
        let title: String
        if !model.settings.desktopLabs[.hideMeetingTimer], let started = model.meetingStartedAt,
           model.isMeetingRecording || model.isMeetingStopping {
            title = " \(ElapsedFormat.string(Date().timeIntervalSince(started)))"
        } else {
            title = ""
        }
        if statusItem.button?.title != title {
            statusItem.button?.imagePosition = .imageLeading
            statusItem.button?.title = title
        }
    }

    private func apply(_ value: StatusMenu.Item, to row: StatusMenu.Row) {
        guard let item = items[row], displayed[row] != value else { return }
        let old = displayed.updateValue(value, forKey: row)
        if !row.isDivider, old?.title != value.title { item.title = value.title }
        if old?.visible != value.visible { item.isHidden = !value.visible }
        if old?.enabled != value.enabled { item.isEnabled = value.enabled }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        updateRows()
        rebuildSubmenus()
        refreshContents()
    }

    func menuWillOpen(_ menu: NSMenu) {
        tracking = true
    }

    func menuDidClose(_ menu: NSMenu) {
        tracking = false
    }

    private func updateTimer() {
        guard model.isMeetingRecording || model.isMeetingStopping else {
            timer?.invalidate()
            timer = nil
            return
        }
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateTimerTitle()
                if self.tracking {
                    var state = StatusMenu()
                    state.meeting = self.meetingStatus
                    self.apply(state[.meetingStatus], to: .meetingStatus)
                }
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func observeMenuSources() {
        withObservationTracking {
            _ = model.activeMeetingID
            _ = model.meetingsRevision
            _ = model.calendarAccess
            _ = model.settings.desktopLabs
            _ = model.settings.retainDictationAudio
            _ = model.settings.historyRetentionDays
            _ = model.history
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeMenuSources() }
        }
        refreshContents()
    }

    private func refreshContents() {
        refresh?.cancel()
        let current = model.activeMeetingID
        refresh = Task { [weak self, model] in
            let now = Date()
            let calendarEnabled = model.calendarAccess == .granted && model.settings.desktopLabs[.upcoming]
            async let calendar = calendarEnabled
                ? model.services.calendarMonitor.upcomingMeetings(now: now, horizon: 2 * 24 * 60 * 60)
                : []
            let audio = await Self.recentAudio(model)
            let headers = ((try? await model.services.meetingStore.list()) ?? []).sorted { $0.createdAt > $1.createdAt }
            let active = headers.first { $0.id == current }
            var latest: MeetingID?
            for header in headers where header.id != current {
                guard !Task.isCancelled else { return }
                if model.readyTranscripts.contains(header.id) || model.draftTranscripts.contains(header.id) {
                    latest = header.id
                    break
                }
                if let doc = try? await model.loadDocument(header.id), doc.hasAnyTranscript {
                    latest = header.id
                    break
                }
            }
            let upcoming = await calendar.filter { $0.end > now }
                .sorted { $0.start < $1.start }.prefix(StatusMenu.calendarLimit)
            guard !Task.isCancelled, let self else { return }
            self.events = calendarEnabled ? Array(upcoming) : nil
            self.lastAudio = audio
            self.meeting = active
            self.chapters = active.map { model.intelligencePending.contains($0.id) ? [] : $0.chapters ?? [] } ?? []
            self.lastTranscript = latest
            self.updateRows()
            if self.tracking { self.rebuildSections() }
        }
    }

    private func clear(_ submenu: NSMenu) {
        for item in submenu.items { actions.removeValue(forKey: ObjectIdentifier(item)) }
        submenu.removeAllItems()
    }

    private func add(_ title: String, to submenu: NSMenu, action: @escaping () -> Void) -> NSMenuItem {
        let item = submenu.addItem(withTitle: title, action: #selector(selectDynamic(_:)), keyEquivalent: "")
        item.target = self
        actions[ObjectIdentifier(item)] = action
        return item
    }

    private func rebuildSubmenus() {
        clear(recent)
        for entry in recentDictations {
            _ = add(StatusMenu.recentTitle(entry.finalText), to: recent) { [model] in
                Task { await model.copy(text: entry.finalText) }
            }
        }
        rebuildVocabulary()
        updateModels()
        rebuildSections()
    }

    private var recentDictations: [DictationEntry] {
        let days = model.settings.historyRetentionDays
        guard model.settings.desktopLabs[.recent], days != DictationRetention.off else { return [] }
        let cutoff = RetentionManager.cutoff(days: days, now: Date()) ?? .distantPast
        return Array(model.history.lazy.filter {
            $0.createdAt >= cutoff && !$0.finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.prefix(5))
    }

    private func rebuildVocabulary() {
        guard model.settings.desktopLabs[.vocabulary] else { return }
        let terms = model.dictionary.reversed().map(\.replacement)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.prefix(5)
        guard shownTerms != Array(terms) else { return }
        shownTerms = Array(terms)
        clear(vocabulary)
        _ = add("Add Term…", to: vocabulary) { [model] in model.openVocabulary(addTerm: true) }
        if !terms.isEmpty { vocabulary.addItem(.separator()) }
        for term in terms {
            let item = NSMenuItem(title: StatusMenu.recentTitle(term), action: nil, keyEquivalent: "")
            item.isEnabled = false
            vocabulary.addItem(item)
        }
        _ = add("Open Vocabulary…", to: vocabulary) { [model] in model.openVocabulary() }
    }

    private static func recentAudio(_ model: AppModel) async -> URL? {
        guard model.settings.desktopLabs[.copyAudio], model.settings.retainDictationAudio else { return nil }
        let cutoff = RetentionManager.cutoff(days: model.settings.historyRetentionDays, now: Date()) ?? .distantPast
        for entry in model.history where entry.createdAt >= cutoff {
            if let url = await model.services.historyStore.recordingURL(for: entry.id) { return url }
        }
        return nil
    }

    private func observeRows() {
        withObservationTracking {
            updateRows()
            updateModels()
            updateTimer()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeRows() }
        }
    }

    private func buildModelRows() {
        modelItem = add("Parakeet · English", to: models) {}
        modelItem?.isEnabled = false
        noModels = add("No downloaded models", to: models) {}
        noModels?.isEnabled = false
        models.addItem(.separator())
        preparingModel = add("Preparing Parakeet…", to: models) {}
        preparingModel?.isEnabled = false
        cancelPreparation = add("Cancel Model Switch", to: models) { [model] in model.modelPreparation.cancel() }
        preparationError = add("Model switch failed — open Settings…", to: models) { [model] in model.openSpeechModels() }
        _ = add("Manage Models…", to: models) { [model] in model.openSpeechModels() }
    }

    private func updateModels() {
        let installed = model.asrStatus == .ready
        modelItem?.isHidden = !installed
        modelItem?.state = .on
        noModels?.isHidden = installed
        let preparing = model.modelPreparation.requested.contains(.asr)
        preparingModel?.isHidden = !preparing
        cancelPreparation?.isHidden = !preparing
        if case .error = model.modelState(.asr) {
            preparationError?.isHidden = false
        } else {
            preparationError?.isHidden = true
        }
    }

    private func rebuildSections() {
        if let id = meeting?.id, !chapters.isEmpty {
            guard shownChapters?.id != id || shownChapters?.chapters != chapters else { return }
            shownChapters = (id, chapters)
            clear(sections)
            for chapter in chapters {
                _ = add("\(ElapsedFormat.string(chapter.startSeconds)) · \(StatusMenu.compactTitle(chapter.title))", to: sections) { [model] in
                    Task { _ = await model.copyMeetingSection(id, chapter: chapter) }
                }
            }
        } else if shownChapters != nil {
            shownChapters = nil
            clear(sections)
        }
    }

    #if DEBUG
    /// Draws the live menu items into an offscreen PNG so UIQA can run on a
    /// locked machine without a WindowServer capture or Screen Recording grant.
    func renderMenuForQA(to url: URL) {
        menuNeedsUpdate(menu)
        let rows = menu.items.filter { !$0.isHidden }
        let font = NSFont.menuFont(ofSize: 0)
        let width = max(220, rows.map { ($0.title as NSString).size(withAttributes: [.font: font]).width + 70 }.max() ?? 220)
        let rowHeight: CGFloat = 23
        let dividerHeight: CGFloat = 8
        let height = 12 + rows.reduce(CGFloat(0)) { $0 + ($1.isSeparatorItem ? dividerHeight : rowHeight) }
        let size = NSSize(width: width, height: height)
        let image = NSImage(size: size, flipped: true) { bounds in
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
            var y: CGFloat = 6
            for item in rows {
                if item.isSeparatorItem {
                    NSColor.separatorColor.setFill()
                    NSRect(x: 12, y: y + 3, width: width - 24, height: 1).fill()
                    y += dividerHeight
                    continue
                }
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: item.isEnabled ? NSColor.labelColor : NSColor.disabledControlTextColor,
                ]
                (item.title as NSString).draw(at: NSPoint(x: 12, y: y + 3), withAttributes: attributes)
                let hint: String
                if item.submenu != nil {
                    hint = "›"
                } else if !item.keyEquivalent.isEmpty {
                    let flags = item.keyEquivalentModifierMask
                    let modifiers = [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
                    hint = modifiers.filter { flags.contains($0.0) }.map(\.1).joined() + item.keyEquivalent.uppercased()
                } else {
                    hint = ""
                }
                let hintWidth = (hint as NSString).size(withAttributes: attributes).width
                (hint as NSString).draw(at: NSPoint(x: width - 12 - hintWidth, y: y + 3), withAttributes: attributes)
                y += rowHeight
            }
            return true
        }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return }
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }
    #endif

    @objc private func selectDynamic(_ sender: NSMenuItem) { actions[ObjectIdentifier(sender)]?() }

    @objc private func openAnnotation() {
        guard model.settings.desktopLabs[.annotate] else { return }
        let id = ScreenshotAnnotationView.windowID
        model.windows.show(id: id, title: "Screenshot Annotation",
                           size: NSSize(width: 820, height: 650), minSize: NSSize(width: 560, height: 440)) {
            ScreenshotAnnotationView()
        }
        model.windows.window(id: id)?.identifier = NSUserInterfaceItemIdentifier(id)
    }

    @objc private func select(_ sender: NSMenuItem) {
        switch StatusMenu.order[sender.tag] {
        case .event(let index):
            guard let events, events.indices.contains(index) else { return }
            model.joinCalendarMeeting(events[index])
        case .meetingStatus: model.openMeetings(selecting: model.activeMeetingID ?? model.menuTranscribingMeeting)
        case .stopMeeting: Task { await model.stopMeeting(finalizeAfter: true) }
        case .muteMeeting: Task { await model.toggleMeetingMute() }
        case .recordMeeting: Task { _ = await model.startMeeting() }
        case .dictate: Task { await model.toggleDictation() }
        case .pause: model.toggleShortcutsPaused()
        case .pasteLast: Task { await model.pasteLast() }
        case .copyAudio:
            guard let lastAudio, FileManager.default.fileExists(atPath: lastAudio.path) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([lastAudio as NSURL])
        case .copyMeeting:
            if let id = lastTranscript { Task { _ = await model.copyMeetingTranscript(id) } }
        case .settings: model.openSettings()
        case .quit: NSApp.terminate(nil)
        default: break
        }
    }
}
