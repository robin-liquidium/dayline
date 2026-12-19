import AppKit
import Foundation

/// Pure AppKit window controller for creating an Apple Reminder through EventKit.
@MainActor
final class AppleReminderEditorWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate, NSTextViewDelegate {
  private let store: StatusStore
  private let onClose: () -> Void

  private var draft = AppleReminderCreateDraft()
  private var isCreating = false
  private var storeObserverToken: UUID?

  private let titleField = NSTextField()
  private let listPopup = NSPopUpButton()
  private let noWritableLabel = AppKitUI.label(
    "Enable a writable list in Settings → Accounts to create reminders.",
    font: .systemFont(ofSize: 11),
    color: .secondaryLabelColor,
    lineLimit: 0
  )
  private let priorityPopup: ColoredPopUpButton
  private let dueDateHost = NSView()
  private let notesView = NSTextView()
  private let errorLabel = AppKitUI.label("", font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2)
  private let createMoreToggle: ClosureToggle
  private let cancelButton: ClosureButton
  private let createButton: ClosureButton

  init(store: StatusStore, onClose: @escaping () -> Void) {
    self.store = store
    self.onClose = onClose
    self.priorityPopup = ColoredPopUpButton(items: AppleReminderPriority.allCases.map { priority in
      let style = AppKitUI.reminderPriorityStyle(for: priority)
      return ColoredMenuPickerItem(tag: String(priority.rawValue), title: priority.label, symbolName: style.symbol, color: style.color)
    })
    self.createMoreToggle = ClosureToggle(title: "Create more", style: .switch, isOn: store.issueCreateMoreEnabled, onToggle: { _ in })
    self.cancelButton = ClosureButton(title: "Cancel", onPress: {})
    self.createButton = ClosureButton(title: "Create", onPress: {})

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 580, height: 540),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.title = "New Apple Reminder"
    window.identifier = NSUserInterfaceItemIdentifier("appleReminderCreator")
    window.minSize = NSSize(width: 520, height: 470)
    window.isReleasedWhenClosed = false
    super.init(window: window)
    window.delegate = self

    priorityPopup.onSelectionChange = { [weak self] raw in
      self?.draft.priority = AppleReminderPriority(eventKitValue: Int(raw) ?? 0)
    }
    createMoreToggle.onToggle = { [weak self] on in
      self?.store.setIssueCreateMoreEnabled(on)
    }
    cancelButton.onPress = { [weak self] in self?.close() }
    createButton.onPress = { [weak self] in
      guard let self, self.canCreate else { return }
      self.isCreating = true
      self.updateCreateButton()
      Task { await self.createReminder() }
    }

    buildUI()
    resetDraft()

    storeObserverToken = store.addObserver { [weak self] in
      self?.syncListPopup()
      self?.createMoreToggle.state = (self?.store.issueCreateMoreEnabled == true) ? .on : .off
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
    draft = AppleReminderCreateDraft(
      title: "",
      notes: "",
      listID: validDefaultListID,
      priority: store.appleReminderCreateDefaultPriority,
      dueDate: nil,
      dueDateIncludesTime: false
    )
    titleField.stringValue = ""
    notesView.string = ""
    errorLabel.isHidden = true
    syncListPopup()
    priorityPopup.configure(
      items: AppleReminderPriority.allCases.map { priority in
        let style = AppKitUI.reminderPriorityStyle(for: priority)
        return ColoredMenuPickerItem(tag: String(priority.rawValue), title: priority.label, symbolName: style.symbol, color: style.color)
      },
      selectedTag: String(draft.priority.rawValue)
    )
    rebuildDueDateControls(openCalendarImmediately: false)
    updateCreateButton()
  }

  private var validDefaultListID: String {
    if store.writableAppleReminderLists.contains(where: { $0.id == store.appleReminderCreateDefaultListID }) {
      return store.appleReminderCreateDefaultListID
    }
    return store.writableAppleReminderLists.first?.id ?? ""
  }

