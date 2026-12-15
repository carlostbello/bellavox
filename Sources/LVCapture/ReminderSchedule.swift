import Foundation
import LVCore

/// Session-local occurrence state. Store only the identifier and start, never the event body.
public struct ReminderSchedule: Sendable {
    private struct Occurrence: Hashable, Sendable {
        let id: String
        let start: Date
        init(_ event: MeetingCalendarContext) {
            id = event.eventIdentifier
            start = event.start
        }
    }
    private var seen: Set<Occurrence> = []
    private var deferred: [Occurrence: Date] = [:]

    public init() {}

    public mutating func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-60)
        seen = seen.filter { $0.start >= cutoff }
        deferred = deferred.filter { $0.key.start >= cutoff }
    }

    public func ready(_ event: MeetingCalendarContext, now: Date) -> Bool {
        let key = Occurrence(event)
        return !seen.contains(key) && (deferred[key] ?? .distantPast) <= now
    }

    public mutating func markShown(_ event: MeetingCalendarContext) {
        let key = Occurrence(event)
        seen.insert(key)
        deferred.removeValue(forKey: key)
    }

    public mutating func reconsider(_ event: MeetingCalendarContext) {
        seen.remove(Occurrence(event))
    }

    public mutating func snooze(_ event: MeetingCalendarContext, now: Date) {
        guard event.start > now else { return }
        reconsider(event)
        deferred[Occurrence(event)] = min(event.start, now.addingTimeInterval(300))
    }
}

extension AppSettings {
    /// A generic browser is a single source. Calendar hints cannot establish the active tab.
    public func allowsCallOffer(_ detection: CallDetection) -> Bool {
        guard offerToRecordCalls else { return false }
        guard detection.kind == .knownApp, let provider = detection.provider else { return offerBrowserCalls }
        return !excludedCallProviders.contains(provider.rawValue)
    }
}
