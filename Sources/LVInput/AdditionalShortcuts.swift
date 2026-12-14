import LVCore

public enum AdditionalShortcut: String, CaseIterable, Sendable {
    case dictationToggle
    case meetingToggle

    var signature: UInt32 {
        switch self {
        case .dictationToggle: 0x4256_4454 // BVDT
        case .meetingToggle: 0x4256_4D54 // BVMT
        }
    }

    public var title: String {
        switch self {
        case .dictationToggle: "Additional dictation toggle"
        case .meetingToggle: "Meeting recording toggle"
        }
    }
}

public enum MeetingShortcutCommand: Equatable, Sendable {
    case start
    case stop(MeetingID)

    /// The press is bound to an idle opportunity or to the recording it was meant to stop.
    public static func resolve(recording: MeetingID?, transitioning: Bool) -> Self? {
        guard !transitioning else { return nil }
        return recording.map(Self.stop) ?? .start
    }
}

public enum AdditionalShortcutStatus: Equatable, Sendable {
    case disabled, paused, active
    case conflictsWithCopyShortcut
    case conflictsWith(AdditionalShortcut)
    case conflictsWithEnhancedShortcut
    case failed(CopyShortcutRegistrationResult)

    public var detail: String? {
        switch self {
        case .disabled, .active: nil
        case .paused: "Shortcut paused."
        case .conflictsWithCopyShortcut: "This combination is assigned to the copy-mode shortcut."
        case .conflictsWith(let action): "This combination is assigned to \(action.title.lowercased())."
        case .conflictsWithEnhancedShortcut: "Choose a combination that does not use the Enhanced Mode trigger or its cancel key."
        case .failed(.conflict(.systemShortcut)): "This combination is reserved by macOS."
        case .failed(.conflict(.alreadyInUse)): "Another app or macOS is using this combination."
        case .failed(.unavailable(.invalidShortcut(let issue))): issue.userMessage
        case .failed(.unavailable(.registrationFailed)): "macOS could not register this combination."
        case .failed(.registered): nil
        }
    }

    public var canRetry: Bool {
        switch self {
        case .failed(.conflict), .failed(.unavailable(.registrationFailed)): true
        default: false
        }
    }
}

@MainActor
public final class AdditionalShortcutController {
    private let monitors: [AdditionalShortcut: any CopyShortcutMonitoring]
    private var attempted: [AdditionalShortcut: CopyShortcutConfiguration] = [:]
    public private(set) var statuses: [AdditionalShortcut: AdditionalShortcutStatus] = [:]

    public convenience init() {
        self.init(makeMonitor: { action in
            CarbonCopyShortcutMonitor(stateMachine: CopyShortcutStateMachine(eventSignature: action.signature))
        })
    }

    init(makeMonitor: (AdditionalShortcut) -> any CopyShortcutMonitoring) {
        monitors = Dictionary(uniqueKeysWithValues: AdditionalShortcut.allCases.map { ($0, makeMonitor($0)) })
    }

    public func setTriggerHandler(_ handler: @escaping @MainActor @Sendable (AdditionalShortcut, UInt32) -> Void) {
        for (action, monitor) in monitors {
            monitor.setTriggerHandler { [weak monitor] in
                guard let id = monitor?.activeRegistrationID else { return }
                handler(action, id)
            }
        }
    }

    public func isCurrent(_ action: AdditionalShortcut, registrationID: UInt32) -> Bool {
        monitors[action]?.activeRegistrationID == registrationID
    }

    public static func conflicts(_ chord: CopyShortcutConfiguration, with other: CopyShortcutConfiguration?) -> Bool {
        guard let other, other.isEnabled else { return false }
        return chord.keyCode == other.keyCode && chord.modifiers == other.modifiers
    }

    public static func conflictsWithEnhanced(_ chord: CopyShortcutConfiguration, configuration: HotkeyConfiguration?) -> Bool {
        guard let configuration else { return false }
        if configuration.escapeCancels && chord.keyCode == KeyCode.escape { return true }
        // Carbon cannot distinguish left and right modifiers. The event tap can act on the
        // modifier before Carbon sees the full chord, so reserve combinations that include it.
        switch configuration.trigger {
        case .rightOption: return chord.modifiers.contains(.option)
        case .rightCommand: return chord.modifiers.contains(.command)
        case .leftControlOption: return chord.modifiers.contains([.control, .option])
        case .function: return false
        }
    }

    /// Release reassigned chords before the primary shortcut is reconciled, then register the
    /// new chords. Either shortcut can move away from a chord the other is about to register.
    public func reconcile(
        bindings: [AdditionalShortcut: CopyShortcutConfiguration],
        copyShortcut: CopyShortcutConfiguration,
        enhancedConfiguration: HotkeyConfiguration? = nil,
        paused: Bool,
        retry: AdditionalShortcut? = nil,
        reconcilePrimary: () -> Void
    ) {
        prepare(bindings: bindings, copyShortcut: copyShortcut, enhancedConfiguration: enhancedConfiguration, paused: paused)
        reconcilePrimary()
        for (action, monitor) in monitors {
            guard let binding = bindings[action],
                  statuses[action] == nil || retry == action && statuses[action]?.canRetry == true else { continue }
            attempted[action] = binding
            let result = monitor.register(binding)
            statuses[action] = result == .registered ? .active : .failed(result)
        }
    }

    private func prepare(
        bindings: [AdditionalShortcut: CopyShortcutConfiguration],
        copyShortcut: CopyShortcutConfiguration,
        enhancedConfiguration: HotkeyConfiguration?,
        paused: Bool
    ) {
        var assigned: [AdditionalShortcut: CopyShortcutConfiguration] = [:]
        for action in AdditionalShortcut.allCases {
            let binding = bindings[action]
            let status: AdditionalShortcutStatus
            if let binding, binding.isEnabled {
                if paused {
                    status = .paused
                } else if Self.conflicts(binding, with: copyShortcut) {
                    status = .conflictsWithCopyShortcut
                } else if Self.conflictsWithEnhanced(binding, configuration: enhancedConfiguration) {
                    status = .conflictsWithEnhancedShortcut
                } else if let other = AdditionalShortcut.allCases.first(where: { Self.conflicts(binding, with: assigned[$0]) }) {
                    status = .conflictsWith(other)
                } else {
                    assigned[action] = binding
                    if attempted[action] != binding {
                        monitors[action]?.unregister()
                        attempted[action] = nil
                        statuses[action] = nil
                    }
                    continue
                }
            } else {
                status = .disabled
            }
            monitors[action]?.unregister()
            attempted[action] = nil
            statuses[action] = status
        }
    }

    public func shutdown() {
        for monitor in monitors.values { monitor.shutdown() }
        attempted.removeAll()
        statuses.removeAll()
    }
}
