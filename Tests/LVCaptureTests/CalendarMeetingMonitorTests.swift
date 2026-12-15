import Foundation
import LVCore
import Synchronization
import Testing
@testable import LVCapture

/// In-memory calendar. Records the queried range; never touches EventKit or TCC.
final class FakeCalendar: CalendarEventProviding {
    private let state: Mutex<(access: CalendarAccess, records: [CalendarEventRecord], queries: [(Date, Date)], requests: Int)>

    init(access: CalendarAccess = .granted, records: [CalendarEventRecord]) {
        state = Mutex((access, records, [], 0))
    }

    var queries: [(Date, Date)] { state.withLock { $0.queries } }
    var requests: Int { state.withLock { $0.requests } }

    func access() -> CalendarAccess { state.withLock { $0.access } }

    func requestAccess() async -> CalendarAccess {
        state.withLock {
            $0.requests += 1
            if $0.access == .notDetermined { $0.access = .granted }
            return $0.access
        }
    }

    func events(from start: Date, to end: Date) async -> [CalendarEventRecord] {
        state.withLock { s in
            s.queries.append((start, end))
            guard s.access == .granted else { return [] }
            return s.records.filter { $0.end > start && $0.start < end }
        }
    }
}

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ minutes: Double) -> Date { now.addingTimeInterval(minutes * 60) }

private func event(_ id: String, _ title: String = "Sync", from: Double, to: Double, url: String? = nil, location: String? = nil, notes: String? = nil, allDay: Bool = false, cancelled: Bool = false, declined: Bool = false, attendees: [MeetingAttendee] = []) -> CalendarEventRecord {
    CalendarEventRecord(identifier: id, title: title, start: at(from), end: at(to), isAllDay: allDay, isCancelled: cancelled, currentUserDeclined: declined, url: url.flatMap(URL.init(string:)), location: location, notes: notes, attendees: attendees)
}

@Suite struct CalendarMeetingMonitorTests {
    @Test func reminderWindowUsesSelectedLeadAndRequiresAnOpenMeetingLink() throws {
        let url = "https://acme.zoom.us/j/1"
        let meeting = try #require(CalendarMeetingMonitor.context(from: event("a", from: 15, to: 30, url: url)))
        #expect(CalendarMeetingMonitor.isReminderCandidate(meeting, now: now, lead: .fifteen))
        #expect(!CalendarMeetingMonitor.isReminderCandidate(meeting, now: now, lead: .ten))
        #expect(CalendarMeetingMonitor.isReminderCandidate(meeting, now: at(16), lead: .two))
        #expect(!CalendarMeetingMonitor.isReminderCandidate(meeting, now: at(16.1), lead: .two))

        let ended = try #require(CalendarMeetingMonitor.context(from: event("b", from: -1, to: 0, url: url)))
        #expect(!CalendarMeetingMonitor.isReminderCandidate(ended, now: now, lead: .two))
        let noLink = try #require(CalendarMeetingMonitor.context(from: event("c", from: 0, to: 30)))
        #expect(!CalendarMeetingMonitor.isReminderCandidate(noLink, now: now, lead: .two))
    }

    @Test func exclusionsApplyToUpcomingAndMatching() async {
        var excluded = event("excluded", from: 0, to: 30)
        excluded.calendarID = "personal"
        var free = event("free", from: -1, to: 30)
        free.isFree = true
        var pending = event("pending", from: -2, to: 30)
        pending.currentUserUnanswered = true
        let busy = event("busy", from: -3, to: 30)
        let provider = FakeCalendar(records: [excluded, free, pending, busy])
        let monitor = CalendarMeetingMonitor(provider: provider)
        #expect(await monitor.context(for: nil, now: now)?.eventIdentifier == "excluded")

        monitor.updateFilters(.init(excludedCalendarIDs: ["personal"], hideFreeEvents: true, hideUnansweredInvites: true))
        #expect(await monitor.upcomingMeetings(now: now).map(\.eventIdentifier) == ["busy"])
        #expect(await monitor.context(for: nil, now: now)?.eventIdentifier == "busy")

        monitor.updateFilters(.init(excludedCalendarIDs: ["personal"]))
        #expect(await monitor.upcomingMeetings(now: now).map(\.eventIdentifier) == ["busy", "pending", "free"])
        #expect(provider.requests == 0)
    }

