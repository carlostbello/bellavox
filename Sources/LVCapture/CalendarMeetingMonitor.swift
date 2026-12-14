import EventKit
import Foundation
import LVCore
import Synchronization

public enum CalendarAccess: String, Sendable, Equatable {
    case notDetermined
    case granted
    case denied
    /// Write-only access cannot read events; treated like denied for matching.
    case writeOnly
}

/// One calendar event, already reduced to the fields meeting intelligence uses. Plain value so
/// matching is testable without EventKit or a TCC prompt.
public struct CalendarEventRecord: Sendable, Equatable {
    /// Notes are bounded before any parsing: call links sit near the top of an invite, and a
    /// pathological description must not cost unbounded scanning.
    public static let maximumNotesBytes = 16 * 1024

    public var identifier: String
    public var title: String
    public var start: Date
    public var end: Date
    public var isAllDay: Bool
    public var isCancelled: Bool
    /// The current user's participation status is "declined".
    public var currentUserDeclined: Bool
    public var url: URL?
    public var location: String?
    /// Truncated to `maximumNotesBytes` UTF-8 bytes on a character boundary.
    public var notes: String?
    public var attendees: [MeetingAttendee]
    public var calendarID: String?
    public var isFree: Bool
    public var currentUserUnanswered: Bool

    public init(identifier: String, title: String, start: Date, end: Date, isAllDay: Bool = false, isCancelled: Bool = false, currentUserDeclined: Bool = false, url: URL? = nil, location: String? = nil, notes: String? = nil, attendees: [MeetingAttendee] = [], calendarID: String? = nil, isFree: Bool = false, currentUserUnanswered: Bool = false) {
        self.identifier = identifier
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.isCancelled = isCancelled
        self.currentUserDeclined = currentUserDeclined
        self.url = url
        self.location = location
        self.notes = notes.map { Self.truncate($0, maxBytes: Self.maximumNotesBytes) }
        self.attendees = attendees
        self.calendarID = calendarID
        self.isFree = isFree
        self.currentUserUnanswered = currentUserUnanswered
    }

    /// Longest prefix of whole characters whose UTF-8 encoding fits in `maxBytes`.
    public static func truncate(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var bytes = 0
        var end = text.startIndex
        for (index, character) in zip(text.indices, text) {
            let width = character.utf8.count
            if bytes + width > maxBytes { break }
            bytes += width
            end = text.index(after: index)
        }
        return String(text[..<end])
    }
}

public struct MeetingCalendarChoice: Sendable, Identifiable {
    public let id: String
    public let title: String
    public let account: String

    public init(id: String, title: String, account: String) {
        self.id = id
        self.title = title
        self.account = account
    }
}

/// Calendar seam. The EventKit implementation never prompts except from `requestAccess()`.
public protocol CalendarEventProviding: Sendable {
    func access() -> CalendarAccess
    /// Prompts for full calendar access if undetermined; returns the resulting state.
    func requestAccess() async -> CalendarAccess
    /// Events overlapping `[start, end)`. Empty without full access.
    func events(from start: Date, to end: Date) async -> [CalendarEventRecord]
    func calendars() -> [MeetingCalendarChoice]
}

public extension CalendarEventProviding {
    func calendars() -> [MeetingCalendarChoice] { [] }
}

/// `EKEventStore`-backed provider.
///
/// `@unchecked Sendable`: the only stored property is an `EKEventStore`, used solely through
/// `authorizationStatus` (a class method), `requestFullAccessToEvents` and synchronous
/// calendar and event fetches.
public final class EventKitCalendarProvider: CalendarEventProviding, @unchecked Sendable {
    private let store: EKEventStore

    public init() {
        self.store = EKEventStore()
    }

    public func access() -> CalendarAccess {
        Self.map(EKEventStore.authorizationStatus(for: .event))
    }

    public func requestAccess() async -> CalendarAccess {
        guard access() == .notDetermined else { return access() }
        do {
            _ = try await store.requestFullAccessToEvents()
        } catch {
            LVLog.capture.info("calendar_access_request_failed")
        }
        return access()
    }

