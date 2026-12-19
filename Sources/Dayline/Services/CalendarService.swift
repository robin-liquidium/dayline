import Foundation

/// Identity and calendar catalog discovered for one authenticated Google account.
struct GoogleAccountDiscovery: Sendable {
  let providerAccountID: String
  let displayLabel: String
  let calendars: [GoogleCalendarSource]
}

/// Bounded ETag cache for Google Calendar event pages so unchanged 2-minute
/// polls return 304 Not Modified without downloading or decoding JSON.
private actor CalendarETagCache {
  static let shared = CalendarETagCache()

  struct Entry {
    let etag: String
    let items: [GoogleCalendarEvent]
    let nextPageToken: String?
  }

  private var entries: [String: Entry] = [:]
  private let maxEntries = 64

  func entry(for key: String) -> Entry? {
    entries[key]
  }

  func store(_ entry: Entry, for key: String) {
    if entries.count >= maxEntries, entries[key] == nil {
      entries.removeAll(keepingCapacity: true)
    }
    entries[key] = entry
  }
}

/// Fetches and normalizes calendar metadata and events from the Google Calendar API.
struct CalendarService: Sendable {
  /// OAuth session supplying one Google account's access tokens.
  let authSession: OAuthSession

  init(authSession: OAuthSession = .google) {
    self.authSession = authSession
  }

  /// Loads the primary identity and complete readable calendar catalog for one account.
  func fetchAccountDiscovery() async throws -> GoogleAccountDiscovery {
    async let identity = fetchPrimaryCalendarIdentity()
    async let calendars = fetchCalendarSources()
    let (resolvedIdentity, resolvedCalendars) = try await (identity, calendars)
    return GoogleAccountDiscovery(
      providerAccountID: resolvedIdentity.id,
      displayLabel: resolvedIdentity.id,
      calendars: resolvedCalendars
    )
  }

  /// Loads the connected Google account label for compatibility with existing call sites.
  func fetchAccountLabel() async throws -> String {
    try await fetchPrimaryCalendarIdentity().id
  }

  /// Loads all calendars for which event details are readable, including hidden entries.
  func fetchCalendarSources() async throws -> [GoogleCalendarSource] {
    var sources: [GoogleCalendarSource] = []
    var pageToken: String?

    repeat {
      var components = URLComponents()
      components.scheme = "https"
      components.host = "www.googleapis.com"
      components.path = "/calendar/v3/users/me/calendarList"
      components.queryItems = [
        URLQueryItem(name: "maxResults", value: "250"),
        URLQueryItem(name: "minAccessRole", value: "reader"),
        URLQueryItem(name: "showDeleted", value: "false"),
        URLQueryItem(name: "showHidden", value: "true")
      ]
      if let pageToken {
        components.queryItems?.append(URLQueryItem(name: "pageToken", value: pageToken))
      }

      guard let url = components.url else {
        throw OAuthError.httpError(-1, "Could not build the Google calendar list URL.")
      }

      let data = try await authSession.authorizedData(for: URLRequest(url: url))
      let response = try JSONDecoder().decode(GoogleCalendarListResponse.self, from: data)
      sources.append(contentsOf: (response.items ?? []).map { entry in
        GoogleCalendarSource(
          id: entry.id,
          name: entry.displayName,
          isPrimary: entry.primary ?? false,
          isEnabled: entry.selected ?? false
        )
      })
      pageToken = response.nextPageToken
    } while pageToken != nil

    return sources
  }

  /// Loads timed events from one enabled calendar in a bounded agenda window,
  /// plus the occurrence keys of invitations the account owner declined.
  func fetchEvents(
    accountID: UUID,
    calendar: GoogleCalendarSource,
    from startDate: Date,
    to endDate: Date,
    cutoff: Date
  ) async throws -> CalendarEventBatch {
    var batch = CalendarEventBatch()
    var pageToken: String?

    repeat {
      guard let url = Self.eventsRequestURL(
        calendarID: calendar.id,
        from: startDate,
        to: endDate,
        pageToken: pageToken
      ) else {
        throw OAuthError.httpError(-1, "Could not build the Google Calendar request URL.")
      }

      let cacheKey = "\(accountID.uuidString)|\(calendar.id)|\(url.absoluteString)"
      let cached = await CalendarETagCache.shared.entry(for: cacheKey)
      let result = try await authSession.authorizedConditionalData(
        for: URLRequest(url: url),
        etag: cached?.etag
      )
      if let data = result.data {
        let response = try JSONDecoder().decode(GoogleCalendarEventsResponse.self, from: data)
        let items = response.items ?? []
        let page = Self.partition(items, accountID: accountID, calendar: calendar, now: cutoff)
        if let etag = result.etag {
          // Cache raw decoded events so 304 Not Modified always applies current
          // calendar metadata (e.g., renamed calendar label) and cutoff time.
          await CalendarETagCache.shared.store(
            CalendarETagCache.Entry(etag: etag, items: items, nextPageToken: response.nextPageToken),
            for: cacheKey
          )
        }
        batch.events += page.events
        batch.declinedKeys.formUnion(page.declinedKeys)
        pageToken = response.nextPageToken
      } else if let cached {
        let page = Self.partition(cached.items, accountID: accountID, calendar: calendar, now: cutoff)
        batch.events += page.events
        batch.declinedKeys.formUnion(page.declinedKeys)
        pageToken = cached.nextPageToken
      } else {
        pageToken = nil
      }
    } while pageToken != nil

    batch.events.sort { $0.startDate < $1.startDate }
    return batch
  }

