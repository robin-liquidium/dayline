import AppKit
import Foundation

/// Pure AppKit Calendar settings tab (menu visibility, menu bar title, meeting alerts).
@MainActor
final class CalendarSettingsTabController: SettingsTabController {
  private let store: StatusStore
  let view = NSStackView()
  var rootView: NSView { view }

  private let menuBarLeadTimeOptions = [0, 5, 10, 15, 20, 25, 30, 45, 60, 90, 120]
  private let meetingAlertLeadOptions = [0, 1, 2, 5, 10, 15, 30]
  private let meetingAlertSnoozeOptions = [1, 2, 5, 10, 15, 30]

  private var showsCalendarToggle: ClosureSwitch!
  private var showsSourceNamesToggle: ClosureSwitch!
  private var showsAllDayToggle: ClosureSwitch!
  private let leadTimePopup = NSPopUpButton()
  private var alertEnabledToggle: ClosureSwitch!
  private var alertRequiresLinkToggle: ClosureSwitch!
  private let alertLeadPopup = NSPopUpButton()
  private let alertSnoozePopup = NSPopUpButton()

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
    let menuSection = GroupedFormSectionView(title: "Menu", systemImage: "list.bullet")
    showsCalendarToggle = menuSection.addToggleRow(
      "Show calendar in menu",
      isOn: store.showsCalendarSection,
      identifier: "settings.showsCalendarSection"
    ) { [weak self] on in self?.store.setShowsCalendarSection(on) }

    showsSourceNamesToggle = menuSection.addToggleRow(
      "Show calendar names",
      isOn: store.showsCalendarSourceNames,
      identifier: "settings.showsCalendarSourceNames"
    ) { [weak self] on in self?.store.setShowsCalendarSourceNames(on) }

    showsAllDayToggle = menuSection.addToggleRow(
      "Show all-day events",
      isOn: store.showsAllDayEvents,
      identifier: "settings.showsAllDayEvents"
    ) { [weak self] on in self?.store.setShowsAllDayEvents(on) }

    let menuBarSection = GroupedFormSectionView(
      title: "Menu bar title",
      systemImage: "menubar.rectangle",
      footer: "Upcoming events appear within the before-start window. Ongoing events stay visible until they end."
    )
    leadTimePopup.target = self
    leadTimePopup.action = #selector(leadTimeSelected)
    leadTimePopup.setAccessibilityIdentifier("settings.menuBarEventLeadTime")
    leadTimePopup.translatesAutoresizingMaskIntoConstraints = false
    menuBarSection.addLabeledRow("Before event starts", control: leadTimePopup)

    let alertsSection = GroupedFormSectionView(title: "Meeting alerts", systemImage: "bell.badge")
    alertEnabledToggle = alertsSection.addToggleRow(
      "Full-screen meeting alerts",
      isOn: store.meetingAlertEnabled,
      identifier: "settings.meetingAlertEnabled"
    ) { [weak self] on in self?.store.setMeetingAlertEnabled(on) }

    alertRequiresLinkToggle = alertsSection.addToggleRow(
      "Only alert for meetings with links",
      isOn: store.meetingAlertRequiresMeetingLink,
      identifier: "settings.meetingAlertRequiresMeetingLink"
    ) { [weak self] on in self?.store.setMeetingAlertRequiresMeetingLink(on) }

    alertLeadPopup.target = self
    alertLeadPopup.action = #selector(alertLeadSelected)
    alertLeadPopup.setAccessibilityIdentifier("settings.meetingAlertLead")
    alertLeadPopup.translatesAutoresizingMaskIntoConstraints = false
    alertsSection.addLabeledRow("Show alert", control: alertLeadPopup)

    alertSnoozePopup.target = self
    alertSnoozePopup.action = #selector(alertSnoozeSelected)
    alertSnoozePopup.setAccessibilityIdentifier("settings.meetingAlertSnooze")
    alertSnoozePopup.translatesAutoresizingMaskIntoConstraints = false
    alertsSection.addLabeledRow("Default snooze", control: alertSnoozePopup)

    for section in [menuSection, menuBarSection, alertsSection] {
      view.addArrangedSubview(section)
      section.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
    }
  }

  func refresh() {
    showsCalendarToggle.state = store.showsCalendarSection ? .on : .off
    showsSourceNamesToggle.state = store.showsCalendarSourceNames ? .on : .off
    showsSourceNamesToggle.isEnabled = store.showsCalendarSection
    showsAllDayToggle.state = store.showsAllDayEvents ? .on : .off
    showsAllDayToggle.isEnabled = store.showsCalendarSection

    let leadChoices = Array(Set(menuBarLeadTimeOptions + [store.menuBarEventLeadTimeMinutes])).sorted()
    leadTimePopup.removeAllItems()
    for m in leadChoices {
      let item = NSMenuItem(title: minutesLabel(m), action: nil, keyEquivalent: "")
      item.representedObject = m
      leadTimePopup.menu?.addItem(item)
    }
    if let idx = leadTimePopup.itemArray.firstIndex(where: { ($0.representedObject as? Int) == store.menuBarEventLeadTimeMinutes }) {
      leadTimePopup.selectItem(at: idx)
    }

    alertEnabledToggle.state = store.meetingAlertEnabled ? .on : .off
    alertRequiresLinkToggle.state = store.meetingAlertRequiresMeetingLink ? .on : .off
    alertRequiresLinkToggle.isEnabled = store.meetingAlertEnabled

    let alertLeadChoices = Array(Set(meetingAlertLeadOptions + [store.meetingAlertLeadMinutes])).sorted()
    alertLeadPopup.removeAllItems()
    for m in alertLeadChoices {
      let title = m == 0 ? "When the meeting starts" : "\(m) min before"
      let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      item.representedObject = m
      alertLeadPopup.menu?.addItem(item)
    }
    if let idx = alertLeadPopup.itemArray.firstIndex(where: { ($0.representedObject as? Int) == store.meetingAlertLeadMinutes }) {
      alertLeadPopup.selectItem(at: idx)
    }
    alertLeadPopup.isEnabled = store.meetingAlertEnabled

    let snoozeChoices = Array(Set(meetingAlertSnoozeOptions + [store.meetingAlertSnoozeMinutes])).sorted()
    alertSnoozePopup.removeAllItems()
    for m in snoozeChoices {
      let item = NSMenuItem(title: minutesLabel(m), action: nil, keyEquivalent: "")
      item.representedObject = m
      alertSnoozePopup.menu?.addItem(item)
    }
    if let idx = alertSnoozePopup.itemArray.firstIndex(where: { ($0.representedObject as? Int) == store.meetingAlertSnoozeMinutes }) {
      alertSnoozePopup.selectItem(at: idx)
    }
    alertSnoozePopup.isEnabled = store.meetingAlertEnabled
  }

  private func minutesLabel(_ minutes: Int) -> String {
    minutes == 1 ? "1 minute" : "\(minutes) minutes"
  }

  @objc private func leadTimeSelected() {
    if let m = leadTimePopup.selectedItem?.representedObject as? Int {
      store.setMenuBarEventLeadTime(minutes: m)
    }
  }

  @objc private func alertLeadSelected() {
    if let m = alertLeadPopup.selectedItem?.representedObject as? Int {
      store.setMeetingAlertLead(minutes: m)
    }
  }

  @objc private func alertSnoozeSelected() {
    if let m = alertSnoozePopup.selectedItem?.representedObject as? Int {
      store.setMeetingAlertSnooze(minutes: m)
    }
  }
}