  private func buildUI() {
    guard let contentView = window?.contentView else { return }

    titleField.placeholderString = "Reminder title"
    titleField.delegate = self
    titleField.setAccessibilityIdentifier("reminderEditor.title")
    titleField.translatesAutoresizingMaskIntoConstraints = false
    titleField.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true

    listPopup.target = self
    listPopup.action = #selector(listSelected)
    listPopup.setAccessibilityIdentifier("reminderEditor.list")
    listPopup.translatesAutoresizingMaskIntoConstraints = false

    noWritableLabel.setAccessibilityIdentifier("reminderEditor.noWritableList")

    priorityPopup.setAccessibilityIdentifier("reminderEditor.priority")

    dueDateHost.translatesAutoresizingMaskIntoConstraints = false

    let reminderSection = GroupedFormSectionView(title: "Reminder", systemImage: "checklist")
    reminderSection.addLabeledRow("Title", control: titleField)
    reminderSection.addLabeledRow("List", control: listPopup)
    reminderSection.addRow(noWritableLabel)
    reminderSection.addLabeledRow("Priority", control: priorityPopup)
    reminderSection.addRow(dueDateHost)

    notesView.font = .systemFont(ofSize: 13)
    notesView.isRichText = false
    notesView.allowsUndo = true
    notesView.drawsBackground = false
    notesView.delegate = self
    notesView.isVerticallyResizable = true
    notesView.isHorizontallyResizable = false
    notesView.autoresizingMask = [.width]
    notesView.setAccessibilityIdentifier("reminderEditor.notes")

    let notesScroll = NSScrollView()
    notesScroll.hasVerticalScroller = true
    notesScroll.hasHorizontalScroller = false
    notesScroll.autohidesScrollers = true
    notesScroll.drawsBackground = false
    notesScroll.borderType = .noBorder
    notesScroll.documentView = notesView
    notesScroll.translatesAutoresizingMaskIntoConstraints = false
    notesScroll.heightAnchor.constraint(equalToConstant: 120).isActive = true

    let notesSection = GroupedFormSectionView(title: "Notes", systemImage: "text.alignleft")
    notesSection.addRow(notesScroll)

    let formStack = NSStackView(views: [reminderSection, notesSection])
    formStack.orientation = .vertical
    formStack.alignment = .leading
    formStack.spacing = 16
    formStack.translatesAutoresizingMaskIntoConstraints = false

    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.translatesAutoresizingMaskIntoConstraints = false

    let doc = FlippedView()
    doc.translatesAutoresizingMaskIntoConstraints = false
    doc.addSubview(formStack)
    NSLayoutConstraint.activate([
      formStack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 16),
      formStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 20),
      formStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -20),
      formStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -16),
      reminderSection.widthAnchor.constraint(equalTo: formStack.widthAnchor),
      notesSection.widthAnchor.constraint(equalTo: formStack.widthAnchor),
    ])
    scroll.documentView = doc

    errorLabel.setAccessibilityIdentifier("reminderEditor.error")
    errorLabel.isHidden = true

    let sep = AppKitUI.separator()

    createMoreToggle.toolTip = "Keep this window open and start a fresh reminder after creating"
    createMoreToggle.setAccessibilityIdentifier("reminderEditor.createMore")

    cancelButton.keyEquivalent = "\u{1b}"
    cancelButton.setAccessibilityIdentifier("reminderEditor.cancel")

    createButton.keyEquivalent = "\r"
    createButton.setAccessibilityIdentifier("reminderEditor.create")

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let footer = NSStackView(views: [createMoreToggle, spacer, cancelButton, createButton])
    footer.orientation = .horizontal
    footer.alignment = .centerY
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

  private func syncListPopup() {
    let lists = store.writableAppleReminderLists
    if !lists.contains(where: { $0.id == draft.listID }) {
      draft.listID = validDefaultListID
    }
    listPopup.removeAllItems()
    if !lists.contains(where: { $0.id == draft.listID }) {
      let item = NSMenuItem(title: "No writable enabled list selected", action: nil, keyEquivalent: "")
      item.representedObject = ""
      listPopup.menu?.addItem(item)
    }
    for list in lists {
      let item = NSMenuItem(title: "\(list.title) · \(list.sourceName)", action: nil, keyEquivalent: "")
      item.representedObject = list.id
      listPopup.menu?.addItem(item)
    }
    if let idx = listPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == draft.listID }) {
      listPopup.selectItem(at: idx)
    }
    noWritableLabel.superview?.isHidden = !lists.isEmpty
  }

  private func rebuildDueDateControls(openCalendarImmediately: Bool) {
    for sub in dueDateHost.subviews { sub.removeFromSuperview() }

    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 10
    stack.translatesAutoresizingMaskIntoConstraints = false

    if let dueDate = draft.dueDate {
      let dateControl = CalendarDatePickerFieldControl(
        date: dueDate,
        fieldIdentifier: "reminderEditor.dueDate",
        calendarIdentifier: "reminderEditor.dueDate.calendar",
        onDateChange: { [weak self] picked in
          self?.updateDueDay(picked)
        }
      )
      let dueLabel = AppKitUI.label("Due date")
      let spacer1 = NSView()
      spacer1.setContentHuggingPriority(.defaultLow, for: .horizontal)
      let dateRow = NSStackView(views: [dueLabel, spacer1, dateControl])
      dateRow.orientation = .horizontal
      dateRow.alignment = .centerY
      stack.addArrangedSubview(dateRow)
      dateRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

      let timeSwitch = ClosureSwitch(isOn: draft.dueDateIncludesTime) { [weak self] includesTime in
        self?.handleDueTimeToggled(includesTime)
      }
      timeSwitch.setAccessibilityLabel("Include time")
      timeSwitch.setAccessibilityIdentifier("reminderEditor.dueTimeEnabled")
      let timeToggleLabel = AppKitUI.label("Include time")
      let spacer2 = NSView()
      spacer2.setContentHuggingPriority(.defaultLow, for: .horizontal)
      let timeToggleRow = NSStackView(views: [timeToggleLabel, spacer2, timeSwitch])
      timeToggleRow.orientation = .horizontal
      timeToggleRow.alignment = .centerY
      stack.addArrangedSubview(timeToggleRow)
      timeToggleRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

      if draft.dueDateIncludesTime {
        let timePicker = NSDatePicker()
        timePicker.datePickerStyle = .textFieldAndStepper
        timePicker.datePickerElements = .hourMinute
        timePicker.dateValue = dueDate
        timePicker.target = self
        timePicker.action = #selector(dueTimeChanged(_:))
        timePicker.setAccessibilityIdentifier("reminderEditor.dueTime")
        timePicker.translatesAutoresizingMaskIntoConstraints = false

        let tLabel = AppKitUI.label("Due time")
        let spacer3 = NSView()
        spacer3.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let tRow = NSStackView(views: [tLabel, spacer3, timePicker])
        tRow.orientation = .horizontal
        tRow.alignment = .centerY
        stack.addArrangedSubview(tRow)
        tRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
      }

      let removeBtn = ClosureButton(
        image: AppKitUI.symbolImage("xmark.circle", pointSize: 12, color: .systemRed) ?? NSImage(),
        title: "Remove due date"
      ) { [weak self] in
        self?.draft.dueDate = nil
        self?.draft.dueDateIncludesTime = false
        self?.rebuildDueDateControls(openCalendarImmediately: false)
      }
      removeBtn.contentTintColor = .systemRed
      removeBtn.setAccessibilityIdentifier("reminderEditor.dueDate.remove")
      stack.addArrangedSubview(removeBtn)

      dueDateHost.addSubview(stack)
      NSLayoutConstraint.activate([
        stack.topAnchor.constraint(equalTo: dueDateHost.topAnchor),
        stack.bottomAnchor.constraint(equalTo: dueDateHost.bottomAnchor),
        stack.leadingAnchor.constraint(equalTo: dueDateHost.leadingAnchor),
        stack.trailingAnchor.constraint(equalTo: dueDateHost.trailingAnchor),
      ])

      if openCalendarImmediately {
        DispatchQueue.main.async {
          dateControl.presentCalendarPopover()
        }
      }
    } else {
      let addBtn = ClosureButton(
        image: AppKitUI.symbolImage("calendar", pointSize: 12) ?? NSImage(),
        title: "Add due date"
      ) { [weak self] in
        self?.draft.dueDate = Calendar.autoupdatingCurrent.startOfDay(for: Date())
        self?.rebuildDueDateControls(openCalendarImmediately: true)
      }
      addBtn.setAccessibilityIdentifier("reminderEditor.dueDate.add")
      stack.addArrangedSubview(addBtn)

      dueDateHost.addSubview(stack)
      NSLayoutConstraint.activate([
        stack.topAnchor.constraint(equalTo: dueDateHost.topAnchor),
        stack.bottomAnchor.constraint(equalTo: dueDateHost.bottomAnchor),
        stack.leadingAnchor.constraint(equalTo: dueDateHost.leadingAnchor),
        stack.trailingAnchor.constraint(equalTo: dueDateHost.trailingAnchor),
      ])
    }
  }

  private func updateDueDay(_ picked: Date) {
    guard let existing = draft.dueDate else {
      draft.dueDate = picked
      return
    }
    let cal = Calendar.autoupdatingCurrent
    let d = cal.dateComponents([.year, .month, .day], from: picked)
    let t = cal.dateComponents([.hour, .minute], from: existing)
    draft.dueDate = cal.date(from: DateComponents(
      year: d.year, month: d.month, day: d.day,
      hour: draft.dueDateIncludesTime ? t.hour : 0,
      minute: draft.dueDateIncludesTime ? t.minute : 0
    )) ?? picked
  }

  private func handleDueTimeToggled(_ includesTime: Bool) {
    draft.dueDateIncludesTime = includesTime
    if includesTime, let dueDate = draft.dueDate {
      let now = Date()
      let cal = Calendar.autoupdatingCurrent
      let day = cal.dateComponents([.year, .month, .day], from: dueDate)
      let time = cal.dateComponents([.hour, .minute], from: now)
      draft.dueDate = cal.date(from: DateComponents(
        year: day.year, month: day.month, day: day.day, hour: time.hour, minute: time.minute
      )) ?? dueDate
    }
    rebuildDueDateControls(openCalendarImmediately: false)
  }

  @objc private func dueTimeChanged(_ sender: NSDatePicker) {
    guard let dueDate = draft.dueDate else { return }
    let cal = Calendar.autoupdatingCurrent
    let day = cal.dateComponents([.year, .month, .day], from: dueDate)
    let time = cal.dateComponents([.hour, .minute], from: sender.dateValue)
    draft.dueDate = cal.date(from: DateComponents(
      year: day.year, month: day.month, day: day.day, hour: time.hour, minute: time.minute
    )) ?? dueDate
  }

  @objc private func listSelected() {
    draft.listID = listPopup.selectedItem?.representedObject as? String ?? ""
    updateCreateButton()
  }

  func controlTextDidChange(_ obj: Notification) {
    draft.title = titleField.stringValue
    updateCreateButton()
  }

  func textDidChange(_ notification: Notification) {
    draft.notes = notesView.string
  }

  private var canCreate: Bool {
    !isCreating
      && !draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && store.writableAppleReminderLists.contains { $0.id == draft.listID }
  }

  private func updateCreateButton() {
    createButton.title = isCreating ? "Creating..." : "Create"
    createButton.isEnabled = canCreate
  }

  private func createReminder() async {
    defer {
      isCreating = false
      updateCreateButton()
    }
    errorLabel.isHidden = true
    do {
      try await store.createAppleReminder(draft: draft)
      if store.issueCreateMoreEnabled {
        resetDraft()
      } else {
        close()
      }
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
