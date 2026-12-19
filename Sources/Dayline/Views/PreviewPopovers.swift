import AppKit
import Foundation

// MARK: - Preserved Static Helpers (Tested Directly)

enum EventPreviewPopover {
  /// Converts an exclusive all-day end into a display end without preceding the start.
  static func inclusiveAllDayEnd(for event: CalendarEventItem, calendar: Calendar) -> Date {
    DisplayFormatters.inclusiveAllDayEnd(for: event, calendar: calendar)
  }
}

enum AppleReminderPreviewPopover {
  static func safeAttachedURL(_ url: URL?) -> URL? {
    guard let url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
      return nil
    }
    return url
  }
}

// MARK: - Detail Preview Popover Controllers

/// Flipped container exposed as an `AXGroup` so its `accessibilityIdentifier` and
/// all child controls are visible to VoiceOver and XCUITest.
private final class AccessibleGroupFlippedView: FlippedView, NSAccessibilityGroup {}

/// Shared preview card builder for Calendar, Linear, GitHub, and Apple Reminder previews.
private final class PreviewCardViewController: NSViewController {
  private let cardTitle: String
  private let subtitle: String?
  private let cardWidth: CGFloat
  private let accessibilityID: String?
  private let buildContent: (NSStackView) -> Void

  init(
    title: String,
    subtitle: String?,
    width: CGFloat = 300,
    identifier: String? = nil,
    buildContent: @escaping (NSStackView) -> Void
  ) {
    self.cardTitle = title
    self.subtitle = subtitle
    self.cardWidth = width
    self.accessibilityID = identifier
    self.buildContent = buildContent
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func loadView() {
    let root = AccessibleGroupFlippedView()
    root.translatesAutoresizingMaskIntoConstraints = false
    if let accessibilityID {
      root.setAccessibilityIdentifier(accessibilityID)
    }

    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 8
    stack.translatesAutoresizingMaskIntoConstraints = false

    let headerStack = NSStackView()
    headerStack.orientation = .vertical
    headerStack.alignment = .leading
    headerStack.spacing = 2
    headerStack.translatesAutoresizingMaskIntoConstraints = false

    let titleLabel = AppKitUI.label(cardTitle, font: .systemFont(ofSize: 13, weight: .semibold), color: .labelColor, lineLimit: 0)
    headerStack.addArrangedSubview(titleLabel)
    titleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: cardWidth - 24).isActive = true

    if let subtitle, !subtitle.isEmpty {
      let subLabel = AppKitUI.label(subtitle, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2)
      headerStack.addArrangedSubview(subLabel)
      subLabel.widthAnchor.constraint(lessThanOrEqualToConstant: cardWidth - 24).isActive = true
    }

    stack.addArrangedSubview(headerStack)
    let sep = AppKitUI.separator()
    stack.addArrangedSubview(sep)
    sep.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

    buildContent(stack)

    root.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
      stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
      stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
      stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
      root.widthAnchor.constraint(equalToConstant: cardWidth),
    ])

    root.layoutSubtreeIfNeeded()
    let fitted = root.fittingSize
    root.frame = NSRect(origin: .zero, size: NSSize(width: cardWidth, height: fitted.height))
    preferredContentSize = root.frame.size
    view = root
  }
}

