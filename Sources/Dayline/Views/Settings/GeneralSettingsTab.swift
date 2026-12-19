import AppKit
import Foundation

/// Pure AppKit General settings tab (startup, refresh, updates, feedback, about).
@MainActor
final class GeneralSettingsTabController: SettingsTabController {
  private let store: StatusStore
  private let updateService: UpdateService
  private let onPresentFeedback: () -> Void

  let view = NSStackView()
  var rootView: NSView { view }
  private let cadenceOptions = [5, 10, 15, 30, 60]

  private var isExportingDiagnostics = false
  private var diagnosticExportStatus: String?
  private var diagnosticExportError: String?

  private var launchToggle: ClosureSwitch!
  private var launchErrorLabel = AppKitUI.label("", font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2)
  private let cadencePopup = NSPopUpButton()
  private var autoUpdatesToggle: ClosureSwitch!
  private var checkUpdatesButton: ClosureButton!
  private var exportDiagnosticsButton: ClosureButton!
  private let diagStatusLabel = AppKitUI.label("", font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2)
  private let diagErrorLabel = AppKitUI.label("", font: .systemFont(ofSize: 11), color: .systemRed, lineLimit: 2)

  init(store: StatusStore, updateService: UpdateService, onPresentFeedback: @escaping () -> Void) {
    self.store = store
    self.updateService = updateService
    self.onPresentFeedback = onPresentFeedback

    view.orientation = .vertical
    view.alignment = .leading
    view.spacing = 18
    view.translatesAutoresizingMaskIntoConstraints = false

    buildUI()
    store.refreshLaunchAtLoginStatus()
    refresh()
  }

