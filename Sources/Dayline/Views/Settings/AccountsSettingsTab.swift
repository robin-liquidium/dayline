import AppKit
import Foundation

/// Pure AppKit Accounts settings tab (Google, Apple Calendar, Apple Reminders, Linear, GitHub).
@MainActor
final class AccountsSettingsTabController: SettingsTabController {
  private let store: StatusStore
  let view = NSStackView()
  var rootView: NSView { view }

  private var expandedGoogleIDs = Set<UUID>()
  private var isLinearExpanded = false
  private var isGitHubExpanded = false

  init(store: StatusStore) {
    self.store = store
    view.orientation = .vertical
    view.alignment = .leading
    view.spacing = 18
    view.translatesAutoresizingMaskIntoConstraints = false
    refresh()
  }

  func refresh() {
    for sub in view.arrangedSubviews {
      view.removeArrangedSubview(sub)
      sub.removeFromSuperview()
    }

    let sections = [
      buildGoogleSection(),
      buildAppleCalendarSection(),
      buildAppleRemindersSection(),
      buildLinearSection(),
      buildGitHubSection(),
    ].compactMap { $0 }

    for section in sections {
      view.addArrangedSubview(section)
      section.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
    }
  }

  private func buildGoogleSection() -> NSView {
    let section = GroupedFormSectionView(title: "Google", systemImage: "calendar")
    if store.googleAccounts.isEmpty {
      section.addRow(AppKitUI.label("No Google accounts linked", color: .secondaryLabelColor))
    } else {
      for status in store.googleAccounts {
        section.addRow(buildGoogleAccountRow(status))
      }
    }

    let addBtn = ClosureButton(
      image: AppKitUI.symbolImage("plus", pointSize: 12) ?? NSImage(),
      title: "Add Google account"
    ) { [weak self] in
      guard let self else { return }
      Task { await self.store.addGoogleAccount() }
    }
    addBtn.isEnabled = store.canAddGoogleAccount && AuthProvider.google.isConfigured
    addBtn.setAccessibilityIdentifier("settings.account.google.add")
    section.addRow(addBtn)

    if store.isGoogleAuthorizationInProgress {
      let spinner = NSProgressIndicator()
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.startAnimation(nil)
      let label = AppKitUI.label("Finish sign-in in your browser.", font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
      let cancel = ClosureButton(title: "Cancel") { [weak self] in self?.store.cancelConnect(.google) }
      cancel.controlSize = .small
      cancel.setAccessibilityIdentifier("settings.account.google.cancel")
      let row = NSStackView(views: [spinner, label, cancel])
      row.orientation = .horizontal
      row.alignment = .centerY
      row.spacing = 8
      section.addRow(row)
    } else if let error = store.googleAuthorizationError {
      let err = AppKitUI.label(error, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 0)
      err.setAccessibilityIdentifier("settings.account.google.error")
      section.addRow(err)
    }
    return section
  }

  private func buildGoogleAccountRow(_ status: GoogleAccountStatus) -> NSView {
    let isExpanded = expandedGoogleIDs.contains(status.id)
    let vStack = NSStackView()
    vStack.orientation = .vertical
    vStack.alignment = .leading
    vStack.spacing = 8
    vStack.translatesAutoresizingMaskIntoConstraints = false

    let disclosure = ClosureButton(
      image: AppKitUI.symbolImage(isExpanded ? "chevron.down" : "chevron.right", pointSize: 11, color: .secondaryLabelColor) ?? NSImage()
    ) { [weak self] in
      guard let self else { return }
      if self.expandedGoogleIDs.contains(status.id) {
        self.expandedGoogleIDs.remove(status.id)
      } else {
        self.expandedGoogleIDs.insert(status.id)
      }
      self.refresh()
    }
    disclosure.isBordered = false

    let nameLabel = AppKitUI.label(status.account.label, font: .systemFont(ofSize: 13))
    nameLabel.setAccessibilityIdentifier("settings.account.google.\(status.id.uuidString)")
    let detailText: String = if let d = status.detail, !d.isEmpty {
      d
    } else {
      "\(status.account.calendars.filter(\.isEnabled).count) of \(status.account.calendars.count) calendars enabled"
    }
    let detailLabel = AppKitUI.label(detailText, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2)
    let labels = NSStackView(views: [nameLabel, detailLabel])
    labels.orientation = .vertical
    labels.alignment = .leading
    labels.spacing = 2

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

    var trailing: [NSView] = []
    switch status.state {
    case .checking:
      let s = NSProgressIndicator(); s.style = .spinning; s.controlSize = .small; s.startAnimation(nil)
      trailing.append(s)
    case .connecting:
      let s = NSProgressIndicator(); s.style = .spinning; s.controlSize = .small; s.startAnimation(nil)
      trailing.append(s)
      let cancel = ClosureButton(title: "Cancel") { [weak self] in self?.store.cancelConnect(.google) }
      cancel.controlSize = .small
      cancel.setAccessibilityIdentifier("settings.account.google.\(status.id.uuidString).cancel")
      trailing.append(cancel)
    case .disconnected:
      let reconnect = ClosureButton(title: "Reconnect") { [weak self] in
        guard let self else { return }
        Task { await self.store.reconnectGoogleAccount(status.id) }
      }
      reconnect.isEnabled = !store.isGoogleAuthorizationInProgress
      reconnect.setAccessibilityIdentifier("settings.account.google.\(status.id.uuidString).reconnect")
      trailing.append(reconnect)
    case .connected:
      break
    }

    let disconnect = ClosureButton(title: "Disconnect") { [weak self] in
      guard let self else { return }
      Task { await self.store.disconnectGoogleAccount(status.id) }
    }
    disconnect.isEnabled = !store.isGoogleAuthorizationInProgress && status.state != .connecting
    disconnect.setAccessibilityIdentifier("settings.account.google.\(status.id.uuidString).disconnect")
    trailing.append(disconnect)

    let headerRow = NSStackView(views: [disclosure, labels, spacer] + trailing)
    headerRow.orientation = .horizontal
    headerRow.alignment = .centerY
    headerRow.spacing = 8
    vStack.addArrangedSubview(headerRow)
    headerRow.widthAnchor.constraint(equalTo: vStack.widthAnchor).isActive = true

    if isExpanded {
      let bodyStack = NSStackView()
      bodyStack.orientation = .vertical
      bodyStack.alignment = .leading
      bodyStack.spacing = 6
      if status.account.calendars.isEmpty {
        bodyStack.addArrangedSubview(AppKitUI.label("Calendars will appear after this account connects.", font: .systemFont(ofSize: 11), color: .secondaryLabelColor))
      } else {
        for cal in status.account.calendars {
          let title = cal.isPrimary ? "\(cal.name) (Primary)" : cal.name
          let cb = ClosureToggle(title: title, style: .switch, isOn: cal.isEnabled) { [weak self] on in
            self?.store.setGoogleCalendarEnabled(accountID: status.id, calendarID: cal.id, isEnabled: on)
          }
          cb.setAccessibilityIdentifier("settings.account.google.\(status.id.uuidString).calendar.\(cal.id)")
          bodyStack.addArrangedSubview(cb)
        }
      }
      let indented = NSView()
      indented.translatesAutoresizingMaskIntoConstraints = false
      bodyStack.translatesAutoresizingMaskIntoConstraints = false
      indented.addSubview(bodyStack)
      NSLayoutConstraint.activate([
        bodyStack.topAnchor.constraint(equalTo: indented.topAnchor, constant: 2),
        bodyStack.bottomAnchor.constraint(equalTo: indented.bottomAnchor),
        bodyStack.leadingAnchor.constraint(equalTo: indented.leadingAnchor, constant: 24),
        bodyStack.trailingAnchor.constraint(equalTo: indented.trailingAnchor),
      ])
      vStack.addArrangedSubview(indented)
      indented.widthAnchor.constraint(equalTo: vStack.widthAnchor).isActive = true
    }

    return vStack
  }

  private func buildAppleCalendarSection() -> NSView {
    let section = GroupedFormSectionView(title: "Apple Calendar", systemImage: "applelogo")
    if store.appleCalendarConnected {
      if store.appleCalendars.isEmpty {
        section.addRow(AppKitUI.label("No device calendars found", color: .secondaryLabelColor))
      } else {
        for cal in store.appleCalendars {
          section.addRow(buildSourceToggleRow(
            title: cal.title,
            sourceName: cal.sourceName,
            isReadOnly: !cal.allowsModifications,
            isOn: cal.isEnabled,
            identifier: "settings.account.apple.calendar.\(cal.id)"
          ) { [weak self] on in
            self?.store.setAppleCalendarEnabled(cal.id, enabled: on)
          })
        }
      }
      let disconnect = ClosureButton(title: "Disconnect") { [weak self] in
        self?.store.disconnectAppleCalendar()
      }
      disconnect.setAccessibilityIdentifier("settings.account.apple.disconnect")
      section.addRow(disconnect)
    } else if AppleCalendarService.canRequestAccess {
      let connect = ClosureButton(
        image: AppKitUI.symbolImage("plus", pointSize: 12) ?? NSImage(),
        title: "Connect Apple Calendar"
      ) { [weak self] in
        guard let self else { return }
        Task { await self.store.connectAppleCalendar() }
      }
      connect.setAccessibilityIdentifier("settings.account.apple.connect")
      section.addRow(connect)
      if let err = store.appleCalendarError {
        let lbl = AppKitUI.label(err, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 0)
        lbl.setAccessibilityIdentifier("settings.account.apple.error")
        section.addRow(lbl)
      }
    } else {
      section.addRow(AppKitUI.label("Apple Calendar is available in the packaged Dayline app.", color: .secondaryLabelColor))
    }
    return section
  }

  private func buildAppleRemindersSection() -> NSView {
    let section = GroupedFormSectionView(
      title: "Apple Reminders",
      systemImage: "checklist",
      footer: "Only incomplete reminders from enabled lists appear in the Issues section."
    )
    if store.appleRemindersConnected {
      if store.appleReminderLists.isEmpty {
        section.addRow(AppKitUI.label("No Reminders lists found", color: .secondaryLabelColor))
      } else {
        for list in store.appleReminderLists {
          section.addRow(buildSourceToggleRow(
            title: list.title,
            sourceName: list.sourceName,
            isReadOnly: !list.allowsModifications,
            isOn: list.isEnabled,
            identifier: "settings.account.reminders.list.\(list.id)"
          ) { [weak self] on in
            self?.store.setAppleReminderListEnabled(list.id, enabled: on)
          })
        }
      }
      let disconnect = ClosureButton(title: "Disconnect") { [weak self] in
        self?.store.disconnectAppleReminders()
      }
      disconnect.setAccessibilityIdentifier("settings.account.reminders.disconnect")
      section.addRow(disconnect)
    } else if AppleRemindersService.canRequestAccess {
      let inProgress = store.isAppleRemindersAuthorizationInProgress
      let connect = ClosureButton(
        image: AppKitUI.symbolImage(inProgress ? "hourglass" : "plus", pointSize: 12) ?? NSImage(),
        title: inProgress ? "Connecting..." : "Connect Apple Reminders"
      ) { [weak self] in
        guard let self else { return }
        Task { await self.store.connectAppleReminders() }
      }
      connect.isEnabled = !inProgress
      connect.setAccessibilityIdentifier("settings.account.reminders.connect")
      section.addRow(connect)
      if let err = store.appleRemindersError {
        let lbl = AppKitUI.label(err, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 0)
        lbl.setAccessibilityIdentifier("settings.account.reminders.error")
        section.addRow(lbl)
      }
    } else {
      section.addRow(AppKitUI.label("Apple Reminders is available in the packaged Dayline app.", color: .secondaryLabelColor))
    }
    return section
  }

  private func buildSourceToggleRow(
    title: String,
    sourceName: String,
    isReadOnly: Bool,
    isOn: Bool,
    identifier: String,
    onToggle: @escaping (Bool) -> Void
  ) -> NSView {
    let titleRowViews: [NSView] = isReadOnly
      ? [
          AppKitUI.label(title, font: .systemFont(ofSize: 13)),
          AppKitUI.label("Read-only", font: .systemFont(ofSize: 11), color: .secondaryLabelColor),
        ]
      : [AppKitUI.label(title, font: .systemFont(ofSize: 13))]
    let topLine = NSStackView(views: titleRowViews)
    topLine.orientation = .horizontal
    topLine.spacing = 6
    topLine.alignment = .centerY

    let left = NSStackView(views: [topLine, AppKitUI.label(sourceName, font: .systemFont(ofSize: 11), color: .secondaryLabelColor)])
    left.orientation = .vertical
    left.alignment = .leading
    left.spacing = 2

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

    let toggle = ClosureSwitch(isOn: isOn, onToggle: onToggle)
    toggle.setAccessibilityLabel(title)
    toggle.setAccessibilityIdentifier(identifier)

    let row = NSStackView(views: [left, spacer, toggle])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 12
    return row
  }

  private func buildLinearSection() -> NSView? {
    guard let status = store.connectionStatuses.first(where: { $0.provider == .linear }) else { return nil }
    let section = GroupedFormSectionView(title: "Linear", systemImage: "checklist")

    let vStack = NSStackView()
    vStack.orientation = .vertical
    vStack.alignment = .leading
    vStack.spacing = 8
    vStack.setAccessibilityIdentifier("settings.account.linear")

    let disclosure = ClosureButton(
      image: AppKitUI.symbolImage(isLinearExpanded ? "chevron.down" : "chevron.right", pointSize: 11, color: .secondaryLabelColor) ?? NSImage()
    ) { [weak self] in
      self?.isLinearExpanded.toggle()
      self?.refresh()
    }
    disclosure.isBordered = false

    let workspace = !store.linearAccount.workspaceName.isEmpty
      ? store.linearAccount.workspaceName
      : (status.accountLabel ?? "Linear")
    let detail: String
    if status.isConnected {
      let enabled = store.linearAccount.teams.filter(\.isEnabled).count
      let countStr = "\(enabled) of \(store.linearAccount.teams.count) teams enabled"
      detail = store.linearAccount.userLabel.isEmpty ? countStr : "\(store.linearAccount.userLabel) · \(countStr)"
    } else {
      detail = status.detail ?? "Not connected"
    }

    let labels = NSStackView(views: [
      AppKitUI.label(workspace, font: .systemFont(ofSize: 13)),
      AppKitUI.label(detail, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2),
    ])
    labels.orientation = .vertical
    labels.alignment = .leading
    labels.spacing = 2

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

    var trailing: [NSView] = []
    if status.state == .checking {
      let s = NSProgressIndicator(); s.style = .spinning; s.controlSize = .small; s.startAnimation(nil)
      trailing.append(s)
    } else if status.state == .connecting {
      let s = NSProgressIndicator(); s.style = .spinning; s.controlSize = .small; s.startAnimation(nil)
      trailing.append(s)
      let cancel = ClosureButton(title: "Cancel") { [weak self] in self?.store.cancelConnect(.linear) }
      cancel.controlSize = .small
      cancel.setAccessibilityIdentifier("settings.account.linear.cancel")
      trailing.append(cancel)
    } else if status.isConnected {
      trailing.append(ClosureButton(title: "Disconnect") { [weak self] in
        guard let self else { return }
        Task { await self.store.disconnect(.linear) }
      })
    } else {
      let btn = ClosureButton(title: "Connect") { [weak self] in
        guard let self else { return }
        Task { await self.store.connect(.linear) }
      }
      btn.isEnabled = AuthProvider.linear.isConfigured
      trailing.append(btn)
    }

    let headerRow = NSStackView(views: [disclosure, labels, spacer] + trailing)
    headerRow.orientation = .horizontal
    headerRow.alignment = .centerY
    headerRow.spacing = 8
    vStack.addArrangedSubview(headerRow)
    headerRow.widthAnchor.constraint(equalTo: vStack.widthAnchor).isActive = true

    if isLinearExpanded {
      let bodyStack = NSStackView()
      bodyStack.orientation = .vertical
      bodyStack.alignment = .leading
      bodyStack.spacing = 6
      if let err = store.linearTeamError {
        let lbl = AppKitUI.label(err, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 0)
        lbl.setAccessibilityIdentifier("settings.account.linear.teamError")
        bodyStack.addArrangedSubview(lbl)
      }
      if store.linearAccount.teams.isEmpty {
        bodyStack.addArrangedSubview(AppKitUI.label("Teams will appear after this workspace connects.", font: .systemFont(ofSize: 11), color: .secondaryLabelColor))
      } else {
        for team in store.linearAccount.teams {
          let cb = ClosureToggle(title: team.label, style: .switch, isOn: team.isEnabled) { [weak self] on in
            self?.store.setLinearTeamEnabled(teamID: team.id, isEnabled: on)
          }
          cb.setAccessibilityIdentifier("settings.account.linear.team.\(team.id)")
          bodyStack.addArrangedSubview(cb)
        }
      }
      let indented = NSView()
      indented.translatesAutoresizingMaskIntoConstraints = false
      bodyStack.translatesAutoresizingMaskIntoConstraints = false
      indented.addSubview(bodyStack)
      NSLayoutConstraint.activate([
        bodyStack.topAnchor.constraint(equalTo: indented.topAnchor, constant: 2),
        bodyStack.bottomAnchor.constraint(equalTo: indented.bottomAnchor),
        bodyStack.leadingAnchor.constraint(equalTo: indented.leadingAnchor, constant: 24),
        bodyStack.trailingAnchor.constraint(equalTo: indented.trailingAnchor),
      ])
      vStack.addArrangedSubview(indented)
      indented.widthAnchor.constraint(equalTo: vStack.widthAnchor).isActive = true
    }

    section.addRow(vStack)
    return section
  }

  private func buildGitHubSection() -> NSView? {
    guard let status = store.connectionStatuses.first(where: { $0.provider == .github }) else { return nil }
    let section = GroupedFormSectionView(title: "GitHub", systemImage: "chevron.left.forwardslash.chevron.right")

    let vStack = NSStackView()
    vStack.orientation = .vertical
    vStack.alignment = .leading
    vStack.spacing = 8
    vStack.setAccessibilityIdentifier("settings.account.github")

    let disclosure = ClosureButton(
      image: AppKitUI.symbolImage(isGitHubExpanded ? "chevron.down" : "chevron.right", pointSize: 11, color: .secondaryLabelColor) ?? NSImage()
    ) { [weak self] in
      self?.isGitHubExpanded.toggle()
      self?.refresh()
    }
    disclosure.isBordered = false

    let enabled = store.githubAccount.repositories.filter(\.isEnabled).count
    let detail = status.isConnected
      ? "\(enabled) of \(store.githubAccount.repositories.count) repositories enabled"
      : (status.detail ?? "Not connected")

    let labels = NSStackView(views: [
      AppKitUI.label(status.accountLabel ?? "GitHub", font: .systemFont(ofSize: 13)),
      AppKitUI.label(detail, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2),
    ])
    labels.orientation = .vertical
    labels.alignment = .leading
    labels.spacing = 2

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

    var trailing: [NSView] = []
    if status.state == .checking {
      let s = NSProgressIndicator(); s.style = .spinning; s.controlSize = .small; s.startAnimation(nil)
      trailing.append(s)
    } else if status.state == .connecting {
      let s = NSProgressIndicator(); s.style = .spinning; s.controlSize = .small; s.startAnimation(nil)
      trailing.append(s)
      if let code = store.githubDeviceUserCode {
        trailing.append(CopyCodeControl(code: code, accessibilityIdentifier: "settings.account.github.copyCode"))
      }
      let cancel = ClosureButton(title: "Cancel") { [weak self] in self?.store.cancelConnect(.github) }
      cancel.controlSize = .small
      cancel.setAccessibilityIdentifier("settings.account.github.cancel")
      trailing.append(cancel)
    } else if status.isConnected {
      trailing.append(ClosureButton(title: "Disconnect") { [weak self] in
        guard let self else { return }
        Task { await self.store.disconnect(.github) }
      })
    } else {
      let btn = ClosureButton(title: "Connect") { [weak self] in
        guard let self else { return }
        Task { await self.store.connect(.github) }
      }
      btn.isEnabled = AuthProvider.github.isConfigured
      trailing.append(btn)
    }

    let headerRow = NSStackView(views: [disclosure, labels, spacer] + trailing)
    headerRow.orientation = .horizontal
    headerRow.alignment = .centerY
    headerRow.spacing = 8
    vStack.addArrangedSubview(headerRow)
    headerRow.widthAnchor.constraint(equalTo: vStack.widthAnchor).isActive = true

    if isGitHubExpanded {
      let bodyStack = NSStackView()
      bodyStack.orientation = .vertical
      bodyStack.alignment = .leading
      bodyStack.spacing = 6
      if let err = store.githubRepositoryError {
        let lbl = AppKitUI.label(err, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 0)
        lbl.setAccessibilityIdentifier("settings.account.github.repositoryError")
        bodyStack.addArrangedSubview(lbl)
      }
      if store.githubAccount.repositories.isEmpty {
        bodyStack.addArrangedSubview(AppKitUI.label("Repositories will appear after this account connects.", font: .systemFont(ofSize: 11), color: .secondaryLabelColor))
      } else {
        for repo in store.githubAccount.repositories {
          let cb = ClosureToggle(title: repo.fullName, style: .switch, isOn: repo.isEnabled) { [weak self] on in
            self?.store.setGitHubRepositoryEnabled(fullName: repo.fullName, isEnabled: on)
          }
          cb.setAccessibilityIdentifier("settings.account.github.repository.\(repo.fullName)")
          bodyStack.addArrangedSubview(cb)
        }
      }
      let indented = NSView()
      indented.translatesAutoresizingMaskIntoConstraints = false
      bodyStack.translatesAutoresizingMaskIntoConstraints = false
      indented.addSubview(bodyStack)
      NSLayoutConstraint.activate([
        bodyStack.topAnchor.constraint(equalTo: indented.topAnchor, constant: 2),
        bodyStack.bottomAnchor.constraint(equalTo: indented.bottomAnchor),
        bodyStack.leadingAnchor.constraint(equalTo: indented.leadingAnchor, constant: 24),
        bodyStack.trailingAnchor.constraint(equalTo: indented.trailingAnchor),
      ])
      vStack.addArrangedSubview(indented)
      indented.widthAnchor.constraint(equalTo: vStack.widthAnchor).isActive = true
    }

    section.addRow(vStack)
    return section
  }
}
