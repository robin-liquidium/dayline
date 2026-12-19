import AppKit
import Foundation

/// Native AppKit sheet controller for submitting anonymous feedback as a public GitHub issue.
@MainActor
final class FeedbackSheetController: NSWindowController, NSTextViewDelegate {
  private let feedbackService = FeedbackService()
  private let onDismiss: () -> Void

  private var category: FeedbackCategory = .bug
  private var isSubmitting = false
  private var submittedIssue: FeedbackIssue?

  private let rootStack = NSStackView()
  private let formContainer = NSView()
  private let submittedContainer = NSView()

  private let categoryControl = NSSegmentedControl()
  private let textView = NSTextView()
  private let systemInfoToggle: ClosureToggle
  private let diagnosticsToggle: ClosureToggle
  private let errorLabel = AppKitUI.label("", font: .systemFont(ofSize: 11), color: .systemRed, lineLimit: 0)
  private let cancelButton: ClosureButton
  private let submitButton: ClosureButton
  private let successLabel = AppKitUI.label("", font: .systemFont(ofSize: 13, weight: .medium), color: .systemGreen, lineLimit: 0)

  private var includesSystemInfo = true
  private var includesDiagnostics = false
  private var submittedIssueURL: URL?

  init(onDismiss: @escaping () -> Void) {
    self.onDismiss = onDismiss
    self.systemInfoToggle = ClosureToggle(title: "Include anonymous app and system information", isOn: true, onToggle: { _ in })
    self.diagnosticsToggle = ClosureToggle(title: "Include diagnostics (logs and crash reports)", isOn: false, onToggle: { _ in })
    self.cancelButton = ClosureButton(title: "Cancel", onPress: {})
    self.submitButton = ClosureButton(title: "Submit", onPress: {})

    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 500, height: 520),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    panel.title = "Submit Feedback"
    panel.isReleasedWhenClosed = false
    super.init(window: panel)

    systemInfoToggle.onToggle = { [weak self] on in self?.includesSystemInfo = on }
    diagnosticsToggle.onToggle = { [weak self] on in self?.includesDiagnostics = on }
    cancelButton.onPress = { [weak self] in
      guard let self, !self.isSubmitting else { return }
      self.dismissSheet()
    }
    submitButton.onPress = { [weak self] in
      guard let self else { return }
      Task { await self.submit() }
    }