  /// Splits Google events into display items and the account owner's declined
  /// invitations. `attendees[].self` means the owner of the calendar being read,
  /// so declines are only trusted on the account's primary calendar; other copies
  /// of those events (shared or team calendars) are hidden by key afterwards.
  static func partition(
    _ items: [GoogleCalendarEvent],
    accountID: UUID,
    calendar: GoogleCalendarSource,
    now: Date
  ) -> CalendarEventBatch {
    var batch = CalendarEventBatch()
    for item in items {
      if calendar.isPrimary, item.isDeclinedBySelf {
        if let key = item.occurrenceKey {
          batch.declinedKeys.insert(key)
        }
        continue
      }
      if let event = item.displayItem(accountID: accountID, calendar: calendar, now: now) {
        batch.events.append(event)
      }
    }
    return batch
  }

  /// Builds the bounded Events.list URL used for every result page.
  static func eventsRequestURL(
    calendarID: String,
    from startDate: Date,
    to endDate: Date,
    pageToken: String? = nil
  ) -> URL? {
    let isoFormatter = ISO8601DateFormatter()
    isoFormatter.timeZone = TimeZone(secondsFromGMT: 0)
    isoFormatter.formatOptions = [.withInternetDateTime]

    var components = URLComponents()
    components.scheme = "https"
    components.host = "www.googleapis.com"
    components.percentEncodedPath = "/calendar/v3/calendars/\(Self.percentEncode(calendarID))/events"
    components.queryItems = [
      URLQueryItem(name: "timeMin", value: isoFormatter.string(from: startDate)),
      URLQueryItem(name: "timeMax", value: isoFormatter.string(from: endDate)),
      URLQueryItem(name: "singleEvents", value: "true"),
      URLQueryItem(name: "orderBy", value: "startTime"),
      URLQueryItem(name: "maxResults", value: "2500"),
      // Only the signed-in attendee is needed to detect declined invitations.
      URLQueryItem(name: "maxAttendees", value: "1"),
      URLQueryItem(name: "fields", value: Self.eventFields)
    ]
    if let pageToken {
      components.queryItems?.append(URLQueryItem(name: "pageToken", value: pageToken))
    }
    return components.url
  }

  /// Partial response covering exactly the fields `GoogleCalendarEvent` decodes.
  private static let eventFields = "nextPageToken,items(id,iCalUID,status,summary,start,end,originalStartTime,"
    + "location,hangoutLink,conferenceData/entryPoints(entryPointType,uri),htmlLink,attendees(self,responseStatus))"

  /// Loads the primary calendar identity, whose ID is the stable Google account email.
  private func fetchPrimaryCalendarIdentity() async throws -> GoogleCalendarIdentity {
    let url = URL(string: "https://www.googleapis.com/calendar/v3/calendars/primary")!
    let data = try await authSession.authorizedData(for: URLRequest(url: url))
    return try JSONDecoder().decode(GoogleCalendarIdentity.self, from: data)
  }

  /// Percent-encodes one URL path component using strict RFC 3986 unreserved characters.
  private static func percentEncode(_ value: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
  }
}

/// Display events from one source plus occurrence keys the user declined there.
struct CalendarEventBatch: Sendable {
  var events: [CalendarEventItem] = []
  var declinedKeys: Set<String> = []
}

/// Primary calendar identity used to identify a Google account.
private struct GoogleCalendarIdentity: Decodable {
  let id: String
}

/// Paginated response returned by CalendarList.list.
private struct GoogleCalendarListResponse: Decodable {
  let items: [GoogleCalendarListEntry]?
  let nextPageToken: String?
}

/// One readable calendar in a Google account's calendar list.
private struct GoogleCalendarListEntry: Decodable {
  let id: String
  let summary: String?
  let summaryOverride: String?
  let primary: Bool?
  let selected: Bool?

  var displayName: String {
    let preferred = summaryOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !preferred.isEmpty {
      return preferred
    }
    let fallback = summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return fallback.isEmpty ? id : fallback
  }
}

/// Paginated response returned by Events.list.
private struct GoogleCalendarEventsResponse: Decodable {
  let items: [GoogleCalendarEvent]?
  let nextPageToken: String?
}

