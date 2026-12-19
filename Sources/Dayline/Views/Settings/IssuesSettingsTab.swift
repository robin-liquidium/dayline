import AppKit
import Foundation

/// Pure AppKit Issues settings tab (menu order, click behavior, filters, row fields, provider defaults).
@MainActor
final class IssuesSettingsTabController: SettingsTabController {
  private let store: StatusStore
  let view = NSStackView()
  var rootView: NSView { view }

  private var linearTeams: [LinearTeamOption] = []
  private var linearProjects: [LinearProjectOption] = []
  private var linearLabels: [LinearLabelOption] = []
  private var isLoadingLinearDefaults = false
  private var linearDefaultsError: String?
  private var hasStartedLoadingLinear = false

  init(store: StatusStore) {
    self.store = store
    view.orientation = .vertical
    view.alignment = .leading
    view.spacing = 18
    view.translatesAutoresizingMaskIntoConstraints = false
    refresh()
    loadLinearDefaultsIfNeeded()
  }

  private var isLinearConnected: Bool {
    store.connectionStatuses.first(where: { $0.provider == .linear })?.isConnected == true
  }

  private var isGitHubConnected: Bool {
    store.connectionStatuses.first(where: { $0.provider == .github })?.isConnected == true
  }

  private var linearProjectOptions: [LinearProjectOption] {
    linearProjects.filter { $0.teamIDs.isEmpty || $0.teamIDs.contains(store.linearIssueCreateDefaultTeamID) }
  }

  private var linearStatusOptions: [LinearWorkflowState] {
    linearTeams.first { $0.id == store.linearIssueCreateDefaultTeamID }?.states ?? []
  }

  func refresh() {
    loadLinearDefaultsIfNeeded()
    for sub in view.arrangedSubviews {
      view.removeArrangedSubview(sub)
      sub.removeFromSuperview()
    }

    var sections: [NSView] = []
    sections.append(buildMenuSection())
    sections.append(buildOpeningSection())
    if isLinearConnected || isGitHubConnected {
      sections.append(buildShownIssuesSection())
    }
    if isLinearConnected || isGitHubConnected || store.appleRemindersConnected {
      sections.append(buildIssueDetailsSection())
    }
    sections.append(buildNewLinearSection())
    sections.append(buildNewGitHubSection())
    sections.append(buildNewRemindersSection())

    for section in sections {
      view.addArrangedSubview(section)
      section.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
    }
  }

  private func buildMenuSection() -> NSView {
    let section = GroupedFormSectionView(title: "Menu", systemImage: "list.bullet")
    _ = section.addToggleRow(
      "Show issues in menu",
      isOn: store.showsLinearSection,
      identifier: "settings.showsLinearSection"
    ) { [weak self] on in
      self?.store.setShowsLinearSection(on)
    }

    if isLinearConnected {
      let popup = makePopup(
        items: LinearIssueOrder.allCases.map { ($0.rawValue, $0.label) },
        selected: store.linearIssueOrder.rawValue,
        enabled: store.showsLinearSection,
        identifier: "settings.linearIssueOrder"
      ) { [weak self] raw in
        if let order = LinearIssueOrder(rawValue: raw) {
          self?.store.setLinearIssueOrder(order)
        }
      }
      section.addLabeledRow("Linear issue order", control: popup)
    }
    return section
  }

  private func buildOpeningSection() -> NSView {
    let section = GroupedFormSectionView(
      title: "Opening issues",
      systemImage: "cursorarrow.click",
      footer: "Applies to Linear and GitHub. \(store.issueClickHint) Space still shows details while hovering."
    )
    let actionPopup = makePopup(
      items: IssueClickAction.allCases.map { ($0.rawValue, $0.label) },
      selected: store.issueClickAction.rawValue,
      enabled: store.showsLinearSection,
      identifier: "settings.issueClickAction"
    ) { [weak self] raw in
      if let action = IssueClickAction(rawValue: raw) {
        self?.store.issueClickAction = action
      }
    }
    section.addLabeledRow("Click an issue", control: actionPopup)

    let modPopup = makePopup(
      items: IssueClickModifier.allCases.map { ($0.rawValue, $0.label) },
      selected: store.issueClickModifier.rawValue,
      enabled: store.showsLinearSection,
      identifier: "settings.issueClickModifier"
    ) { [weak self] raw in
      if let mod = IssueClickModifier(rawValue: raw) {
        self?.store.issueClickModifier = mod
      }
    }
    section.addLabeledRow("Alternate click modifier", control: modPopup)
    return section
  }

