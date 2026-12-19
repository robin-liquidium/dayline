import AppKit
import Foundation

/// Connection state that one asynchronous Reminders load was launched against.
private struct AppleRemindersLoadContext {
  let revision: Int
  let connected: Bool
}

/// Main actor store that owns refreshed calendar and Linear state for the UI.
@MainActor
final class StatusStore {
  /// Lightweight observer registry replacing SwiftUI's `@Observable` tracking graph.
  private var observers: [UUID: () -> Void] = [:]
  private var notifyScheduled = false

  /// App-level callbacks replacing SwiftUI scene `.onChange` hooks.
  var onMenuBarTitleChanged: (() -> Void)?
  var onMeetingAlertChanged: (() -> Void)?
  var onOpenSettings: (() -> Void)?
  var onOpenNoteCreator: (() -> Void)?
  var onOpenLinearCreator: (() -> Void)?
  var onOpenGitHubCreator: (() -> Void)?
  var onOpenReminderCreator: (() -> Void)?
  var onOpenCalendarEventCreator: (() -> Void)?

  /// Whether the menu bar popover is currently visible.
  private(set) var isMenuOpen = false

  /// Whether the system displays are currently asleep.
  private var screensAsleep = false

  @discardableResult
  func addObserver(_ handler: @escaping () -> Void) -> UUID {
    let token = UUID()
    observers[token] = handler
    return token
  }

  func removeObserver(_ token: UUID) {
    observers.removeValue(forKey: token)
  }