    @Test func filtersIneligibleEventsAndSortsByStart() async {
        let calendar = FakeCalendar(records: [
            event("b", "Design review", from: 5, to: 35),
            event("a", "Standup", from: -5, to: 10),
            event("allday", "Offsite", from: -600, to: 600, allDay: true),
            event("cancelled", from: 0, to: 30, cancelled: true),
            event("declined", from: 0, to: 30, declined: true),
            event("past", from: -120, to: -60),
            event("zero", from: 10, to: 10),
        ])
        let monitor = CalendarMeetingMonitor(provider: calendar)
        let meetings = await monitor.upcomingMeetings(now: now)
        #expect(meetings.map(\.eventIdentifier) == ["a", "b"])
        #expect(meetings.first?.title == "Standup")
    }

    @Test func extractsProviderFromURLThenLocationThenNotes() {
        let fromURL = CalendarMeetingMonitor.context(from: event("1", from: 0, to: 30, url: "https://meet.google.com/abc-defg-hij", notes: "https://acme.zoom.us/j/1"))
        #expect(fromURL?.provider == .googleMeet)
        let fromLocation = CalendarMeetingMonitor.context(from: event("2", from: 0, to: 30, location: "Microsoft Teams Meeting https://teams.microsoft.com/l/meetup-join/abc", notes: "https://acme.zoom.us/j/1"))
        #expect(fromLocation?.provider == .microsoftTeams)
        let fromNotes = CalendarMeetingMonitor.context(from: event("3", from: 0, to: 30, location: "Room 4", notes: "Join: https://acme.webex.com/meet/x\nThanks"))
        #expect(fromNotes?.provider == .webex)
        #expect(fromNotes?.joinURL?.absoluteString == "https://acme.webex.com/meet/x")
        let none = CalendarMeetingMonitor.context(from: event("4", from: 0, to: 30, location: "Cafe"))
        #expect(none?.provider == nil)
        #expect(none?.joinURL == nil)
    }

    @Test func notesAreTruncatedTo16KBOnCharacterBoundary() {
        let filler = String(repeating: "é", count: 10_000) // 2 bytes each = 20,000 bytes
        let record = event("long", from: 0, to: 30, notes: filler + " https://meet.google.com/abc-defg-hij")
        #expect(record.notes!.utf8.count <= CalendarEventRecord.maximumNotesBytes)
        #expect(record.notes!.utf8.count == 16_384)
        #expect(record.notes!.allSatisfy { $0 == "é" })
        // A link beyond the bound is not parsed.
        #expect(CalendarMeetingMonitor.context(from: record)?.provider == nil)

        let emoji = String(repeating: "👩‍👩‍👧", count: 2_000) // 18 bytes per grapheme
        let cut = CalendarEventRecord.truncate(emoji, maxBytes: 100)
        #expect(cut.utf8.count <= 100)
        #expect(cut.count == 5)
        #expect(CalendarEventRecord.truncate("short", maxBytes: 100) == "short")
    }

    @Test func attendeesAndTitleCarryIntoContext() {
        let people = [
            MeetingAttendee(name: "Ada", email: "ada@example.com", isOrganizer: true),
            MeetingAttendee(name: nil, email: "bob@example.com"),
            MeetingAttendee(name: "Me", email: nil, isCurrentUser: true),
        ]
        let context = CalendarMeetingMonitor.context(from: event("x", "  Quarterly planning \n", from: 0, to: 60, attendees: people))
        #expect(context?.title == "Quarterly planning")
        #expect(context?.attendees.map(\.displayName) == ["Ada", "bob@example.com", "Me"])
        #expect(context?.attendees.first?.isOrganizer == true)
    }

