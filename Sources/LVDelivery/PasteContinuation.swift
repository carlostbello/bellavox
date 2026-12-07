import AppKit
import LVCore

/// Join consecutive pastes from the same input session, from Hex’s src/continuation.rs.
struct PasteContinuation: Sendable {
    let target: DeliveryTarget
    let revision: UInt64
    let text: String

    private static let continuationWords: Set<String> = [
        "a", "an", "and", "as", "because", "but", "for", "if", "nor", "or", "so", "the", "then", "though",
        "to", "when", "while", "yet",
    ]

    static func join(previous: String, next: String) -> String {
        let trimmed = previous.trimmingCharacters(in: .whitespacesAndNewlines)
        let closers = "'\"”’)]}）】」』》"
        let endsSentence = trimmed.last(where: { !closers.contains($0) })
            .map { ".?!。？！；：".contains($0) } ?? false

        var next = next
        if let index = next.firstIndex(where: \.isLetter) {
            let first = next[index]
            let word = next[index...].prefix(while: { $0.isLetter || $0 == "'" })
            if endsSentence, first.isLowercase {
                next.replaceSubrange(index...index, with: first.uppercased())
            } else if !endsSentence, first.isUppercase, continuationWords.contains(word.lowercased()) {
                next.replaceSubrange(index...index, with: first.lowercased())
            }
        }

        if let before = previous.last, let after = next.first,
           !before.isWhitespace, !after.isWhitespace,
           !"([{“".contains(before), !",.?!;:)]}”".contains(after),
           needsCJKSpace(before, after) {
            return " " + next
        }
        return next
    }

    // Hex src/transcription/cjk_spacing.rs, with its default mixed-script spacing.
    private static func needsCJKSpace(_ left: Character, _ right: Character) -> Bool {
        func widePunctuation(_ char: Character) -> Bool {
            char.unicodeScalars.first.map { scalar in
                let value = scalar.value
                return (0x3000...0x303F).contains(value) || (0xFF01...0xFF0F).contains(value)
                    || (0xFF1A...0xFF20).contains(value) || (0xFF3B...0xFF40).contains(value)
                    || (0xFF5B...0xFF65).contains(value)
            } ?? false
        }
        func spaceless(_ char: Character) -> Bool {
            char.unicodeScalars.first.map { scalar in
                let value = scalar.value
                return (0x3400...0x4DBF).contains(value) || (0x4E00...0x9FFF).contains(value)
                    || (0xF900...0xFAFF).contains(value) || (0x20000...0x2FA1F).contains(value)
                    || (0x3040...0x30FF).contains(value) || (0x31F0...0x31FF).contains(value)
            } ?? false
        }
        return !widePunctuation(left) && !widePunctuation(right) && !(spaceless(left) && spaceless(right))
    }
}

@MainActor
final class PasteInputActivity {
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var activationMonitor: (any NSObjectProtocol)?
    private(set) var revision: UInt64 = 0

    init() {
        let events: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
            self?.note(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.note(event)
            return event
        }
        activationMonitor = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.revision &+= 1 }
        }
    }

    isolated deinit {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let activationMonitor { NSWorkspace.shared.notificationCenter.removeObserver(activationMonitor) }
    }

    var currentRevision: UInt64? { globalMonitor == nil ? nil : revision }

    private func note(_ event: NSEvent) {
        // Only note activity. No key codes or typed text are retained.
        if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == SyntheticEventTag.value { return }
        revision &+= 1
    }
}