  /// Coalesces state notifications to a single pass on the next run-loop turn.
  func notifyObservers() {
    guard !observers.isEmpty, !notifyScheduled else { return }
    notifyScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.notifyScheduled = false
      for handler in self.observers.values {
        handler()
      }
    }
  }

  /// Upcoming timed calendar events for today.
  private(set) var events: [CalendarEventItem] = [] {
    // Re-evaluates the countdown, highlight, and meeting alert against fresh events.
    didSet {
      advanceClock(checkTimeZone: false)
      scheduleMenuBarClockTimer()
      onMenuBarTitleChanged?()
      notifyObservers()
    }
  }

  /// Timed calendar events for tomorrow.
  private(set) var tomorrowEvents: [CalendarEventItem] = [] { didSet { notifyObservers() } }

  /// All-day calendar events overlapping today.
  private(set) var allDayEvents: [CalendarEventItem] = [] { didSet { notifyObservers() } }

  /// All-day calendar events overlapping tomorrow.
  private(set) var tomorrowAllDayEvents: [CalendarEventItem] = [] { didSet { notifyObservers() } }

  /// Highest priority active Linear issues assigned to the user.
  private(set) var issues: [LinearIssueItem] = [] { didSet { notifyObservers() } }

  /// Local notes persisted on this Mac.
  private(set) var notes: [LocalNoteItem] = [] { didSet { notifyObservers() } }

  /// Account- or calendar-scoped warnings that do not hide successful events.
  private(set) var calendarWarnings: [String] = [] { didSet { notifyObservers() } }

  /// Last successful raw per-calendar events used for immediate local recomputation.
  private var googleSourceEvents: [CalendarEventItem] = [] { didSet { scheduleMenuBarClockTimer() } }

  /// Last successful device-calendar events used for immediate local recomputation.
  private var appleSourceEvents: [CalendarEventItem] = [] { didSet { scheduleMenuBarClockTimer() } }

  /// Linear loading error shown as a compact status row.
  private(set) var linearError: String? { didSet { notifyObservers() } }

  /// Linear workspace identity and locally selected teams.
  private(set) var linearAccount = LinearAccount(workspaceName: "", userLabel: "", teams: []) { didSet { notifyObservers() } }

  /// Team discovery error shown in the expandable Linear account row.
  private(set) var linearTeamError: String? { didSet { notifyObservers() } }

  /// Local notes persistence error shown as a compact status row.
  private(set) var notesError: String? { didSet { notifyObservers() } }

  /// Open GitHub issues assigned to the user when GitHub is the issue source.
  private(set) var githubIssues: [GitHubIssueItem] = [] { didSet { notifyObservers() } }

  /// GitHub loading error shown as a compact status row.
  private(set) var githubError: String? { didSet { notifyObservers() } }

  /// Incomplete reminders from the selected Apple Reminders lists.
  private(set) var appleReminders: [AppleReminderItem] = [] { didSet { notifyObservers() } }

  /// Apple Reminders loading or mutation error.
  private(set) var appleRemindersError: String? { didSet { notifyObservers() } }

  /// Repository discovery error shown in the expandable GitHub account row.
  private(set) var githubRepositoryError: String? { didSet { notifyObservers() } }

  /// Accessible GitHub repositories and their local issue-list selections.
  private(set) var githubAccount = GitHubAccount(repositories: []) { didSet { notifyObservers() } }

  /// Issues tab currently selected in the menu.
  var issueSource: IssueSource {
    didSet {
      UserDefaults.standard.set(issueSource.rawValue, forKey: Self.issueSourceKey)
      notifyObservers()
    }
  }

  /// Providers the user dismissed from the menu's setup section.
  private(set) var dismissedProviders: Set<AuthProvider> {
    didSet {
      UserDefaults.standard.set(dismissedProviders.map(\.rawValue).sorted(), forKey: Self.dismissedProvidersKey)
      notifyObservers()
    }
  }

  /// Connection state for Google and Linear accounts.
  private(set) var connectionStatuses = ConnectionStatus.checkingAll {
    didSet {
      scheduleRefreshTimer()
      notifyObservers()
    }
  }

  /// Confirmation code shown while GitHub device authorization is pending.
  private(set) var githubDeviceUserCode: String? { didSet { notifyObservers() } }

  /// Persisted Google accounts with their current runtime connection state.
  private(set) var googleAccounts: [GoogleAccountStatus] = [] {
    didSet {
      scheduleRefreshTimer()
      scheduleCalendarRefreshTimer()
      notifyObservers()
    }
  }

  /// Whether a Google browser authorization is currently in progress.
  private(set) var isGoogleAuthorizationInProgress = false { didSet { notifyObservers() } }

  /// Compact error from the most recent add/reconnect attempt.
  private(set) var googleAuthorizationError: String? { didSet { notifyObservers() } }

  /// Whether a refresh is currently running.
  private(set) var isRefreshing = false { didSet { notifyObservers() } }

  /// Changes whenever a provider disconnects so in-flight results can be discarded.
  private var connectionRevisions: [AuthProvider: Int] = [:]

  /// Time when the last refresh completed successfully or partially.
  private(set) var lastUpdatedAt: Date? { didSet { notifyObservers() } }

  /// Clock tick published to views. It only advances when clock-derived UI
  /// (menu bar countdown or the "happening now" highlight) would change.
  private var menuBarClockDate = Date() {
    didSet {
      onMenuBarTitleChanged?()
      notifyObservers()
    }
  }

  /// Snapshot of the active system time zone used for formatting and day boundaries.
  private(set) var timeZoneSnapshot = SystemTimeZoneSnapshot.current() {
    didSet {
      onMenuBarTitleChanged?()
      if meetingAlertEvent != nil {
        onMeetingAlertChanged?()
      }
      notifyObservers()
    }
  }

  /// Latest clock tick, used for non-visual decisions such as the meeting alert.
  private var currentClockDate = Date() {
    didSet { updateMeetingAlert() }
  }

  /// Identifier for the Linear issue currently under the pointer.
  private(set) var hoveredIssueTarget: IssueActionTarget? { didSet { notifyObservers() } }

  /// Identifier for the local note currently under the pointer.
  private(set) var hoveredNoteID: LocalNoteItem.ID? { didSet { notifyObservers() } }

  /// Identifier for the calendar event currently under the pointer.
  private(set) var hoveredEventID: CalendarEventItem.ID? { didSet { notifyObservers() } }

  /// Identifier for the menu chrome control currently under the pointer.
  private(set) var hoveredControlID: MenuControlID? { didSet { notifyObservers() } }

  /// Whether tomorrow's calendar events are visible.
  private(set) var calendarDay: CalendarDay = .today { didSet { notifyObservers() } }

  /// Identifier for the Linear issue whose URL was most recently copied.
  private(set) var copiedIssueTarget: IssueActionTarget? { didSet { notifyObservers() } }

  /// Identifier for the calendar event whose link was most recently copied.
  private(set) var copiedEventID: CalendarEventItem.ID? { didSet { notifyObservers() } }

  /// Identifier for the Linear issue whose status picker is open.
  private(set) var statusPickerTarget: IssueActionTarget? { didSet { notifyObservers() } }

  /// Issue whose label picker is open.
  private(set) var labelPickerTarget: IssueActionTarget? { didSet { notifyObservers() } }

  /// Issue whose assignee picker is open.
  private(set) var assigneePickerTarget: IssueActionTarget? { didSet { notifyObservers() } }

  /// Provider-qualified item whose priority picker is open.
  private(set) var priorityPickerTarget: IssueActionTarget? { didSet { notifyObservers() } }

  /// Provider-qualified item whose due date picker is open.
  private(set) var dueDatePickerTarget: IssueActionTarget? { didSet { notifyObservers() } }

  /// Event or issue currently shown in a detail preview, if any.
  private(set) var previewTarget: PreviewTarget? { didSet { notifyObservers() } }

  /// Identifier for the Linear issue currently being updated.
  private(set) var updatingIssueTarget: IssueActionTarget? { didSet { notifyObservers() } }

  /// Provider-qualified item whose priority is currently being updated.
  private(set) var updatingPriorityTarget: IssueActionTarget? { didSet { notifyObservers() } }

  /// Provider-qualified item whose due date is currently being updated.
  private(set) var updatingDueDateTarget: IssueActionTarget? { didSet { notifyObservers() } }

  /// Whether the Notes tab is selected instead of an issue source.
  private(set) var isNotesTabSelected: Bool {
    didSet {
      UserDefaults.standard.set(isNotesTabSelected, forKey: Self.notesTabSelectedKey)
      notifyObservers()
    }
  }

  /// Keyboard character used to copy the hovered Linear issue link.
  private(set) var copyIssueHotkey: String {
    didSet {
      let normalizedHotkey = Self.normalizedHotkey(copyIssueHotkey, defaultValue: "c")
      guard copyIssueHotkey == normalizedHotkey else {
        copyIssueHotkey = normalizedHotkey
        return
      }
      UserDefaults.standard.set(copyIssueHotkey, forKey: Self.copyIssueHotkeyKey)
      notifyObservers()
    }
  }

  /// Keyboard character used to open the hovered Linear issue status picker.
  private(set) var statusPickerHotkey: String {
    didSet {
      let normalizedHotkey = Self.normalizedHotkey(statusPickerHotkey, defaultValue: "s")
      guard statusPickerHotkey == normalizedHotkey else {
        statusPickerHotkey = normalizedHotkey
        return
      }
      UserDefaults.standard.set(statusPickerHotkey, forKey: Self.statusPickerHotkeyKey)
      notifyObservers()
    }
  }

  /// Keyboard character used to open the hovered Linear issue priority picker.
  private(set) var priorityPickerHotkey: String {
    didSet {
      let normalizedHotkey = Self.normalizedHotkey(priorityPickerHotkey, defaultValue: "p")
      guard priorityPickerHotkey == normalizedHotkey else {
        priorityPickerHotkey = normalizedHotkey
        return
      }
      UserDefaults.standard.set(priorityPickerHotkey, forKey: Self.priorityPickerHotkeyKey)
      notifyObservers()
    }
  }

  /// Keyboard character used to open the hovered Linear issue due date picker.
  private(set) var dueDatePickerHotkey: String {
    didSet {
      let normalizedHotkey = Self.normalizedHotkey(dueDatePickerHotkey, defaultValue: "d")
      guard dueDatePickerHotkey == normalizedHotkey else {
        dueDatePickerHotkey = normalizedHotkey
        return
      }
      UserDefaults.standard.set(dueDatePickerHotkey, forKey: Self.dueDatePickerHotkeyKey)
      notifyObservers()
    }
  }

  /// Keyboard character used to open the hovered issue label picker.
  private(set) var labelPickerHotkey: String {
    didSet {
      let normalized = Self.normalizedHotkey(labelPickerHotkey, defaultValue: "l")
      guard labelPickerHotkey == normalized else { labelPickerHotkey = normalized; return }
      UserDefaults.standard.set(labelPickerHotkey, forKey: Self.labelPickerHotkeyKey)
      notifyObservers()
    }
  }

  /// Keyboard character used to open the hovered issue assignee picker.
  private(set) var assigneePickerHotkey: String {
    didSet {
      let normalized = Self.normalizedHotkey(assigneePickerHotkey, defaultValue: "a")
      guard assigneePickerHotkey == normalized else { assigneePickerHotkey = normalized; return }
      UserDefaults.standard.set(assigneePickerHotkey, forKey: Self.assigneePickerHotkeyKey)
      notifyObservers()
    }
  }

  /// Whether calendar event rows show their source calendar names.
  var showsCalendarSourceNames: Bool {
    didSet {
      UserDefaults.standard.set(showsCalendarSourceNames, forKey: Self.showsCalendarSourceNamesKey)
      notifyObservers()
    }
  }

  /// Whether the calendar section appears in the menu bar popover.
  var showsCalendarSection: Bool {
    didSet {
      UserDefaults.standard.set(showsCalendarSection, forKey: Self.showsCalendarSectionKey)
      let now = Date()
      currentClockDate = now
      menuBarClockDate = now
      updateMeetingAlert()
      scheduleMenuBarClockTimer(now: now)
      onMenuBarTitleChanged?()
      notifyObservers()
    }
  }

  /// Whether all-day calendar events appear in the menu agenda.
  var showsAllDayEvents: Bool {
    didSet {
      UserDefaults.standard.set(showsAllDayEvents, forKey: Self.showsAllDayEventsKey)
      notifyObservers()
    }
  }

  /// Whether the Linear section appears in the menu bar popover.
  var showsLinearSection: Bool {
    didSet {
      UserDefaults.standard.set(showsLinearSection, forKey: Self.showsLinearSectionKey)
      notifyObservers()
    }
  }

  /// Whether the notes section appears in the menu bar popover.
  var showsNotesSection: Bool {
    didSet {
      UserDefaults.standard.set(showsNotesSection, forKey: Self.showsNotesSectionKey)
      notifyObservers()
    }
  }

  /// Whether note editor windows float above other windows.
  var notesKeepOnTop: Bool {
    didSet {
      UserDefaults.standard.set(notesKeepOnTop, forKey: Self.notesKeepOnTopKey)
      notifyObservers()
    }
  }

  /// Whether issue creators stay open and reset after a successful create.
  var issueCreateMoreEnabled: Bool {
    didSet {
      UserDefaults.standard.set(issueCreateMoreEnabled, forKey: Self.issueCreateMoreEnabledKey)
      notifyObservers()
    }
  }

  /// Device calendars discovered through EventKit with their selections.
  private(set) var appleCalendars: [AppleCalendarSource] = [] { didSet { notifyObservers() } }

  /// Whether Dayline holds calendar access and includes device calendars.
  private(set) var appleCalendarConnected = false { didSet { notifyObservers() } }

  /// Device calendar error shown in Settings, if any.
  private(set) var appleCalendarError: String? { didSet { notifyObservers() } }

  /// Apple Reminders lists discovered through EventKit with their menu selections.
  private(set) var appleReminderLists: [AppleReminderList] = [] { didSet { notifyObservers() } }

  /// Whether Dayline is opted in and currently authorized to access Reminders.
  private(set) var appleRemindersConnected = false { didSet { notifyObservers() } }

  /// Whether a Reminders authorization request is currently awaiting the system response.
  private(set) var isAppleRemindersAuthorizationInProgress = false { didSet { notifyObservers() } }

  var issueClickAction: IssueClickAction {
    didSet {
      UserDefaults.standard.set(issueClickAction.rawValue, forKey: Self.issueClickActionKey)
      notifyObservers()
    }
  }

  var issueClickModifier: IssueClickModifier {
    didSet {
      UserDefaults.standard.set(issueClickModifier.rawValue, forKey: Self.issueClickModifierKey)
      notifyObservers()
    }
  }

  /// Optional metadata fields shown on issue rows in the menu.
  var issueRowFields: IssueRowFields {
    didSet {
      UserDefaults.standard.set(issueRowFields.rawValue, forKey: Self.issueRowFieldsKey)
      notifyObservers()
    }
  }

  /// Whether a full-screen alert appears when a meeting starts.
  var meetingAlertEnabled: Bool {
    didSet {
      UserDefaults.standard.set(meetingAlertEnabled, forKey: Self.meetingAlertEnabledKey)
      let now = Date()
      currentClockDate = now
      updateMeetingAlert()
      scheduleMenuBarClockTimer(now: now)
      notifyObservers()
    }
  }

  /// Whether full-screen alerts are limited to events with a real meeting link.
  var meetingAlertRequiresMeetingLink: Bool {
    didSet {
      UserDefaults.standard.set(
        meetingAlertRequiresMeetingLink,
        forKey: Self.meetingAlertRequiresMeetingLinkKey
      )
      let now = Date()
      currentClockDate = now
      updateMeetingAlert()
      scheduleMenuBarClockTimer(now: now)
      notifyObservers()
    }
  }

  /// Minutes before a meeting starts when the full-screen alert may appear.
  var meetingAlertLeadMinutes: Int {
    didSet {
      UserDefaults.standard.set(meetingAlertLeadMinutes, forKey: Self.meetingAlertLeadMinutesKey)
      let now = Date()
      currentClockDate = now
      updateMeetingAlert()
      scheduleMenuBarClockTimer(now: now)
      notifyObservers()
    }
  }

  /// Default number of minutes used by the full-screen alert's Snooze action.
  var meetingAlertSnoozeMinutes: Int {
    didSet {
      let clampedValue = Self.clampedMeetingAlertSnoozeMinutes(meetingAlertSnoozeMinutes)
      guard meetingAlertSnoozeMinutes == clampedValue else {
        meetingAlertSnoozeMinutes = clampedValue
        return
      }
      UserDefaults.standard.set(meetingAlertSnoozeMinutes, forKey: Self.meetingAlertSnoozeMinutesKey)
      notifyObservers()
    }
  }

  /// Event currently presented by the full-screen meeting alert, if any.
  private(set) var meetingAlertEvent: CalendarEventItem? {
    didSet {
      if oldValue != meetingAlertEvent {
        onMeetingAlertChanged?()
        notifyObservers()
      }
    }
  }

  /// Session-only set of events whose full-screen alert was dismissed.
  private var dismissedMeetingAlertEventIDs = Set<String>() {
    didSet { scheduleMenuBarClockTimer() }
  }

  /// Session-only snooze deadline for each alerted meeting occurrence.
  private var snoozedMeetingAlertUntilByEventID: [String: Date] = [:] {
    didSet { scheduleMenuBarClockTimer() }
  }

  /// What the copy shortcut places on the clipboard.
  var linearCopyStyle: LinearCopyStyle {
    didSet {
      UserDefaults.standard.set(linearCopyStyle.rawValue, forKey: Self.linearCopyStyleKey)
      notifyObservers()
    }
  }

  /// User-selected ordering for Linear issues.
  var linearIssueOrder: LinearIssueOrder {
    didSet {
      UserDefaults.standard.set(linearIssueOrder.rawValue, forKey: Self.linearIssueOrderKey)
      applyLinearIssueOrder()
      notifyObservers()
    }
  }

  /// Which Linear issues appear in the menu.
  private(set) var linearIssueFilter: IssueAssigneeFilter { didSet { notifyObservers() } }

  /// Which GitHub issues appear in the menu.
  private(set) var githubIssueFilter: IssueAssigneeFilter { didSet { notifyObservers() } }

  /// Repository preselected when opening the GitHub issue creator.
  var githubIssueCreateDefaultRepo: String {
    didSet {
      UserDefaults.standard.set(githubIssueCreateDefaultRepo, forKey: Self.githubIssueCreateDefaultRepoKey)
      notifyObservers()
    }
  }

  /// Reminders list preselected when opening the Apple Reminder creator.
  var appleReminderCreateDefaultListID: String {
    didSet {
      UserDefaults.standard.set(
        appleReminderCreateDefaultListID,
        forKey: Self.appleReminderCreateDefaultListIDKey
      )
      notifyObservers()
    }
  }

  /// Priority preselected when opening the Apple Reminder creator.
  var appleReminderCreateDefaultPriority: AppleReminderPriority {
    didSet {
      UserDefaults.standard.set(
        appleReminderCreateDefaultPriority.rawValue,
        forKey: Self.appleReminderCreateDefaultPriorityKey
      )
      notifyObservers()
    }
  }

  /// Team preselected when opening the Linear issue creator.
  var linearIssueCreateDefaultTeamID: String {
    didSet {
      UserDefaults.standard.set(linearIssueCreateDefaultTeamID, forKey: Self.linearIssueCreateDefaultTeamIDKey)
      notifyObservers()
    }
  }

  /// Workflow state preselected when opening the Linear issue creator.
  var linearIssueCreateDefaultStateID: String {
    didSet {
      UserDefaults.standard.set(linearIssueCreateDefaultStateID, forKey: Self.linearIssueCreateDefaultStateIDKey)
      notifyObservers()
    }
  }

  /// Priority preselected when opening the Linear issue creator.
  var linearIssueCreateDefaultPriority: Int {
    didSet {
      UserDefaults.standard.set(linearIssueCreateDefaultPriority, forKey: Self.linearIssueCreateDefaultPriorityKey)
      notifyObservers()
    }
  }

  /// Project preselected when opening the Linear issue creator.
  var linearIssueCreateDefaultProjectID: String {
    didSet {
      UserDefaults.standard.set(linearIssueCreateDefaultProjectID, forKey: Self.linearIssueCreateDefaultProjectIDKey)
      notifyObservers()
    }
  }

  /// Label preselected when opening the Linear issue creator.
  var linearIssueCreateDefaultLabelID: String {
    didSet {
      UserDefaults.standard.set(linearIssueCreateDefaultLabelID, forKey: Self.linearIssueCreateDefaultLabelIDKey)
      notifyObservers()
    }
  }

  /// User-selected ordering for local notes.
  var localNoteSortOrder: LocalNoteSortOrder {
    didSet {
      UserDefaults.standard.set(localNoteSortOrder.rawValue, forKey: Self.localNoteSortOrderKey)
      applyLocalNoteSortOrder()
      notifyObservers()
    }
  }

  /// Refresh cadence in minutes, persisted in user defaults.
  var refreshIntervalMinutes: Int {
    didSet {
      guard refreshIntervalMinutes >= 1 else {
        refreshIntervalMinutes = 1
        return
      }
      UserDefaults.standard.set(refreshIntervalMinutes, forKey: Self.refreshIntervalKey)
      scheduleRefreshTimer()
      notifyObservers()
    }
  }

  /// Minutes before a meeting starts when the menu bar switches from icon to title.
  var menuBarEventLeadTimeMinutes: Int {
    didSet {
      let clampedValue = Self.clampedMenuBarLeadTime(menuBarEventLeadTimeMinutes)
      guard menuBarEventLeadTimeMinutes == clampedValue else {
        menuBarEventLeadTimeMinutes = clampedValue
        return
      }
      UserDefaults.standard.set(menuBarEventLeadTimeMinutes, forKey: Self.menuBarEventLeadTimeKey)
      scheduleMenuBarClockTimer()
      onMenuBarTitleChanged?()
      notifyObservers()
    }
  }

  /// Whether macOS launches Dayline when the user logs in.
  private(set) var launchAtLoginEnabled: Bool { didSet { notifyObservers() } }

  /// Compact error text from the last launch-at-login update attempt.
  private(set) var launchAtLoginError: String? { didSet { notifyObservers() } }

  /// Registration error for the most recently rejected global shortcut.
  private(set) var globalShortcutError: String? { didSet { notifyObservers() } }

  /// Changes when an app-level flow needs to present the Settings window.
  private(set) var settingsPresentationRequestID = UUID() {
    didSet { onOpenSettings?() }
  }

  /// Global shortcut that creates a new note from anywhere.
  private(set) var newNoteShortcut: GlobalShortcut { didSet { notifyObservers() } }

  /// Global shortcut that opens the Linear issue creator from anywhere.
  private(set) var newLinearIssueShortcut: GlobalShortcut { didSet { notifyObservers() } }

  /// Global shortcut that opens Google Calendar from anywhere.
  private(set) var openGoogleCalendarShortcut: GlobalShortcut { didSet { notifyObservers() } }

  /// Global shortcut that opens the GitHub issue creator from anywhere.
  private(set) var newGitHubIssueShortcut: GlobalShortcut { didSet { notifyObservers() } }

  /// Global shortcut that opens the Apple Reminder creator from anywhere.
  private(set) var newAppleReminderShortcut: GlobalShortcut { didSet { notifyObservers() } }

  /// Changes when a global hotkey needs to present a new note editor.
  private(set) var noteCreationRequestID = UUID() {
    didSet { onOpenNoteCreator?() }
  }

  /// Changes when a global hotkey needs to present the Linear issue creator.
  private(set) var linearIssueCreationRequestID = UUID() {
    didSet { onOpenLinearCreator?() }
  }

  /// Changes when a global hotkey needs to present the GitHub issue creator.
  private(set) var githubIssueCreationRequestID = UUID() {
    didSet { onOpenGitHubCreator?() }
  }

  /// Changes when the Apple Calendar event creator should be presented.
  private(set) var appleCalendarEventCreationRequestID = UUID() {
    didSet { onOpenCalendarEventCreator?() }
  }

  /// Changes when a global hotkey needs to present the Apple Reminder creator.
  private(set) var appleReminderCreationRequestID = UUID() {
    didSet { onOpenReminderCreator?() }
  }

  /// Stable system image for the menu bar item.
  var menuBarSystemImage: String {
    "calendar"
  }

  /// Optional text that replaces the menu bar icon near a meeting start.
  var menuBarEventText: String? {
    menuBarEventText(at: menuBarClockDate)
  }

  /// Menu bar countdown text for one clock instant.
  private func menuBarEventText(at now: Date) -> String? {
    guard isCalendarSectionVisible, let event = menuBarEvent(at: now) else {
      return nil
    }

    let startLabel = DisplayFormatters.menuBarEventStart(event.startDate, now: now)
    return "\(event.title.compactLine(limit: 44)) • \(startLabel)"
  }

  /// Visible timed events in progress at one clock instant.
  private func happeningEventIDs(at now: Date) -> Set<CalendarEventItem.ID> {
    Set((events + tomorrowEvents).filter { $0.isHappening(at: now) }.map(\.id))
  }

  /// Advances the clock, publishing it to views only when visible output changes.
  private func advanceClock(
    to now: Date = Date(),
    forcePublish: Bool = false,
    checkTimeZone: Bool = true
  ) {
    if checkTimeZone, syncSystemTimeZoneIfNeeded(now: now) {
      return
    }
    currentClockDate = now
    let published = menuBarClockDate
    let calendar = currentCalendar()
    let dayChanged = !calendar.isDate(now, inSameDayAs: published)
    let hadExpiredEvent = checkTimeZone && events.contains { !$0.isAllDay && $0.endDate <= now }
    if checkTimeZone, dayChanged || hadExpiredEvent {
      rebuildAgendaFromCachedSources(now: now, pruneEnded: hadExpiredEvent)
    }
    if forcePublish
      || dayChanged
      || hadExpiredEvent
      || menuBarEventText(at: now) != menuBarEventText(at: published)
      || happeningEventIDs(at: now) != happeningEventIDs(at: published) {
      menuBarClockDate = now
    }
    if checkTimeZone, dayChanged {
      if mockData == nil {
        Task { await self.refreshCalendarOnly() }
      }
    }
  }

  /// Active time zone for displaying calendar, reminder, and note timestamps.
  var displayTimeZone: TimeZone {
    timeZoneSnapshot.timeZone
  }

  /// Detects a system time zone or DST offset change, updates formatting and cached day
  /// boundaries immediately, and optionally reloads calendars for the new day window.
  @discardableResult
  func syncSystemTimeZoneIfNeeded(
    now: Date = Date(),
    timeZone: TimeZone = .autoupdatingCurrent,
    shouldRefreshCalendar: Bool = true
  ) -> Bool {
    let latest = SystemTimeZoneSnapshot.current(at: now, timeZone: timeZone)
    guard latest != timeZoneSnapshot else {
      return false
    }
    timeZoneSnapshot = latest
    DaylineDiagnostics.record(
      "System time zone changed to \(latest.identifier)",
      category: .lifecycle
    )
    advanceClock(to: now, forcePublish: true, checkTimeZone: false)
    rebuildAgendaFromCachedSources(now: now)
    if shouldRefreshCalendar, mockData == nil {
      Task { await self.refreshCalendarOnly() }
    }
    return true
  }

  /// Re-partitions today/tomorrow and reloads calendars when the local calendar day changes.
  func handleCalendarDayDidChange(
    now: Date = Date(),
    timeZone: TimeZone = .autoupdatingCurrent
  ) {
    let timeZoneChanged = syncSystemTimeZoneIfNeeded(
      now: now,
      timeZone: timeZone,
      shouldRefreshCalendar: false
    )
    if !timeZoneChanged {
      advanceClock(to: now, forcePublish: true, checkTimeZone: false)
      rebuildAgendaFromCachedSources(now: now)
    }
    if mockData == nil {
      Task { await self.refreshCalendarOnly() }
    }
  }

  /// Calendar configured with the active display time zone.
  private func currentCalendar() -> Calendar {
    var calendar = Calendar.autoupdatingCurrent
    calendar.timeZone = displayTimeZone
    return calendar
  }

  /// VoiceOver label for the current menu bar presentation.
  var menuBarAccessibilityLabel: String {
    menuBarEventText ?? "Dayline"
  }

  /// Current lightweight clock tick used by views that need live calendar state.
  var calendarHighlightDate: Date {
    menuBarClockDate
  }

  private static let refreshIntervalKey = "refreshIntervalMinutes"
  private static let copyIssueHotkeyKey = "copyIssueHotkey"
  private static let statusPickerHotkeyKey = "statusPickerHotkey"
  private static let priorityPickerHotkeyKey = "priorityPickerHotkey"
  private static let dueDatePickerHotkeyKey = "dueDatePickerHotkey"
  private static let labelPickerHotkeyKey = "labelPickerHotkey"
  private static let assigneePickerHotkeyKey = "assigneePickerHotkey"
  private static let showsCalendarSourceNamesKey = "showsCalendarSourceNames"
  private static let showsCalendarSectionKey = "showsCalendarSection"
  private static let showsAllDayEventsKey = "showsAllDayEvents"
  private static let showsLinearSectionKey = "showsLinearSection"
  private static let showsNotesSectionKey = "showsNotesSection"
  private static let notesKeepOnTopKey = "notesKeepOnTop"
  private static let issueCreateMoreEnabledKey = "issueCreateMoreEnabled"
  private static let issueClickActionKey = "issueClickAction"
  private static let issueClickModifierKey = "issueClickModifier"
  private static let issueRowFieldsKey = "issueRowFields"
  private static let appleCalendarSelectionsKey = "appleCalendarSelections"
  private static let appleCalendarEnabledKey = "appleCalendarEnabled"
  private static let appleReminderSelectionsKey = "appleReminderSelections"
  private static let appleRemindersEnabledKey = "appleRemindersEnabled"
  private static let meetingAlertEnabledKey = "meetingAlertEnabled"
  private static let meetingAlertRequiresMeetingLinkKey = "meetingAlertRequiresMeetingLink"
  private static let meetingAlertLeadMinutesKey = "meetingAlertLeadMinutes"
  private static let meetingAlertSnoozeMinutesKey = "meetingAlertSnoozeMinutes"
  private static let issueSourceKey = "issueSource"
  private static let dismissedProvidersKey = "dismissedProviders"
  private static let linearIssueOrderKey = "linearIssueOrder"
  private static let linearCopyStyleKey = "linearCopyStyle"
  private static let linearIssueFilterKey = "linearIssueFilter"
  private static let githubIssueFilterKey = "githubIssueFilter"
  private static let githubIssueCreateDefaultRepoKey = "githubIssueCreateDefaultRepo"
  private static let appleReminderCreateDefaultListIDKey = "appleReminderCreateDefaultListID"
  private static let appleReminderCreateDefaultPriorityKey = "appleReminderCreateDefaultPriority"
  private static let linearIssueCreateDefaultTeamIDKey = "linearIssueCreateDefaultTeamID"
  private static let linearIssueCreateDefaultStateIDKey = "linearIssueCreateDefaultStateID"
  private static let linearIssueCreateDefaultPriorityKey = "linearIssueCreateDefaultPriority"
  private static let linearIssueCreateDefaultProjectIDKey = "linearIssueCreateDefaultProjectID"
  private static let linearIssueCreateDefaultLabelIDKey = "linearIssueCreateDefaultLabelID"
  private static let localNoteSortOrderKey = "localNoteSortOrder"
  private static let notesTabSelectedKey = "notesTabSelected"
  private static let menuBarEventLeadTimeKey = "menuBarEventLeadTimeMinutes"
  private static let launchAtLoginDefaultConfiguredKey = "launchAtLoginDefaultConfigured"
  private static let launchAtLoginDefaultPendingKey = "launchAtLoginDefaultPending"
  private static let newNoteShortcutKey = "newNoteGlobalShortcut"
  private static let newLinearIssueShortcutKey = "newLinearIssueGlobalShortcut"
  private static let openGoogleCalendarShortcutKey = "openGoogleCalendarGlobalShortcut"
  private static let newGitHubIssueShortcutKey = "newGitHubIssueGlobalShortcut"
  private static let newAppleReminderShortcutKey = "newAppleReminderGlobalShortcut"
  private static let defaultMenuBarEventLeadTimeMinutes = 30
  static let defaultMeetingAlertSnoozeMinutes = 5
  private static let menuBarClockRefreshSeconds: TimeInterval = 15
  /// Calendar-only reload cadence, independent of the slower full refresh.
  private static let calendarRefreshSeconds: TimeInterval = 2 * 60
  /// Calendar age after which opening the menu triggers a calendar reload.
  private static let calendarStaleAfterMenuOpen: TimeInterval = 60
  /// Post-start window during which the full-screen meeting alert may still appear.
  private static let meetingAlertPostStartGrace: TimeInterval = 10 * 60
  private static let todayEventLimit = 6
  private static let tomorrowEventLimit = 8
  private static let todayAllDayEventLimit = 4
  private static let tomorrowAllDayEventLimit = 6

  private let linearService: LinearService
  private let githubService = GitHubService()
  private let githubAuth = GitHubDeviceAuthService.shared
  private let notesService: LocalNotesService
  private let appleCalendarService: AppleCalendarService
  private let appleRemindersService: AppleRemindersServing
  private let authSessions: [AuthProvider: OAuthSession]
  private let googleAccountRepository: GoogleAccountRepository
  private let linearAccountRepository: LinearAccountRepository
  private let githubAccountRepository: GitHubAccountRepository
  private let launchAtLoginService: LaunchAtLoginService
  private let globalHotkeyService = GlobalHotkeyService()
  private let mockData: MockData?
  private var googleSessions: [UUID: OAuthSession] = [:]
  private var allIssues: [LinearIssueItem] = []
  private var allAppleReminders: [AppleReminderItem] = []
  private var allNotes: [LocalNoteItem] = []
  private var optimisticGitHubIssues: [(issue: GitHubIssueItem, insertedAt: Date)] = []
  private var refreshTimer: Timer?
  private var menuBarClockTimer: Timer?
  private var calendarRefreshTimer: Timer?
  private var wakeObserver: NSObjectProtocol?
  private var screenSleepObserver: NSObjectProtocol?
  private var screenWakeObserver: NSObjectProtocol?
  private var timeZoneObserver: NSObjectProtocol?
  private var calendarDayObserver: NSObjectProtocol?
  private var isRefreshingCalendar = false
  private var appleCalendarChangeTask: Task<Void, Never>?
  /// Start order of calendar loads; a load that started earlier never overwrites a newer one.
  private var calendarLoadSequence = 0
  private var appliedGoogleLoadSequence = 0
  private var appliedAppleLoadSequence = 0
  /// Newest confirmed declines per Google account, with the load that confirmed them, so
  /// an older load finishing later or a failed primary lookup cannot bring a declined
  /// meeting back.
  private var latestGoogleDeclines: [UUID: (loadID: Int, keys: Set<String>)] = [:]
  /// A calendar change arrived while a load was running; reload once it finishes.
  private var calendarRefreshPending = false
  /// Order of local Linear edits, so a refresh that started earlier cannot undo them.
  private var linearEditSequence = 0
  private var linearEditSequenceByIssue: [LinearIssueItem.ID: Int] = [:]
  /// Per-issue queue of status, priority, and due-date requests, sent one at a time.
  /// Keyed by connection revision too, so a reconnected workspace never shares
  /// a queue or snapshot with requests from the previous connection.
  private var linearRequestTails: [LinearEditQueueKey: Task<Void, Never>] = [:]
  private var pendingLinearRequestCounts: [LinearEditQueueKey: Int] = [:]
  /// Last issue state Linear confirmed while requests for it are queued; shown
  /// again if the final queued request fails.
  private var confirmedLinearIssues: [LinearEditQueueKey: LinearIssueItem] = [:]
  /// Issues an optimistic edit removed from the list (completed or canceled), which a
  /// failure may bring back; issues that left the list for other reasons stay gone.
  private var linearIssuesHiddenByEdit = Set<LinearEditQueueKey>()
  private var lastCalendarRefreshAt: Date?
  private var refreshRequested = false
  private var isRefreshingAppleReminders = false
  private var appleRemindersRefreshRequested = false
  private var appleCalendarRevision = 0
  private var appleRemindersRevision = 0
  private var appleRemindersAuthorizationRevision = 0

  /// Creates a live store and immediately starts the background refresh loop.
  init(
    linearService: LinearService = LinearService(),
    notesService: LocalNotesService = LocalNotesService(),
    appleCalendarService: AppleCalendarService = AppleCalendarService(),
    appleRemindersService: AppleRemindersServing? = nil,
    authSessions: [AuthProvider: OAuthSession] = [.linear: .linear],
    googleAccountRepository: GoogleAccountRepository = GoogleAccountRepository(),
    linearAccountRepository: LinearAccountRepository = LinearAccountRepository(),
    githubAccountRepository: GitHubAccountRepository = GitHubAccountRepository(),
    launchAtLoginService: LaunchAtLoginService = LaunchAtLoginService(),
    mockData: MockData? = nil
  ) {
    let defaults = UserDefaults.standard
    // Older builds stored no launch-at-login preference. Using that toggle required opening
    // Settings, which persists the Settings window frame, so an empty domain has no in-app
    // opt-out to preserve and should receive the new default.
    let hadPersistedAppState = Bundle.main.bundleIdentifier
      .flatMap { defaults.persistentDomain(forName: $0) }
      .map { !$0.isEmpty }
      ?? false
    self.linearService = linearService
    self.notesService = notesService
    self.appleCalendarService = appleCalendarService
    self.appleRemindersService = appleRemindersService
      ?? (mockData == nil ? AppleRemindersService() : InertAppleRemindersService())
    self.authSessions = authSessions
    self.googleAccountRepository = googleAccountRepository
    self.linearAccountRepository = linearAccountRepository
    self.githubAccountRepository = githubAccountRepository
    self.launchAtLoginService = launchAtLoginService
    self.mockData = mockData
    self.refreshIntervalMinutes = defaults.integer(forKey: Self.refreshIntervalKey)
    let repairedHotkeys = Self.repairedHoverHotkeys(
      copy: defaults.string(forKey: Self.copyIssueHotkeyKey),
      status: defaults.string(forKey: Self.statusPickerHotkeyKey),
      priority: defaults.string(forKey: Self.priorityPickerHotkeyKey),
      dueDate: defaults.string(forKey: Self.dueDatePickerHotkeyKey),
      label: defaults.string(forKey: Self.labelPickerHotkeyKey),
      assignee: defaults.string(forKey: Self.assigneePickerHotkeyKey)
    )
    self.copyIssueHotkey = repairedHotkeys[0]
    self.statusPickerHotkey = repairedHotkeys[1]
    self.priorityPickerHotkey = repairedHotkeys[2]
    self.dueDatePickerHotkey = repairedHotkeys[3]
    self.labelPickerHotkey = repairedHotkeys[4]
    self.assigneePickerHotkey = repairedHotkeys[5]
    defaults.set(repairedHotkeys[0], forKey: Self.copyIssueHotkeyKey)
    defaults.set(repairedHotkeys[1], forKey: Self.statusPickerHotkeyKey)
    defaults.set(repairedHotkeys[2], forKey: Self.priorityPickerHotkeyKey)
    defaults.set(repairedHotkeys[3], forKey: Self.dueDatePickerHotkeyKey)
    defaults.set(repairedHotkeys[4], forKey: Self.labelPickerHotkeyKey)
    defaults.set(repairedHotkeys[5], forKey: Self.assigneePickerHotkeyKey)
    let noteShortcut = Self.loadShortcut(forKey: Self.newNoteShortcutKey, defaultValue: .newNoteDefault)
    let linearShortcut = Self.loadShortcut(forKey: Self.newLinearIssueShortcutKey, defaultValue: .newLinearIssueDefault)
    let requestedCalendarShortcut = Self.loadShortcut(
      forKey: Self.openGoogleCalendarShortcutKey,
      defaultValue: .openGoogleCalendarDefault
    )
    let calendarShortcut = [noteShortcut, linearShortcut].contains(requestedCalendarShortcut)
      ? GlobalShortcut.openGoogleCalendarFallbacks.first { ![noteShortcut, linearShortcut].contains($0) }
        ?? .openGoogleCalendarDefault
      : requestedCalendarShortcut
    self.newNoteShortcut = noteShortcut
    self.newLinearIssueShortcut = linearShortcut
    self.openGoogleCalendarShortcut = calendarShortcut
    Self.persistShortcut(calendarShortcut, forKey: Self.openGoogleCalendarShortcutKey)
    let requestedGitHubShortcut = Self.loadShortcut(
      forKey: Self.newGitHubIssueShortcutKey,
      defaultValue: .newGitHubIssueDefault
    )
    let shortcutsBeforeGitHub = [noteShortcut, linearShortcut, calendarShortcut]
    let githubShortcut = shortcutsBeforeGitHub.contains(requestedGitHubShortcut)
      ? GlobalShortcut.newGitHubIssueFallbacks.first { !shortcutsBeforeGitHub.contains($0) }
        ?? .newGitHubIssueDefault
      : requestedGitHubShortcut
    self.newGitHubIssueShortcut = githubShortcut
    Self.persistShortcut(githubShortcut, forKey: Self.newGitHubIssueShortcutKey)
    let requestedReminderShortcut = Self.loadShortcut(
      forKey: Self.newAppleReminderShortcutKey,
      defaultValue: .newAppleReminderDefault
    )
    let shortcutsBeforeReminder = shortcutsBeforeGitHub + [githubShortcut]
    let reminderShortcut = shortcutsBeforeReminder.contains(requestedReminderShortcut)
      ? GlobalShortcut.newAppleReminderFallbacks.first { !shortcutsBeforeReminder.contains($0) }
        ?? .newAppleReminderDefault
      : requestedReminderShortcut
    self.newAppleReminderShortcut = reminderShortcut
    Self.persistShortcut(reminderShortcut, forKey: Self.newAppleReminderShortcutKey)
    self.showsCalendarSourceNames = defaults.object(forKey: Self.showsCalendarSourceNamesKey) as? Bool ?? true
    self.showsCalendarSection = defaults.object(forKey: Self.showsCalendarSectionKey) as? Bool ?? true
    self.showsAllDayEvents = defaults.object(forKey: Self.showsAllDayEventsKey) as? Bool ?? false
    self.showsLinearSection = defaults.object(forKey: Self.showsLinearSectionKey) as? Bool ?? true
    // bool(forKey:) also reads launch-argument overrides such as `-showsNotesSection NO`.
    self.showsNotesSection = defaults.object(forKey: Self.showsNotesSectionKey) == nil
      || defaults.bool(forKey: Self.showsNotesSectionKey)
    self.notesKeepOnTop = defaults.object(forKey: Self.notesKeepOnTopKey) as? Bool ?? false
    self.issueCreateMoreEnabled = defaults.object(forKey: Self.issueCreateMoreEnabledKey) as? Bool ?? false
    let hasCalendarAccess = mockData == nil && appleCalendarService.hasFullAccess
    let appleCalendarOptedIn = defaults.object(forKey: Self.appleCalendarEnabledKey) as? Bool
      ?? hasCalendarAccess
    self.appleCalendarConnected = appleCalendarOptedIn && hasCalendarAccess
    if defaults.object(forKey: Self.appleCalendarEnabledKey) == nil {
      defaults.set(appleCalendarOptedIn, forKey: Self.appleCalendarEnabledKey)
    }
    if appleCalendarOptedIn && hasCalendarAccess {
      let persisted = defaults.dictionary(forKey: Self.appleCalendarSelectionsKey) as? [String: Bool] ?? [:]
      self.appleCalendars = AppleCalendarSource.restoringSelections(
        in: appleCalendarService.calendarSources(),
        from: persisted
      )
    }
    let hasRemindersAccess = mockData == nil && self.appleRemindersService.hasFullAccess
    let appleRemindersOptedIn = defaults.object(forKey: Self.appleRemindersEnabledKey) as? Bool
      ?? hasRemindersAccess
    self.appleRemindersConnected = appleRemindersOptedIn && hasRemindersAccess
    if defaults.object(forKey: Self.appleRemindersEnabledKey) == nil {
      defaults.set(appleRemindersOptedIn, forKey: Self.appleRemindersEnabledKey)
    }
    if appleRemindersOptedIn && hasRemindersAccess {
      let persisted = defaults.dictionary(forKey: Self.appleReminderSelectionsKey) as? [String: Bool] ?? [:]
      self.appleReminderLists = AppleReminderList.restoringSelections(
        in: self.appleRemindersService.reminderLists(),
        from: persisted
      )
    }
    self.issueClickAction = defaults.string(forKey: Self.issueClickActionKey)
      .flatMap(IssueClickAction.init(rawValue:)) ?? .showDetails
    self.issueClickModifier = defaults.string(forKey: Self.issueClickModifierKey)
      .flatMap(IssueClickModifier.init(rawValue:)) ?? .command
    self.issueRowFields = (defaults.object(forKey: Self.issueRowFieldsKey) as? Int)
      .map(IssueRowFields.init(rawValue:)) ?? .default
    self.meetingAlertEnabled = defaults.object(forKey: Self.meetingAlertEnabledKey) as? Bool ?? true
    self.meetingAlertRequiresMeetingLink = defaults.object(
      forKey: Self.meetingAlertRequiresMeetingLinkKey
    ) as? Bool ?? true
    self.meetingAlertLeadMinutes = Self.storedInteger(forKey: Self.meetingAlertLeadMinutesKey, defaultValue: 0)
    self.meetingAlertSnoozeMinutes = Self.clampedMeetingAlertSnoozeMinutes(Self.storedInteger(
      forKey: Self.meetingAlertSnoozeMinutesKey,
      defaultValue: Self.defaultMeetingAlertSnoozeMinutes
    ))
    self.issueSource = IssueSource(rawValue: defaults.string(forKey: Self.issueSourceKey) ?? "") ?? .linear
    self.dismissedProviders = Set(
      (defaults.stringArray(forKey: Self.dismissedProvidersKey) ?? []).compactMap(AuthProvider.init(rawValue:))
    )
    self.linearIssueOrder = LinearIssueOrder(rawValue: UserDefaults.standard.string(forKey: Self.linearIssueOrderKey) ?? "") ?? .priority
    self.linearCopyStyle = LinearCopyStyle(rawValue: UserDefaults.standard.string(forKey: Self.linearCopyStyleKey) ?? "") ?? .link
    self.linearIssueFilter = IssueAssigneeFilter(rawValue: defaults.string(forKey: Self.linearIssueFilterKey) ?? "") ?? .assignedToMe
    self.githubIssueFilter = IssueAssigneeFilter(rawValue: defaults.string(forKey: Self.githubIssueFilterKey) ?? "") ?? .assignedToMe
    self.githubIssueCreateDefaultRepo = defaults.string(forKey: Self.githubIssueCreateDefaultRepoKey) ?? ""
    self.appleReminderCreateDefaultListID = defaults.string(
      forKey: Self.appleReminderCreateDefaultListIDKey
    ) ?? ""
    self.appleReminderCreateDefaultPriority = AppleReminderPriority(
      eventKitValue: Self.storedInteger(
        forKey: Self.appleReminderCreateDefaultPriorityKey,
        defaultValue: AppleReminderPriority.none.rawValue
      )
    )
    self.linearIssueCreateDefaultTeamID = defaults.string(forKey: Self.linearIssueCreateDefaultTeamIDKey) ?? ""
    self.linearIssueCreateDefaultStateID = defaults.string(forKey: Self.linearIssueCreateDefaultStateIDKey) ?? ""
    self.linearIssueCreateDefaultPriority = Self.storedInteger(
      forKey: Self.linearIssueCreateDefaultPriorityKey,
      defaultValue: 0
    )
    self.linearIssueCreateDefaultProjectID = defaults.string(forKey: Self.linearIssueCreateDefaultProjectIDKey) ?? ""
    self.linearIssueCreateDefaultLabelID = defaults.string(forKey: Self.linearIssueCreateDefaultLabelIDKey) ?? ""
    self.localNoteSortOrder = LocalNoteSortOrder(rawValue: UserDefaults.standard.string(forKey: Self.localNoteSortOrderKey) ?? "") ?? .updatedAt
    self.isNotesTabSelected = defaults.bool(forKey: Self.notesTabSelectedKey)
    self.launchAtLoginEnabled = mockData == nil ? launchAtLoginService.isEnabled : true
    self.menuBarEventLeadTimeMinutes = Self.storedInteger(
      forKey: Self.menuBarEventLeadTimeKey,
      defaultValue: Self.defaultMenuBarEventLeadTimeMinutes
    )
    if refreshIntervalMinutes <= 0 {
      refreshIntervalMinutes = 15
    }
    menuBarEventLeadTimeMinutes = Self.clampedMenuBarLeadTime(menuBarEventLeadTimeMinutes)
    if mockData == nil && defaults.object(forKey: Self.launchAtLoginDefaultConfiguredKey) == nil {
      let shouldApplyDefault = defaults.bool(forKey: Self.launchAtLoginDefaultPendingKey)
        || !hadPersistedAppState
      if shouldApplyDefault {
        defaults.set(true, forKey: Self.launchAtLoginDefaultPendingKey)
        do {
          try launchAtLoginService.setEnabled(true)
          launchAtLoginEnabled = launchAtLoginService.isEnabled
          if launchAtLoginEnabled {
            defaults.set(true, forKey: Self.launchAtLoginDefaultConfiguredKey)
            defaults.removeObject(forKey: Self.launchAtLoginDefaultPendingKey)
          }
        } catch {
          launchAtLoginError = error.localizedDescription.compactLine(limit: 96)
        }
      } else {
        // Existing installs predate this default; preserve their current login-item choice.
        defaults.set(true, forKey: Self.launchAtLoginDefaultConfiguredKey)
      }
    }
    if let mockData {
      applyMockData(mockData)
    } else {
      do {
        linearAccount = try linearAccountRepository.load()
      } catch {
        linearTeamError = error.localizedDescription
      }
      do {
        githubAccount = try githubAccountRepository.load()
      } catch {
        githubError = error.localizedDescription
      }
      do {
        googleAccounts = try googleAccountRepository.loadAndMigrateLegacyAccount().map {
          GoogleAccountStatus(account: $0, state: .checking, detail: nil)
        }
      } catch {
        googleAuthorizationError = error.localizedDescription
      }
      loadPersistedNotes()
      scheduleRefreshTimer()
      scheduleCalendarRefreshTimer()
      observeSystemWake()
      observeSystemTimeChanges()
      appleCalendarService.setChangeHandler { [weak self] in
        guard let self, self.appleCalendarConnected else { return }
        // EventKit posts bursts of change notifications; reload once they settle.
        self.appleCalendarChangeTask?.cancel()
        self.appleCalendarChangeTask = Task {
          try? await Task.sleep(for: .seconds(1))
          guard !Task.isCancelled else { return }
          // Detached from the debounce task so a later notification cannot
          // cancel in-flight requests; overlapping changes queue a follow-up.
          Task { await self.refreshCalendarOnly() }
        }
      }
      Task { await refresh() }
    }
    repairAppleReminderCreateDefaults()
    if mockData == nil {
      self.appleRemindersService.setChangeHandler { [weak self] in
        guard let self, self.appleRemindersConnected else { return }
        self.appleRemindersRevision += 1
        Task { await self.refreshAppleRemindersOnly() }
      }
    }
    startGlobalHotkeys()
    scheduleMenuBarClockTimer()
  }

  deinit {
    refreshTimer?.invalidate()
    menuBarClockTimer?.invalidate()
    calendarRefreshTimer?.invalidate()
    if let wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
    }
    if let screenSleepObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(screenSleepObserver)
    }
    if let screenWakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(screenWakeObserver)
    }
    if let timeZoneObserver {
      NotificationCenter.default.removeObserver(timeZoneObserver)
    }
    if let calendarDayObserver {
      NotificationCenter.default.removeObserver(calendarDayObserver)
    }
  }

  /// Refreshes connection, calendar, and Linear data.
  func refresh() async {
    if let mockData {
      applyMockData(mockData)
      DaylineDiagnostics.record(
        "Mock refresh completed events \(events.count) issues \(issues.count) notes \(notes.count)",
        category: .refresh
      )
      return
    }

    guard !isRefreshing else {
      refreshRequested = true
      DaylineDiagnostics.record("Refresh coalesced while one was active", category: .refresh)
      return
    }

    isRefreshing = true
    DaylineDiagnostics.record("Refresh started", category: .refresh)
    syncSystemTimeZoneIfNeeded(shouldRefreshCalendar: false)
    await refreshConnectionStatus()
    let googleRevision = connectionRevisions[.google, default: 0]
    let capturedAppleCalendarRevision = appleCalendarRevision
    let appleRemindersLoadContext = AppleRemindersLoadContext(
      revision: appleRemindersRevision,
      connected: appleRemindersConnected
    )
    let linearRevision = connectionRevisions[.linear, default: 0]
    let githubRevision = connectionRevisions[.github, default: 0]

    let shouldLoadLinear = isConnected(.linear) && !dismissedProviders.contains(.linear)
    let shouldLoadGitHub = isConnected(.github) && !dismissedProviders.contains(.github)
    let shouldLoadReminders = appleRemindersLoadContext.connected
    let shouldLoadCalendar = hasConnectedGoogleAccount || appleCalendarConnected

    calendarLoadSequence += 1
    let calendarLoadID = calendarLoadSequence
    let linearEditMark = linearEditSequence
    isRefreshingCalendar = shouldLoadCalendar
    async let calendarResult: CalendarAgendaLoadResult? =
      shouldLoadCalendar ? loadCalendarAgenda() : nil
    async let linearResult: Result<[LinearIssueItem], Error>? = shouldLoadLinear ? loadLinearIssues() : nil
    async let githubResult: Result<[GitHubIssueItem], Error>? = shouldLoadGitHub ? loadGitHubIssues() : nil
    async let reminderResult: Result<[AppleReminderItem], Error>? = shouldLoadReminders
      ? loadAppleReminders()
      : nil

    applyCalendarAgendaResult(
      await calendarResult,
      loadID: calendarLoadID,
      googleRevision: googleRevision,
      appleCalendarRevision: capturedAppleCalendarRevision
    )
    isRefreshingCalendar = false
    runPendingCalendarRefresh()

    switch await linearResult {
    case .success(let fetchedIssues)? where connectionRevisions[.linear, default: 0] == linearRevision && isConnected(.linear):
      allIssues = mergingLocalLinearEdits(into: fetchedIssues, since: linearEditMark)
      applyLinearIssueOrder()
      linearError = nil
    case .failure(let error)? where connectionRevisions[.linear, default: 0] == linearRevision && isConnected(.linear):
      handleFetchFailure(error, for: .linear)
      linearError = error.localizedDescription
    case .some(_):
      break
    case nil:
      allIssues = []
      applyLinearIssueOrder()
      linearError = nil
    }

    switch await githubResult {
    case .success(let fetchedIssues)? where connectionRevisions[.github, default: 0] == githubRevision && isConnected(.github):
      let visibleIssues = fetchedIssues.filter { enabledGitHubRepositories.contains($0.repoFullName.lowercased()) }
      githubIssues = mergingOptimisticGitHubIssues(into: visibleIssues)
      githubError = nil
    case .failure(let error)? where connectionRevisions[.github, default: 0] == githubRevision && isConnected(.github):
      handleFetchFailure(error, for: .github)
      githubError = error.localizedDescription
    case .some(_):
      break
    case nil:
      githubIssues = []
      optimisticGitHubIssues = []
      githubError = nil
    }

    applyAppleReminderLoadResult(
      await reminderResult,
      context: appleRemindersLoadContext
    )

    lastUpdatedAt = Date()
    isRefreshing = false
    let failureCount = [linearError, githubError, appleRemindersError].compactMap { $0 }.count
      + calendarWarnings.count
    DaylineDiagnostics.record(
      "Refresh completed events \(events.count) issues \(issues.count) github \(githubIssues.count) reminders \(appleReminders.count) notes \(notes.count) failures \(failureCount)",
      category: .refresh
    )
    if refreshRequested {
      refreshRequested = false
      await refresh()
    }
  }

  /// Applies one calendar load, ignoring sources whose connection changed meanwhile.
  private func applyCalendarAgendaResult(
    _ calendarResult: CalendarAgendaLoadResult?,
    loadID: Int,
    googleRevision: Int,
    appleCalendarRevision capturedAppleRevision: Int
  ) {
    // Each provider keeps its own order: a slower load that started earlier must not
    // resurrect cancelled events, and one provider failing must not block the other.
    let googleIsCurrent = loadID > appliedGoogleLoadSequence
      && connectionRevisions[.google, default: 0] == googleRevision
    let appleIsCurrent = loadID > appliedAppleLoadSequence
      && appleCalendarRevision == capturedAppleRevision
    var didReplaceCalendarEvents = false
    var didFilterRetainedEvents = false

    if let calendarResult, connectionRevisions[.google, default: 0] == googleRevision {
      for accountID in calendarResult.declineLookupAccountIDs
      where loadID > latestGoogleDeclines[accountID]?.loadID ?? 0 {
        latestGoogleDeclines[accountID] = (loadID, calendarResult.declinedKeysByAccount[accountID] ?? [])
      }
    }
    let confirmedDeclines = latestGoogleDeclines.mapValues(\.keys)

    if googleIsCurrent {
      if let calendarResult {
        if calendarResult.shouldReplaceGoogleEvents {
          googleSourceEvents = Self.removingDeclined(
            calendarResult.googleSourceEvents,
            declinedKeysByAccount: confirmedDeclines
          )
          appliedGoogleLoadSequence = loadID
          didReplaceCalendarEvents = true
        } else {
          // Visible calendars failed, but confirmed declines still hide cached copies.
          let retained = Self.removingDeclined(
            googleSourceEvents,
            declinedKeysByAccount: confirmedDeclines
          )
          if retained.count != googleSourceEvents.count {
            googleSourceEvents = retained
            didFilterRetainedEvents = true
          }
        }
        calendarWarnings = calendarResult.warnings
        for accountID in calendarResult.reauthenticationAccountIDs {
          updateGoogleAccountStatus(accountID, state: .disconnected, detail: "Reconnect required.")
        }
        if !calendarResult.reauthenticationAccountIDs.isEmpty {
          updateGoogleAggregateStatus()
        }
      } else {
        googleSourceEvents = []
        calendarWarnings = []
        appliedGoogleLoadSequence = loadID
        didReplaceCalendarEvents = true
      }
    }

    if appleIsCurrent, calendarResult?.shouldReplaceAppleEvents ?? true {
      appleSourceEvents = calendarResult?.appleSourceEvents ?? []
      appliedAppleLoadSequence = loadID
      didReplaceCalendarEvents = true
    }

    if didReplaceCalendarEvents || didFilterRetainedEvents {
      rebuildAgendaFromCachedSources()
    }
    // A failed load that kept the old snapshot must not make the menu skip its stale reload.
    if didReplaceCalendarEvents {
      lastCalendarRefreshAt = Date()
    }
  }


  /// Reloads only calendar events, skipping account discovery and issue providers.
  /// Runs on a short cadence so cancellations and declines disappear quickly.
  func refreshCalendarOnly() async {
    guard mockData == nil, hasConnectedGoogleAccount || appleCalendarConnected else { return }
    guard !isRefreshingCalendar else {
      // The running load may have read calendars before this change; reload afterwards.
      calendarRefreshPending = true
      return
    }
    isRefreshingCalendar = true
    syncSystemTimeZoneIfNeeded(shouldRefreshCalendar: false)
    calendarLoadSequence += 1
    let loadID = calendarLoadSequence
    let googleRevision = connectionRevisions[.google, default: 0]
    let capturedAppleRevision = appleCalendarRevision
    let result = await loadCalendarAgenda()
    applyCalendarAgendaResult(
      result,
      loadID: loadID,
      googleRevision: googleRevision,
      appleCalendarRevision: capturedAppleRevision
    )
    isRefreshingCalendar = false
    DaylineDiagnostics.record("Calendar refresh completed events \(events.count)", category: .refresh)
    runPendingCalendarRefresh()
  }

  /// Starts the calendar reload deferred while another load was running.
  private func runPendingCalendarRefresh() {
    guard calendarRefreshPending else { return }
    calendarRefreshPending = false
    Task { await refreshCalendarOnly() }
  }

  /// Refreshes calendar events when the menu opens and they are more than a minute old.
  func menuDidOpen() {
    isMenuOpen = true
    advanceClock()
    scheduleMenuBarClockTimer()
    if syncSystemTimeZoneIfNeeded() {
      return
    }
    guard let lastCalendarRefreshAt, Date().timeIntervalSince(lastCalendarRefreshAt) > Self.calendarStaleAfterMenuOpen else {
      return
    }
    Task { await refreshCalendarOnly() }
  }

  /// Clears transient menu hover/picker state and relaxes clock scheduling while hidden.
  func menuDidClose() {
    isMenuOpen = false
    hoveredIssueTarget = nil
    hoveredNoteID = nil
    hoveredEventID = nil
    hoveredControlID = nil
    dismissStatusPicker()
    dismissPriorityPicker()
    dismissDueDatePicker()
    dismissLabelPicker()
    dismissAssigneePicker()
    dismissPreview()
    scheduleMenuBarClockTimer()
  }

  /// Rechecks stored credentials and refreshes each Google account's calendar catalog.
  func refreshConnectionStatus() async {
    if let mockData {
      connectionStatuses = mockData.connectionStatuses
      googleAccounts = mockData.googleAccounts
      return
    }

    refreshAppleRemindersConnectionState()

    let googleRevision = connectionRevisions[.google, default: 0]
    var refreshedGoogleAccounts: [GoogleAccountStatus] = []

    for status in googleAccounts {
      let session = googleSession(for: status.account)
      guard await session.hasTokens() else {
        refreshedGoogleAccounts.append(GoogleAccountStatus(
          account: status.account,
          state: .disconnected,
          detail: "Reconnect required."
        ))
        continue
      }

      do {
        let discovery = try await CalendarService(authSession: session).fetchAccountDiscovery()
        var account = status.account.reconcilingCalendars(discovery.calendars)
        account.providerAccountID = discovery.providerAccountID
        account.displayLabel = discovery.displayLabel
        refreshedGoogleAccounts.append(GoogleAccountStatus(account: account, state: .connected, detail: nil))
      } catch {
        let tokensRemain = await session.hasTokens()
        let needsReauthentication = requiresGoogleReauthentication(error) || !tokensRemain
        refreshedGoogleAccounts.append(GoogleAccountStatus(
          account: status.account,
          state: needsReauthentication ? .disconnected : .connected,
          detail: needsReauthentication
            ? "Reconnect required."
            : error.localizedDescription.compactLine(limit: 96)
        ))
      }
    }

    guard connectionRevisions[.google, default: 0] == googleRevision else {
      return
    }
    googleAccounts = refreshedGoogleAccounts
    persistGoogleAccounts()
    updateGoogleAggregateStatus()

    let linearRevision = connectionRevisions[.linear, default: 0]
    guard let linearSession = authSessions[.linear] else {
      updateConnectionStatus(.linear, state: .disconnected, detail: nil, accountLabel: nil)
      return
    }

    let hasLinearTokens = await linearSession.hasTokens()
    guard connectionRevisions[.linear, default: 0] == linearRevision else { return }
    if hasLinearTokens {
      var accountLabel = linearAccount.workspaceName.isEmpty
        ? connectionStatuses.first(where: { $0.provider == .linear })?.accountLabel
        : linearAccount.workspaceName
      do {
        let discovery = try await linearService.fetchAccountDiscovery()
        guard connectionRevisions[.linear, default: 0] == linearRevision else { return }
        linearAccount = linearAccount.reconciling(
          workspaceName: discovery.workspaceName,
          userLabel: discovery.userLabel,
          teams: discovery.teams
        )
        try linearAccountRepository.save(linearAccount)
        accountLabel = discovery.workspaceName
        linearTeamError = nil
      } catch {
        linearTeamError = "Team discovery failed: \(error.localizedDescription)"
      }
      guard connectionRevisions[.linear, default: 0] == linearRevision else { return }
      updateConnectionStatus(.linear, state: .connected, detail: nil, accountLabel: accountLabel)
    } else {
      let detail = AuthProvider.linear.isConfigured ? nil : "This build is missing its OAuth client ID."
      updateConnectionStatus(.linear, state: .disconnected, detail: detail, accountLabel: nil)
    }

    let githubRevision = connectionRevisions[.github, default: 0]
    if await githubAuth.hasToken() {
      let previousLabel = connectionStatuses.first(where: { $0.provider == .github })?.accountLabel
      let accountLabel: String?
      if let previousLabel {
        accountLabel = previousLabel
      } else {
        accountLabel = try? await githubService.fetchAccountLabel()
      }
      guard connectionRevisions[.github, default: 0] == githubRevision else { return }
      updateConnectionStatus(.github, state: .connected, detail: nil, accountLabel: accountLabel)
      do {
        let discovered = try await githubService.fetchRepositories()
        guard connectionRevisions[.github, default: 0] == githubRevision else { return }
        githubAccount = githubAccount.reconcilingRepositories(discovered)
        try githubAccountRepository.save(githubAccount)
        githubRepositoryError = nil
      } catch {
        githubRepositoryError = "Repository discovery failed: \(error.localizedDescription)"
      }
    } else {
      let currentState = connectionStatuses.first(where: { $0.provider == .github })?.state
      if currentState != .connecting {
        let detail = AuthProvider.github.isConfigured ? nil : "This build is missing its OAuth client ID."
        updateConnectionStatus(.github, state: .disconnected, detail: detail, accountLabel: nil)
      }
    }
  }

  /// Providers that still need the user to connect an account.
  var connectionSetupItems: [ConnectionStatus] {
    connectionStatuses.filter { status in
      guard isSectionEnabled(for: status.provider) else { return false }
      guard !dismissedProviders.contains(status.provider) else { return false }
      return status.state != .connected && (status.provider != .google || googleAccounts.isEmpty)
    }
  }

  /// Issue providers that are connected and have not been dismissed by the user.
  var availableIssueSources: [IssueSource] {
    IssueSource.available(
      linear: isConnected(.linear) && !dismissedProviders.contains(.linear),
      github: isConnected(.github) && !dismissedProviders.contains(.github),
      reminders: appleRemindersConnected
    )
  }

  /// Issue source currently shown in the menu, repaired when its provider is unavailable.
  var activeIssueSource: IssueSource? {
    let sources = availableIssueSources
    if sources.contains(issueSource) {
      return issueSource
    }
    return sources.first
  }

  /// Tabs in the menu's work section: connected issue sources, then Notes.
  var availableMenuTabs: [MenuTab] {
    (showsLinearSection ? availableIssueSources.map(MenuTab.issues) : [])
      + (showsNotesSection ? [.notes] : [])
  }

  /// Tab currently shown, repaired when its source is hidden or disconnected.
  var activeMenuTab: MenuTab? {
    if isNotesTabSelected, showsNotesSection {
      return .notes
    }
    if showsLinearSection, let activeIssueSource {
      return .issues(activeIssueSource)
    }
    return showsNotesSection ? .notes : nil
  }

  /// Switches the work section to another tab.
  func selectMenuTab(_ tab: MenuTab) {
    switch tab {
    case .notes:
      guard !isNotesTabSelected else { return }
      isNotesTabSelected = true
      clearIssueInteractionState()
      DaylineDiagnostics.record("Menu tab selected notes", category: .interaction)
    case .issues(let source):
      let wasNotes = isNotesTabSelected
      isNotesTabSelected = false
      if issueSource != source {
        setIssueSource(source)
      } else if wasNotes {
        DaylineDiagnostics.record("Issue source selected \(source.rawValue)", category: .interaction)
      }
    }
  }

  /// Whether the calendar section should appear in the menu bar popover.
  var isCalendarSectionVisible: Bool {
    showsCalendarSection && (appleCalendarConnected || !dismissedProviders.contains(.google))
  }

  /// Whether at least one Google Calendar account is currently connected.
  var hasConnectedGoogleCalendar: Bool {
    googleAccounts.contains(where: \.isConnected)
  }

  /// All-day events currently allowed by the user's menu preference.
  var visibleAllDayEvents: [CalendarEventItem] {
    showsAllDayEvents ? allDayEvents : []
  }

  /// Tomorrow's all-day events currently allowed by the user's menu preference.
  var visibleTomorrowAllDayEvents: [CalendarEventItem] {
    showsAllDayEvents ? tomorrowAllDayEvents : []
  }

  /// Dismisses one provider's setup prompt and hides its menu content until it connects.
  func dismissProvider(_ provider: AuthProvider) {
    dismissedProviders.insert(provider)
  }

  /// Restores one provider's menu content after a successful connection.
  private func undismissProvider(_ provider: AuthProvider) {
    dismissedProviders.remove(provider)
  }

  /// Whether the menu section tied to a provider is enabled.
  private func isSectionEnabled(for provider: AuthProvider) -> Bool {
    switch provider {
    case .google:
      showsCalendarSection
    case .linear, .github:
      showsLinearSection
    }
  }

  /// Existing Google accounts that need account-specific reauthentication.
  var googleAccountsNeedingAttention: [GoogleAccountStatus] {
    guard isCalendarSectionVisible, !dismissedProviders.contains(.google) else { return [] }
    return googleAccounts.filter(\.needsAttention)
  }

  /// Whether another Google authorization can begin without duplicating a migrated placeholder.
  var canAddGoogleAccount: Bool {
    !isGoogleAuthorizationInProgress
      && !googleAccounts.contains { $0.account.providerAccountID == nil }
  }

  /// Whether the setup section should be visible.
  var hasConnectionSetupItems: Bool {
    !connectionSetupItems.isEmpty || !googleAccountsNeedingAttention.isEmpty
  }

  /// Starts the browser sign-in flow for one provider.
  func connect(_ provider: AuthProvider) async {
    guard mockData == nil else { return }

    if provider == .google {
      await addGoogleAccount()
      return
    }

    if provider == .github {
      await connectGitHub()
      return
    }

    guard let session = authSessions[provider],
          connectionStatuses.first(where: { $0.provider == provider })?.state != .connecting else {
      return
    }
    connectionRevisions[provider, default: 0] += 1
    let revision = connectionRevisions[provider, default: 0]

    updateConnectionStatus(
      provider,
      state: .connecting,
      detail: "Finish sign-in in your browser.",
      accountLabel: nil
    )

    do {
      try await session.signIn()
      guard connectionRevisions[provider, default: 0] == revision else { return }
      let accountLabel = try? await fetchAccountLabel(for: provider)
      guard connectionRevisions[provider, default: 0] == revision else { return }
      updateConnectionStatus(provider, state: .connected, detail: nil, accountLabel: accountLabel)
      undismissProvider(provider)
      await refresh()
      guard connectionRevisions[provider, default: 0] == revision else { return }
      presentSettingsAfterAuth()
    } catch OAuthError.authorizationCancelled {
      guard connectionRevisions[provider, default: 0] == revision else { return }
      updateConnectionStatus(provider, state: .disconnected, detail: nil, accountLabel: nil)
    } catch {
      guard connectionRevisions[provider, default: 0] == revision else { return }
      updateConnectionStatus(
        provider,
        state: .disconnected,
        detail: error.localizedDescription.compactLine(limit: 96),
        accountLabel: nil
      )
    }
  }

  /// Runs the GitHub device authorization flow and connects on success.
  private func connectGitHub() async {
    guard connectionStatuses.first(where: { $0.provider == .github })?.state != .connecting else {
      return
    }
    connectionRevisions[.github, default: 0] += 1
    let revision = connectionRevisions[.github, default: 0]
    githubDeviceUserCode = nil

    updateConnectionStatus(.github, state: .connecting, detail: "Requesting device code...", accountLabel: nil)

    do {
      let code = try await githubAuth.beginSignIn()
      guard connectionRevisions[.github, default: 0] == revision else { return }
      NSWorkspace.shared.open(code.verificationURI)
      githubDeviceUserCode = code.userCode
      updateConnectionStatus(
        .github,
        state: .connecting,
        detail: "Enter code \(code.userCode) on the GitHub page that just opened.",
        accountLabel: nil
      )
      try await githubAuth.pollForAuthorization(code)
      guard connectionRevisions[.github, default: 0] == revision else { return }
      let accountLabel = try? await githubService.fetchAccountLabel()
      guard connectionRevisions[.github, default: 0] == revision else { return }
      githubDeviceUserCode = nil
      updateConnectionStatus(.github, state: .connected, detail: nil, accountLabel: accountLabel)
      undismissProvider(.github)
      await refresh()
      guard connectionRevisions[.github, default: 0] == revision else { return }
      presentSettingsAfterAuth()
    } catch {
      guard connectionRevisions[.github, default: 0] == revision else { return }
      githubDeviceUserCode = nil
      updateConnectionStatus(
        .github,
        state: .disconnected,
        detail: error.localizedDescription.compactLine(limit: 96),
        accountLabel: nil
      )
    }
  }

  /// Cancels an in-progress connection attempt for one provider.
  func cancelConnect(_ provider: AuthProvider) {
    guard mockData == nil else { return }

    connectionRevisions[provider, default: 0] += 1

    switch provider {
    case .github:
      githubDeviceUserCode = nil
      Task {
        await githubAuth.cancelSignIn()
        try? await githubAuth.signOut()
      }
      updateConnectionStatus(.github, state: .disconnected, detail: nil, accountLabel: nil)
    case .google:
      BrowserOAuthCoordinator.shared.cancel()
      isGoogleAuthorizationInProgress = false
      googleAuthorizationError = nil
      for accountID in googleAccounts.filter({ $0.state == .connecting }).map(\.id) {
        updateGoogleAccountStatus(accountID, state: .disconnected, detail: "Reconnect required.")
      }
      updateGoogleAggregateStatus()
    case .linear:
      BrowserOAuthCoordinator.shared.cancel()
      updateConnectionStatus(provider, state: .disconnected, detail: nil, accountLabel: nil)
    }
  }

  /// Revokes and removes the stored credentials for one provider.
  func disconnect(_ provider: AuthProvider) async {
    guard mockData == nil else { return }

    if provider == .google {
      for account in googleAccounts {
        await disconnectGoogleAccount(account.id)
      }
      return
    }

    if provider == .github {
      connectionRevisions[.github, default: 0] += 1
      githubDeviceUserCode = nil
      await githubAuth.cancelSignIn()
      do {
        try await githubAuth.signOut()
      } catch {
        githubError = error.localizedDescription
        return
      }
      updateConnectionStatus(.github, state: .disconnected, detail: nil, accountLabel: nil)
      githubIssues = []
      optimisticGitHubIssues = []
      githubError = nil
      return
    }

    guard let session = authSessions[provider] else {
      return
    }

    connectionRevisions[provider, default: 0] += 1
    await session.signOut()
    updateConnectionStatus(provider, state: .disconnected, detail: nil, accountLabel: nil)

    allIssues = []
    applyLinearIssueOrder()
    linearError = nil
  }

  /// Links a new Google account or refreshes credentials for an already-linked identity.
  func addGoogleAccount() async {
    guard canAddGoogleAccount else { return }
    await authorizeGoogleAccount(reconnecting: nil)
  }

  /// Reauthenticates one existing Google account without allowing an identity swap.
  func reconnectGoogleAccount(_ accountID: UUID) async {
    guard let status = googleAccounts.first(where: { $0.id == accountID }) else { return }
    await authorizeGoogleAccount(reconnecting: status.account)
  }

  /// Revokes and removes one Google account while retaining all other accounts.
  func disconnectGoogleAccount(_ accountID: UUID) async {
    guard mockData == nil,
          let index = googleAccounts.firstIndex(where: { $0.id == accountID }) else {
      return
    }

    connectionRevisions[.google, default: 0] += 1
    let account = googleAccounts[index].account
    await googleSession(for: account).signOut()
    guard let removalIndex = googleAccounts.firstIndex(where: { $0.id == accountID }) else {
      return
    }
    googleAccounts.remove(at: removalIndex)
    connectionRevisions[.google, default: 0] += 1
    googleSessions[accountID] = nil
    let accountPrefix = "\(accountID.uuidString)|"
    googleSourceEvents.removeAll { event in
      event.sourceIDs.contains { $0.hasPrefix(accountPrefix) }
    }
    rebuildAgendaFromCachedSources()
    calendarWarnings = []
    googleAuthorizationError = nil
    persistGoogleAccounts()
    updateGoogleAggregateStatus()
    await refresh()
  }

  /// Updates one calendar checkbox and immediately recomputes the merged agenda.
  func setGoogleCalendarEnabled(accountID: UUID, calendarID: String, isEnabled: Bool) {
    guard let accountIndex = googleAccounts.firstIndex(where: { $0.id == accountID }),
          let calendarIndex = googleAccounts[accountIndex].account.calendars.firstIndex(where: { $0.id == calendarID }) else {
      return
    }

    googleAccounts[accountIndex].account.calendars[calendarIndex].isEnabled = isEnabled
    connectionRevisions[.google, default: 0] += 1
    if !isEnabled {
      let disabledSourceID = CalendarEventItem.sourceID(accountID: accountID, calendarID: calendarID)
      googleSourceEvents.removeAll { $0.sourceIDs.contains(disabledSourceID) }
      rebuildAgendaFromCachedSources()
      calendarWarnings = []
    }
    persistGoogleAccounts()
    Task { await refresh() }
  }

  /// Updates one Linear team checkbox and immediately refreshes the assigned issue list.
  func setLinearTeamEnabled(teamID: String, isEnabled: Bool) {
    guard let index = linearAccount.teams.firstIndex(where: { $0.id == teamID }) else { return }
    linearAccount.teams[index].isEnabled = isEnabled
    do {
      try linearAccountRepository.save(linearAccount)
      allIssues.removeAll { !enabledLinearTeamIDs.contains($0.teamID) }
      applyLinearIssueOrder()
      linearTeamError = nil
      Task { await refresh() }
    } catch {
      linearTeamError = error.localizedDescription
    }
  }

  private var enabledLinearTeamIDs: Set<String> {
    Set(linearAccount.teams.filter(\.isEnabled).map(\.id))
  }

  /// Persists which Linear issues appear in the menu and refreshes the list.
  func setLinearIssueFilter(_ filter: IssueAssigneeFilter) {
    guard filter != linearIssueFilter else { return }
    linearIssueFilter = filter
    UserDefaults.standard.set(filter.rawValue, forKey: Self.linearIssueFilterKey)
    Task { await refresh() }
  }

  /// Persists which GitHub issues appear in the menu and refreshes the list.
  func setGitHubIssueFilter(_ filter: IssueAssigneeFilter) {
    guard filter != githubIssueFilter else { return }
    githubIssueFilter = filter
    UserDefaults.standard.set(filter.rawValue, forKey: Self.githubIssueFilterKey)
    Task { await refresh() }
  }

  private var linearIssueTeamFilter: Set<String>? {
    linearAccount.hasDiscoveredTeams ? enabledLinearTeamIDs : nil
  }

  /// Updates one GitHub repository checkbox and immediately refreshes the issue list.
  func setGitHubRepositoryEnabled(fullName: String, isEnabled: Bool) {
    guard let index = githubAccount.repositories.firstIndex(where: { $0.fullName == fullName }) else { return }
    githubAccount.repositories[index].isEnabled = isEnabled
    do {
      try githubAccountRepository.save(githubAccount)
      githubIssues.removeAll { !enabledGitHubRepositories.contains($0.repoFullName.lowercased()) }
      optimisticGitHubIssues.removeAll { !enabledGitHubRepositories.contains($0.issue.repoFullName.lowercased()) }
      githubRepositoryError = nil
      Task { await refresh() }
    } catch {
      githubRepositoryError = error.localizedDescription
    }
  }

  private var enabledGitHubRepositories: Set<String> {
    Set(githubAccount.repositories.filter(\.isEnabled).map { $0.fullName.lowercased() })
  }

  /// Persists a new refresh cadence selected from Settings.
  func setRefreshInterval(minutes: Int) {
    refreshIntervalMinutes = minutes
  }

  /// Persists how early the menu bar switches to the meeting title.
  func setMenuBarEventLeadTime(minutes: Int) {
    menuBarEventLeadTimeMinutes = minutes
    menuBarClockDate = Date()
    currentClockDate = menuBarClockDate
  }

  /// Persists a new copy hotkey selected from Settings.
  func setCopyIssueHotkey(_ hotkey: String) {
    let normalized = Self.normalizedHotkey(hotkey, defaultValue: "c")
    guard !hoverHotkeys(excluding: copyIssueHotkey).contains(normalized) else { return }
    copyIssueHotkey = normalized
  }

  /// Persists a new status picker hotkey selected from Settings.
  func setStatusPickerHotkey(_ hotkey: String) {
    let normalized = Self.normalizedHotkey(hotkey, defaultValue: "s")
    guard !hoverHotkeys(excluding: statusPickerHotkey).contains(normalized) else { return }
    statusPickerHotkey = normalized
  }

  /// Persists a new priority picker hotkey selected from Settings.
  func setPriorityPickerHotkey(_ hotkey: String) {
    let normalized = Self.normalizedHotkey(hotkey, defaultValue: "p")
    guard !hoverHotkeys(excluding: priorityPickerHotkey).contains(normalized) else { return }
    priorityPickerHotkey = normalized
  }

  /// Persists a new due date picker hotkey selected from Settings.
  func setDueDatePickerHotkey(_ hotkey: String) {
    let normalized = Self.normalizedHotkey(hotkey, defaultValue: "d")
    guard !hoverHotkeys(excluding: dueDatePickerHotkey).contains(normalized) else { return }
    dueDatePickerHotkey = normalized
  }

  func setLabelPickerHotkey(_ hotkey: String) {
    let normalized = Self.normalizedHotkey(hotkey, defaultValue: "l")
    guard !hoverHotkeys(excluding: labelPickerHotkey).contains(normalized) else { return }
    labelPickerHotkey = normalized
  }

  func setAssigneePickerHotkey(_ hotkey: String) {
    let normalized = Self.normalizedHotkey(hotkey, defaultValue: "a")
    guard !hoverHotkeys(excluding: assigneePickerHotkey).contains(normalized) else { return }
    assigneePickerHotkey = normalized
  }

  private func hoverHotkeys(excluding value: String) -> [String] {
    [copyIssueHotkey, statusPickerHotkey, priorityPickerHotkey, dueDatePickerHotkey, labelPickerHotkey, assigneePickerHotkey]
      .filter { $0 != value }
  }

  /// Persists a new global shortcut for creating notes selected from Settings.
  @discardableResult
  func setNewNoteShortcut(_ shortcut: GlobalShortcut) -> Bool {
    guard registerGlobalShortcut(shortcut, for: .newNote) else { return false }
    newNoteShortcut = shortcut
    Self.persistShortcut(shortcut, forKey: Self.newNoteShortcutKey)
    return true
  }

  /// Persists a new global shortcut for creating Linear issues selected from Settings.
  @discardableResult
  func setNewLinearIssueShortcut(_ shortcut: GlobalShortcut) -> Bool {
    guard registerGlobalShortcut(shortcut, for: .newLinearIssue) else { return false }
    newLinearIssueShortcut = shortcut
    Self.persistShortcut(shortcut, forKey: Self.newLinearIssueShortcutKey)
    return true
  }

  /// Persists a new global shortcut for opening Google Calendar.
  @discardableResult
  func setOpenGoogleCalendarShortcut(_ shortcut: GlobalShortcut) -> Bool {
    guard registerGlobalShortcut(shortcut, for: .openGoogleCalendar) else { return false }
    openGoogleCalendarShortcut = shortcut
    Self.persistShortcut(shortcut, forKey: Self.openGoogleCalendarShortcutKey)
    return true
  }

  /// Persists a new global shortcut for creating GitHub issues selected from Settings.
  @discardableResult
  func setNewGitHubIssueShortcut(_ shortcut: GlobalShortcut) -> Bool {
    guard registerGlobalShortcut(shortcut, for: .newGitHubIssue) else { return false }
    newGitHubIssueShortcut = shortcut
    Self.persistShortcut(shortcut, forKey: Self.newGitHubIssueShortcutKey)
    return true
  }

  /// Persists a new global shortcut for creating Apple Reminders.
  @discardableResult
  func setNewAppleReminderShortcut(_ shortcut: GlobalShortcut) -> Bool {
    guard registerGlobalShortcut(shortcut, for: .newAppleReminder) else { return false }
    newAppleReminderShortcut = shortcut
    Self.persistShortcut(shortcut, forKey: Self.newAppleReminderShortcutKey)
    return true
  }

  /// Opens Google Calendar's current week view without requesting write access.
  func openGoogleCalendar() {
    NSWorkspace.shared.open(URL(string: "https://calendar.google.com/calendar/u/0/r/week")!)
  }

  /// Writable enabled device calendars offered by the Apple event editor.
  var writableAppleCalendars: [AppleCalendarSource] {
    appleCalendars.filter { $0.isEnabled && $0.allowsModifications }
  }

  /// Whether Apple Calendar can currently accept a new event.
  var canCreateAppleCalendarEvent: Bool {
    appleCalendarConnected && !writableAppleCalendars.isEmpty
  }

  /// Best writable calendar to preselect for a newly opened event editor.
  var defaultAppleCalendarEventCalendarID: String {
    let systemDefault = appleCalendarService.defaultCalendarIDForNewEvents()
    if let systemDefault, writableAppleCalendars.contains(where: { $0.id == systemDefault }) {
      return systemDefault
    }
    return writableAppleCalendars.first?.id ?? ""
  }

  /// Persists whether calendar event rows show their source calendar names.
  func setShowsCalendarSourceNames(_ shows: Bool) {
    showsCalendarSourceNames = shows
  }

  /// Persists whether the calendar section appears in the menu bar popover.
  func setShowsCalendarSection(_ shows: Bool) {
    showsCalendarSection = shows
  }

  /// Persists whether all-day events appear in the menu agenda.
  func setShowsAllDayEvents(_ shows: Bool) {
    showsAllDayEvents = shows
  }

  /// Persists whether the Linear section appears in the menu bar popover.
  func setShowsLinearSection(_ shows: Bool) {
    showsLinearSection = shows
  }

  /// Persists the issues tab selected in the menu.
  func setIssueSource(_ source: IssueSource) {
    guard issueSource != source else { return }
    issueSource = source
    clearIssueInteractionState()
    DaylineDiagnostics.record("Issue source selected \(source.rawValue)", category: .interaction)
  }

  /// Closes hover state, pickers, and previews that belong to the previous tab.
  private func clearIssueInteractionState() {
    hoveredIssueTarget = nil
    statusPickerTarget = nil
    priorityPickerTarget = nil
    dueDatePickerTarget = nil
    labelPickerTarget = nil
    assigneePickerTarget = nil
    previewTarget = nil
  }

  /// Persists whether the notes section appears in the menu bar popover.
  func setShowsNotesSection(_ shows: Bool) {
    showsNotesSection = shows
  }

  /// Persists whether note editor windows float above other windows.
  func setNotesKeepOnTop(_ keepOnTop: Bool) {
    notesKeepOnTop = keepOnTop
  }

  /// Persists whether issue creators stay open and reset after a successful create.
  func setIssueCreateMoreEnabled(_ enabled: Bool) {
    issueCreateMoreEnabled = enabled
  }

  /// Persists one optional issue row field as shown or hidden.
  func setIssueRowField(_ field: IssueRowFields, enabled: Bool) {
    if enabled {
      issueRowFields.insert(field)
    } else {
      issueRowFields.remove(field)
    }
  }

  /// Requests calendar access and starts including device calendars in the agenda.
  func connectAppleCalendar() async {
    guard mockData == nil, AppleCalendarService.canRequestAccess else {
      return
    }
    do {
      let granted = try await appleCalendarService.requestFullAccess()
      appleCalendarConnected = granted
      UserDefaults.standard.set(granted, forKey: Self.appleCalendarEnabledKey)
      appleCalendarRevision += 1
      appleCalendarError = granted ? nil : "Calendar access was not granted. Allow it in System Settings → Privacy & Security → Calendars."
      if granted {
        let persisted = UserDefaults.standard.dictionary(
          forKey: Self.appleCalendarSelectionsKey
        ) as? [String: Bool] ?? [:]
        appleCalendars = AppleCalendarSource.restoringSelections(
          in: appleCalendarService.calendarSources(),
          from: persisted
        )
        persistAppleCalendarSelections()
        await refresh()
      }
    } catch {
      appleCalendarError = error.localizedDescription.compactLine(limit: 160)
    }
  }

  /// Stops including device calendars without touching the system permission.
  func disconnectAppleCalendar() {
    appleCalendarRevision += 1
    appleCalendarConnected = false
    appleCalendars = []
    appleSourceEvents = []
    appleCalendarError = nil
    UserDefaults.standard.set(false, forKey: Self.appleCalendarEnabledKey)
    rebuildAgendaFromCachedSources()
  }

  /// Persists one device calendar selection and refreshes the visible agenda.
  func setAppleCalendarEnabled(_ calendarID: String, enabled: Bool) {
    guard let index = appleCalendars.firstIndex(where: { $0.id == calendarID }) else {
      return
    }
    appleCalendars[index].isEnabled = enabled
    appleCalendarRevision += 1
    if !enabled {
      let disabledSourceID = CalendarEventItem.sourceID(
        accountID: AppleCalendarService.accountID,
        calendarID: calendarID
      )
      appleSourceEvents.removeAll { $0.sourceIDs.contains(disabledSourceID) }
    }
    persistAppleCalendarSelections()
    rebuildAgendaFromCachedSources()
    Task { await refresh() }
  }

  /// Stores the current device calendar selections.
  private func persistAppleCalendarSelections() {
    let selections = Dictionary(uniqueKeysWithValues: appleCalendars.map { ($0.id, $0.isEnabled) })
    UserDefaults.standard.set(selections, forKey: Self.appleCalendarSelectionsKey)
  }

  /// Writable, enabled Reminders lists offered by the new-reminder window.
  var writableAppleReminderLists: [AppleReminderList] {
    appleReminderLists.filter { $0.isEnabled && $0.allowsModifications }
  }

  /// Whether the Apple Reminder creator has a valid destination.
  var canCreateAppleReminder: Bool {
    appleRemindersConnected && !writableAppleReminderLists.isEmpty
  }

  /// Requests Reminders access and discovers the user's lists.
  func connectAppleReminders() async {
    guard mockData == nil,
          AppleRemindersService.canRequestAccess,
          !isAppleRemindersAuthorizationInProgress else { return }
    appleRemindersAuthorizationRevision += 1
    let requestRevision = appleRemindersAuthorizationRevision
    isAppleRemindersAuthorizationInProgress = true
    defer {
      if appleRemindersAuthorizationRevision == requestRevision {
        isAppleRemindersAuthorizationInProgress = false
      }
    }
    do {
      let granted = try await appleRemindersService.requestFullAccess()
      guard appleRemindersAuthorizationRevision == requestRevision else { return }
      appleRemindersRevision += 1
      appleRemindersConnected = granted
      UserDefaults.standard.set(granted, forKey: Self.appleRemindersEnabledKey)
      appleRemindersError = granted
        ? nil
        : "Reminders access was not granted. Allow it in System Settings → Privacy & Security → Reminders."
      if granted {
        reconcileAppleReminderLists()
        await refresh()
      }
    } catch {
      guard appleRemindersAuthorizationRevision == requestRevision else { return }
      appleRemindersError = error.localizedDescription.compactLine(limit: 160)
    }
  }

  /// Disconnects Apple Reminders locally without changing the system permission.
  func disconnectAppleReminders() {
    appleRemindersAuthorizationRevision += 1
    isAppleRemindersAuthorizationInProgress = false
    appleRemindersRevision += 1
    appleRemindersConnected = false
    appleReminderLists = []
    allAppleReminders = []
    applyAppleReminderOrder()
    appleRemindersError = nil
    UserDefaults.standard.set(false, forKey: Self.appleRemindersEnabledKey)
  }

  /// Persists whether one Reminders list contributes tasks to Dayline.
  func setAppleReminderListEnabled(_ listID: String, enabled: Bool) {
    guard let index = appleReminderLists.firstIndex(where: { $0.id == listID }) else { return }
    appleReminderLists[index].isEnabled = enabled
    appleRemindersRevision += 1
    if !enabled {
      allAppleReminders.removeAll { $0.listID == listID }
      applyAppleReminderOrder()
    }
    persistAppleReminderSelections()
    repairAppleReminderCreateDefaults()
    if mockData == nil {
      Task { await refreshAppleRemindersOnly() }
    }
  }

  /// Coalesces EventKit-driven refreshes without reloading unrelated providers.
  private func refreshAppleRemindersOnly() async {
    guard mockData == nil else { return }
    guard !isRefreshingAppleReminders else {
      appleRemindersRefreshRequested = true
      DaylineDiagnostics.record(
        "Apple Reminders refresh coalesced while one was active",
        category: .refresh
      )
      return
    }

    isRefreshingAppleReminders = true
    repeat {
      appleRemindersRefreshRequested = false
      refreshAppleRemindersConnectionState()
      let context = AppleRemindersLoadContext(
        revision: appleRemindersRevision,
        connected: appleRemindersConnected
      )
      let result = context.connected ? await loadAppleReminders() : nil
      applyAppleReminderLoadResult(result, context: context)
      lastUpdatedAt = Date()
    } while appleRemindersRefreshRequested
    isRefreshingAppleReminders = false

    DaylineDiagnostics.record(
      "Apple Reminders refresh completed reminders \(appleReminders.count)",
      category: .refresh
    )
  }

  /// Applies one Reminders snapshot only when its connection and selection state is still current.
  private func applyAppleReminderLoadResult(
    _ result: Result<[AppleReminderItem], Error>?,
    context: AppleRemindersLoadContext
  ) {
    guard Self.appleReminderLoadIsCurrent(
      capturedRevision: context.revision,
      capturedConnected: context.connected,
      currentRevision: appleRemindersRevision,
      currentConnected: appleRemindersConnected
    ) else { return }

    switch (context.connected, result) {
    case (true, .success(let fetchedReminders)?):
      allAppleReminders = fetchedReminders
      applyAppleReminderOrder()
      appleRemindersError = nil
    case (true, .failure(let error)?):
      appleRemindersError = error.localizedDescription
    case (false, nil):
      allAppleReminders = []
      applyAppleReminderOrder()
      let optedIn = UserDefaults.standard.object(forKey: Self.appleRemindersEnabledKey) as? Bool ?? false
      if !optedIn {
        appleRemindersError = nil
      }
    case (true, nil), (false, .some(_)):
      break
    }
  }

  /// Whether an asynchronous Reminders result still belongs to the active connection state.
  static func appleReminderLoadIsCurrent(
    capturedRevision: Int,
    capturedConnected: Bool,
    currentRevision: Int,
    currentConnected: Bool
  ) -> Bool {
    capturedRevision == currentRevision && capturedConnected == currentConnected
  }

  /// Persists the Reminders list selected by default in the creator.
  func setAppleReminderCreateDefaultListID(_ listID: String) {
    guard writableAppleReminderLists.contains(where: { $0.id == listID }) else { return }
    appleReminderCreateDefaultListID = listID
  }

  /// Persists the priority selected by default in the creator.
  func setAppleReminderCreateDefaultPriority(_ priority: AppleReminderPriority) {
    appleReminderCreateDefaultPriority = priority
  }

  /// Rechecks permission and list identities without undoing an explicit disconnect.
  private func refreshAppleRemindersConnectionState() {
    let optedIn = UserDefaults.standard.object(forKey: Self.appleRemindersEnabledKey) as? Bool ?? false
    let shouldConnect = optedIn && appleRemindersService.hasFullAccess
    if appleRemindersConnected != shouldConnect {
      appleRemindersRevision += 1
    }
    appleRemindersConnected = shouldConnect
    guard shouldConnect else {
      appleReminderLists = []
      allAppleReminders = []
      applyAppleReminderOrder()
      appleRemindersError = optedIn
        ? "Allow Dayline to access Reminders in System Settings → Privacy & Security → Reminders."
        : nil
      return
    }
    reconcileAppleReminderLists()
  }

  /// Reconciles local list selections after EventKit rediscovery or a full sync.
  private func reconcileAppleReminderLists() {
    let persisted = UserDefaults.standard.dictionary(
      forKey: Self.appleReminderSelectionsKey
    ) as? [String: Bool] ?? [:]
    appleReminderLists = AppleReminderList.restoringSelections(
      in: appleRemindersService.reminderLists(),
      from: persisted
    )
    persistAppleReminderSelections()
    repairAppleReminderCreateDefaults()
  }

  /// Stores both direct and uniquely reconcilable list selection identities.
  private func persistAppleReminderSelections() {
    let persisted = UserDefaults.standard.dictionary(
      forKey: Self.appleReminderSelectionsKey
    ) as? [String: Bool] ?? [:]
    let selections = Self.mergingAppleReminderSelections(
      persisted: persisted,
      discoveredLists: appleReminderLists
    )
    UserDefaults.standard.set(selections, forKey: Self.appleReminderSelectionsKey)
  }

  static func mergingAppleReminderSelections(
    persisted: [String: Bool],
    discoveredLists: [AppleReminderList]
  ) -> [String: Bool] {
    var selections = persisted
    for list in discoveredLists {
      selections[list.id] = list.isEnabled
      selections[list.fallbackSelectionKey] = list.isEnabled
    }
    return selections
  }

  /// Repairs a stale or read-only creation default using EventKit's preferred writable list.
  private func repairAppleReminderCreateDefaults() {
    let writableLists = writableAppleReminderLists
    guard appleRemindersConnected, !writableLists.isEmpty else { return }
    guard !writableLists.contains(where: { $0.id == appleReminderCreateDefaultListID }) else { return }
    let systemDefaultID = mockData == nil ? appleRemindersService.defaultReminderListID() : nil
    appleReminderCreateDefaultListID = writableLists.first(where: { $0.id == systemDefaultID })?.id
      ?? writableLists[0].id
  }

  /// Requests the Linear issue creator, resetting any previously entered draft.
  func requestLinearIssueCreation() {
    linearIssueCreationRequestID = UUID()
  }

  /// Requests the GitHub issue creator, resetting any previously entered draft.
  func requestGitHubIssueCreation() {
    githubIssueCreationRequestID = UUID()
  }

  /// Requests the Apple Reminder creator, resetting any previously entered draft.
  func requestAppleReminderCreation() {
    guard appleRemindersConnected else { return }
    appleReminderCreationRequestID = UUID()
  }

  /// Requests the Apple Calendar event creator, resetting its draft.
  func requestAppleCalendarEventCreation() {
    appleCalendarEventCreationRequestID = UUID()
  }

  /// Creates an Apple Calendar event and refreshes the merged agenda.
  func createAppleCalendarEvent(draft: AppleCalendarEventCreateDraft) async throws {
    if mockData != nil {
      let calendar = writableAppleCalendars.first(where: { $0.id == draft.calendarID })
      guard let calendar else { throw AppleCalendarServiceError.calendarNotWritable }
      let localCalendar = currentCalendar()
      let startDate = draft.isAllDay ? localCalendar.startOfDay(for: draft.startDate) : draft.startDate
      let endDate: Date
      if draft.isAllDay {
        let selectedEnd = localCalendar.startOfDay(for: draft.endDate)
        guard selectedEnd >= startDate else { throw AppleCalendarServiceError.invalidDateRange }
        endDate = localCalendar.date(byAdding: .day, value: 1, to: selectedEnd)
          ?? selectedEnd.addingTimeInterval(24 * 60 * 60)
      } else {
        guard draft.endDate > draft.startDate else { throw AppleCalendarServiceError.invalidDateRange }
        endDate = draft.endDate
      }
      let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !title.isEmpty else { throw AppleCalendarServiceError.missingTitle }
      appleSourceEvents.append(CalendarEventItem(
        id: "mock-apple-event-\(UUID().uuidString)",
        title: title,
        startDate: startDate,
        endDate: endDate,
        location: nil,
        isAllDay: draft.isAllDay,
        calendarURL: nil,
        openURL: nil,
        sourceCalendarNames: [calendar.title],
        sourceIDs: [CalendarEventItem.sourceID(accountID: AppleCalendarService.accountID, calendarID: calendar.id)]
      ))
      rebuildAgendaFromCachedSources()
      return
    }

    try appleCalendarService.createEvent(draft)
    await refresh()
  }

  /// Persists whether the full-screen meeting alert is enabled.
  func setMeetingAlertEnabled(_ enabled: Bool) {
    meetingAlertEnabled = enabled
  }

  /// Persists whether full-screen alerts require a real meeting link.
  func setMeetingAlertRequiresMeetingLink(_ requiresMeetingLink: Bool) {
    meetingAlertRequiresMeetingLink = requiresMeetingLink
  }

  /// Persists how early the full-screen meeting alert may appear.
  func setMeetingAlertLead(minutes: Int) {
    meetingAlertLeadMinutes = minutes
  }

  /// Persists the duration used when the full-screen alert is snoozed.
  func setMeetingAlertSnooze(minutes: Int) {
    meetingAlertSnoozeMinutes = minutes
  }

  /// Temporarily hides the current alert until its configured snooze deadline.
  func snoozeMeetingAlert(minutes: Int) {
    guard let event = meetingAlertEvent else { return }
    let now = Date()
    let snoozeMinutes = Self.clampedMeetingAlertSnoozeMinutes(minutes)
    let eventID = event.deduplicationKey ?? event.id
    snoozedMeetingAlertUntilByEventID[eventID] = now.addingTimeInterval(
      TimeInterval(snoozeMinutes * 60)
    )
    meetingAlertEvent = nil
    currentClockDate = now
    updateMeetingAlert()
    scheduleMenuBarClockTimer(now: now)
    DaylineDiagnostics.record(
      "Meeting alert snoozed for \(snoozeMinutes) minutes",
      category: .interaction
    )
  }

  /// Dismisses the full-screen meeting alert for the current event.
  func dismissMeetingAlert() {
    let now = Date()
    if let event = meetingAlertEvent {
      dismissedMeetingAlertEventIDs.insert(event.deduplicationKey ?? event.id)
    }
    meetingAlertEvent = nil
    currentClockDate = now
    updateMeetingAlert()
    scheduleMenuBarClockTimer(now: now)
  }

  /// Opens the current alert event's meeting link and dismisses the alert.
  func joinMeetingAlert() {
    guard let event = meetingAlertEvent else { return }
    if let url = event.meetingURL ?? event.openURL ?? event.calendarURL {
      NSWorkspace.shared.open(url)
    }
    dismissMeetingAlert()
  }

  /// Persists a new Linear issue ordering and reapplies it immediately.
  func setLinearIssueOrder(_ order: LinearIssueOrder) {
    linearIssueOrder = order
  }

  /// Persists what the copy shortcut places on the clipboard.
  func setLinearCopyStyle(_ style: LinearCopyStyle) {
    linearCopyStyle = style
  }

  /// Persists the team preselected by the Linear issue creator.
  func setLinearIssueCreateDefaultTeamID(_ teamID: String) {
    linearIssueCreateDefaultTeamID = teamID
  }

  /// Persists the workflow state preselected by the Linear issue creator.
  func setLinearIssueCreateDefaultStateID(_ stateID: String) {
    linearIssueCreateDefaultStateID = stateID
  }

  /// Persists the priority preselected by the Linear issue creator.
  func setLinearIssueCreateDefaultPriority(_ priority: Int) {
    linearIssueCreateDefaultPriority = priority
  }

  /// Persists the project preselected by the Linear issue creator.
  func setLinearIssueCreateDefaultProjectID(_ projectID: String) {
    linearIssueCreateDefaultProjectID = projectID
  }

  /// Persists the label preselected by the Linear issue creator.
  func setLinearIssueCreateDefaultLabelID(_ labelID: String) {
    linearIssueCreateDefaultLabelID = labelID
  }

  /// Persists a new local note ordering and reapplies it immediately.
  func setLocalNoteSortOrder(_ order: LocalNoteSortOrder) {
    localNoteSortOrder = order
  }

  /// Refreshes launch-at-login state from macOS.
  func refreshLaunchAtLoginStatus() {
    guard mockData == nil else {
      return
    }
    launchAtLoginEnabled = launchAtLoginService.isEnabled
  }

  /// Requests a launch-at-login change and mirrors the resulting macOS state.
  func setLaunchAtLoginEnabled(_ isEnabled: Bool) {
    guard mockData == nil else {
      launchAtLoginEnabled = isEnabled
      return
    }
    do {
      try launchAtLoginService.setEnabled(isEnabled)
      launchAtLoginError = nil
      UserDefaults.standard.set(true, forKey: Self.launchAtLoginDefaultConfiguredKey)
      UserDefaults.standard.removeObject(forKey: Self.launchAtLoginDefaultPendingKey)
    } catch {
      launchAtLoginError = error.localizedDescription.compactLine(limit: 96)
    }
    refreshLaunchAtLoginStatus()
  }

  /// Switches the calendar section between today's and tomorrow's events.
  func selectCalendarDay(_ day: CalendarDay) {
    guard calendarDay != day else { return }
    calendarDay = day
    DaylineDiagnostics.record("Calendar day selected \(day.rawValue)", category: .interaction)
  }


  /// Returns whether a keypress should copy the hovered Linear issue link.
  func matchesCopyIssueHotkey(_ characters: String) -> Bool {
    Self.hotkeyMatches(characters, configured: copyIssueHotkey)
  }

  /// Returns whether a keypress should open the status picker.
  func matchesStatusPickerHotkey(_ characters: String) -> Bool {
    Self.hotkeyMatches(characters, configured: statusPickerHotkey)
  }

  /// Returns whether a keypress should open the priority picker.
  func matchesPriorityPickerHotkey(_ characters: String) -> Bool {
    Self.hotkeyMatches(characters, configured: priorityPickerHotkey)
  }

  /// Returns whether a keypress should open the due date picker.
  func matchesDueDatePickerHotkey(_ characters: String) -> Bool {
    Self.hotkeyMatches(characters, configured: dueDatePickerHotkey)
  }

  func matchesLabelPickerHotkey(_ characters: String) -> Bool {
    Self.hotkeyMatches(characters, configured: labelPickerHotkey)
  }

  func matchesAssigneePickerHotkey(_ characters: String) -> Bool {
    Self.hotkeyMatches(characters, configured: assigneePickerHotkey)
  }

  /// Tracks which Linear issue is currently hovered for keyboard actions.
  func setHoveredIssue(_ target: IssueActionTarget?) {
    hoveredIssueTarget = target
  }

  /// Tracks which local note is currently hovered for row highlighting.
  func setHoveredNote(_ noteID: LocalNoteItem.ID?) {
    hoveredNoteID = noteID
  }

  /// Tracks which menu chrome control is currently hovered.
  func setHoveredControl(_ controlID: MenuControlID?) {
    hoveredControlID = controlID
  }

  /// Opens the status picker for a writable hovered item.
  @discardableResult
  func presentStatusPickerForHoveredIssue() -> Bool {
    guard let target = validHoveredIssueTarget, canChangeStatus(of: target) else { return false }
    statusPickerTarget = target
    priorityPickerTarget = nil
    dueDatePickerTarget = nil
    labelPickerTarget = nil
    assigneePickerTarget = nil
    previewTarget = nil
    return true
  }

  /// Opens the provider-appropriate priority picker for the hovered item.
  @discardableResult
  func presentPriorityPickerForHoveredIssue() -> Bool {
    guard let target = validHoveredIssueTarget, canChangePriority(of: target) else { return false }
    priorityPickerTarget = target
    statusPickerTarget = nil
    dueDatePickerTarget = nil
    labelPickerTarget = nil
    assigneePickerTarget = nil
    previewTarget = nil
    return true
  }

  /// Opens the provider-appropriate due-date picker for the hovered item.
  @discardableResult
  func presentDueDatePickerForHoveredIssue() -> Bool {
    guard let target = validHoveredIssueTarget, canChangeDueDate(of: target) else { return false }
    dueDatePickerTarget = target
    statusPickerTarget = nil
    priorityPickerTarget = nil
    labelPickerTarget = nil
    assigneePickerTarget = nil
    previewTarget = nil
    return true
  }

  @discardableResult
  func presentLabelPickerForHoveredIssue() -> Bool {
    guard let target = validHoveredIssueTarget, target.supportsPeopleAndLabels else { return false }
    labelPickerTarget = target
    dismissOtherPickers(kind: .label)
    return true
  }

  @discardableResult
  func presentAssigneePickerForHoveredIssue() -> Bool {
    guard let target = validHoveredIssueTarget, target.supportsPeopleAndLabels else { return false }
    assigneePickerTarget = target
    dismissOtherPickers(kind: .assignee)
    return true
  }

  /// Opens a detail preview for the hovered event or issue, or closes it when
  /// the preview is already showing for that item.
  @discardableResult
  func presentPreviewForHovered() -> Bool {
    guard let target = currentHoveredPreviewTarget else {
      return false
    }
    if previewTarget == target {
      previewTarget = nil
      return true
    }
    previewTarget = target
    statusPickerTarget = nil
    priorityPickerTarget = nil
    dueDatePickerTarget = nil
    labelPickerTarget = nil
    assigneePickerTarget = nil
    return true
  }

  func activateIssue(_ target: IssueActionTarget, url: URL?, modifiers: NSEvent.ModifierFlags = []) {
    let action = issueClickAction.resolved(modifiers: modifiers, alternateModifier: issueClickModifier)
    if action == .openInBrowser, let url {
      dismissPreview()
      NSWorkspace.shared.open(url)
    } else {
      setHoveredIssue(target)
      presentPreviewForHovered()
    }
  }

  var issueClickHint: String {
    "Click to \(issueClickAction.label.lowercased()). \(issueClickModifier.label)-click to \(issueClickAction.alternate.label.lowercased())."
  }

  /// Closes the detail preview.
  func dismissPreview() {
    previewTarget = nil
  }

  /// Hovered item eligible for a detail preview, if it still exists.
  private var currentHoveredPreviewTarget: PreviewTarget? {
    if let target = validHoveredIssueTarget {
      return .issue(target)
    }
    if let hoveredEventID, visibleCalendarEvents.contains(where: { $0.id == hoveredEventID }) {
      return .event(hoveredEventID)
    }
    return nil
  }

  private var validHoveredIssueTarget: IssueActionTarget? {
    guard let target = hoveredIssueTarget else { return nil }
    switch target {
    case .linear(let id): return allIssues.contains { $0.id == id } ? target : nil
    case .github(let id): return githubIssues.contains { $0.id == id } ? target : nil
    case .reminder(let id): return allAppleReminders.contains { $0.id == id } ? target : nil
    }
  }

  private func canChangeStatus(of target: IssueActionTarget) -> Bool {
    switch target {
    case .linear, .github:
      true
    case .reminder(let id):
      allAppleReminders.first { $0.id == id }?.allowsModifications == true
    }
  }

  private func canChangePriority(of target: IssueActionTarget) -> Bool {
    switch target {
    case .linear:
      true
    case .github:
      false
    case .reminder(let id):
      allAppleReminders.first { $0.id == id }?.allowsModifications == true
    }
  }

  private func canChangeDueDate(of target: IssueActionTarget) -> Bool {
    switch target {
    case .linear:
      return true
    case .github:
      return false
    case .reminder(let id):
      guard let reminder = allAppleReminders.first(where: { $0.id == id }) else { return false }
      return reminder.allowsModifications && !reminder.isRecurring
    }
  }

  private enum PickerKind { case label, assignee }
  private func dismissOtherPickers(kind: PickerKind) {
    statusPickerTarget = nil
    priorityPickerTarget = nil
    dueDatePickerTarget = nil
    previewTarget = nil
    if kind != .label { labelPickerTarget = nil }
    if kind != .assignee { assigneePickerTarget = nil }
  }

  /// Dismisses the status picker without changing Linear.
  func dismissStatusPicker() {
    statusPickerTarget = nil
  }

  /// Dismisses the priority picker without changing Linear.
  func dismissPriorityPicker() {
    priorityPickerTarget = nil
  }

  /// Dismisses the due date picker without changing Linear.
  func dismissDueDatePicker() {
    dueDatePickerTarget = nil
  }

  func dismissLabelPicker() { labelPickerTarget = nil }
  func dismissAssigneePicker() { assigneePickerTarget = nil }

  /// Tracks which calendar event is currently hovered for row highlighting.
  func setHoveredEvent(_ eventID: CalendarEventItem.ID?) {
    hoveredEventID = eventID
  }

  /// Copies the hovered issue link and briefly marks the row as copied.
  @discardableResult
  func copyHoveredIssueLink() -> Bool {
    guard let target = validHoveredIssueTarget else { return false }
    let clipboardText: String?
    switch target {
    case .github(let id):
      clipboardText = githubIssues.first(where: { $0.id == id })?.url?.absoluteString
    case .linear(let id):
      guard let issue = issues.first(where: { $0.id == id }) else { return false }
      switch linearCopyStyle {
      case .link:
        clipboardText = issue.url?.absoluteString
      case .branchName:
        clipboardText = issue.branchName ?? issue.url?.absoluteString
      }
    case .reminder(let id):
      clipboardText = allAppleReminders.first(where: { $0.id == id })?.url?.absoluteString
    }

    guard let clipboardText else {
      return false
    }

    copyToClipboard(clipboardText, markingCopied: target)
    return true
  }

  /// Copies one string and flashes the copied indicator on the matching row.
  private func copyToClipboard(_ text: String, markingCopied target: IssueActionTarget) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    copiedIssueTarget = target

    Task { @MainActor in
      try? await Task.sleep(for: .seconds(1.4))
      if copiedIssueTarget == target {
        copiedIssueTarget = nil
      }
    }
  }

  /// Copies the hovered calendar event's meeting or event link and briefly marks the row.
  @discardableResult
  func copyHoveredEventLink() -> Bool {
    guard let hoveredEventID,
          let event = visibleCalendarEvents.first(where: { $0.id == hoveredEventID }),
          let url = event.openURL ?? event.calendarURL else {
      return false
    }

    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(url.absoluteString, forType: .string)
    copiedEventID = event.id

    Task { @MainActor in
      try? await Task.sleep(for: .seconds(1.4))
      if copiedEventID == event.id {
        copiedEventID = nil
      }
    }

    return true
  }

  /// Calendar rows currently available to hover actions.
  private var visibleCalendarEvents: [CalendarEventItem] {
    events + tomorrowEvents + visibleAllDayEvents + visibleTomorrowAllDayEvents
  }

  /// Changes a Linear issue status, showing the new state before Linear confirms it.
  func changeIssueStatus(issueID: LinearIssueItem.ID, state: LinearWorkflowState) async {
    guard updatingIssueTarget == nil else { return }
    statusPickerTarget = nil
    updatingIssueTarget = .linear(issueID)
    defer { updatingIssueTarget = nil }
    await applyOptimisticLinearChange(
      issueID: issueID,
      diagnostic: "Linear issue status changed",
      optimistic: { $0.replacing(state: state) },
      remote: { [linearService] in try await linearService.updateIssueStatus(issueID: issueID, stateID: state.id) }
    )
  }

  /// Changes a Linear issue priority, showing the new value before Linear confirms it.
  func changeIssuePriority(issueID: LinearIssueItem.ID, priority: LinearPriorityOption) async {
    guard updatingPriorityTarget == nil else { return }
    priorityPickerTarget = nil
    updatingPriorityTarget = .linear(issueID)
    defer { updatingPriorityTarget = nil }
    await applyOptimisticLinearChange(
      issueID: issueID,
      diagnostic: "Linear issue priority changed",
      optimistic: { $0.replacing(priority: priority) },
      remote: { [linearService] in
        try await linearService.updateIssuePriority(issueID: issueID, priority: priority.value)
      }
    )
  }

  /// Changes or clears a Linear issue due date, showing it before Linear confirms it.
  func changeIssueDueDate(issueID: LinearIssueItem.ID, dueDate: Date?) async {
    guard updatingDueDateTarget == nil else { return }
    dueDatePickerTarget = nil
    updatingDueDateTarget = .linear(issueID)
    defer { updatingDueDateTarget = nil }
    let formattedDueDate = dueDate.flatMap { LinearIssueCreateDraft(dueDate: $0).formattedDueDate }
    await applyOptimisticLinearChange(
      issueID: issueID,
      diagnostic: "Linear issue due date changed",
      optimistic: { $0.replacing(dueDate: .some(formattedDueDate)) },
      remote: { [linearService] in
        try await linearService.updateIssueDueDate(issueID: issueID, dueDate: formattedDueDate)
      }
    )
  }

  /// Applies a Linear edit locally right away, then sends it after any earlier
  /// request for the same issue. When the last queued request finishes, the
  /// issue shows Linear's answer, or the last confirmed state if it failed.
  private func applyOptimisticLinearChange(
    issueID: LinearIssueItem.ID,
    diagnostic: String,
    optimistic: (LinearIssueItem) -> LinearIssueItem,
    remote: @escaping () async throws -> LinearIssueItem
  ) async {
    guard let previous = allIssues.first(where: { $0.id == issueID }) else { return }
    replaceFetchedIssue(optimistic(previous))
    guard mockData == nil else {
      DaylineDiagnostics.record(diagnostic, category: .interaction)
      return
    }

    let linearRevision = connectionRevisions[.linear, default: 0]
    let key = LinearEditQueueKey(revision: linearRevision, issueID: issueID)
    if confirmedLinearIssues[key] == nil {
      confirmedLinearIssues[key] = previous
    }
    if !allIssues.contains(where: { $0.id == issueID }) {
      linearIssuesHiddenByEdit.insert(key)
    }
    let earlierRequest = linearRequestTails[key]
    pendingLinearRequestCounts[key, default: 0] += 1
    let request = Task { @MainActor [weak self] in
      await earlierRequest?.value
      guard let self else { return }
      let result: Result<LinearIssueItem, Error>
      if self.connectionRevisions[.linear, default: 0] != linearRevision {
        // The workspace changed while this edit waited; never send it to another one.
        result = .failure(CancellationError())
      } else {
        do {
          result = .success(try await remote())
        } catch {
          result = .failure(error)
        }
      }
      self.finishLinearChange(key: key, result: result, diagnostic: diagnostic)
    }
    linearRequestTails[key] = request
    await request.value
    if linearRequestTails[key] == request {
      linearRequestTails[key] = nil
    }
  }

  /// Reconciles one finished Linear request with the local issue.
  private func finishLinearChange(
    key: LinearEditQueueKey,
    result: Result<LinearIssueItem, Error>,
    diagnostic: String
  ) {
    let remainingRequests = pendingLinearRequestCounts[key, default: 1] - 1
    pendingLinearRequestCounts[key] = remainingRequests > 0 ? remainingRequests : nil
    let isLastRequest = remainingRequests == 0
    let confirmed = isLastRequest ? confirmedLinearIssues.removeValue(forKey: key) : confirmedLinearIssues[key]
    let wasHiddenByEdit = isLastRequest
      ? linearIssuesHiddenByEdit.remove(key) != nil
      : linearIssuesHiddenByEdit.contains(key)
    // Linear was disconnected meanwhile; do not resurrect its issues.
    guard connectionRevisions[.linear, default: 0] == key.revision else { return }

    switch result {
    case .success(let updatedIssue):
      linearError = nil
      DaylineDiagnostics.record(diagnostic, category: .interaction)
      // Earlier responses would briefly undo queued optimistic edits, so the
      // issue settles only once its last queued request is done.
      if isLastRequest {
        replaceFetchedIssue(updatedIssue)
      } else {
        confirmedLinearIssues[key] = updatedIssue
      }
    case .failure(let error):
      linearError = error.localizedDescription
      guard isLastRequest, let confirmed else { return }
      // Restore only the fields this queue edits, keeping newer labels or assignees.
      guard let current = allIssues.first(where: { $0.id == key.issueID })
        ?? (wasHiddenByEdit ? confirmed : nil) else { return }
      let confirmedState = confirmed.workflowStates.first { $0.id == confirmed.stateID }
        ?? LinearWorkflowState(id: confirmed.stateID, name: confirmed.stateName, type: confirmed.stateType, position: 0)
      replaceFetchedIssue(current.replacing(
        state: confirmedState,
        priority: LinearPriorityOption(value: confirmed.priority, label: confirmed.priorityLabel),
        dueDate: .some(confirmed.dueDate)
      ))
    }
  }

  /// Moves a Linear issue to its team's canceled workflow state.
  func cancelLinearIssue(issueID: LinearIssueItem.ID) async {
    guard updatingIssueTarget == nil else {
      return
    }

    guard let issue = allIssues.first(where: { $0.id == issueID }),
          let canceledState = issue.workflowStates.first(where: { $0.type == "canceled" }) else {
      linearError = "No canceled Linear state is available for this issue."
      return
    }

    await changeIssueStatus(issueID: issueID, state: canceledState)
  }

  /// Closes or reopens a GitHub issue. Closed issues leave the assigned-open list immediately.
  func changeGitHubIssueState(issueID: String, isOpen: Bool) async {
    let target = IssueActionTarget.github(issueID)
    guard updatingIssueTarget == nil,
          let issue = githubIssues.first(where: { $0.id == issueID }) else { return }
    updatingIssueTarget = target
    statusPickerTarget = nil
    defer { updatingIssueTarget = nil }
    if mockData == nil {
      do {
        try await githubService.updateIssueState(repoFullName: issue.repoFullName, number: issue.number, isOpen: isOpen)
      } catch {
        githubError = error.localizedDescription
        return
      }
    }
    if !isOpen {
      githubIssues.removeAll { $0.id == issueID }
      optimisticGitHubIssues.removeAll { $0.issue.id == issueID }
    }
    githubError = nil
  }

  /// Marks an Apple Reminder completed and removes it from the incomplete feed.
  func completeAppleReminder(id: String) async {
    let target = IssueActionTarget.reminder(id)
    guard updatingIssueTarget == nil,
          let reminder = allAppleReminders.first(where: { $0.id == id }),
          reminder.allowsModifications else { return }
    updatingIssueTarget = target
    statusPickerTarget = nil
    defer { updatingIssueTarget = nil }

    do {
      if mockData == nil {
        try appleRemindersService.setReminderCompleted(id: id)
      }
      appleRemindersRevision += 1
      allAppleReminders.removeAll { $0.id == id }
      applyAppleReminderOrder()
      appleRemindersError = nil
      lastUpdatedAt = Date()
      DaylineDiagnostics.record("Apple Reminder completed", category: .interaction)
      if reminder.isRecurring, mockData == nil {
        Task { await refreshAppleRemindersOnly() }
      }
    } catch {
      appleRemindersError = error.localizedDescription
    }
  }

  /// Permanently deletes an Apple Reminder and removes it from the incomplete feed.
  func deleteAppleReminder(id: String) async {
    let target = IssueActionTarget.reminder(id)
    guard updatingIssueTarget == nil,
          let reminder = allAppleReminders.first(where: { $0.id == id }),
          reminder.allowsModifications else { return }
    updatingIssueTarget = target
    statusPickerTarget = nil
    defer { updatingIssueTarget = nil }

    do {
      if mockData == nil {
        try appleRemindersService.deleteReminder(id: id)
      }
      appleRemindersRevision += 1
      allAppleReminders.removeAll { $0.id == id }
      applyAppleReminderOrder()
      appleRemindersError = nil
      lastUpdatedAt = Date()
      DaylineDiagnostics.record("Apple Reminder deleted", category: .interaction)
    } catch {
      appleRemindersError = error.localizedDescription
    }
  }

  /// Changes an Apple Reminder's native priority.
  func changeAppleReminderPriority(id: String, priority: AppleReminderPriority) async {
    let target = IssueActionTarget.reminder(id)
    guard updatingPriorityTarget == nil,
          let reminder = allAppleReminders.first(where: { $0.id == id }),
          reminder.allowsModifications else { return }
    updatingPriorityTarget = target
    priorityPickerTarget = nil
    defer { updatingPriorityTarget = nil }

    do {
      let updated = mockData == nil
        ? try appleRemindersService.updateReminderPriority(id: id, priority: priority)
        : reminder.replacing(priority: priority, updatedAt: .some(Date()))
      appleRemindersRevision += 1
      replaceAppleReminder(updated)
      appleRemindersError = nil
      DaylineDiagnostics.record("Apple Reminder priority changed", category: .interaction)
    } catch {
      appleRemindersError = error.localizedDescription
    }
  }

  /// Changes or clears a nonrecurring Apple Reminder's due date.
  func changeAppleReminderDueDate(id: String, dueDate: Date?) async {
    let target = IssueActionTarget.reminder(id)
    guard updatingDueDateTarget == nil,
          let reminder = allAppleReminders.first(where: { $0.id == id }),
          reminder.allowsModifications,
          !reminder.isRecurring else { return }
    updatingDueDateTarget = target
    dueDatePickerTarget = nil
    defer { updatingDueDateTarget = nil }

    do {
      let updated: AppleReminderItem
      if mockData == nil {
        updated = try appleRemindersService.updateReminderDueDate(id: id, dueDate: dueDate)
      } else {
        let normalizedDueDate = dueDate.map { date in
          reminder.dueDate?.replacingDay(with: date) ?? .dateOnly(from: date)
        }
        updated = reminder.replacing(dueDate: .some(normalizedDueDate), updatedAt: .some(Date()))
      }
      appleRemindersRevision += 1
      replaceAppleReminder(updated)
      appleRemindersError = nil
      DaylineDiagnostics.record("Apple Reminder due date changed", category: .interaction)
    } catch {
      appleRemindersError = error.localizedDescription
    }
  }

  /// Loads labels appropriate for one issue target.
  func labelOptions(for target: IssueActionTarget) async throws -> [IssueLabelOption] {
    switch target {
    case .linear(let id):
      guard let issue = allIssues.first(where: { $0.id == id }) else { return [] }
      return try await linearIssueCreateLabelOptions(teamID: issue.teamID).map {
        IssueLabelOption(id: $0.id, name: $0.name, color: $0.color)
      }
    case .github(let id):
      guard let issue = githubIssues.first(where: { $0.id == id }) else { return [] }
      if let mockData { return mockData.labels.map { IssueLabelOption(id: $0.id, name: $0.name, color: $0.color) } }
      return try await githubService.fetchLabels(repoFullName: issue.repoFullName).map {
        IssueLabelOption(id: $0.id, name: $0.name, color: $0.color)
      }
    case .reminder:
      return []
    }
  }

  func selectedLabelIDs(for target: IssueActionTarget) -> Set<String> {
    switch target {
    case .linear(let id): return Set(allIssues.first { $0.id == id }?.labels.map(\.id) ?? [])
    case .github(let id): return Set(githubIssues.first { $0.id == id }?.labels.map(\.id) ?? [])
    case .reminder: return []
    }
  }

  /// Toggles one label while preserving every other applied label.
  func toggleLabel(target: IssueActionTarget, option: IssueLabelOption) async {
    guard updatingIssueTarget == nil else { return }
    updatingIssueTarget = target
    defer { updatingIssueTarget = nil }
    switch target {
    case .linear(let id):
      guard let issue = allIssues.first(where: { $0.id == id }) else { return }
      do {
        var ids: [String]
        if mockData == nil {
          ids = Array(try await linearService.fetchAppliedLabelIDs(issueID: id))
        } else {
          ids = issue.labels.map(\.id)
        }
        if let index = ids.firstIndex(of: option.id) { ids.remove(at: index) } else { ids.append(option.id) }
        if mockData != nil {
          replaceFetchedIssue(issue.replacing(labels: ids.map { labelID in
            let existing = issue.labels.first { $0.id == labelID }
            return existing ?? LinearLabelOption(id: option.id, name: option.name, color: option.color)
          }))
        } else {
          replaceFetchedIssue(try await linearService.updateIssueLabels(issueID: id, labelIDs: ids))
        }
        linearError = nil
        DaylineDiagnostics.record("Linear issue labels changed count \(ids.count)", category: .interaction)
      } catch { linearError = error.localizedDescription }
    case .github(let id):
      guard let issue = githubIssues.first(where: { $0.id == id }) else { return }
      var labels = issue.labels
      if let index = labels.firstIndex(where: { $0.id == option.id }) {
        labels.remove(at: index)
      } else {
        labels.append(GitHubLabelOption(name: option.name, color: option.color))
      }
      do {
        if mockData == nil {
          try await githubService.updateIssueLabels(repoFullName: issue.repoFullName, number: issue.number, labels: labels.map(\.name))
        }
        replaceGitHubIssue(issue.replacing(labels: labels))
        githubError = nil
        DaylineDiagnostics.record("GitHub issue labels changed count \(labels.count)", category: .interaction)
      } catch { githubError = error.localizedDescription }
    case .reminder:
      return
    }
  }

  /// Loads assignable users appropriate for one issue target.
  func assigneeOptions(for target: IssueActionTarget) async throws -> [IssueAssigneeOption] {
    switch target {
    case .linear:
      return [IssueAssigneeOption(id: "", name: "Unassigned")] + (try await linearIssueCreateAssigneeOptions().map {
        IssueAssigneeOption(id: $0.id, name: $0.label)
      })
    case .github(let id):
      guard let issue = githubIssues.first(where: { $0.id == id }) else { return [] }
      if let mockData { return mockData.users.map { IssueAssigneeOption(id: $0.id, name: $0.label) } }
      return try await githubService.fetchAssignees(repoFullName: issue.repoFullName).map {
        IssueAssigneeOption(id: $0.id, name: $0.login)
      }
    case .reminder:
      return []
    }
  }

  func selectedAssigneeIDs(for target: IssueActionTarget) -> Set<String> {
    switch target {
    case .linear(let id): return Set(allIssues.first { $0.id == id }?.assignee.map { [$0.id] } ?? [""])
    case .github(let id): return Set(githubIssues.first { $0.id == id }?.assignees.map(\.id) ?? [])
    case .reminder: return []
    }
  }

  /// Applies singular Linear assignment or toggles one GitHub assignee while preserving the rest.
  func toggleAssignee(target: IssueActionTarget, option: IssueAssigneeOption) async {
    guard updatingIssueTarget == nil else { return }
    updatingIssueTarget = target
    defer { updatingIssueTarget = nil }
    switch target {
    case .linear(let id):
      guard let issue = allIssues.first(where: { $0.id == id }) else { return }
      let assigneeID = option.id.isEmpty || issue.assignee?.id == option.id ? nil : option.id
      do {
        if mockData != nil {
          if linearIssueFilter == .allOpen {
            let newAssignee: LinearUserOption? = assigneeID.map {
              LinearUserOption(id: $0, name: option.name, displayName: option.name, isActive: true)
            }
            replaceFetchedIssue(issue.replacing(assignee: .some(newAssignee)))
          } else {
            allIssues.removeAll { $0.id == id }
            applyLinearIssueOrder()
          }
        } else {
          let updatedIssue = try await linearService.updateIssueAssignee(issueID: id, assigneeID: assigneeID)
          if linearIssueFilter == .allOpen {
            replaceFetchedIssue(updatedIssue)
          } else {
            // The menu only shows issues assigned to the viewer, so any singular
            // reassignment or unassignment removes this issue from the active list.
            allIssues.removeAll { $0.id == id }
            applyLinearIssueOrder()
          }
        }
        linearError = nil
        DaylineDiagnostics.record("Linear issue assignee changed", category: .interaction)
      } catch { linearError = error.localizedDescription }
    case .github(let id):
      guard let issue = githubIssues.first(where: { $0.id == id }) else { return }
      var assignees = issue.assignees
      if let index = assignees.firstIndex(where: { $0.id == option.id }) {
        assignees.remove(at: index)
      } else {
        assignees.append(GitHubAssigneeOption(login: option.name))
      }
      do {
        if mockData == nil {
          try await githubService.updateIssueAssignees(repoFullName: issue.repoFullName, number: issue.number, assignees: assignees.map(\.login))
        }
        let viewerLogin = connectionStatuses
          .first(where: { $0.provider == .github })?
          .accountLabel?
          .lowercased()
        if githubIssueFilter == .allOpen {
          replaceGitHubIssue(issue.replacing(assignees: assignees))
        } else if let viewerLogin, !assignees.contains(where: { $0.login.lowercased() == viewerLogin }) {
          githubIssues.removeAll { $0.id == id }
          optimisticGitHubIssues.removeAll { $0.issue.id == id }
        } else {
          replaceGitHubIssue(issue.replacing(assignees: assignees))
        }
        githubError = nil
        DaylineDiagnostics.record("GitHub issue assignees changed count \(assignees.count)", category: .interaction)
      } catch { githubError = error.localizedDescription }
    case .reminder:
      return
    }
  }

  /// Loads Linear teams and states for the issue creator.
  func linearIssueCreateTeamOptions() async throws -> [LinearTeamOption] {
    if let mockData { return mockData.teams }
    return try await linearService.fetchTeamOptions()
  }

  /// Loads Linear users for the issue creator assignee picker.
  func linearIssueCreateAssigneeOptions() async throws -> [LinearUserOption] {
    if let mockData { return mockData.users }
    return try await linearService.fetchUserOptions()
  }

  /// Loads Linear projects for the issue creator project picker.
  func linearIssueCreateProjectOptions() async throws -> [LinearProjectOption] {
    if let mockData { return mockData.projects }
    return try await linearService.fetchProjectOptions()
  }

  /// Loads a team's cycles for the issue creator cycle picker.
  func linearIssueCreateCycleOptions(teamID: String) async throws -> [LinearCycleOption] {
    if let mockData { return mockData.cycles }
    return try await linearService.fetchCycleOptions(teamID: teamID)
  }

  /// Loads a team's labels for the issue creator label picker.
  func linearIssueCreateLabelOptions(teamID: String) async throws -> [LinearLabelOption] {
    if let mockData { return mockData.labels }
    return try await linearService.fetchLabelOptions(teamID: teamID)
  }

  /// Loads a project's milestones for the issue creator milestone picker.
  func linearIssueCreateMilestoneOptions(projectID: String) async throws -> [LinearMilestoneOption] {
    if let mockData { return mockData.milestones }
    return try await linearService.fetchMilestoneOptions(projectID: projectID)
  }

  /// Creates a Linear issue from a draft and refreshes assigned issues.
  func createLinearIssue(draft: LinearIssueCreateDraft) async throws {
    if let mockData {
      let team = mockData.teams.first { $0.id == draft.team }
      let state = team?.states.first(where: { $0.id == draft.state })
        ?? team?.states.first(where: { $0.type == "unstarted" })
      let priority = LinearPriorityOption.allCases.first(where: { $0.value == draft.priority })
        ?? LinearPriorityOption(value: 0, label: "No priority")
      allIssues.append(LinearIssueItem(
        id: "DAY-\(120 + allIssues.count)",
        title: draft.title,
        priority: priority.value,
        priorityLabel: priority.label,
        stateName: state?.name ?? "Todo",
        stateID: state?.id ?? "mock-todo",
        stateType: state?.type ?? "unstarted",
        workflowStates: team?.states ?? [],
        teamID: team?.id ?? "mock-team",
        labels: draft.label.isEmpty ? [] : mockData.labels.filter { $0.id == draft.label },
        assignee: nil,
        dueDate: draft.formattedDueDate,
        updatedAt: Date(),
        projectName: nil,
        branchName: nil,
        url: URL(string: "https://linear.app/dayline"),
        body: draft.description
      ))
      applyLinearIssueOrder()
      lastUpdatedAt = Date()
      DaylineDiagnostics.record("Linear issue created", category: .interaction)
      return
    }

    try await linearService.createIssue(draft: draft)
    lastUpdatedAt = Date()
    DaylineDiagnostics.record("Linear issue created", category: .interaction)
    Task { await refresh() }
  }

  /// Loads a repository's assignable collaborators for the GitHub issue creator.
  func githubIssueCreateAssigneeOptions(repoFullName: String) async throws -> [GitHubAssigneeOption] {
    if let mockData {
      var logins = Set(mockData.githubIssues.flatMap { $0.assignees.map(\.login) })
      if let own = connectionStatuses.first(where: { $0.provider == .github })?.accountLabel {
        logins.insert(own)
      }
      return logins.sorted().map { GitHubAssigneeOption(login: $0) }
    }
    return try await githubService.fetchAssignees(repoFullName: repoFullName)
  }

  /// Loads a repository's labels for the GitHub issue creator.
  func githubIssueCreateLabelOptions(repoFullName: String) async throws -> [GitHubLabelOption] {
    if let mockData {
      return mockData.githubIssues
        .flatMap(\.labels)
        .reduce(into: [String: GitHubLabelOption]()) { $0[$1.name] = $1 }
        .values
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    return try await githubService.fetchLabels(repoFullName: repoFullName)
  }

  /// Creates a GitHub issue in a repository, shows it optimistically, and refreshes assigned issues.
  func createGitHubIssue(repoFullName: String, title: String, body: String, labels: [String], assignees: [String]) async throws {
    if let mockData {
      let knownLabels = mockData.githubIssues.flatMap(\.labels)
      githubIssues.insert(GitHubIssueItem(
        id: "mock-github-\(UUID().uuidString)",
        title: title,
        repoFullName: repoFullName,
        number: (githubIssues.map(\.number).max() ?? 100) + 1,
        url: URL(string: "https://github.com/\(repoFullName)"),
        updatedAt: Date(),
        labels: labels.map { name in
          knownLabels.first(where: { $0.name == name }) ?? GitHubLabelOption(name: name, color: "cccccc")
        },
        assignees: assignees.map { GitHubAssigneeOption(login: $0) },
        body: body
      ), at: 0)
      lastUpdatedAt = Date()
      DaylineDiagnostics.record("GitHub issue created", category: .interaction)
      return
    }

    let created = try await githubService.createIssue(
      repoFullName: repoFullName,
      title: title,
      body: body,
      labels: labels,
      assignees: assignees
    )
    insertOptimisticGitHubIssue(created)
    lastUpdatedAt = Date()
    DaylineDiagnostics.record("GitHub issue created", category: .interaction)
    Task { await refresh() }
  }

  /// Creates an Apple Reminder in one enabled writable list and shows it immediately.
  func createAppleReminder(draft: AppleReminderCreateDraft) async throws {
    guard let list = writableAppleReminderLists.first(where: { $0.id == draft.listID }) else {
      throw AppleRemindersServiceError.listUnavailable
    }

    let created: AppleReminderItem
    if mockData == nil {
      created = try appleRemindersService.createReminder(draft)
    } else {
      let trimmedNotes = draft.notes.trimmingCharacters(in: .whitespacesAndNewlines)
      let dueDate = draft.dueDate.map { date in
        draft.dueDateIncludesTime
          ? AppleReminderDueDate.timed(date, timeZoneIdentifier: displayTimeZone.identifier)
          : AppleReminderDueDate.dateOnly(from: date, currentTimeZone: displayTimeZone)
      }
      created = AppleReminderItem(
        id: "mock-reminder-\(UUID().uuidString)",
        title: draft.title.trimmingCharacters(in: .whitespacesAndNewlines),
        notes: trimmedNotes.isEmpty ? nil : trimmedNotes,
        listID: list.id,
        listTitle: list.title,
        priority: draft.priority,
        dueDate: dueDate,
        updatedAt: Date(),
        url: nil,
        isRecurring: false,
        allowsModifications: true
      )
    }

    allAppleReminders.removeAll { $0.id == created.id }
    allAppleReminders.append(created)
    appleRemindersRevision += 1
    applyAppleReminderOrder()
    appleRemindersError = nil
    lastUpdatedAt = Date()
    DaylineDiagnostics.record("Apple Reminder created", category: .interaction)
  }

  /// Shows a freshly created issue until GitHub's search-backed feeds include it.
  private func insertOptimisticGitHubIssue(_ issue: GitHubIssueItem) {
    guard matchesCurrentGitHubFilter(issue) else { return }
    optimisticGitHubIssues.removeAll { $0.issue.id == issue.id }
    optimisticGitHubIssues.append((issue: issue, insertedAt: Date()))
    githubIssues.removeAll { $0.id == issue.id }
    githubIssues.insert(issue, at: 0)
  }

  /// Whether an issue belongs in the feed selected by the current GitHub filter.
  private func matchesCurrentGitHubFilter(_ issue: GitHubIssueItem) -> Bool {
    switch githubIssueFilter {
    case .allOpen:
      return true
    case .assignedToMe:
      let ownLogin = connectionStatuses.first(where: { $0.provider == .github })?.accountLabel?.lowercased()
      return ownLogin != nil && issue.assignees.contains { $0.login.lowercased() == ownLogin }
    }
  }

  /// Reconciles optimistic issues with a fetched feed, expiring entries GitHub still has not indexed.
  private func mergingOptimisticGitHubIssues(into fetched: [GitHubIssueItem]) -> [GitHubIssueItem] {
    let cutoff = Date().addingTimeInterval(-90)
    let enabledRepositories = enabledGitHubRepositories
    optimisticGitHubIssues.removeAll { $0.insertedAt < cutoff }
    optimisticGitHubIssues.removeAll { !enabledRepositories.contains($0.issue.repoFullName.lowercased()) }
    let fetchedIDs = Set(fetched.map(\.id))
    optimisticGitHubIssues.removeAll { fetchedIDs.contains($0.issue.id) }
    let missing = optimisticGitHubIssues.map(\.issue)
      .filter { !fetchedIDs.contains($0.id) && matchesCurrentGitHubFilter($0) }
    return missing + fetched
  }

  /// Returns a local note by identifier.
  func localNote(withID noteID: LocalNoteItem.ID) -> LocalNoteItem? {
    allNotes.first { $0.id == noteID }
  }

  /// Creates or updates a local note and persists the full collection.
  @discardableResult
  func saveLocalNote(id noteID: LocalNoteItem.ID?, text: String) throws -> LocalNoteItem {
    let previousNotes = allNotes
    let now = Date()

    let savedNote: LocalNoteItem
    if let noteID, let index = allNotes.firstIndex(where: { $0.id == noteID }) {
      allNotes[index].text = text
      allNotes[index].updatedAt = now
      savedNote = allNotes[index]
    } else if noteID != nil {
      notesError = StatusStoreError.missingLocalNote.localizedDescription
      throw StatusStoreError.missingLocalNote
    } else {
      savedNote = LocalNoteItem(
        id: UUID().uuidString,
        text: text,
        createdAt: now,
        updatedAt: now
      )
      allNotes.append(savedNote)
    }

    do {
      if mockData == nil {
        try notesService.saveNotes(allNotes)
      }
      applyLocalNoteSortOrder()
      notesError = nil
      DaylineDiagnostics.record(
        "Local note \(noteID == nil ? "created" : "updated") total \(allNotes.count)",
        category: .interaction
      )
      return savedNote
    } catch {
      allNotes = previousNotes
      applyLocalNoteSortOrder()
      notesError = error.localizedDescription
      throw error
    }
  }

  /// Deletes a local note and persists the updated collection.
  func deleteLocalNote(id noteID: LocalNoteItem.ID) {
    let previousNotes = allNotes
    allNotes.removeAll { $0.id == noteID }

    do {
      if mockData == nil {
        try notesService.saveNotes(allNotes)
      }
      applyLocalNoteSortOrder()
      notesError = nil
      DaylineDiagnostics.record("Local note deleted total \(allNotes.count)", category: .interaction)
    } catch {
      allNotes = previousNotes
      applyLocalNoteSortOrder()
      notesError = error.localizedDescription
    }
  }

  /// Whether any remote network provider needs periodic polling.
  private var hasAnyRemoteProviderConnected: Bool {
    hasConnectedGoogleAccount || isConnected(.linear) || isConnected(.github)
  }

  /// Schedules the repeating refresh timer only when remote providers are connected and displays are awake.
  private func scheduleRefreshTimer() {
    refreshTimer?.invalidate()
    refreshTimer = nil
    guard mockData == nil, !screensAsleep, hasAnyRemoteProviderConnected else { return }
    let interval = TimeInterval(refreshIntervalMinutes * 60)
    let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
      Task { @MainActor in
        await self?.refresh()
      }
    }
    timer.tolerance = min(interval * 0.15, 90)
    RunLoop.main.add(timer, forMode: .common)
    refreshTimer = timer
  }

  /// Schedules the short calendar-only reload loop only when Google Calendar is connected
  /// (Apple Calendar pushes live EventKit change notifications and needs no polling).
  private func scheduleCalendarRefreshTimer() {
    calendarRefreshTimer?.invalidate()
    calendarRefreshTimer = nil
    guard mockData == nil, !screensAsleep, hasConnectedGoogleAccount else { return }
    let timer = Timer(timeInterval: Self.calendarRefreshSeconds, repeats: true) { [weak self] _ in
      Task { @MainActor in
        await self?.refreshCalendarOnly()
      }
    }
    timer.tolerance = 20
    RunLoop.main.add(timer, forMode: .common)
    calendarRefreshTimer = timer
  }

  /// Refreshes everything after the Mac wakes and pauses network polling while screens sleep.
  private func observeSystemWake() {
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        self.screensAsleep = false
        self.syncSystemTimeZoneIfNeeded(shouldRefreshCalendar: false)
        self.advanceClock(checkTimeZone: false)
        self.scheduleMenuBarClockTimer()
        self.scheduleRefreshTimer()
        self.scheduleCalendarRefreshTimer()
        await self.refresh()
      }
    }
    screenSleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.screensDidSleepNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        self.screensAsleep = true
        self.scheduleRefreshTimer()
        self.scheduleCalendarRefreshTimer()
      }
    }
    screenWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.screensDidWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        guard let self else { return }
        self.screensAsleep = false
        self.syncSystemTimeZoneIfNeeded(shouldRefreshCalendar: false)
        self.advanceClock(checkTimeZone: false)
        self.scheduleMenuBarClockTimer()
        self.scheduleRefreshTimer()
        self.scheduleCalendarRefreshTimer()
        let fullStale = self.lastUpdatedAt.map {
          Date().timeIntervalSince($0) >= TimeInterval(self.refreshIntervalMinutes * 60)
        } ?? true
        if fullStale {
          await self.refresh()
        } else if self.hasConnectedGoogleAccount {
          await self.refreshCalendarOnly()
        }
      }
    }
  }

  /// Watches for system time zone and midnight day changes so displayed times and
  /// today/tomorrow boundaries stay accurate without restarting the app.
  private func observeSystemTimeChanges() {
    timeZoneObserver = NotificationCenter.default.addObserver(
      forName: .NSSystemTimeZoneDidChange,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        self?.syncSystemTimeZoneIfNeeded()
      }
    }
    calendarDayObserver = NotificationCenter.default.addObserver(
      forName: .NSCalendarDayChanged,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        self?.handleCalendarDayDidChange()
      }
    }
  }

  /// Computes the exact next timestamp when the menu bar title, meeting alert,
  /// or (while open) in-menu highlight changes. Returns `nil` when nothing is pending
  /// so Dayline sleeps with zero timer wakeups.
  static func nextClockTransitionDate(
    after now: Date,
    events: [CalendarEventItem],
    alertPool: [CalendarEventItem],
    isCalendarSectionVisible: Bool,
    menuBarLeadMinutes: Int,
    meetingAlertEnabled: Bool,
    meetingAlertLeadMinutes: Int,
    meetingAlertRequiresMeetingLink: Bool,
    dismissedAlertIDs: Set<String>,
    snoozedAlertUntilByID: [String: Date],
    isMenuOpen: Bool
  ) -> Date? {
    var earliest: Date?
    func consider(_ date: Date) {
      guard date > now else { return }
      if let current = earliest {
        if date < current { earliest = date }
      } else {
        earliest = date
      }
    }

    if isCalendarSectionVisible {
      let lead = TimeInterval(menuBarLeadMinutes * 60)
      for event in events where !event.isAllDay && event.endDate > now {
        consider(event.startDate.addingTimeInterval(-lead))
        consider(event.startDate)
        consider(event.endDate)
      }
      if let active = CalendarEventItem.menuBarCandidate(in: events, at: now, leadTime: lead) {
        let secondsUntilStart = active.startDate.timeIntervalSince(now)
        if secondsUntilStart > 30 {
          let mins = max(1, Int(ceil(secondsUntilStart / 60)))
          if mins == 1 {
            consider(active.startDate.addingTimeInterval(-30))
          } else {
            consider(active.startDate.addingTimeInterval(-TimeInterval((mins - 1) * 60)))
          }
        }
      }
    }

    if isMenuOpen {
      for event in events where !event.isAllDay && event.endDate > now {
        consider(event.startDate)
        consider(event.endDate)
      }
    }

    if meetingAlertEnabled {
      let alertLead = TimeInterval(meetingAlertLeadMinutes * 60)
      for event in alertPool where !event.isAllDay && event.endDate > now {
        let eventID = event.deduplicationKey ?? event.id
        guard !dismissedAlertIDs.contains(eventID) else { continue }
        if meetingAlertRequiresMeetingLink && !event.hasMeetingLink { continue }
        consider(event.startDate.addingTimeInterval(-alertLead))
        let snoozedUntil = snoozedAlertUntilByID[eventID]
        if let snoozedUntil {
          consider(snoozedUntil)
        }
        consider(meetingAlertEligibilityEnd(for: event, snoozedUntil: snoozedUntil))
      }
    }

    return earliest
  }

  /// Schedules a single-shot clock timer for the exact next menu bar or alert transition.
  /// When no transition is upcoming, no timer is scheduled (zero idle wakeups).
  private func scheduleMenuBarClockTimer(now: Date = Date()) {
    menuBarClockTimer?.invalidate()
    menuBarClockTimer = nil

    let alertPool = CalendarEventItem.mergedAgenda(googleSourceEvents + appleSourceEvents)
    guard let nextDate = Self.nextClockTransitionDate(
      after: now,
      events: events,
      alertPool: alertPool,
      isCalendarSectionVisible: isCalendarSectionVisible,
      menuBarLeadMinutes: menuBarEventLeadTimeMinutes,
      meetingAlertEnabled: meetingAlertEnabled,
      meetingAlertLeadMinutes: meetingAlertLeadMinutes,
      meetingAlertRequiresMeetingLink: meetingAlertRequiresMeetingLink,
      dismissedAlertIDs: dismissedMeetingAlertEventIDs,
      snoozedAlertUntilByID: snoozedMeetingAlertUntilByEventID,
      isMenuOpen: isMenuOpen
    ) else {
      return
    }

    let delay = max(0.25, nextDate.timeIntervalSince(now) + 0.05)
    let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.advanceClock()
        self.scheduleMenuBarClockTimer()
      }
    }
    timer.tolerance = delay > 60 ? min(5, delay * 0.02) : 0.25
    RunLoop.main.add(timer, forMode: .common)
    menuBarClockTimer = timer
  }

  /// Runs a Google authorization and assigns its tokens only after identity verification.
  private func authorizeGoogleAccount(reconnecting expectedAccount: GoogleAccount?) async {
    guard mockData == nil, !isGoogleAuthorizationInProgress else { return }

    isGoogleAuthorizationInProgress = true
    googleAuthorizationError = nil
    connectionRevisions[.google, default: 0] += 1

    if let expectedAccount {
      updateGoogleAccountStatus(
        expectedAccount.id,
        state: .connecting,
        detail: "Finish sign-in in your browser."
      )
    } else {
      updateConnectionStatus(
        .google,
        state: .connecting,
        detail: "Finish sign-in in your browser.",
        accountLabel: nil
      )
    }

    var pendingSession: OAuthSession?

    do {
      let pendingID = UUID()
      let session = OAuthSession(
        provider: .google,
        credentials: googleAccountRepository.credentials,
        credentialAccount: "google.pending.\(pendingID.uuidString.lowercased())"
      )
      pendingSession = session
      let tokens = try await session.authorize()
      await session.stage(tokens)
      let discovery = try await CalendarService(authSession: session).fetchAccountDiscovery()

      if let expectedID = expectedAccount?.providerAccountID,
         expectedID.caseInsensitiveCompare(discovery.providerAccountID) != .orderedSame {
        let selectedAccountIsAlreadyLinked = googleAccounts.contains {
          $0.account.providerAccountID?.caseInsensitiveCompare(discovery.providerAccountID) == .orderedSame
        }
        if !selectedAccountIsAlreadyLinked {
          await session.signOut()
        }
        throw StatusStoreError.googleAccountMismatch(
          expected: expectedAccount?.label ?? expectedID,
          actual: discovery.displayLabel
        )
      }

      let existingIndex = googleAccounts.firstIndex {
        $0.account.providerAccountID?.caseInsensitiveCompare(discovery.providerAccountID) == .orderedSame
      }
      let targetIndex: Int?
      let targetAccount: GoogleAccount

      if let expectedAccount,
         let reconnectIndex = googleAccounts.firstIndex(where: { $0.id == expectedAccount.id }) {
        targetIndex = reconnectIndex
        targetAccount = googleAccounts[reconnectIndex].account
      } else if let existingIndex {
        targetIndex = existingIndex
        targetAccount = googleAccounts[existingIndex].account
      } else {
        targetIndex = nil
        targetAccount = GoogleAccount(
          id: UUID(),
          providerAccountID: nil,
          displayLabel: nil,
          calendars: []
        )
      }

      let targetSession = googleSession(for: targetAccount)
      guard let verifiedTokens = try await session.currentTokens() else {
        throw OAuthError.notSignedIn
      }
      try await targetSession.install(verifiedTokens)
      await session.discardCredentials()
      pendingSession = nil

      var verifiedAccount = targetAccount.reconcilingCalendars(discovery.calendars)
      verifiedAccount.providerAccountID = discovery.providerAccountID
      verifiedAccount.displayLabel = discovery.displayLabel
      let verifiedStatus = GoogleAccountStatus(account: verifiedAccount, state: .connected, detail: nil)
      if let targetIndex {
        googleAccounts[targetIndex] = verifiedStatus
      } else {
        googleAccounts.append(verifiedStatus)
      }

      connectionRevisions[.google, default: 0] += 1
      persistGoogleAccounts()
      updateGoogleAggregateStatus()
      undismissProvider(.google)
      isGoogleAuthorizationInProgress = false
      await refresh()
      presentSettingsAfterAuth()
    } catch OAuthError.authorizationCancelled {
      await pendingSession?.discardCredentials()
      isGoogleAuthorizationInProgress = false
      if let expectedAccount {
        updateGoogleAccountStatus(expectedAccount.id, state: .disconnected, detail: "Reconnect required.")
        connectionRevisions[.google, default: 0] += 1
      }
      updateGoogleAggregateStatus()
    } catch {
      await pendingSession?.discardCredentials()
      isGoogleAuthorizationInProgress = false
      googleAuthorizationError = error.localizedDescription.compactLine(limit: 120)
      if let expectedAccount {
        updateGoogleAccountStatus(
          expectedAccount.id,
          state: .disconnected,
          detail: googleAuthorizationError
        )
        connectionRevisions[.google, default: 0] += 1
      }
      updateGoogleAggregateStatus()
    }
  }

  /// Returns the cached account-scoped session or creates it on demand.
  private func googleSession(for account: GoogleAccount) -> OAuthSession {
    if let session = googleSessions[account.id] {
      return session
    }
    let session = OAuthSession(
      provider: .google,
      credentials: googleAccountRepository.credentials,
      credentialAccount: account.credentialAccount
    )
    googleSessions[account.id] = session
    return session
  }

  /// Persists the current Google account descriptors without runtime state.
  private func persistGoogleAccounts() {
    do {
      try googleAccountRepository.save(googleAccounts.map(\.account))
    } catch {
      googleAuthorizationError = error.localizedDescription
    }
  }

  /// Recomputes the provider-level Google status retained for first-run setup.
  private func updateGoogleAggregateStatus() {
    if googleAccounts.isEmpty {
      let detail = AuthProvider.google.isConfigured
        ? googleAuthorizationError
        : "This build is missing its OAuth client ID."
      updateConnectionStatus(.google, state: .disconnected, detail: detail, accountLabel: nil)
      return
    }

    let connectedCount = googleAccounts.filter(\.isConnected).count
    if connectedCount > 0 {
      let label = connectedCount == 1
        ? googleAccounts.first(where: \.isConnected)?.account.label
        : "\(connectedCount) accounts"
      updateConnectionStatus(.google, state: .connected, detail: nil, accountLabel: label)
    } else if isGoogleAuthorizationInProgress {
      updateConnectionStatus(
        .google,
        state: .connecting,
        detail: "Finish sign-in in your browser.",
        accountLabel: nil
      )
    } else {
      updateConnectionStatus(.google, state: .disconnected, detail: "Reconnect required.", accountLabel: nil)
    }
  }

  /// Updates one Google account's runtime status in place.
  private func updateGoogleAccountStatus(_ accountID: UUID, state: ConnectionState, detail: String?) {
    guard let index = googleAccounts.firstIndex(where: { $0.id == accountID }) else { return }
    googleAccounts[index].state = state
    googleAccounts[index].detail = detail
  }

  /// Whether at least one Google account can currently contribute calendar events.
  private var hasConnectedGoogleAccount: Bool {
    googleAccounts.contains(where: \.isConnected)
  }

  /// Returns whether one provider currently has usable credentials.
  private func isConnected(_ provider: AuthProvider) -> Bool {
    connectionStatuses.first { $0.provider == provider }?.isConnected == true
  }

  /// Replaces one provider's connection status in the published list.
  private func updateConnectionStatus(
    _ provider: AuthProvider,
    state: ConnectionState,
    detail: String?,
    accountLabel: String?
  ) {
    guard let index = connectionStatuses.firstIndex(where: { $0.provider == provider }) else {
      return
    }
    connectionStatuses[index].state = state
    connectionStatuses[index].detail = detail
    connectionStatuses[index].accountLabel = accountLabel
  }

  /// Marks a provider as needing sign-in again when its tokens are rejected.
  private func handleFetchFailure(_ error: Error, for provider: AuthProvider) {
    guard let oauthError = error as? OAuthError else {
      return
    }
    switch oauthError {
    case .reauthenticationRequired, .notSignedIn:
      break
    default:
      return
    }
    connectionRevisions[provider, default: 0] += 1
    if provider == .github {
      Task { try? await githubAuth.signOut() }
    }
    updateConnectionStatus(provider, state: .disconnected, detail: "Sign in again.", accountLabel: nil)
  }

  /// Loads a display label for the connected provider account.
  private func fetchAccountLabel(for provider: AuthProvider) async throws -> String {
    switch provider {
    case .google:
      googleAccounts.first?.account.label ?? "Google Calendar"
    case .linear:
      try await linearService.fetchAccountLabel()
    case .github:
      try await githubService.fetchAccountLabel()
    }
  }

  /// Opens Settings after a successful browser auth so the user can confirm the account.
  private func presentSettingsAfterAuth() {
    settingsPresentationRequestID = UUID()
  }

  /// Starts the global hotkey handler and registers the configured shortcuts.
  private func startGlobalHotkeys() {
    globalHotkeyService.start { [weak self] hotkey in
      guard let self else {
        return
      }
      switch hotkey {
      case .newNote:
        self.noteCreationRequestID = UUID()
      case .newLinearIssue:
        guard self.availableIssueSources.contains(.linear) else { return }
        self.requestLinearIssueCreation()
      case .newGitHubIssue:
        guard self.availableIssueSources.contains(.github) else { return }
        self.requestGitHubIssueCreation()
      case .newAppleReminder:
        guard self.availableIssueSources.contains(.reminders) else { return }
        self.requestAppleReminderCreation()
      case .openGoogleCalendar:
        self.openGoogleCalendar()
      }
    }
    registerPersistedGlobalShortcuts()
  }

  /// Registers the persisted global shortcuts at launch.
  private func registerPersistedGlobalShortcuts() {
    let noteStatus = globalHotkeyService.update(shortcut: newNoteShortcut, for: .newNote)
    let linearStatus = globalHotkeyService.update(shortcut: newLinearIssueShortcut, for: .newLinearIssue)
    let calendarStatus = globalHotkeyService.update(shortcut: openGoogleCalendarShortcut, for: .openGoogleCalendar)
    let githubStatus = globalHotkeyService.update(shortcut: newGitHubIssueShortcut, for: .newGitHubIssue)
    let reminderStatus = globalHotkeyService.update(
      shortcut: newAppleReminderShortcut,
      for: .newAppleReminder
    )
    if noteStatus != noErr {
      globalShortcutError = Self.globalShortcutRegistrationError(newNoteShortcut, status: noteStatus)
    } else if linearStatus != noErr {
      globalShortcutError = Self.globalShortcutRegistrationError(newLinearIssueShortcut, status: linearStatus)
    } else if calendarStatus != noErr {
      globalShortcutError = Self.globalShortcutRegistrationError(openGoogleCalendarShortcut, status: calendarStatus)
    } else if githubStatus != noErr {
      globalShortcutError = Self.globalShortcutRegistrationError(newGitHubIssueShortcut, status: githubStatus)
    } else if reminderStatus != noErr {
      globalShortcutError = Self.globalShortcutRegistrationError(
        newAppleReminderShortcut,
        status: reminderStatus
      )
    }
  }

  /// Attempts one global shortcut replacement without discarding the previous registration.
  private func registerGlobalShortcut(_ shortcut: GlobalShortcut, for hotkey: GlobalHotkeyService.Hotkey) -> Bool {
    let status = globalHotkeyService.update(shortcut: shortcut, for: hotkey)
    guard status == noErr else {
      globalShortcutError = Self.globalShortcutRegistrationError(shortcut, status: status)
      return false
    }
    globalShortcutError = nil
    return true
  }

  /// User-facing registration failure that identifies the rejected shortcut.
  private static func globalShortcutRegistrationError(_ shortcut: GlobalShortcut, status: OSStatus) -> String {
    "Could not register \(shortcut.displayString). macOS or another app may already be using it. (\(status))"
  }

  /// Loads a persisted global shortcut, falling back to the default when absent or invalid.
  private static func loadShortcut(forKey key: String, defaultValue: GlobalShortcut) -> GlobalShortcut {
    guard let data = UserDefaults.standard.data(forKey: key),
          let shortcut = try? JSONDecoder().decode(GlobalShortcut.self, from: data) else {
      return defaultValue
    }
    return shortcut
  }

  /// Persists a global shortcut as JSON data.
  private static func persistShortcut(_ shortcut: GlobalShortcut, forKey key: String) {
    guard let data = try? JSONEncoder().encode(shortcut) else {
      return
    }
    UserDefaults.standard.set(data, forKey: key)
  }

  /// Returns the event that should currently replace the menu bar icon.
  private func menuBarEvent(at now: Date) -> CalendarEventItem? {
    let leadTime = TimeInterval(menuBarEventLeadTimeMinutes * 60)

    return CalendarEventItem.menuBarCandidate(
      in: events,
      at: now,
      leadTime: leadTime
    )
  }

  /// Recomputes which event, if any, the full-screen meeting alert should present.
  private func updateMeetingAlert() {
    guard meetingAlertEnabled else {
      meetingAlertEvent = nil
      return
    }

    let now = currentClockDate
    let lead = TimeInterval(meetingAlertLeadMinutes * 60)
    // Evaluate against the uncapped merged source pool so capped menu slices
    // cannot hide meetings still inside the alert lead window.
    let nextAlertEvent = CalendarEventItem.mergedAgenda(googleSourceEvents + appleSourceEvents)
      .filter { event in
        let eventID = event.deduplicationKey ?? event.id
        let snoozedUntil = snoozedMeetingAlertUntilByEventID[eventID]
        return Self.isMeetingAlertEligible(
          event,
          at: now,
          lead: lead,
          requiresMeetingLink: meetingAlertRequiresMeetingLink,
          snoozedUntil: snoozedUntil,
          isDismissed: dismissedMeetingAlertEventIDs.contains(eventID)
        )
      }
      .min { $0.startDate < $1.startDate }
    if meetingAlertEvent != nextAlertEvent {
      meetingAlertEvent = nextAlertEvent
    }
  }

  /// Applies the selected Linear ordering to fetched issue candidates.
  private func applyLinearIssueOrder() {
    issues = sortedLinearIssues(allIssues)
  }

  /// Applies Dayline's deterministic priority/due-date order to Apple Reminders.
  private func applyAppleReminderOrder() {
    appleReminders = sortedAppleReminders(allAppleReminders)
  }

  /// Applies the selected local ordering to fetched note candidates.
  private func applyLocalNoteSortOrder() {
    notes = sortedLocalNotes(allNotes)
  }

  /// Replaces or removes an updated issue, matching the active issue filter.
  private func replaceFetchedIssue(_ updatedIssue: LinearIssueItem) {
    linearEditSequence += 1
    linearEditSequenceByIssue[updatedIssue.id] = linearEditSequence
    allIssues.removeAll { $0.id == updatedIssue.id }

    if updatedIssue.stateType != "completed" && updatedIssue.stateType != "canceled" {
      allIssues.append(updatedIssue)
    }

    applyLinearIssueOrder()
  }

  /// Keeps the local copy of issues edited after a fetch started or still
  /// waiting on Linear, since the fetch may predate the edit.
  private func mergingLocalLinearEdits(
    into fetchedIssues: [LinearIssueItem],
    since mark: Int
  ) -> [LinearIssueItem] {
    linearEditSequenceByIssue = linearEditSequenceByIssue.filter { $0.value > mark }
    // Requests still in flight may be answered after this fetch read old values.
    let currentRevision = connectionRevisions[.linear, default: 0]
    let pendingIDs = pendingLinearRequestCounts.keys.filter { $0.revision == currentRevision }.map(\.issueID)
    let editedIDs = Set(linearEditSequenceByIssue.keys).union(pendingIDs)
    guard !editedIDs.isEmpty else { return fetchedIssues }
    return fetchedIssues.filter { !editedIDs.contains($0.id) }
      + allIssues.filter { editedIDs.contains($0.id) }
  }

  private func replaceGitHubIssue(_ updatedIssue: GitHubIssueItem) {
    guard let index = githubIssues.firstIndex(where: { $0.id == updatedIssue.id }) else { return }
    githubIssues[index] = updatedIssue
    if let optimisticIndex = optimisticGitHubIssues.firstIndex(where: { $0.issue.id == updatedIssue.id }) {
      optimisticGitHubIssues[optimisticIndex].issue = updatedIssue
    }
  }

  /// Replaces one reminder in the current incomplete snapshot and reapplies ordering.
  private func replaceAppleReminder(_ updatedReminder: AppleReminderItem) {
    guard let index = allAppleReminders.firstIndex(where: { $0.id == updatedReminder.id }) else {
      return
    }
    allAppleReminders[index] = updatedReminder
    applyAppleReminderOrder()
  }

  /// Returns Linear issues sorted by the current user preference.
  private func sortedLinearIssues(_ issues: [LinearIssueItem]) -> [LinearIssueItem] {
    issues.sorted { lhs, rhs in
      switch linearIssueOrder {
      case .priority:
        comparePriority(lhs, rhs) ?? compareStatus(lhs, rhs) ?? compareDueDate(lhs, rhs) ?? (lhs.id < rhs.id)
      case .dueDate:
        compareDueDate(lhs, rhs) ?? comparePriority(lhs, rhs) ?? (lhs.id < rhs.id)
      case .status:
        compareStatus(lhs, rhs) ?? comparePriority(lhs, rhs) ?? compareDueDate(lhs, rhs) ?? (lhs.id < rhs.id)
      case .title:
        compareTitle(lhs, rhs) ?? comparePriority(lhs, rhs) ?? (lhs.id < rhs.id)
      }
    }
  }

  /// Sorts reminders by priority, due date, recent activity, and stable snapshot identity.
  private func sortedAppleReminders(_ reminders: [AppleReminderItem]) -> [AppleReminderItem] {
    reminders.sorted { lhs, rhs in
      if lhs.priority.sortRank != rhs.priority.sortRank {
        return lhs.priority.sortRank < rhs.priority.sortRank
      }
      switch (lhs.dueDate, rhs.dueDate) {
      case let (lhsDate?, rhsDate?) where lhsDate.date != rhsDate.date:
        return lhsDate.date < rhsDate.date
      case (_?, nil):
        return true
      case (nil, _?):
        return false
      default:
        break
      }
      if let lhsUpdated = lhs.updatedAt,
         let rhsUpdated = rhs.updatedAt,
         lhsUpdated != rhsUpdated {
        return lhsUpdated > rhsUpdated
      }
      return lhs.id < rhs.id
    }
  }

  /// Returns local notes sorted by the current user preference.
  private func sortedLocalNotes(_ notes: [LocalNoteItem]) -> [LocalNoteItem] {
    notes.sorted { lhs, rhs in
      switch localNoteSortOrder {
      case .updatedAt:
        compareNewest(lhs.updatedAt, rhs.updatedAt) ?? compareNoteTitle(lhs, rhs) ?? (lhs.id < rhs.id)
      case .createdAt:
        compareNewest(lhs.createdAt, rhs.createdAt) ?? compareNoteTitle(lhs, rhs) ?? (lhs.id < rhs.id)
      case .title:
        compareNoteTitle(lhs, rhs) ?? compareNewest(lhs.updatedAt, rhs.updatedAt) ?? (lhs.id < rhs.id)
      }
    }
  }

  /// Loads local notes from disk into the in-memory sorted list.
  private func loadPersistedNotes() {
    do {
      allNotes = try notesService.loadNotes()
      applyLocalNoteSortOrder()
      notesError = nil
    } catch {
      allNotes = []
      applyLocalNoteSortOrder()
      notesError = error.localizedDescription
    }
  }

  /// Restores the isolated screenshot state without touching OAuth or disk persistence.
  private func applyMockData(_ mockData: MockData) {
    if ProcessInfo.processInfo.arguments.contains("--mock-meeting-alert") {
      let now = Date()
      let alertEvent = CalendarEventItem(
        id: "mock-meeting-alert",
        title: "Product stand-up",
        startDate: now,
        endDate: now.addingTimeInterval(30 * 60),
        location: nil,
        calendarURL: URL(string: "https://calendar.google.com"),
        meetingURL: URL(string: "https://meet.google.com/mock-dayline-demo"),
        openURL: URL(string: "https://meet.google.com/mock-dayline-demo"),
        sourceCalendarNames: ["Product Team"]
      )
      events = [alertEvent] + mockData.events
      meetingAlertEvent = alertEvent
    } else {
      events = mockData.events
    }
    googleSourceEvents = events
      + mockData.tomorrowEvents
      + mockData.allDayEvents
      + mockData.tomorrowAllDayEvents
    appleSourceEvents = []
    tomorrowEvents = mockData.tomorrowEvents
    allDayEvents = mockData.allDayEvents
    tomorrowAllDayEvents = mockData.tomorrowAllDayEvents
    appleCalendarConnected = true
    appleCalendars = mockData.appleCalendars
    allIssues = mockData.issueSources.contains(.linear) ? mockData.issues : []
    allAppleReminders = mockData.issueSources.contains(.reminders) ? mockData.appleReminders : []
    allNotes = mockData.notes
    linearAccount = LinearAccount(
      workspaceName: "Dayline",
      userLabel: "Alex Morgan",
      teams: mockData.teams.map {
        LinearTeamSelection(id: $0.id, key: $0.key, name: $0.name, isEnabled: true)
      },
      hasDiscoveredTeams: true
    )
    githubIssues = mockData.issueSources.contains(.github) ? mockData.githubIssues : []
    githubAccount = GitHubAccount(repositories: Array(Set(mockData.githubIssues.map(\.repoFullName))).map {
      GitHubRepository(fullName: $0, isEnabled: true)
    }.sorted { $0.fullName < $1.fullName })
    connectionStatuses = mockData.connectionStatuses
    googleAccounts = mockData.googleAccounts
    appleRemindersConnected = mockData.issueSources.contains(.reminders)
    appleReminderLists = appleRemindersConnected ? mockData.appleReminderLists : []
    calendarWarnings = []
    googleAuthorizationError = nil
    linearError = nil
    linearTeamError = nil
    githubError = nil
    appleRemindersError = nil
    notesError = nil
    applyLinearIssueOrder()
    applyAppleReminderOrder()
    repairAppleReminderCreateDefaults()
    applyLocalNoteSortOrder()
    lastUpdatedAt = Date()
    isRefreshing = false
  }

  /// Compares two dates newest-first and returns `nil` for ties.
  private func compareNewest(_ lhs: Date, _ rhs: Date) -> Bool? {
    guard lhs != rhs else {
      return nil
    }
    return lhs > rhs
  }

  /// Compares two notes by title and returns `nil` for ties.
  private func compareNoteTitle(_ lhs: LocalNoteItem, _ rhs: LocalNoteItem) -> Bool? {
    let comparison = lhs.title.localizedStandardCompare(rhs.title)
    guard comparison != .orderedSame else {
      return nil
    }
    return comparison == .orderedAscending
  }

  /// Compares two issues by Linear priority and returns `nil` for ties.
  private func comparePriority(_ lhs: LinearIssueItem, _ rhs: LinearIssueItem) -> Bool? {
    guard lhs.prioritySortRank != rhs.prioritySortRank else {
      return nil
    }
    return lhs.prioritySortRank < rhs.prioritySortRank
  }

  /// Compares two issues by workflow status and returns `nil` for ties.
  private func compareStatus(_ lhs: LinearIssueItem, _ rhs: LinearIssueItem) -> Bool? {
    guard lhs.stateSortRank != rhs.stateSortRank else {
      return nil
    }
    return lhs.stateSortRank < rhs.stateSortRank
  }

  /// Compares two issues by due date and returns `nil` for ties.
  private func compareDueDate(_ lhs: LinearIssueItem, _ rhs: LinearIssueItem) -> Bool? {
    switch (lhs.dueDate, rhs.dueDate) {
    case let (lhsDate?, rhsDate?) where lhsDate != rhsDate:
      return lhsDate < rhsDate
    case (nil, _?):
      return false
    case (_?, nil):
      return true
    default:
      return nil
    }
  }

  /// Compares two issues by title and returns `nil` for ties.
  private func compareTitle(_ lhs: LinearIssueItem, _ rhs: LinearIssueItem) -> Bool? {
    let comparison = lhs.title.localizedStandardCompare(rhs.title)
    guard comparison != .orderedSame else {
      return nil
    }
    return comparison == .orderedAscending
  }

  /// Normalizes a user-selected hotkey to a single lowercase character.
  private static func normalizedHotkey(_ hotkey: String?, defaultValue: String) -> String {
    hotkey?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
      .first
      .map(String.init) ?? defaultValue
  }

  /// Matches raw key input without converting empty input into an action default.
  static func hotkeyMatches(_ input: String, configured: String) -> Bool {
    guard let character = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().first else {
      return false
    }
    return String(character) == configured
  }

  /// Repairs persisted hover shortcuts in precedence order so every action remains reachable.
  static func repairedHoverHotkeys(
    copy: String?,
    status: String?,
    priority: String?,
    dueDate: String?,
    label: String? = nil,
    assignee: String? = nil
  ) -> [String] {
    let preferred = [
      normalizedHotkey(copy, defaultValue: "c"),
      normalizedHotkey(status, defaultValue: "s"),
      normalizedHotkey(priority, defaultValue: "p"),
      normalizedHotkey(dueDate, defaultValue: "d"),
      normalizedHotkey(label, defaultValue: "l"),
      normalizedHotkey(assignee, defaultValue: "a")
    ]
    let fallbacks = [
      ["c", "l", "k", "y"],
      ["s", "w", "u", "d"],
      ["p", "r", "i", "o"],
      ["d", "e", "t", "x"],
      ["l", "f", "g", "b"],
      ["a", "q", "v", "z"]
    ]
    var used = Set<String>()
    return preferred.enumerated().map { index, candidate in
      let repaired = used.contains(candidate)
        ? fallbacks[index].first(where: { !used.contains($0) }) ?? candidate
        : candidate
      used.insert(repaired)
      return repaired
    }
  }

  /// Returns a persisted integer or the supplied default when the key is unset.
  private static func storedInteger(forKey key: String, defaultValue: Int) -> Int {
    guard UserDefaults.standard.object(forKey: key) != nil else {
      return defaultValue
    }
    return UserDefaults.standard.integer(forKey: key)
  }

  /// Keeps the pre-meeting title window in a practical Settings range.
  private static func clampedMenuBarLeadTime(_ minutes: Int) -> Int {
    min(max(minutes, 0), 240)
  }

  /// Keeps meeting-alert snoozes useful without allowing accidental zero or day-long values.
  static func clampedMeetingAlertSnoozeMinutes(_ minutes: Int) -> Int {
    min(max(minutes, 1), 120)
  }

  /// Applies the persisted alert filter and the session-specific timing state.
  static func isMeetingAlertEligible(
    _ event: CalendarEventItem,
    at now: Date,
    lead: TimeInterval,
    requiresMeetingLink: Bool,
    snoozedUntil: Date?,
    isDismissed: Bool
  ) -> Bool {
    guard !event.isAllDay,
          !isDismissed,
          !requiresMeetingLink || event.hasMeetingLink else {
      return false
    }
    if let snoozedUntil, now < snoozedUntil {
      return false
    }
    return now >= event.startDate.addingTimeInterval(-lead)
      && now < meetingAlertEligibilityEnd(for: event, snoozedUntil: snoozedUntil)
  }

  /// Keeps an explicitly snoozed meeting eligible to re-alert after the original start window.
  static func meetingAlertEligibilityEnd(
    for event: CalendarEventItem,
    snoozedUntil: Date?
  ) -> Date {
    min(
      event.endDate,
      max(event.startDate, snoozedUntil ?? event.startDate)
        .addingTimeInterval(Self.meetingAlertPostStartGrace)
    )
  }

  /// Computes exact DST-safe today, tomorrow, and day-after-tomorrow boundaries.
  static func agendaDayBoundaries(
    for now: Date,
    calendar: Calendar
  ) -> (todayStart: Date, tomorrowStart: Date, dayAfterTomorrow: Date) {
    let todayInterval = calendar.dateInterval(of: .day, for: now)
    let todayStart = todayInterval?.start ?? calendar.startOfDay(for: now)
    let tomorrowStart = todayInterval?.end
      ?? calendar.date(byAdding: .day, value: 1, to: todayStart)
      ?? todayStart.addingTimeInterval(24 * 60 * 60)
    let tomorrowInterval = calendar.dateInterval(of: .day, for: tomorrowStart)
    let dayAfterTomorrow = tomorrowInterval?.end
      ?? calendar.date(byAdding: .day, value: 1, to: tomorrowStart)
      ?? tomorrowStart.addingTimeInterval(24 * 60 * 60)
    return (todayStart, tomorrowStart, dayAfterTomorrow)
  }

  /// Loads all enabled calendars, preserving successful results when individual sources fail.
  private func loadCalendarAgenda(now: Date = Date()) async -> CalendarAgendaLoadResult {
    let calendar = currentCalendar()
    let (todayStart, tomorrowStart, dayAfterTomorrow) = Self.agendaDayBoundaries(for: now, calendar: calendar)
    let contexts = googleAccounts
      .filter(\.isConnected)
      .flatMap { status in
        let service = CalendarService(authSession: googleSession(for: status.account))
        let enabled = status.account.calendars.filter(\.isEnabled)
        var contexts = enabled.map { source in
          GoogleCalendarFetchContext(
            accountID: status.id,
            accountLabel: status.account.label,
            calendar: source,
            service: service,
            declinesOnly: false
          )
        }
        // The user's RSVPs live on the primary calendar; read it for declines
        // even when its events are hidden, so shared copies still disappear.
        if !enabled.isEmpty, let primary = status.account.calendars.first(where: { $0.isPrimary && !$0.isEnabled }) {
          contexts.append(GoogleCalendarFetchContext(
            accountID: status.id,
            accountLabel: status.account.label,
            calendar: primary,
            service: service,
            declinesOnly: true
          ))
        }
        return contexts
      }

    var sourceBatches: [CalendarAgendaSourceBatch] = []
    let accountWarnings = googleAccounts.compactMap { status -> String? in
      guard status.isConnected, let detail = status.detail, !detail.isEmpty else { return nil }
      return "\(status.account.label): \(detail)"
    }
    var reauthenticationAccountIDs: Set<UUID> = []
    let appleFetchTask: Task<[CalendarEventItem], Never>? = {
      guard appleCalendarConnected, mockData == nil else { return nil }
      let enabledCalendarIDs = Set(appleCalendars.filter(\.isEnabled).map(\.id))
      return Task.detached(priority: .userInitiated) { [appleCalendarService] in
        guard !Task.isCancelled else { return [] }
        let events = appleCalendarService.events(in: enabledCalendarIDs, from: now, to: dayAfterTomorrow)
        return Task.isCancelled ? [] : events
      }
    }()

    await withTaskGroup(of: GoogleCalendarFetchOutcome.self) { group in
      for context in contexts {
        group.addTask {
          do {
            let batch = try await context.service.fetchEvents(
              accountID: context.accountID,
              calendar: context.calendar,
              from: todayStart,
              to: dayAfterTomorrow,
              cutoff: now
            )
            return GoogleCalendarFetchOutcome(context: context, batch: batch, error: nil, needsReauthentication: false)
          } catch {
            return GoogleCalendarFetchOutcome(
              context: context,
              batch: CalendarEventBatch(),
              error: error.localizedDescription,
              needsReauthentication: requiresGoogleReauthentication(error)
            )
          }
        }
      }

      for await outcome in group {
        if outcome.context.declinesOnly {
          // A failed RSVP lookup is not a visible calendar problem.
          if outcome.error == nil {
            sourceBatches.append(CalendarAgendaSourceBatch(
              provider: .google,
              events: [],
              warning: nil,
              declinedKeys: outcome.batch.declinedKeys,
              accountID: outcome.context.accountID,
              declinesOnly: true,
              isPrimaryLookup: true
            ))
          }
          continue
        }
        sourceBatches.append(CalendarAgendaSourceBatch(
          provider: .google,
          events: outcome.batch.events,
          warning: outcome.error.map {
            "\(outcome.context.calendar.name) (\(outcome.context.accountLabel)): \($0)"
          },
          declinedKeys: outcome.batch.declinedKeys,
          accountID: outcome.context.accountID,
          isPrimaryLookup: outcome.error == nil && outcome.context.calendar.isPrimary
        ))
        if outcome.needsReauthentication {
          reauthenticationAccountIDs.insert(outcome.context.accountID)
        }
      }
    }

    if Task.isCancelled {
      appleFetchTask?.cancel()
    } else if let appleFetchTask {
      let events = await appleFetchTask.value
      if !Task.isCancelled {
        sourceBatches.append(CalendarAgendaSourceBatch(provider: .apple, events: events, warning: nil))
      }
    }

    return Self.assembleCalendarAgenda(
      sourceBatches: sourceBatches,
      additionalWarnings: accountWarnings,
      reauthenticationAccountIDs: reauthenticationAccountIDs,
      todayStart: todayStart,
      tomorrowStart: tomorrowStart,
      dayAfterTomorrow: dayAfterTomorrow
    )
  }

  /// Merges successful source batches without allowing sibling warnings to hide them.
  static func assembleCalendarAgenda(
    sourceBatches: [CalendarAgendaSourceBatch],
    additionalWarnings: [String] = [],
    reauthenticationAccountIDs: Set<UUID> = [],
    todayStart: Date,
    tomorrowStart: Date,
    dayAfterTomorrow: Date
  ) -> CalendarAgendaLoadResult {
    // A decline on an account's own calendar also hides that account's copies on
    // shared or team calendars, which carry another owner's RSVP. Other accounts
    // keep their copy, since they may have accepted the same meeting.
    var declinedKeysByAccount: [UUID: Set<String>] = [:]
    for batch in sourceBatches {
      if let accountID = batch.accountID, !batch.declinedKeys.isEmpty {
        declinedKeysByAccount[accountID, default: []].formUnion(batch.declinedKeys)
      }
    }
    let sourceBatches = sourceBatches.map { batch in
      guard let accountID = batch.accountID, let declinedKeys = declinedKeysByAccount[accountID] else {
        return batch
      }
      var batch = batch
      batch.events.removeAll { $0.deduplicationKey.map(declinedKeys.contains) == true }
      return batch
    }
    let sections = CalendarEventItem.agendaSections(
      from: sourceBatches.flatMap(\.events),
      todayStart: todayStart,
      tomorrowStart: tomorrowStart,
      dayAfterTomorrow: dayAfterTomorrow,
      todayLimit: Self.todayEventLimit,
      tomorrowLimit: Self.tomorrowEventLimit,
      todayAllDayLimit: Self.todayAllDayEventLimit,
      tomorrowAllDayLimit: Self.tomorrowAllDayEventLimit
    )
    let warnings = additionalWarnings + sourceBatches.compactMap(\.warning)
    let googleBatches = sourceBatches.filter { $0.provider == .google && !$0.declinesOnly }
    let appleBatches = sourceBatches.filter { $0.provider == .apple }
    return CalendarAgendaLoadResult(
      googleSourceEvents: googleBatches.flatMap(\.events),
      appleSourceEvents: appleBatches.flatMap(\.events),
      today: sections.today,
      tomorrow: sections.tomorrow,
      allDayToday: sections.allDayToday,
      allDayTomorrow: sections.allDayTomorrow,
      warnings: Array(Set(warnings)).sorted(),
      reauthenticationAccountIDs: reauthenticationAccountIDs,
      shouldReplaceGoogleEvents: googleBatches.isEmpty || googleBatches.contains { $0.warning == nil },
      declinedKeysByAccount: declinedKeysByAccount,
      declineLookupAccountIDs: Set(sourceBatches.filter(\.isPrimaryLookup).compactMap(\.accountID)),
      shouldReplaceAppleEvents: appleBatches.contains { $0.warning == nil }
    )
  }

  /// Rebuilds the visible agenda after a local source changes or an event ends.
  private func rebuildAgendaFromCachedSources(now: Date = Date(), pruneEnded: Bool = false) {
    let calendar = currentCalendar()
    let (todayStart, tomorrowStart, dayAfterTomorrow) = Self.agendaDayBoundaries(for: now, calendar: calendar)
    var resolvedEvents = (googleSourceEvents + appleSourceEvents).map { $0.resolved(in: displayTimeZone) }
    if pruneEnded {
      resolvedEvents.removeAll { !$0.isAllDay && $0.endDate <= now }
    }
    let sections = CalendarEventItem.agendaSections(
      from: resolvedEvents,
      todayStart: todayStart,
      tomorrowStart: tomorrowStart,
      dayAfterTomorrow: dayAfterTomorrow,
      todayLimit: Self.todayEventLimit,
      tomorrowLimit: Self.tomorrowEventLimit,
      todayAllDayLimit: Self.todayAllDayEventLimit,
      tomorrowAllDayLimit: Self.tomorrowAllDayEventLimit
    )
    if events != sections.today { events = sections.today }
    if tomorrowEvents != sections.tomorrow { tomorrowEvents = sections.tomorrow }
    if allDayEvents != sections.allDayToday { allDayEvents = sections.allDayToday }
    if tomorrowAllDayEvents != sections.allDayTomorrow { tomorrowAllDayEvents = sections.allDayTomorrow }
    // The alert reads the uncapped source pool, which can change while Today's rows don't.
    updateMeetingAlert()
  }

  /// Drops events whose occurrence an account declined, using each event's own account.
  static func removingDeclined(
    _ events: [CalendarEventItem],
    declinedKeysByAccount: [UUID: Set<String>]
  ) -> [CalendarEventItem] {
    guard !declinedKeysByAccount.isEmpty else { return events }
    return events.filter { event in
      guard let key = event.deduplicationKey else { return true }
      return !event.sourceIDs.contains { sourceID in
        let accountPart = sourceID.prefix { $0 != "|" }
        guard let accountID = UUID(uuidString: String(accountPart)) else { return false }
        return declinedKeysByAccount[accountID]?.contains(key) == true
      }
    }
  }

  /// Loads Linear issues and packages thrown errors as `Result`.
  private func loadLinearIssues() async -> Result<[LinearIssueItem], Error> {
    do {
      return .success(try await fetchLinearIssues())
    } catch {
      return .failure(error)
    }
  }

  /// Loads open GitHub issues matching the configured filter.
  private func loadGitHubIssues() async -> Result<[GitHubIssueItem], Error> {
    do {
      return .success(try await fetchGitHubIssues())
    } catch {
      return .failure(error)
    }
  }

  /// Loads incomplete Apple Reminders from the currently enabled lists.
  private func loadAppleReminders() async -> Result<[AppleReminderItem], Error> {
    do {
      let listIDs = Set(appleReminderLists.filter(\.isEnabled).map(\.id))
      return .success(try await appleRemindersService.fetchIncompleteReminders(in: listIDs))
    } catch {
      return .failure(error)
    }
  }

  /// Fetches Linear issues matching the configured assignee filter.
  private func fetchLinearIssues() async throws -> [LinearIssueItem] {
    switch linearIssueFilter {
    case .assignedToMe:
      return try await linearService.fetchAssignedIssues(enabledTeamIDs: linearIssueTeamFilter)
    case .allOpen:
      return try await linearService.fetchOpenIssues(enabledTeamIDs: linearIssueTeamFilter)
    }
  }

  /// Fetches GitHub issues matching the configured assignee filter.
  private func fetchGitHubIssues() async throws -> [GitHubIssueItem] {
    switch githubIssueFilter {
    case .assignedToMe:
      return try await githubService.fetchAssignedIssues(enabledRepositories: enabledGitHubRepositories)
    case .allOpen:
      return try await githubService.fetchOpenIssues(enabledRepositories: enabledGitHubRepositories)
    }
  }

}

