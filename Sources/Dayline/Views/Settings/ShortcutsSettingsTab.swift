import AppKit
import Foundation

/// Pure AppKit Shortcuts settings tab (hover hotkeys & global shortcuts).
@MainActor
final class ShortcutsSettingsTabController: SettingsTabController {
  private let store: StatusStore
  let view = NSStackView()
  var rootView: NSView { view }

  private var globalShortcutError: String?

  private let copyHotkeyOptions = ["c", "l", "k", "y"]
  private let statusPickerHotkeyOptions = ["s", "w", "d", "u"]
  private let priorityPickerHotkeyOptions = ["p", "r", "i", "o"]
  private let dueDatePickerHotkeyOptions = ["d", "e", "t", "x"]
  private let labelPickerHotkeyOptions = ["l", "f", "g", "b"]
  private let assigneePickerHotkeyOptions = ["a", "q", "v", "z"]

  private let copyPopup = NSPopUpButton()
  private let copyStylePopup = NSPopUpButton()
  private let statusPopup = NSPopUpButton()
  private let priorityPopup = NSPopUpButton()
  private let dueDatePopup = NSPopUpButton()
  private let labelPopup = NSPopUpButton()
  private let assigneePopup = NSPopUpButton()

  private var newNoteRecorder: ShortcutRecorderControl!
  private var newLinearRecorder: ShortcutRecorderControl!
  private var newGitHubRecorder: ShortcutRecorderControl!
  private var newReminderRecorder: ShortcutRecorderControl!
  private var openCalendarRecorder: ShortcutRecorderControl!
  private let shortcutErrorLabel = AppKitUI.label("", font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 0)

  init(store: StatusStore) {
    self.store = store
    view.orientation = .vertical
    view.alignment = .leading
    view.spacing = 18
    view.translatesAutoresizingMaskIntoConstraints = false

    buildUI()
    refresh()
  }

