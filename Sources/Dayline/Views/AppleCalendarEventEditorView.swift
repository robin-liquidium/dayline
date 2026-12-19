import AppKit
import Foundation

/// Pure AppKit window controller for creating an Apple Calendar event through EventKit.
@MainActor
final class AppleCalendarEventEditorWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
  private let store: StatusStore
  private let onClose: () -> Void

  private var draft = AppleCalendarEventCreateDraft()
  private var isCreating = false
  private var storeObserverToken: UUID?

  private let titleField = NSTextField()
  private let calendarPopup = NSPopUpButton()
  private let noWritableLabel = AppKitUI.label(
    "Enable a writable Apple calendar in Settings → Accounts to create events.",
    font: .systemFont(ofSize: 11),
    color: .secondaryLabelColor,
    lineLimit: 0
  )
  private let allDaySwitch: ClosureSwitch
  private let startDateControl: CalendarDatePickerFieldControl
  private let startTimePicker = NSDatePicker()
  private let endDateControl: CalendarDatePickerFieldControl
  private let endTimePicker = NSDatePicker()
  private let allDayHintLabel = AppKitUI.label("The end date is inclusive.", font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
  private let errorLabel = AppKitUI.label("", font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2)
  private let cancelButton: ClosureButton
  private let createButton: ClosureButton

  init(store: StatusStore, onClose: @escaping () -> Void) {
    self.store = store
    self.onClose = onClose
    self.allDaySwitch = ClosureSwitch(isOn: false, onToggle: { _ in })
    self.startDateControl = CalendarDatePickerFieldControl(
      date: Date(),
      fieldIdentifier: "calendarEventEditor.start.date",
      calendarIdentifier: "calendarEventEditor.start.calendar",
      onDateChange: { _ in }
    )
    self.endDateControl = CalendarDatePickerFieldControl(
      date: Date(),
      fieldIdentifier: "calendarEventEditor.end.date",
      calendarIdentifier: "calendarEventEditor.end.calendar",
      onDateChange: { _ in }
    )
    self.cancelButton = ClosureButton(title: "Cancel", onPress: {})
    self.createButton = ClosureButton(title: "Create", onPress: {})

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 560, height: 420),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.title = "New Apple Calendar Event"
    window.identifier = NSUserInterfaceItemIdentifier("appleCalendarEventCreator")
    window.minSize = NSSize(width: 500, height: 380)
    window.isReleasedWhenClosed = false
    super.init(window: window)
    window.delegate = self

    allDaySwitch.onToggle = { [weak self] isAllDay in
      self?.handleAllDayChanged(isAllDay)
    }
    startDateControl.onDateChange = { [weak self] newDate in
      self?.handleStartDateChanged(newDate)
    }
    endDateControl.onDateChange = { [weak self] newDate in
      self?.handleEndDateChanged(newDate)
    }
    cancelButton.onPress = { [weak self] in self?.close() }
    createButton.onPress = { [weak self] in
      guard let self, self.canCreate else { return }
      self.isCreating = true
      self.updateCreateButton()
      Task { await self.createEvent() }
    }

    buildUI()
    resetDraft()

    storeObserverToken = store.addObserver { [weak self] in
      self?.syncCalendarPopup()
      self?.updateCreateButton()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  deinit {
    if let token = storeObserverToken {
      let s = store
      Task { @MainActor in s.removeObserver(token) }
    }
  }

  func resetDraft() {
    let calendar = Calendar.autoupdatingCurrent
    let now = Date()
    let minute = calendar.component(.minute, from: now)
    let minutesToNextHalfHour = minute < 30 ? 30 - minute : 60 - minute
    let start = calendar.date(byAdding: .minute, value: minutesToNextHalfHour, to: now) ?? now
    let roundedStart = calendar.date(bySetting: .second, value: 0, of: start) ?? start
    draft = AppleCalendarEventCreateDraft(
      title: "",
      calendarID: store.defaultAppleCalendarEventCalendarID,
      startDate: roundedStart,
      endDate: roundedStart.addingTimeInterval(30 * 60),
      isAllDay: false
    )
    titleField.stringValue = ""
    allDaySwitch.state = .off
    errorLabel.isHidden = true
    syncCalendarPopup()
    syncDateControls()
    updateCreateButton()
  }

  private func buildUI() {
    guard let contentView = window?.contentView else { return }

    titleField.placeholderString = "Event title"
    titleField.delegate = self
    titleField.setAccessibilityIdentifier("calendarEventEditor.title")
    titleField.translatesAutoresizingMaskIntoConstraints = false
    titleField.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true

    calendarPopup.target = self
    calendarPopup.action = #selector(calendarSelected)
    calendarPopup.setAccessibilityIdentifier("calendarEventEditor.calendar")
    calendarPopup.translatesAutoresizingMaskIntoConstraints = false

    noWritableLabel.setAccessibilityIdentifier("calendarEventEditor.noWritableCalendar")

    allDaySwitch.setAccessibilityLabel("All-day event")
    allDaySwitch.setAccessibilityIdentifier("calendarEventEditor.allDay")

    startTimePicker.datePickerStyle = .textFieldAndStepper
    startTimePicker.datePickerElements = .hourMinute
    startTimePicker.target = self
    startTimePicker.action = #selector(startTimeChanged)
    startTimePicker.setAccessibilityLabel("Starts time")
    startTimePicker.setAccessibilityIdentifier("calendarEventEditor.start.time")
    startTimePicker.translatesAutoresizingMaskIntoConstraints = false

    endTimePicker.datePickerStyle = .textFieldAndStepper
    endTimePicker.datePickerElements = .hourMinute
    endTimePicker.target = self
    endTimePicker.action = #selector(endTimeChanged)
    endTimePicker.setAccessibilityLabel("Ends time")
    endTimePicker.setAccessibilityIdentifier("calendarEventEditor.end.time")
    endTimePicker.translatesAutoresizingMaskIntoConstraints = false

    let startRow = NSStackView(views: [startDateControl, startTimePicker])
    startRow.orientation = .horizontal
    startRow.spacing = 8
    startRow.alignment = .centerY

    let endRow = NSStackView(views: [endDateControl, endTimePicker])
    endRow.orientation = .horizontal
    endRow.spacing = 8
    endRow.alignment = .centerY

    let section = GroupedFormSectionView(title: "Event", systemImage: "calendar.badge.plus")
    section.addLabeledRow("Title", control: titleField)
    section.addLabeledRow("Calendar", control: calendarPopup)
    section.addRow(noWritableLabel)
    section.addLabeledRow("All-day event", control: allDaySwitch)
    section.addLabeledRow("Starts", control: startRow)
    section.addLabeledRow("Ends", control: endRow)
    section.addRow(allDayHintLabel)

    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.translatesAutoresizingMaskIntoConstraints = false

    let doc = FlippedView()
    doc.translatesAutoresizingMaskIntoConstraints = false
    doc.addSubview(section)
    NSLayoutConstraint.activate([
      section.topAnchor.constraint(equalTo: doc.topAnchor, constant: 16),
      section.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 20),
      section.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -20),
      section.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -16),
    ])
    scroll.documentView = doc

    errorLabel.setAccessibilityIdentifier("calendarEventEditor.error")
    errorLabel.isHidden = true

    let sep = AppKitUI.separator()

    cancelButton.keyEquivalent = "\u{1b}"
    cancelButton.setAccessibilityIdentifier("calendarEventEditor.cancel")

    createButton.keyEquivalent = "\r"
    createButton.setAccessibilityIdentifier("calendarEventEditor.create")

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let footer = NSStackView(views: [spacer, cancelButton, createButton])
    footer.orientation = .horizontal
    footer.spacing = 8
    footer.translatesAutoresizingMaskIntoConstraints = false

    contentView.addSubview(scroll)
    contentView.addSubview(errorLabel)
    contentView.addSubview(sep)
    contentView.addSubview(footer)

    NSLayoutConstraint.activate([
      scroll.topAnchor.constraint(equalTo: contentView.topAnchor),
      scroll.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
      scroll.bottomAnchor.constraint(equalTo: errorLabel.topAnchor, constant: -4),
      doc.widthAnchor.constraint(equalTo: scroll.widthAnchor),

      errorLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
      errorLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
      errorLabel.bottomAnchor.constraint(equalTo: sep.topAnchor, constant: -6),

      sep.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      sep.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
      sep.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -12),

      footer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
      footer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
      footer.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -14),
    ])
  }

  private func syncCalendarPopup() {
    let calendars = store.writableAppleCalendars
    if !calendars.contains(where: { $0.id == draft.calendarID }) {
      draft.calendarID = store.defaultAppleCalendarEventCalendarID
    }
    calendarPopup.removeAllItems()
    if !calendars.contains(where: { $0.id == draft.calendarID }) {
      let item = NSMenuItem(title: "No writable enabled calendar selected", action: nil, keyEquivalent: "")
      item.representedObject = ""
      calendarPopup.menu?.addItem(item)
    }
    for cal in calendars {
      let item = NSMenuItem(title: "\(cal.title) · \(cal.sourceName)", action: nil, keyEquivalent: "")
      item.representedObject = cal.id
      calendarPopup.menu?.addItem(item)
    }
    if let idx = calendarPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == draft.calendarID }) {
      calendarPopup.selectItem(at: idx)
    }
    noWritableLabel.superview?.isHidden = !calendars.isEmpty
  }

  private func syncDateControls() {
    startDateControl.date = draft.startDate
    endDateControl.date = draft.endDate
    startTimePicker.dateValue = draft.startDate
    endTimePicker.dateValue = draft.endDate
    startTimePicker.isHidden = draft.isAllDay
    endTimePicker.isHidden = draft.isAllDay
    allDayHintLabel.superview?.isHidden = !draft.isAllDay
  }

  private func handleAllDayChanged(_ isAllDay: Bool) {
    draft.isAllDay = isAllDay
    let cal = Calendar.autoupdatingCurrent
    if isAllDay {
      draft.startDate = cal.startOfDay(for: draft.startDate)
      draft.endDate = max(cal.startOfDay(for: draft.endDate), draft.startDate)
    } else if draft.endDate <= draft.startDate {
      draft.endDate = draft.startDate.addingTimeInterval(30 * 60)
    }
    syncDateControls()
    updateCreateButton()
  }

  private func handleStartDateChanged(_ pickedDay: Date) {
    let oldStart = draft.startDate
    draft.startDate = combine(day: pickedDay, timeFrom: draft.startDate)
    repairEndDate(previousStart: oldStart, newStart: draft.startDate)
    syncDateControls()
    updateCreateButton()
  }

  private func handleEndDateChanged(_ pickedDay: Date) {
    draft.endDate = combine(day: pickedDay, timeFrom: draft.endDate)
    syncDateControls()
    updateCreateButton()
  }

  @objc private func startTimeChanged() {
    let oldStart = draft.startDate
    draft.startDate = combine(day: draft.startDate, timeFrom: startTimePicker.dateValue)
    repairEndDate(previousStart: oldStart, newStart: draft.startDate)
    syncDateControls()
    updateCreateButton()
  }

  @objc private func endTimeChanged() {
    draft.endDate = combine(day: draft.endDate, timeFrom: endTimePicker.dateValue)
    syncDateControls()
    updateCreateButton()
  }

  @objc private func calendarSelected() {
    draft.calendarID = calendarPopup.selectedItem?.representedObject as? String ?? ""
    updateCreateButton()
  }

  func controlTextDidChange(_ obj: Notification) {
    draft.title = titleField.stringValue
    updateCreateButton()
  }

  private func combine(day: Date, timeFrom: Date) -> Date {
    let cal = Calendar.autoupdatingCurrent
    let d = cal.dateComponents([.year, .month, .day], from: day)
    let t = cal.dateComponents([.hour, .minute], from: timeFrom)
    return cal.date(from: DateComponents(year: d.year, month: d.month, day: d.day, hour: t.hour, minute: t.minute)) ?? day
  }

  private func repairEndDate(previousStart: Date, newStart: Date) {
    if draft.isAllDay {
      let cal = Calendar.autoupdatingCurrent
      let startDay = cal.startOfDay(for: newStart)
      if cal.startOfDay(for: draft.endDate) < startDay {
        draft.endDate = startDay
      }
      return
    }
    let duration = draft.endDate.timeIntervalSince(previousStart)
    if duration > 0 {
      draft.endDate = newStart.addingTimeInterval(duration)
    } else if draft.endDate <= newStart {
      draft.endDate = newStart.addingTimeInterval(30 * 60)
    }
  }

  private var validDateRange: Bool {
    if draft.isAllDay {
      let cal = Calendar.autoupdatingCurrent
      return cal.startOfDay(for: draft.endDate) >= cal.startOfDay(for: draft.startDate)
    }
    return draft.endDate > draft.startDate
  }

  private var canCreate: Bool {
    !isCreating
      && !draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && store.writableAppleCalendars.contains { $0.id == draft.calendarID }
      && validDateRange
  }

  private func updateCreateButton() {
    createButton.title = isCreating ? "Creating..." : "Create"
    createButton.isEnabled = canCreate
  }

  private func createEvent() async {
    defer {
      isCreating = false
      updateCreateButton()
    }
    errorLabel.isHidden = true
    do {
      try await store.createAppleCalendarEvent(draft: draft)
      close()
    } catch {
      errorLabel.stringValue = error.localizedDescription.compactLine(limit: 160)
      errorLabel.isHidden = false
    }
  }

  func windowWillClose(_ notification: Notification) {
    if let token = storeObserverToken {
      store.removeObserver(token)
      storeObserverToken = nil
    }
    onClose()
  }
}