  private func buildUI() {
    launchErrorLabel.setAccessibilityIdentifier("settings.launchAtLoginError")
    let generalSection = GroupedFormSectionView(title: "General", systemImage: "gearshape", footerView: launchErrorLabel)
    launchToggle = generalSection.addToggleRow(
      "Launch at login",
      isOn: store.launchAtLoginEnabled,
      identifier: "settings.launchAtLogin"
    ) { [weak self] enabled in
      self?.store.setLaunchAtLoginEnabled(enabled)
    }

    cadencePopup.target = self
    cadencePopup.action = #selector(cadenceSelected)
    cadencePopup.setAccessibilityIdentifier("settings.refreshCadence")
    cadencePopup.translatesAutoresizingMaskIntoConstraints = false
    generalSection.addLabeledRow("Refresh interval", control: cadencePopup)

    let updatesSection = GroupedFormSectionView(
      title: "Updates",
      systemImage: "arrow.triangle.2.circlepath",
      footer: "Automatic updates download in the background and install when you quit Dayline."
    )
    autoUpdatesToggle = updatesSection.addToggleRow(
      "Install updates automatically",
      isOn: updateService.automaticallyInstallsUpdates,
      isEnabled: updateService.isUpdaterAvailable,
      identifier: "settings.automaticUpdates"
    ) { [weak self] enabled in
      self?.updateService.setAutomaticallyInstallsUpdates(enabled)
    }

    checkUpdatesButton = ClosureButton(title: "Check for updates…") { [weak self] in
      self?.updateService.checkForUpdates()
    }
    checkUpdatesButton.setAccessibilityIdentifier("settings.checkForUpdates")
    updatesSection.addRow(checkUpdatesButton)

    let feedbackSection = GroupedFormSectionView(
      title: "Feedback and diagnostics",
      systemImage: "text.bubble",
      footer: "Feedback is submitted anonymously as a public GitHub issue. Manual diagnostic exports stay local; diagnostics are uploaded only when you explicitly include them with feedback."
    )
    let submitBtn = ClosureButton(title: "Submit feedback…") { [weak self] in
      self?.onPresentFeedback()
    }
    submitBtn.setAccessibilityIdentifier("settings.submitFeedback")
    feedbackSection.addRow(submitBtn)

    exportDiagnosticsButton = ClosureButton(title: "Export diagnostics…") { [weak self] in
      guard let self else { return }
      Task { await self.exportDiagnostics() }
    }
    exportDiagnosticsButton.setAccessibilityIdentifier("settings.exportDiagnostics")
    feedbackSection.addRow(exportDiagnosticsButton)

    diagStatusLabel.setAccessibilityIdentifier("settings.diagnosticExportStatus")
    diagErrorLabel.setAccessibilityIdentifier("settings.diagnosticExportError")
    feedbackSection.addRow(diagStatusLabel)
    feedbackSection.addRow(diagErrorLabel)

    let aboutSection = GroupedFormSectionView(title: "About", systemImage: "info.circle")
    let versionField = AppKitUI.label(versionLabel, font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
    versionField.setAccessibilityIdentifier("settings.version")
    aboutSection.addLabeledRow("Version", control: versionField)

    let changelogBtn = ClosureButton(title: "View changelog…") {
      NSWorkspace.shared.open(URL(string: "https://dayline.robin.build/changelog")!)
    }
    changelogBtn.setAccessibilityIdentifier("settings.viewChangelog")
    aboutSection.addRow(changelogBtn)

    for section in [generalSection, updatesSection, feedbackSection, aboutSection] {
      view.addArrangedSubview(section)
      section.widthAnchor.constraint(equalTo: view.widthAnchor).isActive = true
    }
  }

  func refresh() {
    launchToggle.state = store.launchAtLoginEnabled ? .on : .off
    if let err = store.launchAtLoginError, !err.isEmpty {
      launchErrorLabel.stringValue = err
      launchErrorLabel.isHidden = false
    } else {
      launchErrorLabel.isHidden = true
    }

    let options = Array(Set(cadenceOptions + [store.refreshIntervalMinutes])).sorted()
    cadencePopup.removeAllItems()
    for minutes in options {
      let title = minutes == 60 ? "Every hour" : "Every \(minutes) minutes"
      let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      item.representedObject = minutes
      cadencePopup.menu?.addItem(item)
    }
    if let idx = cadencePopup.itemArray.firstIndex(where: { ($0.representedObject as? Int) == store.refreshIntervalMinutes }) {
      cadencePopup.selectItem(at: idx)
    }

    autoUpdatesToggle.state = updateService.automaticallyInstallsUpdates ? .on : .off
    autoUpdatesToggle.isEnabled = updateService.isUpdaterAvailable
    checkUpdatesButton.isEnabled = updateService.canCheckForUpdates

    exportDiagnosticsButton.isEnabled = !isExportingDiagnostics
    diagStatusLabel.stringValue = diagnosticExportStatus ?? ""
    diagStatusLabel.superview?.isHidden = diagnosticExportStatus == nil
    diagErrorLabel.stringValue = diagnosticExportError ?? ""
    diagErrorLabel.superview?.isHidden = diagnosticExportError == nil
  }

  @objc private func cadenceSelected() {
    if let minutes = cadencePopup.selectedItem?.representedObject as? Int {
      store.setRefreshInterval(minutes: minutes)
    }
  }

  private var versionLabel: String {
    let info = Bundle.main.infoDictionary
    let version = info?["CFBundleShortVersionString"] as? String
    let build = info?["CFBundleVersion"] as? String
    switch (version, build) {
    case let (v?, b?): return "\(v) (\(b))"
    case let (v?, nil): return v
    default: return "Unknown"
    }
  }

  private func exportDiagnostics() async {
    guard !isExportingDiagnostics else { return }
    isExportingDiagnostics = true
    diagnosticExportStatus = nil
    diagnosticExportError = nil
    refresh()
    defer {
      isExportingDiagnostics = false
      refresh()
    }
    do {
      if let destination = try await DiagnosticsExporter().export() {
        diagnosticExportStatus = "Saved \(destination.lastPathComponent)"
      }
    } catch {
      diagnosticExportError = error.localizedDescription
      DaylineDiagnostics.record("Diagnostic export failed", category: .feedback)
    }
  }
}