/// Immutable context for one enabled calendar fetch.
private struct GoogleCalendarFetchContext: Sendable {
  let accountID: UUID
  let accountLabel: String
  let calendar: GoogleCalendarSource
  let service: CalendarService
  /// Hidden primary calendar read only for the user's declines.
  let declinesOnly: Bool
}

/// Success or failure from one enabled calendar without aborting sibling fetches.
private struct GoogleCalendarFetchOutcome: Sendable {
  let context: GoogleCalendarFetchContext
  let batch: CalendarEventBatch
  let error: String?
  let needsReauthentication: Bool
}

/// One Linear issue's edit queue within a single connection.
private struct LinearEditQueueKey: Hashable {
  let revision: Int
  let issueID: LinearIssueItem.ID
}

/// Calendar provider owning one independent source result.
enum CalendarAgendaProvider: Equatable, Sendable {
  case google
  case apple
}

/// Successful events and an optional warning produced by one independent source.
struct CalendarAgendaSourceBatch: Sendable {
  let provider: CalendarAgendaProvider
  var events: [CalendarEventItem]
  let warning: String?
  /// Occurrences the user declined in this source; hidden from every source of the same account.
  var declinedKeys: Set<String> = []
  /// Account the source belongs to; declines never hide another account's copy.
  var accountID: UUID?
  /// Contributes declines only, so it says nothing about whether events loaded.
  var declinesOnly = false
  /// The account's primary calendar loaded, so its declines are complete.
  var isPrimaryLookup = false
}