@MainActor
private func makePreviewRow(label: String, value: String, systemImage: String, maxLines: Int = 3, width: CGFloat) -> NSView {
  let icon = NSImageView()
  icon.image = AppKitUI.symbolImage(systemImage, pointSize: 12, weight: .regular, color: .secondaryLabelColor)
  icon.translatesAutoresizingMaskIntoConstraints = false
  NSLayoutConstraint.activate([
    icon.widthAnchor.constraint(equalToConstant: 14),
    icon.heightAnchor.constraint(equalToConstant: 14),
  ])

  let keyLabel = AppKitUI.label(label, font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
  keyLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

  let left = NSStackView(views: [icon, keyLabel])
  left.orientation = .horizontal
  left.spacing = 5
  left.alignment = .centerY
  left.setContentHuggingPriority(.required, for: .horizontal)

  let valLabel = AppKitUI.label(value, font: .systemFont(ofSize: 12), color: .labelColor, lineLimit: maxLines, alignment: .right)
  valLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

  let row = NSStackView(views: [left, valLabel])
  row.orientation = .horizontal
  row.alignment = .firstBaseline
  row.spacing = 10
  row.translatesAutoresizingMaskIntoConstraints = false
  row.widthAnchor.constraint(equalToConstant: width - 24).isActive = true
  return row
}

private func makePreviewOpenButton(title: String, url: URL, width: CGFloat) -> NSView {
  let button = ClosureButton(title: title) {
    NSWorkspace.shared.open(url)
  }
  button.controlSize = .small
  button.keyEquivalent = "\r"
  let spacer = NSView()
  spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
  let row = NSStackView(views: [spacer, button])
  row.orientation = .horizontal
  row.translatesAutoresizingMaskIntoConstraints = false
  row.widthAnchor.constraint(equalToConstant: width - 24).isActive = true
  return row
}

private func addMarkdownDescription(to stack: NSStackView, bodyText: String?, width: CGFloat) {
  guard let bodyText, !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
  let sep = AppKitUI.separator()
  stack.addArrangedSubview(sep)
  sep.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

  let header = AppKitUI.label("Description", font: .systemFont(ofSize: 12, weight: .semibold), color: .labelColor)
  stack.addArrangedSubview(header)

  let contentWidth = width - 24
  let textView = MarkdownTextView(style: DaylineMarkdownStyle.configuration(compact: true), isEditable: false)
  textView.setAccessibilityLabel("Issue description")
  textView.setMarkdown(bodyText)
  let fittedHeight = min(max(textView.fittedHeight(forWidth: contentWidth), 24), 260)

  let scrollView = NSScrollView()
  scrollView.drawsBackground = false
  scrollView.borderType = .noBorder
  scrollView.hasVerticalScroller = fittedHeight >= 260
  scrollView.hasHorizontalScroller = false
  scrollView.autohidesScrollers = true
  scrollView.documentView = textView
  scrollView.translatesAutoresizingMaskIntoConstraints = false
  NSLayoutConstraint.activate([
    scrollView.widthAnchor.constraint(equalToConstant: contentWidth),
    scrollView.heightAnchor.constraint(equalToConstant: fittedHeight),
  ])
  stack.addArrangedSubview(scrollView)
}

@MainActor
enum PopoverFactory {
  static func makeEventPreview(event: CalendarEventItem, timeZone: TimeZone) -> NSViewController {
    let width: CGFloat = 300
    return PreviewCardViewController(
      title: event.title,
      subtitle: event.accessibilitySourceLabel,
      width: width,
      identifier: "calendar.preview.\(event.id)"
    ) { stack in
      let timeRange = DisplayFormatters.eventPreviewTimeRange(for: event, timeZone: timeZone)
      stack.addArrangedSubview(makePreviewRow(label: "When", value: timeRange, systemImage: "clock", width: width))
      if let location = event.location, !location.isEmpty {
        stack.addArrangedSubview(makePreviewRow(label: "Where", value: location, systemImage: "mappin", width: width))
      }
      if let openURL = event.openURL {
        stack.addArrangedSubview(makePreviewOpenButton(title: "Open event", url: openURL, width: width))
      } else if let calendarURL = event.calendarURL {
        stack.addArrangedSubview(makePreviewOpenButton(title: "Open in calendar", url: calendarURL, width: width))
      }
    }
  }

  static func makeLinearIssuePreview(issue: LinearIssueItem) -> NSViewController {
    let width: CGFloat = 360
    return PreviewCardViewController(
      title: issue.title,
      subtitle: issue.id,
      width: width,
      identifier: "linear.preview.\(issue.id)"
    ) { stack in
      stack.addArrangedSubview(makePreviewRow(label: "Status", value: issue.stateName, systemImage: "circle.fill", width: width))
      stack.addArrangedSubview(makePreviewRow(label: "Priority", value: issue.priorityLabel, systemImage: "flag", width: width))
      if let assignee = issue.assignee {
        stack.addArrangedSubview(makePreviewRow(label: "Assignee", value: assignee.label, systemImage: "person", width: width))
      }
      if !issue.labels.isEmpty {
        stack.addArrangedSubview(makePreviewRow(label: "Labels", value: issue.labels.map(\.label).joined(separator: ", "), systemImage: "tag", width: width))
      }
      if let projectName = issue.projectName, !projectName.isEmpty {
        stack.addArrangedSubview(makePreviewRow(label: "Project", value: projectName, systemImage: "folder", width: width))
      }
      if let dueDate = issue.dueDate, !dueDate.isEmpty {
        stack.addArrangedSubview(makePreviewRow(label: "Due", value: DisplayFormatters.linearDueDate(dueDate), systemImage: "calendar", width: width))
      }
      if let updatedAt = issue.updatedAt {
        let rel = DisplayFormatters.relative.localizedString(fromTimeInterval: updatedAt.timeIntervalSinceNow)
        stack.addArrangedSubview(makePreviewRow(label: "Updated", value: rel, systemImage: "clock", width: width))
      }
      if let branchName = issue.branchName, !branchName.isEmpty {
        stack.addArrangedSubview(makePreviewRow(label: "Branch", value: branchName, systemImage: "arrow.triangle.branch", width: width))
      }
      addMarkdownDescription(to: stack, bodyText: issue.body, width: width)
      if let url = issue.url {
        stack.addArrangedSubview(makePreviewOpenButton(title: "Open in Linear", url: url, width: width))
      }
    }
  }

  static func makeGitHubIssuePreview(issue: GitHubIssueItem) -> NSViewController {
    let width: CGFloat = 360
    return PreviewCardViewController(
      title: issue.title,
      subtitle: issue.reference,
      width: width,
      identifier: "github.preview.\(issue.id)"
    ) { stack in
      if !issue.assignees.isEmpty {
        stack.addArrangedSubview(makePreviewRow(label: "Assignees", value: issue.assignees.map(\.login).joined(separator: ", "), systemImage: "person", width: width))
      }
      if !issue.labels.isEmpty {
        stack.addArrangedSubview(makePreviewRow(label: "Labels", value: issue.labels.map(\.name).joined(separator: ", "), systemImage: "tag", width: width))
      }
      if let updatedAt = issue.updatedAt {
        let rel = DisplayFormatters.relative.localizedString(fromTimeInterval: updatedAt.timeIntervalSinceNow)
        stack.addArrangedSubview(makePreviewRow(label: "Updated", value: rel, systemImage: "clock", width: width))
      }
      addMarkdownDescription(to: stack, bodyText: issue.body, width: width)
      if let url = issue.url {
        stack.addArrangedSubview(makePreviewOpenButton(title: "Open in GitHub", url: url, width: width))
      }
    }
  }

  static func makeAppleReminderPreview(reminder: AppleReminderItem, timeZone: TimeZone) -> NSViewController {
    let width: CGFloat = 300
    return PreviewCardViewController(
      title: reminder.title,
      subtitle: reminder.listTitle,
      width: width,
      identifier: "reminders.preview.\(reminder.id)"
    ) { stack in
      stack.addArrangedSubview(makePreviewRow(label: "Status", value: "Incomplete", systemImage: "circle", width: width))
      stack.addArrangedSubview(makePreviewRow(label: "Priority", value: reminder.priority.label, systemImage: "flag", width: width))
      if let dueDate = reminder.dueDate {
        stack.addArrangedSubview(makePreviewRow(
          label: "Due",
          value: DisplayFormatters.appleReminderDueDate(dueDate, timeZone: timeZone),
          systemImage: "calendar",
          width: width
        ))
      }
      if reminder.isRecurring {
        stack.addArrangedSubview(makePreviewRow(label: "Repeats", value: "Recurring reminder", systemImage: "repeat", width: width))
      }
      if let updatedAt = reminder.updatedAt {
        let rel = DisplayFormatters.relative.localizedString(fromTimeInterval: updatedAt.timeIntervalSinceNow)
        stack.addArrangedSubview(makePreviewRow(label: "Updated", value: rel, systemImage: "clock", width: width))
      }
      if let notes = reminder.notes, !notes.isEmpty {
        stack.addArrangedSubview(makePreviewRow(label: "Notes", value: notes, systemImage: "text.alignleft", maxLines: 8, width: width))
      }
      if let url = AppleReminderPreviewPopover.safeAttachedURL(reminder.url) {
        stack.addArrangedSubview(makePreviewOpenButton(title: "Open attached URL", url: url, width: width))
      }
    }
  }
}

// MARK: - Picker Popover Controllers

/// One selectable option row inside a picker popover.
private final class PickerOptionRowButton: NSView {
  private let onPress: () -> Void
  private let isDisabled: Bool
  private var trackingArea: NSTrackingArea?
  private var isHovered = false {
    didSet {
      guard oldValue != isHovered else { return }
      needsDisplay = true
    }
  }

  init(
    title: String,
    leadingSymbol: String?,
    leadingColor: NSColor,
    trailingCheckmark: Bool = false,
    isDisabled: Bool,
    accessibilityLabel: String? = nil,
    accessibilityValue: String? = nil,
    accessibilityHint: String? = nil,
    identifier: String? = nil,
    onPress: @escaping () -> Void
  ) {
    self.isDisabled = isDisabled
    self.onPress = onPress
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    wantsLayer = true

    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(accessibilityLabel ?? title)
    if let accessibilityValue { setAccessibilityValue(accessibilityValue) }
    if let accessibilityHint { setAccessibilityHelp(accessibilityHint) }
    if let identifier { setAccessibilityIdentifier(identifier) }
    setAccessibilityEnabled(!isDisabled)

    var subviews: [NSView] = []
    if let leadingSymbol {
      let iv = NSImageView()
      iv.image = AppKitUI.symbolImage(leadingSymbol, pointSize: 13, weight: .regular, color: leadingColor)
      iv.translatesAutoresizingMaskIntoConstraints = false
      NSLayoutConstraint.activate([
        iv.widthAnchor.constraint(equalToConstant: 16),
        iv.heightAnchor.constraint(equalToConstant: 16),
      ])
      subviews.append(iv)
    }

    let label = AppKitUI.label(title, font: .systemFont(ofSize: 13), color: isDisabled ? .secondaryLabelColor : .labelColor)
    subviews.append(label)

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    subviews.append(spacer)

    if trailingCheckmark {
      let check = NSImageView()
      check.image = AppKitUI.symbolImage("checkmark", pointSize: 12, weight: .semibold, color: .secondaryLabelColor)
      check.translatesAutoresizingMaskIntoConstraints = false
      subviews.append(check)
    }

    let stack = NSStackView(views: subviews)
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = 8
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
      stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var wantsUpdateLayer: Bool { true }

  override func updateLayer() {
    super.updateLayer()
    layer?.cornerRadius = 6
    layer?.backgroundColor = (isHovered && !isDisabled)
      ? NSColor.labelColor.withAlphaComponent(0.06).cgColor
      : NSColor.clear.cgColor
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingArea { removeTrackingArea(trackingArea) }
    let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
    addTrackingArea(area)
    trackingArea = area
  }

  override func mouseEntered(with event: NSEvent) {
    isHovered = true
  }

  override func mouseExited(with event: NSEvent) {
    isHovered = false
  }

  override func mouseUp(with event: NSEvent) {
    guard !isDisabled else { return }
    let point = convert(event.locationInWindow, from: nil)
    if bounds.contains(point) {
      onPress()
    }
  }

  override func accessibilityPerformPress() -> Bool {
    guard !isDisabled else { return false }
    onPress()
    return true
  }
}

/// Static-list picker popover (Linear Status/Priority, GitHub Status, Reminder Status/Priority).
final class OptionListPickerViewController: NSViewController {
  struct Option {
    let title: String
    let leadingSymbol: String?
    let leadingColor: NSColor
    let isSelected: Bool
    let isDisabled: Bool
    let accessibilityLabel: String?
    let accessibilityValue: String?
    let accessibilityHint: String?
    let identifier: String?
    let action: () -> Void
  }

  private let heading: String
  private let subtitle: String
  private let options: [Option]
  private let width: CGFloat

  init(heading: String, subtitle: String, width: CGFloat = 240, options: [Option]) {
    self.heading = heading
    self.subtitle = subtitle
    self.width = width
    self.options = options
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func loadView() {
    let root = FlippedView()
    root.translatesAutoresizingMaskIntoConstraints = false

    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 8
    stack.translatesAutoresizingMaskIntoConstraints = false

    stack.addArrangedSubview(AppKitUI.label(heading, font: .systemFont(ofSize: 13, weight: .semibold)))
    let sub = AppKitUI.label(subtitle, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2)
    sub.widthAnchor.constraint(lessThanOrEqualToConstant: width - 24).isActive = true
    stack.addArrangedSubview(sub)

    let sep = AppKitUI.separator()
    stack.addArrangedSubview(sep)
    sep.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

    let rowsStack = NSStackView()
    rowsStack.orientation = .vertical
    rowsStack.alignment = .leading
    rowsStack.spacing = 0
    rowsStack.translatesAutoresizingMaskIntoConstraints = false
    for option in options {
      let row = PickerOptionRowButton(
        title: option.title,
        leadingSymbol: option.leadingSymbol,
        leadingColor: option.leadingColor,
        isDisabled: option.isDisabled,
        accessibilityLabel: option.accessibilityLabel,
        accessibilityValue: option.accessibilityValue,
        accessibilityHint: option.accessibilityHint,
        identifier: option.identifier,
        onPress: option.action
      )
      rowsStack.addArrangedSubview(row)
      row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
    }
    stack.addArrangedSubview(rowsStack)
    rowsStack.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

    root.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
      stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
      stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
      stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
      root.widthAnchor.constraint(equalToConstant: width),
    ])

    root.layoutSubtreeIfNeeded()
    let fitted = root.fittingSize
    root.frame = NSRect(origin: .zero, size: NSSize(width: width, height: fitted.height))
    preferredContentSize = root.frame.size
    view = root
  }
}

/// Async multi-select picker popover for Linear/GitHub labels and assignees.
@MainActor
final class IssueMultiValuePickerViewController: NSViewController {
  enum Kind { case labels, assignees }

  private let store: StatusStore
  private let target: IssueActionTarget
  private let issueTitle: String
  private let kind: Kind
  private let width: CGFloat = 250

  private var labels: [IssueLabelOption] = []
  private var assignees: [IssueAssigneeOption] = []
  private var errorMessage: String?
  private var isLoading = true
  private var observerToken: UUID?

  private let bodyContainer = FlippedView()
  private let rootView = FlippedView()
  private let outerStack = NSStackView()

  init(store: StatusStore, target: IssueActionTarget, title: String, kind: Kind) {
    self.store = store
    self.target = target
    self.issueTitle = title
    self.kind = kind
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  deinit {
    if let token = observerToken {
      let s = store
      Task { @MainActor in s.removeObserver(token) }
    }
  }

  override func loadView() {
    rootView.translatesAutoresizingMaskIntoConstraints = false
    outerStack.orientation = .vertical
    outerStack.alignment = .leading
    outerStack.spacing = 8
    outerStack.translatesAutoresizingMaskIntoConstraints = false

    let heading: String
    if kind == .labels {
      heading = "Change Labels"
    } else if case .linear = target {
      heading = "Change Assignee"
    } else {
      heading = "Change Assignees"
    }

    outerStack.addArrangedSubview(AppKitUI.label(heading, font: .systemFont(ofSize: 13, weight: .semibold)))
    let sub = AppKitUI.label(issueTitle, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2)
    sub.widthAnchor.constraint(lessThanOrEqualToConstant: width - 24).isActive = true
    outerStack.addArrangedSubview(sub)

    let sep = AppKitUI.separator()
    outerStack.addArrangedSubview(sep)
    sep.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true

    bodyContainer.translatesAutoresizingMaskIntoConstraints = false
    outerStack.addArrangedSubview(bodyContainer)
    bodyContainer.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true

    rootView.addSubview(outerStack)
    NSLayoutConstraint.activate([
      outerStack.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 12),
      outerStack.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -12),
      outerStack.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 12),
      outerStack.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -12),
      rootView.widthAnchor.constraint(equalToConstant: width),
    ])

    view = rootView
    rebuildBody()

    observerToken = store.addObserver { [weak self] in
      self?.rebuildBody()
    }

    Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        if self.kind == .labels {
          self.labels = try await self.store.labelOptions(for: self.target)
        } else {
          self.assignees = try await self.store.assigneeOptions(for: self.target)
        }
      } catch {
        self.errorMessage = error.localizedDescription
      }
      self.isLoading = false
      self.rebuildBody()
    }
  }

  private func rebuildBody() {
    let savedScrollY = bodyContainer.subviews
      .compactMap { $0 as? NSScrollView }
      .first?
      .contentView.bounds.origin.y ?? 0
    for sub in bodyContainer.subviews { sub.removeFromSuperview() }

    if let errorMessage {
      let label = AppKitUI.label(errorMessage, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 0)
      bodyContainer.addSubview(label)
      NSLayoutConstraint.activate([
        label.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
        label.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
        label.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
        label.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
      ])
    } else if isLoading {
      let spinner = NSProgressIndicator()
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.startAnimation(nil)
      spinner.translatesAutoresizingMaskIntoConstraints = false
      bodyContainer.addSubview(spinner)
      NSLayoutConstraint.activate([
        spinner.centerXAnchor.constraint(equalTo: bodyContainer.centerXAnchor),
        spinner.topAnchor.constraint(equalTo: bodyContainer.topAnchor, constant: 4),
        spinner.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor, constant: -4),
      ])
    } else if (kind == .labels && labels.isEmpty) || (kind == .assignees && assignees.isEmpty) {
      let empty = AppKitUI.label(
        kind == .labels ? "No labels available" : "No assignees available",
        font: .systemFont(ofSize: 11),
        color: .secondaryLabelColor
      )
      bodyContainer.addSubview(empty)
      NSLayoutConstraint.activate([
        empty.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
        empty.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
        empty.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
        empty.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
      ])
    } else {
      let listStack = NSStackView()
      listStack.orientation = .vertical
      listStack.alignment = .leading
      listStack.spacing = 0
      listStack.translatesAutoresizingMaskIntoConstraints = false

      let isBusy = store.updatingIssueTarget == target
      if kind == .labels {
        let selected = store.selectedLabelIDs(for: target)
        for option in labels {
          let isSelected = selected.contains(option.id)
          let row = PickerOptionRowButton(
            title: option.name,
            leadingSymbol: "circle.fill",
            leadingColor: NSColor(linearHex: option.color),
            trailingCheckmark: isSelected,
            isDisabled: isBusy,
            accessibilityValue: isSelected ? "Selected" : "Not selected",
            identifier: "issue.label.\(option.id)"
          ) { [weak self] in
            guard let self else { return }
            Task { await self.store.toggleLabel(target: self.target, option: option) }
          }
          listStack.addArrangedSubview(row)
          row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }
      } else {
        let selected = store.selectedAssigneeIDs(for: target)
        for option in assignees {
          let isSelected = selected.contains(option.id)
          let row = PickerOptionRowButton(
            title: option.name,
            leadingSymbol: "person",
            leadingColor: .secondaryLabelColor,
            trailingCheckmark: isSelected,
            isDisabled: isBusy,
            accessibilityValue: isSelected ? "Selected" : "Not selected",
            identifier: "issue.assignee.\(option.id)"
          ) { [weak self] in
            guard let self else { return }
            Task { await self.store.toggleAssignee(target: self.target, option: option) }
          }
          listStack.addArrangedSubview(row)
          row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }
      }

      let count = kind == .labels ? labels.count : assignees.count
      let listHeight = min(CGFloat(count) * 32, 280)
      let scroll = HiddenScrollerScrollView()
      scroll.translatesAutoresizingMaskIntoConstraints = false
      let doc = FlippedView()
      doc.translatesAutoresizingMaskIntoConstraints = false
      doc.addSubview(listStack)
      NSLayoutConstraint.activate([
        listStack.topAnchor.constraint(equalTo: doc.topAnchor),
        listStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        listStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
        listStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
        doc.widthAnchor.constraint(equalToConstant: width - 24),
      ])
      scroll.documentView = doc
      bodyContainer.addSubview(scroll)
      NSLayoutConstraint.activate([
        scroll.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
        scroll.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
        scroll.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
        scroll.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
        scroll.heightAnchor.constraint(equalToConstant: listHeight),
      ])
      if savedScrollY > 0 {
        scroll.layoutSubtreeIfNeeded()
        let maxY = max(0, doc.frame.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(savedScrollY, maxY)))
        scroll.reflectScrolledClipView(scroll.contentView)
      }
    }

    rootView.layoutSubtreeIfNeeded()
    let fitted = rootView.fittingSize
    preferredContentSize = NSSize(width: width, height: fitted.height)
  }
}