    public func events(from start: Date, to end: Date) async -> [CalendarEventRecord] {
        guard access() == .granted, end > start else { return [] }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate).compactMap(Self.record)
    }

    public func calendars() -> [MeetingCalendarChoice] {
        guard access() == .granted else { return [] }
        return store.calendars(for: .event).map {
            MeetingCalendarChoice(id: $0.calendarIdentifier, title: $0.title, account: $0.source.title)
        }
    }

    static func map(_ status: EKAuthorizationStatus) -> CalendarAccess {
        switch status {
        case .fullAccess: return .granted
        case .writeOnly: return .writeOnly
        case .notDetermined: return .notDetermined
        case .denied, .restricted: return .denied
        @unknown default: return .denied
        }
    }

    static func record(_ event: EKEvent) -> CalendarEventRecord? {
        guard let identifier = event.eventIdentifier, let start = event.startDate, let end = event.endDate else { return nil }
        let organizerURL = event.organizer?.url
        let participants = event.attendees ?? []
        let attendees = participants.map { participant in
            MeetingAttendee(
                name: participant.name,
                email: email(from: participant.url),
                isOrganizer: organizerURL != nil && participant.url == organizerURL,
                isCurrentUser: participant.isCurrentUser
            )
        }
        let declined = participants.contains { $0.isCurrentUser && $0.participantStatus == .declined }
        return CalendarEventRecord(
            identifier: identifier,
            title: event.title ?? "",
            start: start,
            end: end,
            isAllDay: event.isAllDay,
            isCancelled: event.status == .canceled,
            currentUserDeclined: declined,
            url: event.url,
            location: event.location,
            notes: event.hasNotes ? event.notes : nil,
            attendees: attendees,
            calendarID: event.calendar?.calendarIdentifier,
            isFree: event.availability == .free,
            currentUserUnanswered: participants.contains {
                $0.isCurrentUser && $0.url != organizerURL && $0.participantStatus == .pending
            }
        )
    }

    static func email(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "mailto" else { return nil }
        let address = url.absoluteString.dropFirst("mailto:".count)
        return address.isEmpty ? nil : String(address).removingPercentEncoding ?? String(address)
    }
}

/// Reads upcoming and in-progress meetings from the calendar and matches them to detected calls.
///
/// Only non-all-day, non-cancelled events the user has not declined are considered. The call
/// provider and join link come from the event URL, then location, then (bounded) notes.
public final class CalendarMeetingMonitor: Sendable {
    public struct Filters: Sendable, Equatable {
        public var excludedCalendarIDs: Set<String> = []
        public var hideFreeEvents = false
        public var hideUnansweredInvites = false

        public init(excludedCalendarIDs: Set<String> = [], hideFreeEvents: Bool = false, hideUnansweredInvites: Bool = false) {
            self.excludedCalendarIDs = excludedCalendarIDs
            self.hideFreeEvents = hideFreeEvents
            self.hideUnansweredInvites = hideUnansweredInvites
        }

        func includes(_ record: CalendarEventRecord) -> Bool {
            if let id = record.calendarID, excludedCalendarIDs.contains(id) { return false }
            return !(hideFreeEvents && record.isFree) && !(hideUnansweredInvites && record.currentUserUnanswered)
        }
    }

    public struct Configuration: Sendable, Equatable {
        /// A detected call can match an event starting up to this far in the future.
        public var earlyJoin: TimeInterval
        /// ... or one that ended up to this long ago (meetings overrun).
        public var overrun: TimeInterval
        public init(earlyJoin: TimeInterval = 10 * 60, overrun: TimeInterval = 15 * 60) {
            self.earlyJoin = earlyJoin
            self.overrun = overrun
        }
    }

    private let provider: any CalendarEventProviding
    private let filters = Mutex(Filters())
    public let configuration: Configuration

    public init(provider: any CalendarEventProviding = EventKitCalendarProvider(), configuration: Configuration = Configuration()) {
        self.provider = provider
        self.configuration = configuration
    }

    public func access() -> CalendarAccess { provider.access() }

    public func requestAccess() async -> CalendarAccess { await provider.requestAccess() }

    public func calendars() -> [MeetingCalendarChoice] {
        guard access() == .granted else { return [] }
        return provider.calendars().sorted {
            ($0.account, $0.title, $0.id) < ($1.account, $1.title, $1.id)
        }
    }

    public func updateFilters(_ filters: Filters) {
        self.filters.withLock { $0 = filters }
    }

    public static func isReminderCandidate(_ meeting: MeetingCalendarContext, now: Date, lead: AppSettings.CalendarReminderLead) -> Bool {
        let untilStart = meeting.start.timeIntervalSince(now)
        return meeting.joinURL != nil && meeting.end > now && (-60...lead.seconds).contains(untilStart)
    }