    @Test func bestMatchPrefersProviderThenInProgressThenClosestStart() {
        let zoomLater = MeetingCalendarContext(eventIdentifier: "zoom-later", title: "Z", start: at(5), end: at(35), provider: .zoom)
        let meetNow = MeetingCalendarContext(eventIdentifier: "meet-now", title: "M", start: at(-10), end: at(20), provider: .googleMeet)
        let plainNow = MeetingCalendarContext(eventIdentifier: "plain-now", title: "P", start: at(-2), end: at(28))
        let plainOld = MeetingCalendarContext(eventIdentifier: "plain-old", title: "O", start: at(-50), end: at(-1))
        let all = [zoomLater, meetNow, plainNow, plainOld]

        // A Zoom call: the Zoom event wins even though it has not started (early join).
        #expect(CalendarMeetingMonitor.bestMatch(all, now: now, provider: .zoom)?.eventIdentifier == "zoom-later")
        // A Meet call: Meet event.
        #expect(CalendarMeetingMonitor.bestMatch(all, now: now, provider: .googleMeet)?.eventIdentifier == "meet-now")
        // Unknown provider (generic browser): in progress, closest start.
        #expect(CalendarMeetingMonitor.bestMatch(all, now: now, provider: nil)?.eventIdentifier == "plain-now")
        // Teams call: events with a different known provider are excluded.
        #expect(CalendarMeetingMonitor.bestMatch(all, now: now, provider: .microsoftTeams)?.eventIdentifier == "plain-now")
        // Too early / too late.
        #expect(CalendarMeetingMonitor.bestMatch([zoomLater], now: at(-6), provider: .zoom) == nil)
        #expect(CalendarMeetingMonitor.bestMatch([plainOld], now: at(15), provider: nil) == nil)
        #expect(CalendarMeetingMonitor.bestMatch([plainOld], now: at(13), provider: nil)?.eventIdentifier == "plain-old")
    }

    @Test func contextForDetectionUsesCalendar() async {
        let calendar = FakeCalendar(records: [
            event("standup", "Standup", from: -3, to: 12, url: "https://meet.google.com/abc-defg-hij"),
            event("zoom", "Customer call", from: 4, to: 34, notes: "https://acme.zoom.us/j/99"),
        ])
        let monitor = CalendarMeetingMonitor(provider: calendar)
        let detection = CallDetection(appID: "us.zoom.xos", provider: .zoom, kind: .knownApp, startedAt: 0, detectedAt: 2)
        let context = await monitor.context(for: detection, now: now)
        #expect(context?.eventIdentifier == "zoom")
        #expect(context?.title == "Customer call")
        #expect(context?.provider == .zoom)
        #expect(calendar.queries.count == 1)
    }

    @Test func genericBrowserGetsOnlyAnUnambiguousCurrentCallHint() async {
        let browser = CallDetection(appID: "com.google.chrome", provider: nil, kind: .genericBrowser, startedAt: 0, detectedAt: 20)
        let block = event("block", "Focus time", from: -2, to: 30)
        let later = event("later", from: 2, to: 20, url: "https://zoom.us/j/99")
        let meet = event("meet", from: -5, to: 20, url: "https://meet.google.com/abc-defg-hij")
        let overlapping = event("other", from: -10, to: 30, url: "https://zoom.us/j/99")

        let unique = CalendarMeetingMonitor(provider: FakeCalendar(records: [block, later, meet]))
        #expect(await unique.context(for: browser, now: now)?.eventIdentifier == "meet")
        let ambiguous = CalendarMeetingMonitor(provider: FakeCalendar(records: [meet, overlapping]))
        #expect(await ambiguous.context(for: browser, now: now) == nil)
        let noCall = CalendarMeetingMonitor(provider: FakeCalendar(records: [block, later]))
        #expect(await noCall.context(for: browser, now: now) == nil)
    }

    @Test func noAccessYieldsNothingAndNeverPromptsImplicitly() async {
        let calendar = FakeCalendar(access: .notDetermined, records: [event("a", from: 0, to: 30)])
        let monitor = CalendarMeetingMonitor(provider: calendar)
        #expect(await monitor.upcomingMeetings(now: now).isEmpty)
        #expect(await monitor.context(for: nil, now: now) == nil)
        #expect(calendar.requests == 0)
        #expect(await monitor.requestAccess() == .granted)
        #expect(calendar.requests == 1)
        #expect(await monitor.upcomingMeetings(now: now).map(\.eventIdentifier) == ["a"])
    }