/// Graphical due date picker popover for Linear issues and Apple Reminders.
@MainActor
final class DueDatePickerPopoverController: NSViewController {
  private let issueTitle: String
  private let initialDate: Date
  private let hasDueDate: Bool
  private let isDisabled: Bool
  private let calendarIdentifier: String
  private let removeIdentifier: String
  private let onSelectDate: (Date) -> Void
  private let onRemove: () -> Void
  private let picker = NSDatePicker()

  init(
    title: String,
    initialDate: Date,
    hasDueDate: Bool,
    isDisabled: Bool,
    calendarIdentifier: String,
    removeIdentifier: String,
    onSelectDate: @escaping (Date) -> Void,
    onRemove: @escaping () -> Void
  ) {
    self.issueTitle = title
    self.initialDate = initialDate
    self.hasDueDate = hasDueDate
    self.isDisabled = isDisabled
    self.calendarIdentifier = calendarIdentifier
    self.removeIdentifier = removeIdentifier
    self.onSelectDate = onSelectDate
    self.onRemove = onRemove
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func loadView() {
    let root = FlippedView()
    root.translatesAutoresizingMaskIntoConstraints = false

    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 8
    stack.translatesAutoresizingMaskIntoConstraints = false

    stack.addArrangedSubview(AppKitUI.label("Change Due Date", font: .systemFont(ofSize: 13, weight: .semibold)))
    let sub = AppKitUI.label(issueTitle, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2)
    stack.addArrangedSubview(sub)

    let sep = AppKitUI.separator()
    stack.addArrangedSubview(sep)
    sep.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

    picker.datePickerStyle = .clockAndCalendar
    picker.datePickerElements = .yearMonthDay
    picker.dateValue = initialDate
    picker.isEnabled = !isDisabled
    picker.target = self
    picker.action = #selector(dateChanged)
    picker.setAccessibilityIdentifier(calendarIdentifier)
    picker.translatesAutoresizingMaskIntoConstraints = false
    stack.addArrangedSubview(picker)

    if hasDueDate {
      let remove = HoverButton()
      remove.title = "Remove due date"
      remove.image = AppKitUI.symbolImage("xmark.circle", pointSize: 11, color: .systemRed)
      remove.imagePosition = .imageLeading
      remove.font = .systemFont(ofSize: 11)
      remove.contentTintColor = .systemRed
      remove.isEnabled = !isDisabled
      remove.setAccessibilityIdentifier(removeIdentifier)
      remove.onPress = onRemove
      stack.addArrangedSubview(remove)
    }

    root.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
      stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
      stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
      stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
    ])

    root.layoutSubtreeIfNeeded()
    let fitted = root.fittingSize
    root.frame = NSRect(origin: .zero, size: fitted)
    preferredContentSize = fitted
    view = root
  }

  @objc private func dateChanged() {
    onSelectDate(picker.dateValue)
  }
}
