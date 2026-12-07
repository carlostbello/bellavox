import AppKit
import LVCapture
import LVCore
import LVAppUI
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
    private var items: [StatusMenu.Row: NSMenuItem] = [:]
    private var displayed: [StatusMenu.Row: StatusMenu.Item] = [:]
    private var actions: [ObjectIdentifier: () -> Void] = [:]
    private var meeting: MeetingHeader?
    private var lastTranscript: MeetingID?
    private var events: [MeetingCalendarContext] = []
    private var chapters: [MeetingChapter] = []
    private var timer: Timer?
    private var refresh: Task<Void, Never>?
    private var tracking = false
    private var icon: BrandMenuState?
    private var shownModels: [String] = []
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
            switch row {
            case .settings: item.keyEquivalent = ","
            case .quit: item.keyEquivalent = "q"
            default: break
            }
            item.tag = index
            menu.addItem(item)
            items[row] = item
        }
        for (row, submenu) in [(StatusMenu.Row.speechModel, models), (.copyRecent, recent), (.vocabulary, vocabulary), (.copySection, sections)] {
            submenu.autoenablesItems = false
            items[row]?.submenu = submenu
        }
        statusItem.menu = menu
        updateIcon()
        updateRows()
        observeMenuSources()
    }

    var isAvailable: Bool { statusItem.button != nil && statusItem.isVisible }

    private func updateIcon() {
        let state = withObservationTracking {
            model.menuBarBrandState
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateIcon() }
        }
        guard state != icon else { return }
        icon = state
        statusItem.button?.image = Brand.menuImages[state] ?? Brand.mark
        statusItem.button?.setAccessibilityLabel("\(Brand.name), \(state.accessibilityStatus)")
    }

    private enum Warning {
        case models, accessibility, shortcut, capture

        var title: String {
            switch self {
            case .models: "Speech model needed"
            case .accessibility: "Accessibility needed"
            case .shortcut: "Dictation shortcut unavailable"
            case .capture: "Meeting audio needs attention"
            }
        }
    }

    private var warning: Warning? {
        if model.captureHealthWarning != nil { return .capture }
        if model.asrStatus != .ready { return .models }
        if model.settings.accessibilityEnhancedMode && model.accessibilityPermission != .granted { return .accessibility }
        if (model.enhancedModeActive && !model.hotkeyActive) || model.copyShortcutStatus.hasWarning { return .shortcut }
        return nil
    }

    private var meetingStatus: StatusMenu.Meeting {
        if model.isMeetingStopping { return .stopping }
        if model.startingMeeting { return .starting }
        guard case .recording(let id, let sources, _) = model.meetingState else { return .idle }
        let title = meeting?.id == id ? meeting?.title ?? "Meeting" : "Meeting"
        let elapsed = model.meetingStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        return .recording(title: title, elapsed: ElapsedFormat.string(elapsed), muted: model.meetingMicMuted,
                          canMute: sources.contains(.microphone), hasSections: meeting?.id == id && !chapters.isEmpty)
    }

    private func updateRows() {
        var state = StatusMenu()
        let now = Date()
        state.events = events.map { event in
            let format = Date.FormatStyle(date: .omitted, time: .shortened)
            let range = "\(event.start.formatted(format))–\(event.end.formatted(format))"
            let prefix = event.start <= now ? "Now · " : Calendar.current.isDateInTomorrow(event.start) ? "Tomorrow " : ""
            return "\(prefix)\(range)  \(StatusMenu.compactTitle(event.title))"
        }
        state.warning = warning?.title
        state.meeting = meetingStatus
        state.dictation = model.isDictating ? .recording : model.dictationState.isBusy ? .processing : .idle
        state.speechReady = model.asrStatus == .ready
        state.hasResult = model.hasLastResult || !model.history.isEmpty
        state.hasHistory = !model.history.isEmpty
        state.hasMeetingTranscript = lastTranscript != nil
        state.shortcuts = MenuShortcuts(settings: model.settings, enhanced: model.enhancedModeActive,
                                        hotkeyActive: model.hotkeyActive, copyStatus: model.copyShortcutStatus)
        for row in StatusMenu.order { apply(state[row], to: row) }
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
        guard case .recording = meetingStatus else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let item = self.items[.meetingStatus], !item.isHidden else { return }
                if case .recording = self.meetingStatus {
                    var state = StatusMenu()
                    state.meeting = self.meetingStatus
                    self.apply(state[.meetingStatus], to: .meetingStatus)
                }
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .eventTracking)
        RunLoop.main.add(timer, forMode: .common)
    }

    func menuDidClose(_ menu: NSMenu) {
        tracking = false
        timer?.invalidate()
        timer = nil
    }

    private func observeMenuSources() {
        withObservationTracking {
            _ = model.activeMeetingID
            _ = model.meetingsRevision
            _ = model.calendarAccess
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
            async let calendar = model.calendarAccess == .granted
                ? model.services.calendarMonitor.upcomingMeetings(now: now, horizon: 24 * 60 * 60)
                : []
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
            let upcoming = await calendar.filter { $0.joinURL != nil && $0.end > now }.prefix(StatusMenu.calendarLimit)
            guard !Task.isCancelled, let self else { return }
            self.events = model.calendarAccess == .granted ? Array(upcoming) : []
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
        for entry in model.history.prefix(5) {
            _ = add(StatusMenu.compactTitle(entry.finalText), to: recent) { [model] in
                Task { await model.copy(text: entry.finalText) }
            }
        }
        rebuildVocabulary()
        updateModels()
        rebuildSections()
    }

    private func rebuildVocabulary() {
        let terms = model.dictionary.reversed().map(\.replacement)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.prefix(5)
        guard shownTerms != Array(terms) else { return }
        shownTerms = Array(terms)
        clear(vocabulary)
        _ = add("Add Term…", to: vocabulary) { [model] in model.openVocabulary(addTerm: true) }
        if !terms.isEmpty { vocabulary.addItem(.separator()) }
        for term in terms {
            _ = add(StatusMenu.compactTitle(term), to: vocabulary) { [model] in model.openVocabulary() }
        }
        vocabulary.addItem(.separator())
        _ = add("Manage Vocabulary…", to: vocabulary) { [model] in model.openVocabulary() }
    }

    private func updateModels() {
        let speech = model.services.assetStore?.manifest.components.filter { $0.kind == .asr } ?? []
        let titles = speech.map { $0.id.localizedCaseInsensitiveContains("parakeet") ? "Parakeet" : $0.id }
        let available = titles.isEmpty ? ["Parakeet"] : titles
        if available != shownModels {
            shownModels = available
            clear(models)
            for title in available {
                _ = add(title, to: models) { [model] in model.openDesktop(.models) }
            }
            models.addItem(.separator())
            _ = add("Manage Models…", to: models) { [model] in model.openDesktop(.models) }
        }
        let state: NSControl.StateValue = model.asrStatus == .ready ? .on : .off
        if let active = models.items.first, active.state != state { active.state = state }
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

    @objc private func selectDynamic(_ sender: NSMenuItem) { actions[ObjectIdentifier(sender)]?() }

    @objc private func select(_ sender: NSMenuItem) {
        switch StatusMenu.order[sender.tag] {
        case .event(let index):
            guard events.indices.contains(index), let url = events[index].joinURL else { return }
            NSWorkspace.shared.open(url)
        case .warning:
            switch warning {
            case .models: model.openDesktop(.models)
            case .accessibility, .shortcut:
                model.openSettings()
                model.windows.navigation.settingsAnchor = warning == .accessibility ? "Accessibility" : "Copy-mode shortcut"
            case .capture: model.openMeetings(selecting: model.activeMeetingID)
            case nil: break
            }
        case .meetingStatus: model.openMeetings(selecting: model.activeMeetingID)
        case .stopMeeting: Task { await model.stopMeeting(finalizeAfter: true) }
        case .muteMeeting: Task { await model.toggleMeetingMute() }
        case .recordMeeting: Task { _ = await model.startMeeting() }
        case .dictate: Task { await model.toggleDictation() }
        case .cancelDictation: Task { await model.cancelDictation() }
        case .pasteLast: Task { await model.pasteLast() }
        case .copyLast: Task { await model.copyLast() }
        case .browseHistory: DispatchQueue.main.async { [model] in model.openPasteLastPicker() }
        case .copyMeeting:
            if let id = lastTranscript { Task { _ = await model.copyMeetingTranscript(id) } }
        case .history: model.openHistory()
        case .meetings: model.openMeetings()
        case .settings: model.openSettings()
        case .quit: NSApp.terminate(nil)
        default: break
        }
    }
}