/// Fully merged agenda and recoverable source failures from one refresh.
struct CalendarAgendaLoadResult: Sendable {
  let googleSourceEvents: [CalendarEventItem]
  let appleSourceEvents: [CalendarEventItem]
  let today: [CalendarEventItem]
  let tomorrow: [CalendarEventItem]
  let allDayToday: [CalendarEventItem]
  let allDayTomorrow: [CalendarEventItem]
  let warnings: [String]
  let reauthenticationAccountIDs: Set<UUID>
  let shouldReplaceGoogleEvents: Bool
  /// Declines confirmed by this load, per Google account.
  let declinedKeysByAccount: [UUID: Set<String>]
  /// Accounts whose primary calendar loaded, so their decline sets are authoritative.
  let declineLookupAccountIDs: Set<UUID>
  let shouldReplaceAppleEvents: Bool
}

/// Recognizes OAuth failures that invalidate only the affected Google account.
private func requiresGoogleReauthentication(_ error: Error) -> Bool {
  guard let oauthError = error as? OAuthError else { return false }
  switch oauthError {
  case .reauthenticationRequired, .notSignedIn, .refreshFailed:
    return true
  default:
    return false
  }
}

/// Errors produced by local store operations.
private enum StatusStoreError: LocalizedError {
  /// The requested local note no longer exists in memory.
  case missingLocalNote

  /// A reconnect flow authenticated a different Google identity.
  case googleAccountMismatch(expected: String, actual: String)

  /// Human-readable local store error text.
  var errorDescription: String? {
    switch self {
    case .missingLocalNote:
      "This note was deleted before it could be saved."
    case .googleAccountMismatch(let expected, let actual):
      "Expected \(expected), but Google signed in as \(actual)."
    }
  }
}