    buildUI()
    updateControls()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func buildUI() {
    guard let contentView = window?.contentView else { return }

    let heading = AppKitUI.label("Submit Feedback", font: .systemFont(ofSize: 17, weight: .semibold))

    categoryControl.segmentCount = FeedbackCategory.allCases.count
    categoryControl.segmentStyle = .rounded
    categoryControl.trackingMode = .selectOne
    for (i, cat) in FeedbackCategory.allCases.enumerated() {
      categoryControl.setLabel(cat.label, forSegment: i)
    }
    categoryControl.selectedSegment = 0
    categoryControl.target = self
    categoryControl.action = #selector(categoryChanged)
    categoryControl.setAccessibilityIdentifier("feedback.category")
    categoryControl.translatesAutoresizingMaskIntoConstraints = false

    let prompt = AppKitUI.label("What would you like us to know?", font: .systemFont(ofSize: 13, weight: .semibold))

    textView.font = .systemFont(ofSize: 13)
    textView.isRichText = false
    textView.allowsUndo = true
    textView.drawsBackground = false
    textView.textContainerInset = NSSize(width: 6, height: 6)
    textView.delegate = self
    textView.isVerticallyResizable = true
    textView.isHorizontallyResizable = false
    textView.autoresizingMask = [.width]
    textView.setAccessibilityLabel("Feedback message")
    textView.setAccessibilityIdentifier("feedback.message")

    let textScroll = NSScrollView()
    textScroll.hasVerticalScroller = true
    textScroll.hasHorizontalScroller = false
    textScroll.autohidesScrollers = true
    textScroll.drawsBackground = true
    textScroll.backgroundColor = NSColor.labelColor.withAlphaComponent(0.04)
    textScroll.borderType = .bezelBorder
    textScroll.documentView = textView
    textScroll.translatesAutoresizingMaskIntoConstraints = false
    textScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true

    systemInfoToggle.setAccessibilityIdentifier("feedback.includeSystemInformation")
    let sysCaption = AppKitUI.label(
      "This option includes only the Dayline version, macOS version, and chip type. It does not add your name, device name, IP address, accounts, calendar, Linear data, notes, tokens, or logs.",
      font: .systemFont(ofSize: 11),
      color: .secondaryLabelColor,
      lineLimit: 0
    )

    diagnosticsToggle.setAccessibilityIdentifier("feedback.includeDiagnostics")
    let diagCaption = AppKitUI.label(
      "Creates and uploads a diagnostic ZIP with Dayline's bounded logs and up to five recent macOS crash reports. A public download link is added to the GitHub issue for 30 days. Native crash reports may contain system and device identifiers, loaded-image information, and process metadata.",
      font: .systemFont(ofSize: 11),
      color: .secondaryLabelColor,
      lineLimit: 0
    )

    let warningCaption = AppKitUI.label(
      "Your feedback and anything you choose to include will be posted publicly in the Dayline GitHub repository. Do not include personal or sensitive information.",
      font: .systemFont(ofSize: 11),
      color: .secondaryLabelColor,
      lineLimit: 0
    )

    errorLabel.setAccessibilityIdentifier("feedback.error")
    errorLabel.isHidden = true

    cancelButton.keyEquivalent = "\u{1b}"
    cancelButton.setAccessibilityIdentifier("feedback.cancel")
    submitButton.keyEquivalent = "\r"
    submitButton.setAccessibilityIdentifier("feedback.submit")

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let buttonRow = NSStackView(views: [spacer, cancelButton, submitButton])
    buttonRow.orientation = .horizontal
    buttonRow.spacing = 8
    buttonRow.translatesAutoresizingMaskIntoConstraints = false

    let formStack = NSStackView(views: [
      categoryControl,
      prompt,
      textScroll,
      systemInfoToggle,
      sysCaption,
      diagnosticsToggle,
      diagCaption,
      warningCaption,
      errorLabel,
      buttonRow,
    ])
    formStack.orientation = .vertical
    formStack.alignment = .leading
    formStack.spacing = 10
    formStack.translatesAutoresizingMaskIntoConstraints = false
    formContainer.translatesAutoresizingMaskIntoConstraints = false
    formContainer.addSubview(formStack)
    NSLayoutConstraint.activate([
      formStack.topAnchor.constraint(equalTo: formContainer.topAnchor),
      formStack.bottomAnchor.constraint(equalTo: formContainer.bottomAnchor),
      formStack.leadingAnchor.constraint(equalTo: formContainer.leadingAnchor),
      formStack.trailingAnchor.constraint(equalTo: formContainer.trailingAnchor),
      categoryControl.widthAnchor.constraint(equalTo: formStack.widthAnchor),
      textScroll.widthAnchor.constraint(equalTo: formStack.widthAnchor),
      sysCaption.widthAnchor.constraint(equalTo: formStack.widthAnchor),
      diagCaption.widthAnchor.constraint(equalTo: formStack.widthAnchor),
      warningCaption.widthAnchor.constraint(equalTo: formStack.widthAnchor),
      errorLabel.widthAnchor.constraint(equalTo: formStack.widthAnchor),
      buttonRow.widthAnchor.constraint(equalTo: formStack.widthAnchor),
    ])

    // Submitted view
    successLabel.setAccessibilityIdentifier("feedback.success")
    let subNote = AppKitUI.label(
      "The issue is public, so you can view it on GitHub without signing in.",
      font: .systemFont(ofSize: 12),
      color: .secondaryLabelColor,
      lineLimit: 0
    )
    let viewBtn = ClosureButton(title: "View on GitHub") { [weak self] in
      if let url = self?.submittedIssueURL {
        NSWorkspace.shared.open(url)
      }
    }
    let doneBtn = ClosureButton(title: "Done") { [weak self] in
      self?.dismissSheet()
    }
    doneBtn.keyEquivalent = "\r"
    let doneSpacer = NSView()
    doneSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let doneRow = NSStackView(views: [doneSpacer, viewBtn, doneBtn])
    doneRow.orientation = .horizontal
    doneRow.spacing = 8

    let doneStack = NSStackView(views: [successLabel, subNote, doneRow])
    doneStack.orientation = .vertical
    doneStack.alignment = .leading
    doneStack.spacing = 14
    doneStack.translatesAutoresizingMaskIntoConstraints = false
    submittedContainer.translatesAutoresizingMaskIntoConstraints = false
    submittedContainer.addSubview(doneStack)
    NSLayoutConstraint.activate([
      doneStack.topAnchor.constraint(equalTo: submittedContainer.topAnchor),
      doneStack.leadingAnchor.constraint(equalTo: submittedContainer.leadingAnchor),
      doneStack.trailingAnchor.constraint(equalTo: submittedContainer.trailingAnchor),
      doneStack.bottomAnchor.constraint(lessThanOrEqualTo: submittedContainer.bottomAnchor),
      doneRow.widthAnchor.constraint(equalTo: doneStack.widthAnchor),
    ])
    submittedContainer.isHidden = true

    rootStack.orientation = .vertical
    rootStack.alignment = .leading
    rootStack.spacing = 14
    rootStack.translatesAutoresizingMaskIntoConstraints = false
    rootStack.addArrangedSubview(heading)
    rootStack.addArrangedSubview(formContainer)
    rootStack.addArrangedSubview(submittedContainer)

    contentView.addSubview(rootStack)
    NSLayoutConstraint.activate([
      rootStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 20),
      rootStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -20),
      rootStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
      rootStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
      formContainer.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
      submittedContainer.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
    ])
  }

  @objc private func categoryChanged() {
    let idx = categoryControl.selectedSegment
    if idx >= 0 && idx < FeedbackCategory.allCases.count {
      category = FeedbackCategory.allCases[idx]
    }
  }

  func textDidChange(_ notification: Notification) {
    updateControls()
  }

  private var canSubmit: Bool {
    !isSubmitting && textView.string.trimmingCharacters(in: .whitespacesAndNewlines).count >= 10
  }

  private func updateControls() {
    categoryControl.isEnabled = !isSubmitting
    textView.isEditable = !isSubmitting
    systemInfoToggle.isEnabled = !isSubmitting
    diagnosticsToggle.isEnabled = !isSubmitting
    cancelButton.isEnabled = !isSubmitting
    submitButton.isEnabled = canSubmit
    submitButton.title = isSubmitting ? "Submitting..." : "Submit"
  }

  private func submit() async {
    guard canSubmit else { return }
    isSubmitting = true
    errorLabel.isHidden = true
    updateControls()

    let message = textView.string
    let selectedCategory = category
    let sysInfo = includesSystemInfo
    let includeDiag = includesDiagnostics

    do {
      let diagnosticsArchiveURL = includeDiag
        ? try await DiagnosticsExporter().createFeedbackAttachment()
        : nil
      defer {
        if let diagnosticsArchiveURL {
          try? FileManager.default.removeItem(at: diagnosticsArchiveURL)
        }
      }
      let issue = try await feedbackService.submit(
        category: selectedCategory,
        message: message,
        includeAnonymousSystemInformation: sysInfo,
        diagnosticsArchiveURL: diagnosticsArchiveURL
      )
      DaylineDiagnostics.record(
        includeDiag ? "Feedback submitted with diagnostic archive" : "Feedback submitted without diagnostic archive",
        category: .feedback
      )
      submittedIssue = issue
      submittedIssueURL = issue.issueURL
      successLabel.stringValue = "Thanks — feedback submitted as issue #\(issue.issueNumber)."
      formContainer.isHidden = true
      submittedContainer.isHidden = false
    } catch {
      errorLabel.stringValue = error.localizedDescription
      errorLabel.isHidden = false
    }

    isSubmitting = false
    updateControls()
  }

  private func dismissSheet() {
    if let window, let parent = window.sheetParent {
      parent.endSheet(window)
    } else {
      window?.close()
    }
    onDismiss()
  }
}