/// Google Calendar event shape used by the app.
struct GoogleCalendarEvent: Decodable {
  let id: String
  let iCalUID: String?
  let status: String?
  let summary: String?
  let start: GoogleCalendarEventDate
  let end: GoogleCalendarEventDate
  let originalStartTime: GoogleCalendarEventDate?
  let location: String?
  let hangoutLink: String?
  let conferenceData: GoogleCalendarConferenceData?
  let htmlLink: String?
  let attendees: [GoogleCalendarAttendee]?

  /// Key shared by every copy of this occurrence, across calendars and EventKit.
  var occurrenceKey: String? {
    guard let iCalUID, let occurrenceDate = originalStartTime?.resolvedDate ?? start.resolvedDate else {
      return nil
    }
    return "\(iCalUID)|\(occurrenceDate.timeIntervalSince1970)"
  }

  /// Whether the owner of the calendar being read declined this invitation.
  var isDeclinedBySelf: Bool {
    attendees?.contains { $0.isSelf == true && $0.responseStatus == "declined" } == true
  }

  /// Converts a Google event into one account- and calendar-scoped display item.
  func displayItem(accountID: UUID, calendar: GoogleCalendarSource, now: Date) -> CalendarEventItem? {
    let isAllDay = start.isDateOnly && end.isDateOnly
    guard status != "cancelled",
          let startDate = start.resolvedDate,
          let endDate = end.resolvedDate,
          endDate > now else {
      return nil
    }

    let deduplicationKey = occurrenceKey
    let structuredMeetingURL = CalendarEventItem.safeWebURL(conferenceURL)
    let locationURL = location.flatMap(Self.firstURL(in:)).flatMap(CalendarEventItem.safeWebURL)
    let meetingURL = structuredMeetingURL ?? CalendarEventItem.recognizedMeetingURL(locationURL)
    let calendarURL = CalendarEventItem.safeWebURL(htmlLink.flatMap(URL.init(string:)))
    let floatingAllDayRange: FloatingCalendarDateRange? = if isAllDay,
      let startRaw = start.date,
      let endRaw = end.date {
      FloatingCalendarDateRange(startDateString: startRaw, endDateString: endRaw)
    } else {
      nil
    }
    return CalendarEventItem(
      id: CalendarEventItem.compositeID(accountID: accountID, calendarID: calendar.id, eventID: id),
      title: (summary?.isEmpty == false ? summary : "Untitled event") ?? "Untitled event",
      startDate: startDate,
      endDate: endDate,
      location: location,
      isAllDay: isAllDay,
      calendarURL: calendarURL,
      meetingURL: meetingURL,
      openURL: meetingURL ?? locationURL ?? calendarURL,
      sourceCalendarNames: [calendar.name],
      sourceIDs: [CalendarEventItem.sourceID(accountID: accountID, calendarID: calendar.id)],
      deduplicationKey: deduplicationKey,
      floatingAllDayRange: floatingAllDayRange
    )
  }

  /// Best structured conferencing URL from Google Calendar.
  private var conferenceURL: URL? {
    if let hangoutURL = CalendarEventItem.safeWebURL(hangoutLink.flatMap(URL.init(string:))) {
      return hangoutURL
    }
    let entries = conferenceData?.entryPoints ?? []
    if let videoURL = entries
      .first(where: { $0.entryPointType == "video" })
      .flatMap({ CalendarEventItem.safeWebURL($0.url) }) {
      return videoURL
    }
    return entries.lazy
      .filter { $0.entryPointType?.lowercased() != "more" }
      .compactMap { CalendarEventItem.safeWebURL($0.url) }
      .first
  }

  /// Finds the first URL embedded in a location string.
  private static func firstURL(in text: String) -> URL? {
    let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return detector?.firstMatch(in: text, options: [], range: range)?.url
  }
}

/// Attendee entry; with `maxAttendees=1` Google returns only the signed-in user.
struct GoogleCalendarAttendee: Decodable {
  let isSelf: Bool?
  let responseStatus: String?

  enum CodingKeys: String, CodingKey {
    case isSelf = "self"
    case responseStatus
  }
}

struct GoogleCalendarConferenceData: Decodable {
  let entryPoints: [GoogleCalendarEntryPoint]?
}

struct GoogleCalendarEntryPoint: Decodable {
  let entryPointType: String?
  let uri: String?

  var url: URL? {
    uri.flatMap(URL.init(string:))
  }
}

/// Google Calendar timestamp or floating all-day date.
struct GoogleCalendarEventDate: Decodable {
  let dateTime: String?
  let date: String?
  let timeZone: String?

  var isDateOnly: Bool {
    dateTime == nil && date != nil
  }

  var resolvedDate: Date? {
    resolvedDate(in: .autoupdatingCurrent)
  }

  /// Resolves a fixed RFC3339 instant or a floating `yyyy-MM-dd` date in the supplied time zone.
  func resolvedDate(in timeZone: TimeZone) -> Date? {
    if let dateTime {
      return DateParsers.rfc3339Date(from: dateTime)
    }
    guard let date else { return nil }
    return FloatingCalendarDateRange.parse(date, in: timeZone)
  }
}
