import AppKit
import Foundation

/// Pure AppKit window controller for creating a GitHub issue through the API.
@MainActor
final class GitHubIssueEditorWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate, NSTextViewDelegate {
  private let store: StatusStore
  private let onClose: () -> Void

  private var titleText = ""
  private var bodyText = ""
  private var repository = ""
  private var assignee = ""
  private var selectedLabel = ""
  private var assignees: [GitHubAssigneeOption] = []
  private var labels: [GitHubLabelOption] = []
  private var isCreating = false
  private var isLoadingOptions = false
  private var storeObserverToken: UUID?

  private let titleField = NSTextField()
  private let repoPopup = NSPopUpButton()
  private let assigneePopup = NSPopUpButton()
  private let labelPopup = ColoredPopUpButton()
  private let bodyView = NSTextView()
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
      contentRect: NSRect(x: 0, y: 0, width: 600, height: 520),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.title = "New GitHub Issue"
    window.identifier = NSUserInterfaceItemIdentifier("githubIssueCreator")
    window.minSize = NSSize(width: 560, height: 460)
    window.isReleasedWhenClosed = false
    super.init(window: window)
    window.delegate = self

    labelPopup.onSelectionChange = { [weak self] tag in
      self?.selectedLabel = tag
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
    resetDraft()

    storeObserverToken = store.addObserver { [weak self] in
      self?.createMoreToggle.state = (self?.store.issueCreateMoreEnabled == true) ? .on : .off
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

  private var enabledRepositories: [GitHubRepository] {
    store.githubAccount.repositories.filter(\.isEnabled)
  }

  private var ownLogin: String? {
    store.connectionStatuses.first(where: { $0.provider == .github })?.accountLabel
  }

  func resetDraft() {
    titleText = ""
    bodyText = ""
    selectedLabel = ""
    assignees = []
    labels = []
    titleField.stringValue = ""
    bodyView.string = ""
    errorLabel.isHidden = true

    let defaultRepo = store.githubIssueCreateDefaultRepo
    let enabled = enabledRepositories.map(\.fullName)
    repository = enabled.contains(defaultRepo) ? defaultRepo : (enabled.first ?? "")
    assignee = ownLogin ?? ""

    syncRepositoryPopup()
    syncAssigneePopup()
    syncLabelPopup()
    updateControls()
    Task { await loadRepositoryOptions() }
  }

  private func buildUI() {
    guard let contentView = window?.contentView else { return }

    titleField.placeholderString = "Issue title"
    titleField.delegate = self
    titleField.setAccessibilityIdentifier("githubEditor.title")
    titleField.translatesAutoresizingMaskIntoConstraints = false
    titleField.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true

    repoPopup.target = self
    repoPopup.action = #selector(repoSelected)
    repoPopup.setAccessibilityIdentifier("githubEditor.repository")
    repoPopup.translatesAutoresizingMaskIntoConstraints = false

    assigneePopup.target = self
    assigneePopup.action = #selector(assigneeSelected)
    assigneePopup.setAccessibilityIdentifier("githubEditor.assignee")
    assigneePopup.translatesAutoresizingMaskIntoConstraints = false

    labelPopup.setAccessibilityIdentifier("githubEditor.labels")

    let issueSection = GroupedFormSectionView(title: "Issue", systemImage: "square.and.pencil")
    issueSection.addLabeledRow("Title", control: titleField)
    issueSection.addLabeledRow("Repository", control: repoPopup)
    issueSection.addLabeledRow("Assignee", control: assigneePopup)
    issueSection.addLabeledRow("Label", control: labelPopup)

    bodyView.font = .systemFont(ofSize: 13)
    bodyView.isRichText = false
    bodyView.allowsUndo = true
    bodyView.drawsBackground = false
    bodyView.delegate = self
    bodyView.isVerticallyResizable = true
    bodyView.isHorizontallyResizable = false
    bodyView.autoresizingMask = [.width]
    bodyView.setAccessibilityIdentifier("githubEditor.body")

    let bodyScroll = NSScrollView()
    bodyScroll.hasVerticalScroller = true
    bodyScroll.hasHorizontalScroller = false
    bodyScroll.autohidesScrollers = true
    bodyScroll.drawsBackground = false
    bodyScroll.borderType = .noBorder
    bodyScroll.documentView = bodyView
    bodyScroll.translatesAutoresizingMaskIntoConstraints = false
    bodyScroll.heightAnchor.constraint(equalToConstant: 120).isActive = true

    let descSection = GroupedFormSectionView(title: "Description", systemImage: "text.alignleft")
    descSection.addRow(bodyScroll)

    let formStack = NSStackView(views: [issueSection, descSection])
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
      issueSection.widthAnchor.constraint(equalTo: formStack.widthAnchor),
      descSection.widthAnchor.constraint(equalTo: formStack.widthAnchor),
    ])
    scroll.documentView = doc

    errorLabel.setAccessibilityIdentifier("githubEditor.error")
    errorLabel.isHidden = true

    let sep = AppKitUI.separator()

    createMoreToggle.toolTip = "Keep this window open and start a fresh issue after creating"
    createMoreToggle.setAccessibilityIdentifier("githubEditor.createMore")

    loadingSpinner.style = .spinning
    loadingSpinner.controlSize = .small
    loadingSpinner.isDisplayedWhenStopped = false
    loadingSpinner.setAccessibilityIdentifier("githubEditor.loading")
    loadingSpinner.translatesAutoresizingMaskIntoConstraints = false

    cancelButton.keyEquivalent = "\u{1b}"
    cancelButton.setAccessibilityIdentifier("githubEditor.cancel")

    createButton.keyEquivalent = "\r"
    createButton.setAccessibilityIdentifier("githubEditor.create")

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

  private func syncRepositoryPopup() {
    repoPopup.removeAllItems()
    let placeholder = NSMenuItem(title: "Select repository", action: nil, keyEquivalent: "")
    placeholder.representedObject = ""
    repoPopup.menu?.addItem(placeholder)
    for repo in enabledRepositories {
      let item = NSMenuItem(title: repo.fullName, action: nil, keyEquivalent: "")
      item.representedObject = repo.fullName
      repoPopup.menu?.addItem(item)
    }
    if let idx = repoPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == repository }) {
      repoPopup.selectItem(at: idx)
    }
  }

  private func syncAssigneePopup() {
    assigneePopup.removeAllItems()
    let noneItem = NSMenuItem(title: "No assignee", action: nil, keyEquivalent: "")
    noneItem.representedObject = ""
    assigneePopup.menu?.addItem(noneItem)
    if let ownLogin {
      let meItem = NSMenuItem(title: "Me (\(ownLogin))", action: nil, keyEquivalent: "")
      meItem.representedObject = ownLogin
      assigneePopup.menu?.addItem(meItem)
    }
    for user in assignees where user.login != ownLogin {
      let item = NSMenuItem(title: user.login, action: nil, keyEquivalent: "")
      item.representedObject = user.login
      assigneePopup.menu?.addItem(item)
    }
    if let idx = assigneePopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == assignee }) {
      assigneePopup.selectItem(at: idx)
    }
    assigneePopup.isEnabled = !repository.isEmpty
  }

  private func syncLabelPopup() {
    let items = [ColoredMenuPickerItem(tag: "", title: "None", symbolName: nil, color: .secondaryLabelColor)]
      + labels.map { label in
        ColoredMenuPickerItem(
          tag: label.name,
          title: label.name,
          symbolName: "circle.fill",
          color: NSColor(linearHex: label.color)
        )
      }
    labelPopup.configure(items: items, selectedTag: selectedLabel)
  }

  @objc private func repoSelected() {
    let picked = repoPopup.selectedItem?.representedObject as? String ?? ""
    guard picked != repository else { return }
    repository = picked
    selectedLabel = ""
    assignee = ""
    assignees = []
    labels = []
    syncAssigneePopup()
    syncLabelPopup()
    updateControls()
    Task { await loadRepositoryOptions() }
  }

  @objc private func assigneeSelected() {
    assignee = assigneePopup.selectedItem?.representedObject as? String ?? ""
  }

  func controlTextDidChange(_ obj: Notification) {
    titleText = titleField.stringValue
    updateControls()
  }

  func textDidChange(_ notification: Notification) {
    bodyText = bodyView.string
  }

  private var canCreate: Bool {
    !isCreating
      && !isLoadingOptions
      && !titleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !repository.isEmpty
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

  private func loadRepositoryOptions() async {
    let targetRepo = repository
    guard !targetRepo.isEmpty else {
      isLoadingOptions = false
      updateControls()
      return
    }
    isLoadingOptions = true
    updateControls()
    defer {
      if repository == targetRepo {
        isLoadingOptions = false
        updateControls()
      }
    }

    do {
      let fetchedAssignees = try await store.githubIssueCreateAssigneeOptions(repoFullName: targetRepo)
      guard repository == targetRepo else { return }
      assignees = fetchedAssignees
      if !assignee.isEmpty, !fetchedAssignees.contains(where: { $0.login == assignee }) {
        assignee = ""
      }
      syncAssigneePopup()
    } catch {
      guard repository == targetRepo else { return }
      assignees = []
      syncAssigneePopup()
      errorLabel.stringValue = error.localizedDescription.compactLine(limit: 160)
      errorLabel.isHidden = false
    }

    do {
      let fetchedLabels = try await store.githubIssueCreateLabelOptions(repoFullName: targetRepo)
      guard repository == targetRepo else { return }
      labels = fetchedLabels
      if !selectedLabel.isEmpty, !fetchedLabels.contains(where: { $0.name == selectedLabel }) {
        selectedLabel = ""
      }
      syncLabelPopup()
    } catch {
      guard repository == targetRepo else { return }
      labels = []
      syncLabelPopup()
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
      try await store.createGitHubIssue(
        repoFullName: repository,
        title: titleText.trimmingCharacters(in: .whitespacesAndNewlines),
        body: bodyText.trimmingCharacters(in: .whitespacesAndNewlines),
        labels: selectedLabel.isEmpty ? [] : [selectedLabel],
        assignees: assignee.isEmpty ? [] : [assignee]
      )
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
