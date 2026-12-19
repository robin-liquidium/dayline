import AppKit
import Foundation

/// Pure AppKit Notes settings tab.
@MainActor
final class NotesSettingsTabController: SettingsTabController {
  private let store: StatusStore
  let view = NSStackView()
  var rootView: NSView { view }

  private var showsNotesToggle: ClosureSwitch!
  private let sortOrderPopup = NSPopUpButton()
  private var keepOnTopToggle: ClosureSwitch!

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
    let menuSection = GroupedFormSectionView(
      title: "Menu",
      systemImage: "list.bullet",
      footer: "Notes appear as a tab next to your issues. Scroll the list to see all of them."
    )
    showsNotesToggle = menuSection.addToggleRow(
      "Show Notes tab in menu",
      isOn: store.showsNotesSection,
      identifier: "settings.showsNotesSection"
    ) { [weak self] on in self?.store.setShowsNotesSection(on) }

    sortOrderPopup.target = self
    sortOrderPopup.action = #selector(sortOrderSelected)
    sortOrderPopup.setAccessibilityIdentifier("settings.localNoteSortOrder")
    sortOrderPopup.translatesAutoresizingMaskIntoConstraints = false
    for order in LocalNoteSortOrder.allCases {
      let item = NSMenuItem(title: order.label, action: nil, keyEquivalent: "")
      item.representedObject = order.rawValue
      sortOrderPopup.menu?.addItem(item)
    }
    menuSection.addLabeledRow("Sort notes by", control: sortOrderPopup)

    let windowSection = GroupedFormSectionView(title: "Window", systemImage: "macwindow")
    keepOnTopToggle = windowSection.addToggleRow(
      "Keep note windows on top",
      isOn: store.notesKeepOnTop,
      identifier: "settings.notesKeepOnTop"
    ) { [weak self] on in self?.store.setNotesKeepOnTop(on) }

    for section in [menuSection, windowSection] {
      view.addArrangedSubview(section)
      section.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
    }
  }

  func refresh() {
    showsNotesToggle.state = store.showsNotesSection ? .on : .off
    if let idx = sortOrderPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == store.localNoteSortOrder.rawValue }) {
      sortOrderPopup.selectItem(at: idx)
    }
    sortOrderPopup.isEnabled = store.showsNotesSection
    keepOnTopToggle.state = store.notesKeepOnTop ? .on : .off
  }

  @objc private func sortOrderSelected() {
    if let raw = sortOrderPopup.selectedItem?.representedObject as? String,
       let order = LocalNoteSortOrder(rawValue: raw) {
      store.setLocalNoteSortOrder(order)
    }
  }
}
