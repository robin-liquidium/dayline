import Foundation

/// Snapshot of the active system time zone used to detect runtime zone and offset shifts.
struct SystemTimeZoneSnapshot: Equatable, Sendable {
  let identifier: String
  let secondsFromGMT: Int

  /// Captures the current system time zone identity and offset at the supplied moment.
  static func current(
    at date: Date = Date(),
    timeZone: TimeZone = .autoupdatingCurrent
  ) -> Self {
    Self(identifier: timeZone.identifier, secondsFromGMT: timeZone.secondsFromGMT(for: date))
  }

  /// Concrete time zone resolved from this snapshot.
  var timeZone: TimeZone {
    TimeZone(identifier: identifier)
      ?? TimeZone(secondsFromGMT: secondsFromGMT)
      ?? .autoupdatingCurrent
  }
}

/// Shared display formatters for compact menu bar text.
enum DisplayFormatters {
  /// Relative formatter for the last refresh timestamp.
  static let relative: RelativeDateTimeFormatter = {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .short
    return formatter
  }()

  /// Formats an event time range for one-line display in the active time zone.
  static func eventTimeRange(
    start: Date,
    end: Date,
    now: Date = Date(),
    timeZone: TimeZone = .autoupdatingCurrent,
    locale: Locale = .autoupdatingCurrent
  ) -> String {
    let style = formatStyle(date: .omitted, time: .shortened, timeZone: timeZone, locale: locale)
    if start <= now && end > now {
      return "Now until \(end.formatted(style))"
    }
    return "\(start.formatted(style))-\(end.formatted(style))"
  }

  /// Formats a single clock time (such as the full-screen alert clock) in the active time zone.
  static func clockTime(
    _ date: Date,
    timeZone: TimeZone = .autoupdatingCurrent,
    locale: Locale = .autoupdatingCurrent
  ) -> String {
    date.formatted(formatStyle(date: .omitted, time: .shortened, timeZone: timeZone, locale: locale))
  }

  /// Formats an event date and time range for the hover preview popover.
  static func eventPreviewTimeRange(
    for event: CalendarEventItem,
    timeZone: TimeZone = .autoupdatingCurrent,
    locale: Locale = .autoupdatingCurrent
  ) -> String {
    let event = event.resolved(in: timeZone)
    var calendar = Calendar.autoupdatingCurrent
    calendar.timeZone = timeZone
    let dayStyle = formatStyle(date: .abbreviated, time: .omitted, timeZone: timeZone, locale: locale)
    if event.isAllDay {
      let inclusiveEnd = Self.inclusiveAllDayEnd(for: event, calendar: calendar)
      let startDay = event.startDate.formatted(dayStyle)
      let endDay = inclusiveEnd.formatted(dayStyle)
      return calendar.isDate(event.startDate, inSameDayAs: inclusiveEnd)
        ? "\(startDay), all day"
        : "\(startDay) – \(endDay), all day"
    }
    let timeStyle = formatStyle(date: .omitted, time: .shortened, timeZone: timeZone, locale: locale)
    let start = event.startDate.formatted(timeStyle)
    let end = event.endDate.formatted(timeStyle)
    let day = event.startDate.formatted(dayStyle)
    return "\(day), \(start) – \(end)"
  }

  /// Formats a meeting start time for compact menu bar countdown text.
  static func menuBarEventStart(_ start: Date, now: Date = Date()) -> String {
    let secondsUntilStart = start.timeIntervalSince(now)
    guard secondsUntilStart > 30 else {
      return "now"
    }

    let minutesUntilStart = max(1, Int(ceil(secondsUntilStart / 60)))
    return "in \(minutesUntilStart)m"
  }

  /// Formats the last updated timestamp for the header.
  static func lastUpdated(_ date: Date?) -> String {
    guard let date else {
      return "Not updated yet"
    }
    let elapsed = Date().timeIntervalSince(date)
    guard elapsed >= 5 else {
      return "Updated now"
    }
    return "Updated \(relative.localizedString(fromTimeInterval: -elapsed))"
  }

  /// Converts an exclusive all-day end into a display end without preceding the start.
  static func inclusiveAllDayEnd(for event: CalendarEventItem, calendar: Calendar) -> Date {
    let candidate = calendar.date(byAdding: .day, value: -1, to: event.endDate) ?? event.endDate
    return max(event.startDate, candidate)
  }

  /// Formats a Linear `YYYY-MM-DD` due date for compact metadata.
  static func linearDueDate(
    _ rawDate: String,
    locale: Locale = .autoupdatingCurrent
  ) -> String {
    let parts = rawDate.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 3,
          let year = Int(parts[0]),
          let month = Int(parts[1]),
          let day = Int(parts[2]) else {
      return rawDate
    }

    let utc = TimeZone(secondsFromGMT: 0)!
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = utc
    guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else {
      return rawDate
    }

    let style = Date.FormatStyle(
      date: .abbreviated,
      time: .omitted,
      locale: locale,
      calendar: calendar,
      timeZone: utc
    )
    return date.formatted(style)
  }

  /// Formats an Apple Reminder due date without losing date-only versus timed meaning.
  static func appleReminderDueDate(
    _ dueDate: AppleReminderDueDate,
    timeZone: TimeZone = .autoupdatingCurrent,
    locale: Locale = .autoupdatingCurrent
  ) -> String {
    switch dueDate {
    case .dateOnly(let year, let month, let day):
      let utc = TimeZone(secondsFromGMT: 0)!
      var calendar = Calendar(identifier: .gregorian)
      calendar.timeZone = utc
      let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) ?? dueDate.date
      let style = Date.FormatStyle(
        date: .abbreviated,
        time: .omitted,
        locale: locale,
        calendar: calendar,
        timeZone: utc
      )
      return date.formatted(style)

    case .timed(let date, let timeZoneIdentifier):
      let resolvedTimeZone = timeZoneIdentifier.flatMap(TimeZone.init(identifier:)) ?? timeZone
      let style = formatStyle(
        date: .abbreviated,
        time: .shortened,
        timeZone: resolvedTimeZone,
        locale: locale
      )
      return date.formatted(style)
    }
  }

  /// Formats a local note timestamp for compact metadata.
  static func noteDate(
    _ date: Date,
    timeZone: TimeZone = .autoupdatingCurrent,
    locale: Locale = .autoupdatingCurrent
  ) -> String {
    date.formatted(formatStyle(date: .abbreviated, time: .shortened, timeZone: timeZone, locale: locale))
  }

  /// Builds a dynamic format style pinned to the supplied time zone and locale.
  private static func formatStyle(
    date: Date.FormatStyle.DateStyle,
    time: Date.FormatStyle.TimeStyle,
    timeZone: TimeZone,
    locale: Locale
  ) -> Date.FormatStyle {
    var calendar = Calendar.autoupdatingCurrent
    calendar.timeZone = timeZone
    return Date.FormatStyle(
      date: date,
      time: time,
      locale: locale,
      calendar: calendar,
      timeZone: timeZone
    )
  }
}
