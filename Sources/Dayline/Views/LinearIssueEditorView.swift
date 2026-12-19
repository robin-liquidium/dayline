import AppKit
import Foundation

/// Pure AppKit window controller for creating a Linear issue through the API.
@MainActor
final class LinearIssueEditorWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate, NSTextViewDelegate {
  private let store: StatusStore
  private let onClose: () -> Void

  private var issue = LinearIssueCreateDraft()
  private var teams: [LinearTeamOption] = []
  private var assignees: [LinearUserOption] = []
  private var projects: [LinearProjectOption] = []
  private var cycles: [LinearCycleOption] = []
  private var labels: [LinearLabelOption] = []
  private var milestones: [LinearMilestoneOption] = []
  private var isCreating = false
  private var isLoadingOptions = false
  private var hasLoadedOptions = false
  private var storeObserverToken: UUID?

  private let titleField = NSTextField()
  private let teamPopup = NSPopUpButton()
  private let statusPopup = ColoredPopUpButton()
  private let priorityPopup = ColoredPopUpButton()
  private let assigneePopup = NSPopUpButton()
  private let dueDateHost = NSView()
  private let descriptionView = NSTextView()
  private let estimatePopup = NSPopUpButton()
  private let projectPopup = NSPopUpButton()
  private let milestonePopup = NSPopUpButton()
  private let cyclePopup = NSPopUpButton()
  private let labelPopup = ColoredPopUpButton()
  private let parentField = NSTextField()
  private let errorLabel = AppKitUI.label("", font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2)
  private let loadingSpinner = NSProgressIndicator()
  private let createMoreToggle: ClosureToggle
  private let cancelButton: ClosureButton
  private let createButton: ClosureButton

  init(store: StatusStore, onClose: @escaping () -> Void) {
    self.store = store
    self.onClose = onClose
    self.createMoreToggle = ClosureToggle(title: "Create more", style: .switch, isOn: store.issueCreateMoreEnabled, onToggle: { _ in })
    self.cancelButton = ClosureButton(title: "Cancel", onPress: {})
    self.createButton = ClosureButton(title: "Create", onPress: {})

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 600, height: 740),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.title = "New Linear Issue"
    window.identifier = NSUserInterfaceItemIdentifier("linearIssueCreator")
    window.minSize = NSSize(width: 560, height: 600)
    window.isReleasedWhenClosed = false
    super.init(window: window)
    window.delegate = self

    statusPopup.onSelectionChange = { [weak self] tag in
      self?.issue.state = tag
    }
    priorityPopup.onSelectionChange = { [weak self] raw in
      let value = Int(raw) ?? -1
      self?.issue.priority = value == -1 ? nil : value
    }
    labelPopup.onSelectionChange = { [weak self] tag in
      self?.issue.label = tag
    }
    createMoreToggle.onToggle = { [weak self] on in
      self?.store.setIssueCreateMoreEnabled(on)
    }
    cancelButton.onPress = { [weak self] in self?.close() }
    createButton.onPress = { [weak self] in
      guard let self else { return }
      Task { await self.createIssue() }
    }

    buildUI()
    syncAllPickers()
    rebuildDueDateControl(openImmediately: false)
    updateControls()

    storeObserverToken = store.addObserver { [weak self] in
      self?.createMoreToggle.state = (self?.store.issueCreateMoreEnabled == true) ? .on : .off
    }