  private func buildShownIssuesSection() -> NSView {
    let section = GroupedFormSectionView(title: "Shown issues", systemImage: "line.3.horizontal.decrease.circle")
    if isLinearConnected {
      let popup = makePopup(
        items: IssueAssigneeFilter.allCases.map { ($0.rawValue, $0.label) },
        selected: store.linearIssueFilter.rawValue,
        enabled: store.showsLinearSection,
        identifier: "settings.linearIssueFilter"
      ) { [weak self] raw in
        if let f = IssueAssigneeFilter(rawValue: raw) {
          self?.store.setLinearIssueFilter(f)
        }
      }
      section.addLabeledRow("Linear issues", control: popup)
    }
    if isGitHubConnected {
      let popup = makePopup(
        items: IssueAssigneeFilter.allCases.map { ($0.rawValue, $0.label) },
        selected: store.githubIssueFilter.rawValue,
        enabled: store.showsLinearSection,
        identifier: "settings.githubIssueFilter"
      ) { [weak self] raw in
        if let f = IssueAssigneeFilter(rawValue: raw) {
          self?.store.setGitHubIssueFilter(f)
        }
      }
      section.addLabeledRow("GitHub issues", control: popup)
    }
    return section
  }

  private func buildIssueDetailsSection() -> NSView {
    let section = GroupedFormSectionView(title: "Issue details", systemImage: "text.line.first.and.arrowtriangle.forward")
    let enabled = store.showsLinearSection
    if isLinearConnected || isGitHubConnected {
      _ = section.addToggleRow("Assignee", isOn: store.issueRowFields.contains(.assignee), isEnabled: enabled, identifier: "settings.issueRowFieldAssignee") { [weak self] on in
        self?.store.setIssueRowField(.assignee, enabled: on)
      }
      _ = section.addToggleRow("Labels", isOn: store.issueRowFields.contains(.labels), isEnabled: enabled, identifier: "settings.issueRowFieldLabels") { [weak self] on in
        self?.store.setIssueRowField(.labels, enabled: on)
      }
    }
    if isLinearConnected {
      _ = section.addToggleRow("Project (Linear)", isOn: store.issueRowFields.contains(.project), isEnabled: enabled, identifier: "settings.issueRowFieldProject") { [weak self] on in
        self?.store.setIssueRowField(.project, enabled: on)
      }
    }
    if isLinearConnected || isGitHubConnected {
      _ = section.addToggleRow("Last updated", isOn: store.issueRowFields.contains(.updated), isEnabled: enabled, identifier: "settings.issueRowFieldUpdated") { [weak self] on in
        self?.store.setIssueRowField(.updated, enabled: on)
      }
    }
    if isLinearConnected || store.appleRemindersConnected {
      _ = section.addToggleRow("Due date", isOn: store.issueRowFields.contains(.dueDate), isEnabled: enabled, identifier: "settings.issueRowFieldDueDate") { [weak self] on in
        self?.store.setIssueRowField(.dueDate, enabled: on)
      }
    }
    return section
  }