    @Test func promptSuppressionCoversEventAcrossApps() {
        var suppression = CalendarPromptSuppression()
        let context = MeetingCalendarContext(eventIdentifier: "e1", title: "T", start: at(0), end: at(30), provider: .zoom)
        let other = MeetingCalendarContext(eventIdentifier: "e2", title: "U", start: at(0), end: at(30))
        #expect(!suppression.isSuppressed(context, now: now))
        suppression.dismiss(context)
        #expect(suppression.isSuppressed(context, now: at(10)))
        #expect(!suppression.isSuppressed(other, now: at(10)))
        #expect(!suppression.isSuppressed(nil, now: at(10)))
        #expect(!suppression.isSuppressed(context, now: at(30)))
        suppression.prune(now: at(31))
        #expect(suppression.dismissedCount == 0)
    }

    @Test func eventKitStatusMapping() {
        #expect(EventKitCalendarProvider.map(.fullAccess) == .granted)
        #expect(EventKitCalendarProvider.map(.writeOnly) == .writeOnly)
        #expect(EventKitCalendarProvider.map(.denied) == .denied)
        #expect(EventKitCalendarProvider.map(.restricted) == .denied)
        #expect(EventKitCalendarProvider.map(.notDetermined) == .notDetermined)
        #expect(EventKitCalendarProvider.email(from: URL(string: "mailto:ada%40example.com")!) == "ada@example.com")
        #expect(EventKitCalendarProvider.email(from: URL(string: "mailto:bob@example.com")!) == "bob@example.com")
        #expect(EventKitCalendarProvider.email(from: URL(string: "https://example.com")!) == nil)
    }
}

@Suite struct ReminderScheduleTests {
    @Test func snoozeIsLimitedToFiveMinutesAndNeverGoesPastStart() throws {
        let meeting = try #require(CalendarMeetingMonitor.context(from: event("a", from: 8, to: 30, url: "https://acme.zoom.us/j/1")))
        var schedule = ReminderSchedule()
        schedule.markShown(meeting)
        #expect(!schedule.ready(meeting, now: at(1)))
        schedule.snooze(meeting, now: now)
        #expect(!schedule.ready(meeting, now: at(4.99)))
        #expect(schedule.ready(meeting, now: at(5)))
        schedule.markShown(meeting)
        schedule.snooze(meeting, now: at(5))
        #expect(!schedule.ready(meeting, now: at(7.99)))
        #expect(schedule.ready(meeting, now: at(8)))
        #expect(!CalendarMeetingMonitor.isReminderCandidate(meeting, now: at(7.99), lead: .atStart))
        #expect(CalendarMeetingMonitor.isReminderCandidate(meeting, now: at(8), lead: .atStart))
        schedule.markShown(meeting)
        schedule.snooze(meeting, now: at(8))
        #expect(!schedule.ready(meeting, now: at(8)))
        var recurring = meeting
        recurring.start = at(100)
        #expect(schedule.ready(recurring, now: at(99)))
    }

    @Test func callOfferPreferencesRespectProviderAndBrowserIndependently() throws {
        var settings = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        let teams = CallDetection(appID: "com.microsoft.teams2", provider: .microsoftTeams, kind: .knownApp, startedAt: 1, detectedAt: 3)
        let browser = CallDetection(appID: "com.google.chrome", provider: nil, kind: .genericBrowser, startedAt: 1, detectedAt: 21)
        #expect(settings.allowsCallOffer(teams) && settings.allowsCallOffer(browser))
        settings.excludedCallProviders = [CallProvider.microsoftTeams.rawValue]
        #expect(!settings.allowsCallOffer(teams) && settings.allowsCallOffer(browser))
        settings.offerBrowserCalls = false
        settings.calendarReminderLead = .atStart
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded == settings)
        #expect(!decoded.allowsCallOffer(browser))
        settings.offerToRecordCalls = false
        settings.offerBrowserCalls = true
        #expect(!settings.allowsCallOffer(browser))
    }
}
