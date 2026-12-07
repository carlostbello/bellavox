// Settings edits coalesce on the main actor. Commits run in order even if a save is in flight.
@MainActor
public final class SettingsDebounce<Value: Sendable> {
    private let delay: Duration
    private let commit: @MainActor (Value) async -> Void
    private var pending: Value?
    private var timer: Task<Void, Never>?
    private var inFlight: Task<Void, Never>?
    private var revision = 0

    public init(delay: Duration = .milliseconds(350), commit: @escaping @MainActor (Value) async -> Void) {
        self.delay = delay
        self.commit = commit
    }

    public var hasPendingWork: Bool { pending != nil || inFlight != nil }

    public func submit(_ value: Value) {
        pending = value
        timer?.cancel()
        timer = Task { [weak self, delay] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.enqueue()
        }
    }

    public func flush() async {
        timer?.cancel()
        enqueue()
        await inFlight?.value
    }

    private func enqueue() {
        timer = nil
        guard let value = pending else { return }
        pending = nil
        let previous = inFlight
        revision += 1
        let revision = self.revision
        inFlight = Task { [weak self, commit] in
            await previous?.value
            await commit(value)
            if self?.revision == revision { self?.inFlight = nil }
        }
    }
}

public enum RetentionChoices {
    public static func days(including current: Int) -> [Int] {
        Array(Set([1, 7, 14, 30, 90, 365, current])).filter { $0 > 0 }.sorted() + [0]
    }

    public static func label(_ days: Int) -> String {
        days == 0 ? "Kept forever" : "Kept \(days) day\(days == 1 ? "" : "s")"
    }

    public static func shortensAudio(from old: Int, to new: Int, meetingDays: Int) -> Bool {
        let limit = meetingDays > 0 ? meetingDays : Int.max
        let oldDays = old > 0 ? min(old, limit) : limit
        let newDays = new > 0 ? min(new, limit) : limit
        return newDays < oldDays
    }
}