  private func buildNewLinearSection() -> NSView {
    let errLabel: NSView? = linearDefaultsError.map { text in
      let lbl = AppKitUI.label(text, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 0)
      lbl.setAccessibilityIdentifier("settings.linearCreateDefaultsError")
      return lbl
    }
    let section = GroupedFormSectionView(title: "New Linear issues", systemImage: "square.and.pencil", footerView: errLabel)
    guard isLinearConnected else {
      section.addRow(AppKitUI.label("Connect Linear in Accounts to configure new Linear issue defaults.", color: .secondaryLabelColor))
      return section
    }

    let teamItems: [(String, String)] = linearTeams.isEmpty
      ? [(store.linearIssueCreateDefaultTeamID, isLoadingLinearDefaults ? "Loading..." : "Unavailable")]
      : linearTeams.map { ($0.id, $0.label) }
    let teamPopup = makePopup(
      items: teamItems,
      selected: store.linearIssueCreateDefaultTeamID,
      enabled: !linearTeams.isEmpty,
      identifier: "settings.linearCreateDefaultTeam"
    ) { [weak self] teamID in
      guard let self else { return }
      self.store.setLinearIssueCreateDefaultTeamID(teamID)
      if let team = self.linearTeams.first(where: { $0.id == teamID }) {
        let state = team.states.first(where: { $0.type == "unstarted" }) ?? team.states.first
        self.store.setLinearIssueCreateDefaultStateID(state?.id ?? "")
      }
      if !self.store.linearIssueCreateDefaultProjectID.isEmpty,
         !self.linearProjects.isEmpty,
         !self.linearProjectOptions.contains(where: { $0.id == self.store.linearIssueCreateDefaultProjectID }) {
        self.store.setLinearIssueCreateDefaultProjectID("")
      }
      Task { await self.loadLinearLabels() }
    }
    section.addLabeledRow("Default team", control: teamPopup)

    let statusPicker = ColoredPopUpButton(
      items: linearStatusOptions.map { st in
        let style = AppKitUI.linearStatusStyle(for: st)
        return ColoredMenuPickerItem(tag: st.id, title: st.name, symbolName: style.symbol, color: style.color)
      },
      selectedTag: store.linearIssueCreateDefaultStateID
    ) { [weak self] id in
      self?.store.setLinearIssueCreateDefaultStateID(id)
    }
    statusPicker.isEnabled = !linearStatusOptions.isEmpty
    statusPicker.setAccessibilityIdentifier("settings.linearCreateDefaultStatus")
    section.addLabeledRow("Default status", control: statusPicker)

    let prioPicker = ColoredPopUpButton(
      items: LinearPriorityOption.allCases.map { p in
        let style = AppKitUI.linearPriorityStyle(for: p.value)
        return ColoredMenuPickerItem(tag: String(p.value), title: p.label, symbolName: style.symbol, color: style.color)
      },
      selectedTag: String(store.linearIssueCreateDefaultPriority)
    ) { [weak self] raw in
      self?.store.setLinearIssueCreateDefaultPriority(Int(raw) ?? 0)
    }
    prioPicker.setAccessibilityIdentifier("settings.linearCreateDefaultPriority")
    section.addLabeledRow("Default priority", control: prioPicker)

    let projectItems = [("", "None")] + linearProjectOptions.map { ($0.id, $0.label) }
    let projectPopup = makePopup(
      items: projectItems,
      selected: store.linearIssueCreateDefaultProjectID,
      enabled: true,
      identifier: "settings.linearCreateDefaultProject"
    ) { [weak self] id in
      self?.store.setLinearIssueCreateDefaultProjectID(id)
    }
    section.addLabeledRow("Default project", control: projectPopup)

    let labelPicker = ColoredPopUpButton(
      items: [ColoredMenuPickerItem(tag: "", title: "None", symbolName: nil, color: .secondaryLabelColor)]
        + linearLabels.map { l in
          ColoredMenuPickerItem(tag: l.id, title: l.label, symbolName: "circle.fill", color: NSColor(linearHex: l.color))
        },
      selectedTag: store.linearIssueCreateDefaultLabelID
    ) { [weak self] id in
      self?.store.setLinearIssueCreateDefaultLabelID(id)
    }
    labelPicker.setAccessibilityIdentifier("settings.linearCreateDefaultLabel")
    section.addLabeledRow("Default label", control: labelPicker)

    return section
  }

  private func buildNewGitHubSection() -> NSView {
    let section = GroupedFormSectionView(title: "New GitHub issues", systemImage: "square.and.pencil")
    guard isGitHubConnected else {
      section.addRow(AppKitUI.label("Connect GitHub in Accounts to configure new GitHub issue defaults.", color: .secondaryLabelColor))
      return section
    }
    let items = [("", "None")] + store.githubAccount.repositories.filter(\.isEnabled).map { ($0.fullName, $0.fullName) }
    let popup = makePopup(
      items: items,
      selected: store.githubIssueCreateDefaultRepo,
      enabled: true,
      identifier: "settings.githubCreateDefaultRepo"
    ) { [weak self] repo in
      self?.store.githubIssueCreateDefaultRepo = repo
    }
    section.addLabeledRow("Default repository", control: popup)
    return section
  }

