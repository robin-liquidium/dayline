import Foundation
import Testing
@testable import Dayline

struct TimeZoneDisplayTests {
  private static let enUS = Locale(identifier: "en_US")

  /// Normalizes ICU's narrow no-break space before AM/PM for readable assertions.
  private static func normalized(_ value: String) -> String {
    value.replacingOccurrences(of: "\u{202F}", with: " ")
  }

  @Test func eventTimeRangeFormatsInActiveTimeZone() throws {
    let start = try #require(DateParsers.rfc3339Date(from: "2026-12-16T14:00:00Z"))
    let end = try #require(DateParsers.rfc3339Date(from: "2026-12-16T14:30:00Z"))
    let beforeStart = try #require(DateParsers.rfc3339Date(from: "2026-12-16T13:01:00Z"))
    let duringMeeting = try #require(DateParsers.rfc3339Date(from: "2026-12-16T14:10:00Z"))
    let singapore = try #require(TimeZone(identifier: "Asia/Singapore"))
    let berlin = try #require(TimeZone(identifier: "Europe/Berlin"))

    #expect(
      Self.normalized(DisplayFormatters.eventTimeRange(
        start: start,
        end: end,
        now: beforeStart,
        timeZone: singapore,
        locale: Self.enUS
      )) == "10:00 PM-10:30 PM"
    )
    #expect(
      Self.normalized(DisplayFormatters.eventTimeRange(
        start: start,
        end: end,
        now: beforeStart,
        timeZone: berlin,
        locale: Self.enUS
      )) == "3:00 PM-3:30 PM"
    )
    #expect(
      Self.normalized(DisplayFormatters.eventTimeRange(
        start: start,
        end: end,
        now: duringMeeting,
        timeZone: singapore,
        locale: Self.enUS
      )) == "Now until 10:30 PM"
    )
    #expect(
      Self.normalized(DisplayFormatters.eventTimeRange(
        start: start,
        end: end,
        now: duringMeeting,
        timeZone: berlin,
        locale: Self.enUS
      )) == "Now until 3:30 PM"
    )
  }

  @Test func previewNoteAndClockFormattersFollowSuppliedTimeZone() throws {
    let start = try #require(DateParsers.rfc3339Date(from: "2026-12-16T14:00:00Z"))
    let end = try #require(DateParsers.rfc3339Date(from: "2026-12-16T14:30:00Z"))
    let singapore = try #require(TimeZone(identifier: "Asia/Singapore"))
    let berlin = try #require(TimeZone(identifier: "Europe/Berlin"))
    let event = CalendarEventItem(
      id: "roadmap",
      title: "Quarterly roadmap review",
      startDate: start,
      endDate: end,
      location: nil,
      calendarURL: nil,
      openURL: nil
    )

    #expect(
      Self.normalized(DisplayFormatters.eventPreviewTimeRange(
        for: event,
        timeZone: singapore,
        locale: Self.enUS
      )) == "Dec 16, 2026, 10:00 PM – 10:30 PM"
    )
    #expect(
      Self.normalized(DisplayFormatters.eventPreviewTimeRange(
        for: event,
        timeZone: berlin,
        locale: Self.enUS
      )) == "Dec 16, 2026, 3:00 PM – 3:30 PM"
    )
    #expect(
      Self.normalized(DisplayFormatters.clockTime(start, timeZone: singapore, locale: Self.enUS))
        == "10:00 PM"
    )
    #expect(
      Self.normalized(DisplayFormatters.clockTime(start, timeZone: berlin, locale: Self.enUS))
        == "3:00 PM"
    )
    #expect(
      Self.normalized(DisplayFormatters.noteDate(start, timeZone: singapore, locale: Self.enUS))
        .contains("10:00 PM")
    )
    #expect(
      Self.normalized(DisplayFormatters.noteDate(start, timeZone: berlin, locale: Self.enUS))
        .contains("3:00 PM")
    )
  }

  @Test func dateOnlyDueDatesStayOnExactCalendarDayAndTimedRemindersFollowTimeZone() throws {
    let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let berlin = try #require(TimeZone(identifier: "Europe/Berlin"))
    let instant = try #require(DateParsers.rfc3339Date(from: "2026-12-16T14:00:00Z"))

    #expect(DisplayFormatters.linearDueDate("2026-12-16", locale: Self.enUS) == "Dec 16, 2026")
    #expect(
      DisplayFormatters.appleReminderDueDate(
        .dateOnly(year: 2026, month: 12, day: 16),
        timeZone: losAngeles,
        locale: Self.enUS
      ) == "Dec 16, 2026"
    )
    #expect(
      Self.normalized(DisplayFormatters.appleReminderDueDate(
        .timed(instant, timeZoneIdentifier: nil),
        timeZone: berlin,
        locale: Self.enUS
      )).contains("3:00 PM")
    )
    #expect(
      Self.normalized(DisplayFormatters.appleReminderDueDate(
        .timed(instant, timeZoneIdentifier: "Asia/Singapore"),
        timeZone: berlin,
        locale: Self.enUS
      )).contains("10:00 PM")
    )
  }

  @Test func googleFloatingAllDayDateResolvesInSuppliedTimeZone() throws {
    let singapore = try #require(TimeZone(identifier: "Asia/Singapore"))
    let berlin = try #require(TimeZone(identifier: "Europe/Berlin"))
    let raw = GoogleCalendarEventDate(dateTime: nil, date: "2026-12-16", timeZone: nil)

    #expect(raw.resolvedDate(in: singapore) == DateParsers.rfc3339Date(from: "2026-12-15T16:00:00Z"))
    #expect(raw.resolvedDate(in: berlin) == DateParsers.rfc3339Date(from: "2026-12-15T23:00:00Z"))
  }

  @Test func systemTimeZoneSnapshotDetectsZoneAndDSTTransitions() throws {
    let winter = try #require(DateParsers.rfc3339Date(from: "2026-01-15T12:00:00Z"))
    let summer = try #require(DateParsers.rfc3339Date(from: "2026-07-15T12:00:00Z"))
    let singapore = try #require(TimeZone(identifier: "Asia/Singapore"))
    let berlin = try #require(TimeZone(identifier: "Europe/Berlin"))

    let singaporeWinter = SystemTimeZoneSnapshot.current(at: winter, timeZone: singapore)
    let berlinWinter = SystemTimeZoneSnapshot.current(at: winter, timeZone: berlin)
    let berlinSummer = SystemTimeZoneSnapshot.current(at: summer, timeZone: berlin)

    #expect(singaporeWinter != berlinWinter)
    #expect(berlinWinter.identifier == berlinSummer.identifier)
    #expect(berlinWinter != berlinSummer)
  }

  @Test @MainActor func statusStoreRepartitionsAgendaWhenSystemTimeZoneChanges() throws {
    let now = try #require(DateParsers.rfc3339Date(from: "2026-12-16T13:01:00Z"))
    let singapore = try #require(TimeZone(identifier: "Asia/Singapore"))
    let berlin = try #require(TimeZone(identifier: "Europe/Berlin"))

    let afternoonEurope = CalendarEventItem(
      id: "meeting-a",
      title: "Quarterly roadmap review",
      startDate: try #require(DateParsers.rfc3339Date(from: "2026-12-16T14:00:00Z")),
      endDate: try #require(DateParsers.rfc3339Date(from: "2026-12-16T14:30:00Z")),
      location: nil,
      calendarURL: nil,
      openURL: nil
    )
    // 18:00Z is 02:00 Dec 17 in Singapore (tomorrow) and 19:00 Dec 16 in Berlin (today).
    let eveningEurope = CalendarEventItem(
      id: "meeting-b",
      title: "Evening sync",
      startDate: try #require(DateParsers.rfc3339Date(from: "2026-12-16T18:00:00Z")),
      endDate: try #require(DateParsers.rfc3339Date(from: "2026-12-16T18:30:00Z")),
      location: nil,
      calendarURL: nil,
      openURL: nil
    )

    let baseMock = MockData.make(now: now)
    let mock = MockData(
      issueSources: baseMock.issueSources,
      availableUpdateVersion: nil,
      events: [afternoonEurope],
      tomorrowEvents: [eveningEurope],
      allDayEvents: [],
      tomorrowAllDayEvents: [],
      appleCalendars: baseMock.appleCalendars,
      issues: [],
      notes: [],
      connectionStatuses: baseMock.connectionStatuses,
      googleAccounts: baseMock.googleAccounts,
      githubIssues: [],
      appleReminderLists: [],
      appleReminders: [],
      teams: [],
      users: [],
      projects: [],
      cycles: [],
      labels: [],
      milestones: []
    )
    let store = StatusStore(mockData: mock)

    store.syncSystemTimeZoneIfNeeded(now: now, timeZone: singapore)
    #expect(store.displayTimeZone.identifier == "Asia/Singapore")
    #expect(store.events.map(\.id) == ["meeting-a"])
    #expect(store.tomorrowEvents.map(\.id) == ["meeting-b"])

    let didSwitch = store.syncSystemTimeZoneIfNeeded(now: now, timeZone: berlin)
    #expect(didSwitch)
    #expect(store.displayTimeZone.identifier == "Europe/Berlin")
    #expect(store.events.map(\.id) == ["meeting-a", "meeting-b"])
    #expect(store.tomorrowEvents.isEmpty)

    let redundantSwitch = store.syncSystemTimeZoneIfNeeded(now: now, timeZone: berlin)
    #expect(!redundantSwitch)
  }

  @Test @MainActor func cachedFloatingAllDayEventDoesNotBleedIntoPreviousDayAfterTimeZoneSwitch() throws {
    let now = try #require(DateParsers.rfc3339Date(from: "2026-12-16T13:01:00Z"))
    let singapore = try #require(TimeZone(identifier: "Asia/Singapore"))
    let berlin = try #require(TimeZone(identifier: "Europe/Berlin"))

    let floatingRange = FloatingCalendarDateRange(
      startDateString: "2026-12-17",
      endDateString: "2026-12-18"
    )
    let singaporeBounds = try #require(floatingRange.resolvedBounds(in: singapore))
    let tomorrowAllDay = CalendarEventItem(
      id: "all-day-dec-17",
      title: "Team offsite",
      startDate: singaporeBounds.start,
      endDate: singaporeBounds.end,
      location: nil,
      isAllDay: true,
      calendarURL: nil,
      openURL: nil,
      floatingAllDayRange: floatingRange
    )

    let baseMock = MockData.make(now: now)
    let mock = MockData(
      issueSources: baseMock.issueSources,
      availableUpdateVersion: nil,
      events: [],
      tomorrowEvents: [],
      allDayEvents: [],
      tomorrowAllDayEvents: [tomorrowAllDay],
      appleCalendars: baseMock.appleCalendars,
      issues: [],
      notes: [],
      connectionStatuses: baseMock.connectionStatuses,
      googleAccounts: baseMock.googleAccounts,
      githubIssues: [],
      appleReminderLists: [],
      appleReminders: [],
      teams: [],
      users: [],
      projects: [],
      cycles: [],
      labels: [],
      milestones: []
    )
    let store = StatusStore(mockData: mock)

    store.syncSystemTimeZoneIfNeeded(now: now, timeZone: singapore)
    #expect(store.allDayEvents.isEmpty)
    #expect(store.tomorrowAllDayEvents.map(\.id) == ["all-day-dec-17"])

    #expect(store.syncSystemTimeZoneIfNeeded(now: now, timeZone: berlin))
    #expect(store.allDayEvents.isEmpty)
    #expect(store.tomorrowAllDayEvents.map(\.id) == ["all-day-dec-17"])
    #expect(
      DisplayFormatters.eventPreviewTimeRange(
        for: try #require(store.tomorrowAllDayEvents.first),
        timeZone: berlin,
        locale: Self.enUS
      ) == "Dec 17, 2026, all day"
    )
  }

  @Test @MainActor func agendaDayBoundariesStayExactAcrossMidnightDSTSpringForward() throws {
    let havana = try #require(TimeZone(identifier: "America/Havana"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = havana

    // Havana springs forward at 00:00 -> 01:00 on 2027-03-14.
    let noonOnSpringForward = try #require(calendar.date(from: DateComponents(
      timeZone: havana,
      year: 2027,
      month: 3,
      day: 14,
      hour: 12,
      minute: 0
    )))
    let march15HalfPastMidnight = try #require(calendar.date(from: DateComponents(
      timeZone: havana,
      year: 2027,
      month: 3,
      day: 15,
      hour: 0,
      minute: 30
    )))

    let boundaries = StatusStore.agendaDayBoundaries(for: noonOnSpringForward, calendar: calendar)
    let tomorrowComponents = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: boundaries.tomorrowStart)

    #expect(tomorrowComponents.year == 2027)
    #expect(tomorrowComponents.month == 3)
    #expect(tomorrowComponents.day == 15)
    #expect(tomorrowComponents.hour == 0)
    #expect(tomorrowComponents.minute == 0)
    #expect(march15HalfPastMidnight >= boundaries.tomorrowStart)
    #expect(FloatingCalendarDateRange.parse("2026-02-31", in: havana) == nil)
  }
}