    Task { await loadOptionsIfNeeded() }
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
    issue = LinearIssueCreateDraft()
    titleField.stringValue = ""
    descriptionView.string = ""
    parentField.stringValue = ""
    errorLabel.isHidden = true
    applyCoreDefaults()
    syncAllPickers()
    rebuildDueDateControl(openImmediately: false)
    updateControls()
    Task {
      await loadTeamExtras()
      await loadMilestones()
      applyOptionDefaults()
      syncAllPickers()
      updateControls()
    }
  }

  private func buildUI() {
    guard let contentView = window?.contentView else { return }

    titleField.placeholderString = "Issue title"
    titleField.delegate = self
    titleField.setAccessibilityIdentifier("linearEditor.title")
    titleField.translatesAutoresizingMaskIntoConstraints = false
    titleField.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true

    teamPopup.target = self
    teamPopup.action = #selector(teamSelected)
    teamPopup.setAccessibilityIdentifier("linearEditor.team")
    teamPopup.translatesAutoresizingMaskIntoConstraints = false

    statusPopup.setAccessibilityIdentifier("linearEditor.status")
    priorityPopup.setAccessibilityIdentifier("linearEditor.priority")

    assigneePopup.target = self
    assigneePopup.action = #selector(assigneeSelected)
    assigneePopup.setAccessibilityIdentifier("linearEditor.assignee")
    assigneePopup.translatesAutoresizingMaskIntoConstraints = false

    dueDateHost.translatesAutoresizingMaskIntoConstraints = false

    let coreSection = GroupedFormSectionView(title: "Issue", systemImage: "square.and.pencil")
    coreSection.addLabeledRow("Title", control: titleField)
    coreSection.addLabeledRow("Team", control: teamPopup)
    coreSection.addLabeledRow("Status", control: statusPopup)
    coreSection.addLabeledRow("Priority", control: priorityPopup)
    coreSection.addLabeledRow("Assignee", control: assigneePopup)
    coreSection.addLabeledRow("Due", control: dueDateHost)

    descriptionView.font = .systemFont(ofSize: 13)
    descriptionView.isRichText = false
    descriptionView.allowsUndo = true
    descriptionView.drawsBackground = false
    descriptionView.delegate = self
    descriptionView.isVerticallyResizable = true
    descriptionView.isHorizontallyResizable = false
    descriptionView.autoresizingMask = [.width]
    descriptionView.setAccessibilityIdentifier("linearEditor.description")

    let descScroll = NSScrollView()
    descScroll.hasVerticalScroller = true
    descScroll.hasHorizontalScroller = false
    descScroll.autohidesScrollers = true
    descScroll.drawsBackground = false
    descScroll.borderType = .noBorder
    descScroll.documentView = descriptionView
    descScroll.translatesAutoresizingMaskIntoConstraints = false
    descScroll.heightAnchor.constraint(equalToConstant: 110).isActive = true

    let descSection = GroupedFormSectionView(title: "Description", systemImage: "text.alignleft")
    descSection.addRow(descScroll)

    estimatePopup.target = self
    estimatePopup.action = #selector(estimateSelected)
    estimatePopup.setAccessibilityIdentifier("linearEditor.estimate")
    estimatePopup.translatesAutoresizingMaskIntoConstraints = false

    projectPopup.target = self
    projectPopup.action = #selector(projectSelected)
    projectPopup.setAccessibilityIdentifier("linearEditor.project")
    projectPopup.translatesAutoresizingMaskIntoConstraints = false

    milestonePopup.target = self
    milestonePopup.action = #selector(milestoneSelected)
    milestonePopup.setAccessibilityIdentifier("linearEditor.milestone")
    milestonePopup.translatesAutoresizingMaskIntoConstraints = false

    cyclePopup.target = self
    cyclePopup.action = #selector(cycleSelected)
    cyclePopup.setAccessibilityIdentifier("linearEditor.cycle")
    cyclePopup.translatesAutoresizingMaskIntoConstraints = false

    labelPopup.setAccessibilityIdentifier("linearEditor.labels")

    parentField.placeholderString = "TEAM-123"
    parentField.delegate = self
    parentField.setAccessibilityIdentifier("linearEditor.parent")
    parentField.translatesAutoresizingMaskIntoConstraints = false
    parentField.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true

    let advancedSection = GroupedFormSectionView(title: "Advanced", systemImage: "slider.horizontal.3")
    advancedSection.setAccessibilityIdentifier("linearEditor.advanced")
    advancedSection.addLabeledRow("Estimate", control: estimatePopup)
    advancedSection.addLabeledRow("Project", control: projectPopup)
    advancedSection.addLabeledRow("Milestone", control: milestonePopup)
    advancedSection.addLabeledRow("Cycle", control: cyclePopup)
    advancedSection.addLabeledRow("Label", control: labelPopup)
    advancedSection.addLabeledRow("Parent", control: parentField)

    let formStack = NSStackView(views: [coreSection, descSection, advancedSection])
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
      coreSection.widthAnchor.constraint(equalTo: formStack.widthAnchor),
      descSection.widthAnchor.constraint(equalTo: formStack.widthAnchor),
      advancedSection.widthAnchor.constraint(equalTo: formStack.widthAnchor),
    ])
    scroll.documentView = doc

    errorLabel.setAccessibilityIdentifier("linearEditor.error")
    errorLabel.isHidden = true

    let sep = AppKitUI.separator()

    createMoreToggle.toolTip = "Keep this window open and start a fresh issue after creating"
    createMoreToggle.setAccessibilityIdentifier("linearEditor.createMore")

    loadingSpinner.style = .spinning
    loadingSpinner.controlSize = .small
    loadingSpinner.isDisplayedWhenStopped = false
    loadingSpinner.setAccessibilityIdentifier("linearEditor.loading")
    loadingSpinner.translatesAutoresizingMaskIntoConstraints = false

    cancelButton.keyEquivalent = "\u{1b}"
    cancelButton.setAccessibilityIdentifier("linearEditor.cancel")

    createButton.keyEquivalent = "\r"
    createButton.setAccessibilityIdentifier("linearEditor.create")

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let footer = NSStackView(views: [createMoreToggle, loadingSpinner, spacer, cancelButton, createButton])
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

  private var selectedTeam: LinearTeamOption? {
    teams.first { $0.id == issue.team }
  }

  private var statusOptions: [LinearWorkflowState] {
    selectedTeam?.states ?? []
  }

  private var projectOptions: [LinearProjectOption] {
    projects.filter { $0.teamIDs.isEmpty || $0.teamIDs.contains(issue.team) }
  }

  private var estimateOptions: [LinearEstimateOption] {
    selectedTeam?.estimateOptions ?? []
  }

  private func defaultAnnotatedLabel(_ label: String, isDefault: Bool) -> String {
    isDefault ? "\(label) (Default)" : label
  }

  private func syncAllPickers() {
    teamPopup.removeAllItems()
    let selTeam = NSMenuItem(title: "Select team", action: nil, keyEquivalent: "")
    selTeam.representedObject = ""
    teamPopup.menu?.addItem(selTeam)
    for team in teams {
      let item = NSMenuItem(title: defaultAnnotatedLabel(team.label, isDefault: team.id == store.linearIssueCreateDefaultTeamID), action: nil, keyEquivalent: "")
      item.representedObject = team.id
      teamPopup.menu?.addItem(item)
    }
    if let idx = teamPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == issue.team }) {
      teamPopup.selectItem(at: idx)
    }

    let statusItems = statusOptions.map { state -> ColoredMenuPickerItem in
      let style = AppKitUI.linearStatusStyle(for: state)
      let isDefault = state.id == store.linearIssueCreateDefaultStateID && issue.team == store.linearIssueCreateDefaultTeamID
      return ColoredMenuPickerItem(
        tag: state.id,
        title: defaultAnnotatedLabel(state.name, isDefault: isDefault),
        symbolName: style.symbol,
        color: style.color
      )
    }
    statusPopup.configure(items: statusItems, selectedTag: issue.state)
    statusPopup.isEnabled = !statusItems.isEmpty

    let prioItems = LinearPriorityOption.allCases.map { p -> ColoredMenuPickerItem in
      let style = AppKitUI.linearPriorityStyle(for: p.value)
      return ColoredMenuPickerItem(
        tag: String(p.value),
        title: defaultAnnotatedLabel(p.label, isDefault: p.value == store.linearIssueCreateDefaultPriority),
        symbolName: style.symbol,
        color: style.color
      )
    }
    priorityPopup.configure(items: prioItems, selectedTag: String(issue.priority ?? 0))

    assigneePopup.removeAllItems()
    let me = NSMenuItem(title: "Me (self)", action: nil, keyEquivalent: "")
    me.representedObject = "self"
    assigneePopup.menu?.addItem(me)
    let none = NSMenuItem(title: "No assignee", action: nil, keyEquivalent: "")
    none.representedObject = ""
    assigneePopup.menu?.addItem(none)
    for user in assignees {
      let item = NSMenuItem(title: user.label, action: nil, keyEquivalent: "")
      item.representedObject = user.id
      assigneePopup.menu?.addItem(item)
    }
    if let idx = assigneePopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == issue.assignee }) {
      assigneePopup.selectItem(at: idx)
    }

    estimatePopup.removeAllItems()
    let noEst = NSMenuItem(title: "None", action: nil, keyEquivalent: "")
    noEst.representedObject = -1
    estimatePopup.menu?.addItem(noEst)
    for opt in estimateOptions {
      let item = NSMenuItem(title: opt.label, action: nil, keyEquivalent: "")
      item.representedObject = opt.value
      estimatePopup.menu?.addItem(item)
    }
    let currentEst = issue.estimate ?? -1
    if let idx = estimatePopup.itemArray.firstIndex(where: { ($0.representedObject as? Int) == currentEst }) {
      estimatePopup.selectItem(at: idx)
    }
    estimatePopup.isEnabled = !estimateOptions.isEmpty

    projectPopup.removeAllItems()
    let noProj = NSMenuItem(title: "None", action: nil, keyEquivalent: "")
    noProj.representedObject = ""
    projectPopup.menu?.addItem(noProj)
    for proj in projectOptions {
      let item = NSMenuItem(title: defaultAnnotatedLabel(proj.label, isDefault: proj.id == store.linearIssueCreateDefaultProjectID), action: nil, keyEquivalent: "")
      item.representedObject = proj.id
      projectPopup.menu?.addItem(item)
    }
    if let idx = projectPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == issue.project }) {
      projectPopup.selectItem(at: idx)
    }

    milestonePopup.removeAllItems()
    let noMile = NSMenuItem(title: "None", action: nil, keyEquivalent: "")
    noMile.representedObject = ""
    milestonePopup.menu?.addItem(noMile)
    for ms in milestones {
      let item = NSMenuItem(title: ms.label, action: nil, keyEquivalent: "")
      item.representedObject = ms.id
      milestonePopup.menu?.addItem(item)
    }
    if let idx = milestonePopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == issue.milestone }) {
      milestonePopup.selectItem(at: idx)
    }
    milestonePopup.isEnabled = !issue.project.isEmpty

    cyclePopup.removeAllItems()
    let noCycle = NSMenuItem(title: "None", action: nil, keyEquivalent: "")
    noCycle.representedObject = ""
    cyclePopup.menu?.addItem(noCycle)
    for cyc in cycles {
      let item = NSMenuItem(title: cyc.label, action: nil, keyEquivalent: "")
      item.representedObject = cyc.id
      cyclePopup.menu?.addItem(item)
    }
    if let idx = cyclePopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == issue.cycle }) {
      cyclePopup.selectItem(at: idx)
    }

    let labelItems = [ColoredMenuPickerItem(tag: "", title: "None", symbolName: nil, color: .secondaryLabelColor)]
      + labels.map { l in
        ColoredMenuPickerItem(
          tag: l.id,
          title: defaultAnnotatedLabel(l.label, isDefault: l.id == store.linearIssueCreateDefaultLabelID),
          symbolName: "circle.fill",
          color: NSColor(linearHex: l.color)
        )
      }
    labelPopup.configure(items: labelItems, selectedTag: issue.label)
  }

  private func rebuildDueDateControl(openImmediately: Bool) {
    for sub in dueDateHost.subviews { sub.removeFromSuperview() }
    if let dueDate = issue.dueDate {
      let control = CalendarDatePickerFieldControl(
        date: dueDate,
        fieldIdentifier: "linearEditor.dueDate",
        calendarIdentifier: "linearEditor.dueDate.calendar",
        removeIdentifier: "linearEditor.dueDate.remove",
        removeHelp: "Remove due date",
        onDateChange: { [weak self] picked in
          self?.issue.dueDate = picked
        },
        onRemove: { [weak self] in
          self?.issue.dueDate = nil
          self?.rebuildDueDateControl(openImmediately: false)
        }
      )
      dueDateHost.addSubview(control)
      NSLayoutConstraint.activate([
        control.topAnchor.constraint(equalTo: dueDateHost.topAnchor),
        control.bottomAnchor.constraint(equalTo: dueDateHost.bottomAnchor),
        control.leadingAnchor.constraint(equalTo: dueDateHost.leadingAnchor),
        control.trailingAnchor.constraint(equalTo: dueDateHost.trailingAnchor),
      ])
      if openImmediately {
        DispatchQueue.main.async { control.presentCalendarPopover() }
      }
    } else {
      let addBtn = ClosureButton(
        image: AppKitUI.symbolImage("calendar", pointSize: 12) ?? NSImage(),
        title: "Add due date"
      ) { [weak self] in
        self?.issue.dueDate = Calendar.autoupdatingCurrent.startOfDay(for: Date())
        self?.rebuildDueDateControl(openImmediately: true)
      }
      addBtn.setAccessibilityIdentifier("linearEditor.dueDate.add")
      dueDateHost.addSubview(addBtn)
      NSLayoutConstraint.activate([
        addBtn.topAnchor.constraint(equalTo: dueDateHost.topAnchor),
        addBtn.bottomAnchor.constraint(equalTo: dueDateHost.bottomAnchor),
        addBtn.leadingAnchor.constraint(equalTo: dueDateHost.leadingAnchor),
        addBtn.trailingAnchor.constraint(equalTo: dueDateHost.trailingAnchor),
      ])
    }
  }

  @objc private func teamSelected() {
    issue.team = teamPopup.selectedItem?.representedObject as? String ?? ""
    if !statusOptions.contains(where: { $0.id == issue.state }) {
      issue.state = defaultState(for: selectedTeam)?.id ?? ""
    }
    if !issue.project.isEmpty, !projectOptions.contains(where: { $0.id == issue.project }) {
      issue.project = ""
    }
    if let est = issue.estimate, !estimateOptions.contains(where: { $0.value == est }) {
      issue.estimate = nil
    }
    syncAllPickers()
    updateControls()
    Task {
      await loadTeamExtras()
      syncAllPickers()
    }
  }

  @objc private func assigneeSelected() {
    issue.assignee = assigneePopup.selectedItem?.representedObject as? String ?? ""
  }

  @objc private func estimateSelected() {
    let val = estimatePopup.selectedItem?.representedObject as? Int ?? -1
    issue.estimate = val == -1 ? nil : val
  }

  @objc private func projectSelected() {
    issue.project = projectPopup.selectedItem?.representedObject as? String ?? ""
    syncAllPickers()
    Task {
      await loadMilestones()
      syncAllPickers()
    }
  }

  @objc private func milestoneSelected() {
    issue.milestone = milestonePopup.selectedItem?.representedObject as? String ?? ""
  }

  @objc private func cycleSelected() {
    issue.cycle = cyclePopup.selectedItem?.representedObject as? String ?? ""
  }

  func controlTextDidChange(_ obj: Notification) {
    if obj.object as? NSTextField === titleField {
      issue.title = titleField.stringValue
    } else if obj.object as? NSTextField === parentField {
      issue.parent = parentField.stringValue
    }
    updateControls()
  }

  func textDidChange(_ notification: Notification) {
    issue.description = descriptionView.string
  }

  private var canCreate: Bool {
    !isCreating
      && !issue.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !issue.team.isEmpty
  }

  private func updateControls() {
    if isLoadingOptions {
      loadingSpinner.startAnimation(nil)
    } else {
      loadingSpinner.stopAnimation(nil)
    }
    createButton.title = isCreating ? "Creating..." : "Create"
    createButton.isEnabled = canCreate
  }

  private func loadOptionsIfNeeded() async {
    guard !hasLoadedOptions else { return }
    hasLoadedOptions = true
    isLoadingOptions = true
    updateControls()
    defer {
      isLoadingOptions = false
      updateControls()
    }

    var optionError: String?
    do {
      teams = try await store.linearIssueCreateTeamOptions()
      applyCoreDefaults()
    } catch {
      optionError = error.localizedDescription.compactLine(limit: 160)
    }
    do {
      assignees = try await store.linearIssueCreateAssigneeOptions()
    } catch {
      optionError = optionError ?? error.localizedDescription.compactLine(limit: 160)
    }
    do {
      projects = try await store.linearIssueCreateProjectOptions()
    } catch {
      optionError = optionError ?? error.localizedDescription.compactLine(limit: 160)
    }
    await loadTeamExtras()
    await loadMilestones()
    applyOptionDefaults()
    if let optionError {
      errorLabel.stringValue = optionError
      errorLabel.isHidden = false
    }
    syncAllPickers()
  }

  private func applyCoreDefaults() {
    let defaultTeam = teams.first { $0.id == store.linearIssueCreateDefaultTeamID } ?? teams.first
    if let defaultTeam, store.linearIssueCreateDefaultTeamID != defaultTeam.id {
      store.setLinearIssueCreateDefaultTeamID(defaultTeam.id)
    }
    issue.team = defaultTeam?.id ?? ""
    let state = defaultState(for: defaultTeam)
    if let state, store.linearIssueCreateDefaultStateID != state.id {
      store.setLinearIssueCreateDefaultStateID(state.id)
    }
    issue.state = state?.id ?? ""
    let hasValidPrio = LinearPriorityOption.allCases.contains { $0.value == store.linearIssueCreateDefaultPriority }
    if !hasValidPrio {
      store.setLinearIssueCreateDefaultPriority(0)
    }
    issue.priority = hasValidPrio ? store.linearIssueCreateDefaultPriority : 0
  }

  private func applyOptionDefaults() {
    if projectOptions.contains(where: { $0.id == store.linearIssueCreateDefaultProjectID }) {
      issue.project = store.linearIssueCreateDefaultProjectID
    }
    if labels.contains(where: { $0.id == store.linearIssueCreateDefaultLabelID }) {
      issue.label = store.linearIssueCreateDefaultLabelID
    }
  }

  private func defaultState(for team: LinearTeamOption?) -> LinearWorkflowState? {
    guard let team else { return nil }
    if team.id == store.linearIssueCreateDefaultTeamID,
       let configured = team.states.first(where: { $0.id == store.linearIssueCreateDefaultStateID }) {
      return configured
    }
    return team.states.first(where: { $0.type == "unstarted" }) ?? team.states.first
  }

  private func loadTeamExtras() async {
    let teamID = issue.team
    guard !teamID.isEmpty else {
      cycles = []
      labels = []
      issue.cycle = ""
      issue.label = ""
      return
    }
    do {
      let c = try await store.linearIssueCreateCycleOptions(teamID: teamID)
      let l = try await store.linearIssueCreateLabelOptions(teamID: teamID)
      guard issue.team == teamID else { return }
      cycles = c
      labels = l
      if !cycles.contains(where: { $0.id == issue.cycle }) { issue.cycle = "" }
      if !labels.contains(where: { $0.id == issue.label }) { issue.label = "" }
    } catch {
      guard issue.team == teamID else { return }
      cycles = []
      labels = []
      issue.cycle = ""
      issue.label = ""
      if errorLabel.isHidden {
        errorLabel.stringValue = error.localizedDescription.compactLine(limit: 160)
        errorLabel.isHidden = false
      }
    }
  }

  private func loadMilestones() async {
    let projectID = issue.project
    guard !projectID.isEmpty else {
      milestones = []
      issue.milestone = ""
      return
    }
    do {
      let ms = try await store.linearIssueCreateMilestoneOptions(projectID: projectID)
      guard issue.project == projectID else { return }
      milestones = ms
      if !milestones.contains(where: { $0.id == issue.milestone }) { issue.milestone = "" }
    } catch {
      guard issue.project == projectID else { return }
      milestones = []
      issue.milestone = ""
      if errorLabel.isHidden {
        errorLabel.stringValue = error.localizedDescription.compactLine(limit: 160)
        errorLabel.isHidden = false
      }
    }
  }

  private func createIssue() async {
    guard canCreate else { return }
    isCreating = true
    errorLabel.isHidden = true
    updateControls()
    do {
      try await store.createLinearIssue(draft: issue)
      if store.issueCreateMoreEnabled {
        resetDraft()
      } else {
        close()
      }
    } catch {
      errorLabel.stringValue = error.localizedDescription.compactLine(limit: 160)
      errorLabel.isHidden = false
    }
    isCreating = false
    updateControls()
  }

  func windowWillClose(_ notification: Notification) {
    if let token = storeObserverToken {
      store.removeObserver(token)
      storeObserverToken = nil
    }
    onClose()
  }
}