  private func buildNewRemindersSection() -> NSView {
    let section = GroupedFormSectionView(title: "New reminders", systemImage: "checklist")
    guard store.appleRemindersConnected else {
      section.addRow(AppKitUI.label("Connect Apple Reminders in Accounts to configure new reminder defaults.", color: .secondaryLabelColor))
      return section
    }
    let lists = store.writableAppleReminderLists
    var listItems: [(String, String)] = []
    if !lists.contains(where: { $0.id == store.appleReminderCreateDefaultListID }) {
      listItems.append((store.appleReminderCreateDefaultListID, "No writable enabled list"))
    }
    listItems += lists.map { ($0.id, "\($0.title) · \($0.sourceName)") }
    let listPopup = makePopup(
      items: listItems,
      selected: store.appleReminderCreateDefaultListID,
      enabled: !lists.isEmpty,
      identifier: "settings.appleReminderDefaultList"
    ) { [weak self] id in
      self?.store.setAppleReminderCreateDefaultListID(id)
    }
    section.addLabeledRow("Default list", control: listPopup)

    let prioPicker = ColoredPopUpButton(
      items: AppleReminderPriority.allCases.map { p in
        let style = AppKitUI.reminderPriorityStyle(for: p)
        return ColoredMenuPickerItem(tag: String(p.rawValue), title: p.label, symbolName: style.symbol, color: style.color)
      },
      selectedTag: String(store.appleReminderCreateDefaultPriority.rawValue)
    ) { [weak self] raw in
      self?.store.setAppleReminderCreateDefaultPriority(AppleReminderPriority(eventKitValue: Int(raw) ?? 0))
    }
    prioPicker.setAccessibilityIdentifier("settings.appleReminderDefaultPriority")
    section.addLabeledRow("Default priority", control: prioPicker)
    return section
  }

  private func makePopup(
    items: [(String, String)],
    selected: String,
    enabled: Bool,
    identifier: String,
    onChange: @escaping (String) -> Void
  ) -> NSPopUpButton {
    let popup = ClosurePopUpButton(items: items, selected: selected, onChange: onChange)
    popup.isEnabled = enabled
    popup.setAccessibilityIdentifier(identifier)
    return popup
  }

  private func loadLinearDefaultsIfNeeded() {
    guard isLinearConnected else {
      linearTeams = []
      linearProjects = []
      linearLabels = []
      linearDefaultsError = nil
      hasStartedLoadingLinear = false
      return
    }
    guard !hasStartedLoadingLinear, !isLoadingLinearDefaults else { return }
    hasStartedLoadingLinear = true
    isLoadingLinearDefaults = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.isLoadingLinearDefaults = false
        self.refresh()
      }
      do {
        self.linearTeams = try await self.store.linearIssueCreateTeamOptions()
        if let team = self.linearTeams.first(where: { $0.id == self.store.linearIssueCreateDefaultTeamID }) ?? self.linearTeams.first {
          if self.store.linearIssueCreateDefaultTeamID != team.id {
            self.store.setLinearIssueCreateDefaultTeamID(team.id)
          }
          if !team.states.contains(where: { $0.id == self.store.linearIssueCreateDefaultStateID }) {
            let st = team.states.first(where: { $0.type == "unstarted" }) ?? team.states.first
            self.store.setLinearIssueCreateDefaultStateID(st?.id ?? "")
          }
        }
        self.linearDefaultsError = nil
      } catch {
        self.linearDefaultsError = error.localizedDescription.compactLine(limit: 160)
      }
      do {
        self.linearProjects = try await self.store.linearIssueCreateProjectOptions()
      } catch {
        self.linearDefaultsError = self.linearDefaultsError ?? error.localizedDescription.compactLine(limit: 160)
      }
      await self.loadLinearLabels()
    }
  }

  private func loadLinearLabels() async {
    let teamID = store.linearIssueCreateDefaultTeamID
    guard !teamID.isEmpty else {
      linearLabels = []
      refresh()
      return
    }
    do {
      let labels = try await store.linearIssueCreateLabelOptions(teamID: teamID)
      guard store.linearIssueCreateDefaultTeamID == teamID else { return }
      linearLabels = labels
      if !store.linearIssueCreateDefaultLabelID.isEmpty,
         !labels.contains(where: { $0.id == store.linearIssueCreateDefaultLabelID }) {
        store.setLinearIssueCreateDefaultLabelID("")
      }
      refresh()
    } catch {
      guard store.linearIssueCreateDefaultTeamID == teamID else { return }
      linearLabels = []
      refresh()
    }
  }
}

private final class ClosurePopUpButton: NSPopUpButton {
  private let onChange: (String) -> Void

  init(items: [(String, String)], selected: String, onChange: @escaping (String) -> Void) {
    self.onChange = onChange
    super.init(frame: .zero, pullsDown: false)
    translatesAutoresizingMaskIntoConstraints = false
    target = self
    action = #selector(changed)
    for (tag, title) in items {
      let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      item.representedObject = tag
      menu?.addItem(item)
    }
    if let idx = itemArray.firstIndex(where: { ($0.representedObject as? String) == selected }) {
      selectItem(at: idx)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  @objc private func changed() {
    if let tag = selectedItem?.representedObject as? String {
      onChange(tag)
    }
  }
}