  private func buildUI() {
    let hoverSection = GroupedFormSectionView(
      title: "Hover shortcuts",
      systemImage: "cursorarrow.rays",
      footer: "Press the key while hovering an issue in the menu."
    )

    configurePopup(copyPopup, identifier: "settings.copyIssueHotkey", action: #selector(copyHotkeySelected))
    hoverSection.addLabeledRow("Copy issue/meeting link", control: copyPopup)

    configurePopup(copyStylePopup, identifier: "settings.linearCopyStyle", action: #selector(copyStyleSelected))
    for style in LinearCopyStyle.allCases {
      let item = NSMenuItem(title: style.label, action: nil, keyEquivalent: "")
      item.representedObject = style.rawValue
      copyStylePopup.menu?.addItem(item)
    }
    hoverSection.addLabeledRow("Issue copy target", control: copyStylePopup)

    configurePopup(statusPopup, identifier: "settings.statusPickerHotkey", action: #selector(statusHotkeySelected))
    hoverSection.addLabeledRow("Change status", control: statusPopup)

    configurePopup(priorityPopup, identifier: "settings.priorityPickerHotkey", action: #selector(priorityHotkeySelected))
    hoverSection.addLabeledRow("Change priority", control: priorityPopup)

    configurePopup(dueDatePopup, identifier: "settings.dueDatePickerHotkey", action: #selector(dueDateHotkeySelected))
    hoverSection.addLabeledRow("Change due date", control: dueDatePopup)

    configurePopup(labelPopup, identifier: "settings.labelPickerHotkey", action: #selector(labelHotkeySelected))
    hoverSection.addLabeledRow("Change labels", control: labelPopup)

    configurePopup(assigneePopup, identifier: "settings.assigneePickerHotkey", action: #selector(assigneeHotkeySelected))
    hoverSection.addLabeledRow("Change assignees", control: assigneePopup)

    let footerStack = NSStackView()
    footerStack.orientation = .vertical
    footerStack.alignment = .leading
    footerStack.spacing = 4
    footerStack.translatesAutoresizingMaskIntoConstraints = false
    footerStack.addArrangedSubview(AppKitUI.label(
      "Global shortcuts work from anywhere, even when Dayline is in the background.",
      font: .systemFont(ofSize: 11),
      color: .secondaryLabelColor,
      lineLimit: 0
    ))
    shortcutErrorLabel.setAccessibilityIdentifier("settings.globalShortcutError")
    footerStack.addArrangedSubview(shortcutErrorLabel)

    let globalSection = GroupedFormSectionView(title: "Global shortcuts", systemImage: "globe", footerView: footerStack)

    newNoteRecorder = ShortcutRecorderControl(
      shortcut: store.newNoteShortcut,
      defaultShortcut: .newNoteDefault,
      accessibilityLabel: "New note shortcut",
      identifier: "settings.newNoteShortcut"
    ) { [weak self] candidate in
      self?.recordShortcut(candidate, excluding: self?.store.newNoteShortcut) {
        self?.store.setNewNoteShortcut($0) ?? false
      }
    }
    globalSection.addLabeledRow("New note", control: newNoteRecorder)

    newLinearRecorder = ShortcutRecorderControl(
      shortcut: store.newLinearIssueShortcut,
      defaultShortcut: .newLinearIssueDefault,
      accessibilityLabel: "New Linear issue shortcut",
      identifier: "settings.newLinearIssueShortcut"
    ) { [weak self] candidate in
      self?.recordShortcut(candidate, excluding: self?.store.newLinearIssueShortcut) {
        self?.store.setNewLinearIssueShortcut($0) ?? false
      }
    }
    globalSection.addLabeledRow("New Linear issue", control: newLinearRecorder)

    newGitHubRecorder = ShortcutRecorderControl(
      shortcut: store.newGitHubIssueShortcut,
      defaultShortcut: .newGitHubIssueDefault,
      accessibilityLabel: "New GitHub issue shortcut",
      identifier: "settings.newGitHubIssueShortcut"
    ) { [weak self] candidate in
      self?.recordShortcut(candidate, excluding: self?.store.newGitHubIssueShortcut) {
        self?.store.setNewGitHubIssueShortcut($0) ?? false
      }
    }
    globalSection.addLabeledRow("New GitHub issue", control: newGitHubRecorder)

    newReminderRecorder = ShortcutRecorderControl(
      shortcut: store.newAppleReminderShortcut,
      defaultShortcut: .newAppleReminderDefault,
      accessibilityLabel: "New Apple Reminder shortcut",
      identifier: "settings.newAppleReminderShortcut"
    ) { [weak self] candidate in
      self?.recordShortcut(candidate, excluding: self?.store.newAppleReminderShortcut) {
        self?.store.setNewAppleReminderShortcut($0) ?? false
      }
    }
    globalSection.addLabeledRow("New Apple Reminder", control: newReminderRecorder)

    openCalendarRecorder = ShortcutRecorderControl(
      shortcut: store.openGoogleCalendarShortcut,
      defaultShortcut: .openGoogleCalendarDefault,
      accessibilityLabel: "Open Google Calendar shortcut",
      identifier: "settings.openGoogleCalendarShortcut"
    ) { [weak self] candidate in
      self?.recordShortcut(candidate, excluding: self?.store.openGoogleCalendarShortcut) {
        self?.store.setOpenGoogleCalendarShortcut($0) ?? false
      }
    }
    globalSection.addLabeledRow("Open Google Calendar", control: openCalendarRecorder)

    for section in [hoverSection, globalSection] {
      view.addArrangedSubview(section)
      section.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
    }
  }

  private func configurePopup(_ popup: NSPopUpButton, identifier: String, action: Selector) {
    popup.target = self
    popup.action = action
    popup.setAccessibilityIdentifier(identifier)
    popup.translatesAutoresizingMaskIntoConstraints = false
  }

  func refresh() {
    populateHotkeyPopup(
      copyPopup,
      options: copyHotkeyOptions,
      current: store.copyIssueHotkey,
      used: [store.statusPickerHotkey, store.priorityPickerHotkey, store.dueDatePickerHotkey, store.labelPickerHotkey, store.assigneePickerHotkey]
    )
    if let idx = copyStylePopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == store.linearCopyStyle.rawValue }) {
      copyStylePopup.selectItem(at: idx)
    }
    populateHotkeyPopup(
      statusPopup,
      options: statusPickerHotkeyOptions,
      current: store.statusPickerHotkey,
      used: [store.copyIssueHotkey, store.priorityPickerHotkey, store.dueDatePickerHotkey, store.labelPickerHotkey, store.assigneePickerHotkey]
    )
    populateHotkeyPopup(
      priorityPopup,
      options: priorityPickerHotkeyOptions,
      current: store.priorityPickerHotkey,
      used: [store.copyIssueHotkey, store.statusPickerHotkey, store.dueDatePickerHotkey, store.labelPickerHotkey, store.assigneePickerHotkey]
    )
    populateHotkeyPopup(
      dueDatePopup,
      options: dueDatePickerHotkeyOptions,
      current: store.dueDatePickerHotkey,
      used: [store.copyIssueHotkey, store.statusPickerHotkey, store.priorityPickerHotkey, store.labelPickerHotkey, store.assigneePickerHotkey]
    )
    populateHotkeyPopup(
      labelPopup,
      options: labelPickerHotkeyOptions,
      current: store.labelPickerHotkey,
      used: [store.copyIssueHotkey, store.statusPickerHotkey, store.priorityPickerHotkey, store.dueDatePickerHotkey, store.assigneePickerHotkey]
    )
    populateHotkeyPopup(
      assigneePopup,
      options: assigneePickerHotkeyOptions,
      current: store.assigneePickerHotkey,
      used: [store.copyIssueHotkey, store.statusPickerHotkey, store.priorityPickerHotkey, store.dueDatePickerHotkey, store.labelPickerHotkey]
    )

    newNoteRecorder.updateShortcut(store.newNoteShortcut)
    newLinearRecorder.updateShortcut(store.newLinearIssueShortcut)
    newGitHubRecorder.updateShortcut(store.newGitHubIssueShortcut)
    newReminderRecorder.updateShortcut(store.newAppleReminderShortcut)
    openCalendarRecorder.updateShortcut(store.openGoogleCalendarShortcut)

    let errorText = globalShortcutError ?? store.globalShortcutError
    shortcutErrorLabel.stringValue = errorText ?? ""
    shortcutErrorLabel.isHidden = errorText == nil
  }

  private func populateHotkeyPopup(_ popup: NSPopUpButton, options: [String], current: String, used: [String]) {
    let base = options.contains(current) ? options : options + [current]
    let available = base.filter { $0 == current || !used.contains($0) }
    popup.removeAllItems()
    for hotkey in available {
      let item = NSMenuItem(title: hotkey.uppercased(), action: nil, keyEquivalent: "")
      item.representedObject = hotkey
      popup.menu?.addItem(item)
    }
    if let idx = popup.itemArray.firstIndex(where: { ($0.representedObject as? String) == current }) {
      popup.selectItem(at: idx)
    }
  }

  private func recordShortcut(_ candidate: GlobalShortcut, excluding current: GlobalShortcut?, apply: (GlobalShortcut) -> Bool) {
    let others = [
      store.newNoteShortcut,
      store.newLinearIssueShortcut,
      store.openGoogleCalendarShortcut,
      store.newGitHubIssueShortcut,
      store.newAppleReminderShortcut,
    ].filter { $0 != current }
    guard !others.contains(candidate) else {
      globalShortcutError = "\(candidate.displayString) is already used by another global shortcut."
      refresh()
      return
    }
    globalShortcutError = nil
    _ = apply(candidate)
    refresh()
  }

  @objc private func copyHotkeySelected() {
    if let val = copyPopup.selectedItem?.representedObject as? String { store.setCopyIssueHotkey(val) }
  }

  @objc private func copyStyleSelected() {
    if let raw = copyStylePopup.selectedItem?.representedObject as? String,
       let style = LinearCopyStyle(rawValue: raw) {
      store.setLinearCopyStyle(style)
    }
  }

  @objc private func statusHotkeySelected() {
    if let val = statusPopup.selectedItem?.representedObject as? String { store.setStatusPickerHotkey(val) }
  }

  @objc private func priorityHotkeySelected() {
    if let val = priorityPopup.selectedItem?.representedObject as? String { store.setPriorityPickerHotkey(val) }
  }

  @objc private func dueDateHotkeySelected() {
    if let val = dueDatePopup.selectedItem?.representedObject as? String { store.setDueDatePickerHotkey(val) }
  }

  @objc private func labelHotkeySelected() {
    if let val = labelPopup.selectedItem?.representedObject as? String { store.setLabelPickerHotkey(val) }
  }

  @objc private func assigneeHotkeySelected() {
    if let val = assigneePopup.selectedItem?.representedObject as? String { store.setAssigneePickerHotkey(val) }
  }
}