    /// Eligible meetings overlapping `[now - overrun, now + horizon]`, ordered by start time.
    public func upcomingMeetings(now: Date, horizon: TimeInterval = 60 * 60) async -> [MeetingCalendarContext] {
        let records = await provider.events(from: now.addingTimeInterval(-configuration.overrun), to: now.addingTimeInterval(max(horizon, configuration.earlyJoin)))
        let filters = self.filters.withLock { $0 }
        return records
            .filter(filters.includes)
            .compactMap(Self.context(from:))
            .filter { $0.end > now.addingTimeInterval(-configuration.overrun) }
            .sorted { ($0.start, $0.eventIdentifier) < ($1.start, $1.eventIdentifier) }
    }

    /// Best calendar context for a detected call happening now, or nil.
    public func context(for detection: CallDetection?, now: Date) async -> MeetingCalendarContext? {
        let meetings = await upcomingMeetings(now: now, horizon: configuration.earlyJoin)
        if detection?.kind == .genericBrowser {
            // Mic activity identifies the browser, not the site. A single ongoing event with a
            // recognized call link can be shown as context; don't guess between calendar events.
            let candidates = meetings.filter { $0.provider != nil && $0.start <= now && now < $0.end }
            return candidates.count == 1 ? candidates.first : nil
        }
        return Self.bestMatch(meetings, now: now, provider: detection?.provider, configuration: configuration)
    }

    /// Reduces a record to a context; nil when the event is not a meeting the user attends.
    public static func context(from record: CalendarEventRecord) -> MeetingCalendarContext? {
        guard !record.isAllDay, !record.isCancelled, !record.currentUserDeclined, record.end > record.start else { return nil }
        let link = callLink(for: record)
        let title = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return MeetingCalendarContext(
            eventIdentifier: record.identifier,
            title: title,
            attendees: record.attendees,
            start: record.start,
            end: record.end,
            provider: link?.provider,
            joinURL: link?.url
        )
    }

    public static func callLink(for record: CalendarEventRecord) -> (provider: CallProvider, url: URL)? {
        if let url = record.url, let provider = CallLinkParser.provider(for: url) { return (provider, url) }
        if let location = record.location, let link = CallLinkParser.firstCallLink(in: location) { return link }
        if let notes = record.notes, let link = CallLinkParser.firstCallLink(in: notes) { return link }
        return nil
    }

    /// Picks the event a call at `now` most likely belongs to. Ranking: provider agreement
    /// (a known, different provider is excluded), then in progress over starting soon, then the
    /// closest start, then identifier for determinism.
    public static func bestMatch(_ meetings: [MeetingCalendarContext], now: Date, provider: CallProvider?, configuration: Configuration = Configuration()) -> MeetingCalendarContext? {
        let candidates = meetings.filter { meeting in
            guard meeting.start.addingTimeInterval(-configuration.earlyJoin) <= now,
                  now <= meeting.end.addingTimeInterval(configuration.overrun) else { return false }
            if let provider, let eventProvider = meeting.provider, provider != eventProvider { return false }
            return true
        }
        func rank(_ m: MeetingCalendarContext) -> (Int, Int, Double, String) {
            let providerScore = (provider != nil && m.provider == provider) ? 0 : 1
            let inProgress = (m.start <= now && now <= m.end) ? 0 : 1
            return (providerScore, inProgress, abs(m.start.timeIntervalSince(now)), m.eventIdentifier)
        }
        return candidates.min { rank($0) < rank($1) }
    }
}

/// Coordinates call prompts with the calendar: dismissing a prompt for a call that matched an
/// event suppresses prompts for *any* app during that event (e.g. the user moves from the
/// browser to the desktop app), until the event ends. Per-app snoozing stays in `CallDetector`.
public struct CalendarPromptSuppression: Sendable, Equatable {
    private var dismissed: [String: Date] = [:]

    public init() {}

    public mutating func dismiss(_ context: MeetingCalendarContext) {
        dismissed[context.eventIdentifier] = max(dismissed[context.eventIdentifier] ?? .distantPast, context.end)
    }

    public func isSuppressed(_ context: MeetingCalendarContext?, now: Date) -> Bool {
        guard let context, let until = dismissed[context.eventIdentifier] else { return false }
        return now < until
    }

    /// Drops dismissals for events that have ended.
    public mutating func prune(now: Date) {
        dismissed = dismissed.filter { now < $0.value }
    }

    public var dismissedCount: Int { dismissed.count }
}
