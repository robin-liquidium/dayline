import AppKit
import Foundation

/// Presents a borderless full-screen meeting alert above all other content,
/// including other apps' full-screen Spaces. Destroys its panel on dismiss so
/// zero memory or timers remain while no alert is visible.
@MainActor
final class MeetingAlertWindowController {
  static let shared = MeetingAlertWindowController()

  private var panel: AlertPanel?
  private var alertView: MeetingAlertContentView?
  private var tickTimer: Timer?

  private init() {}

  private final class AlertPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var onEscape: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
      onEscape?()
    }
  }

  /// Shows the alert for a meeting, updating the content in place when already visible.
  func show(
    event: CalendarEventItem,
    snoozeMinutes: Int,
    timeZone: TimeZone = .autoupdatingCurrent,
    onJoin: @escaping () -> Void,
    onSnooze: @escaping () -> Void,
    onDismiss: @escaping () -> Void
  ) {
    guard let screen = Self.activeScreen else { return }
    let wasVisible = panel?.isVisible == true

    let content = MeetingAlertContentView(
      event: event,
      snoozeMinutes: snoozeMinutes,
      timeZone: timeZone,
      onJoin: onJoin,
      onSnooze: onSnooze,
      onDismiss: onDismiss
    )
    alertView = content

    let alertPanel: AlertPanel
    if let existing = panel {
      existing.onEscape = onDismiss
      existing.contentView = content
      alertPanel = existing
    } else {
      alertPanel = AlertPanel(
        contentRect: screen.frame,
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: false
      )
      alertPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
      alertPanel.hidesOnDeactivate = false
      alertPanel.isReleasedWhenClosed = false
      alertPanel.isOpaque = false
      alertPanel.backgroundColor = .clear
      alertPanel.hasShadow = false
      alertPanel.onEscape = onDismiss
      alertPanel.contentView = content
      panel = alertPanel
    }

    alertPanel.level = .screenSaver
    alertPanel.setFrame(screen.frame, display: true)
    alertPanel.orderFrontRegardless()
    alertPanel.makeKey()
    startTickTimer()

    if !wasVisible {
      DaylineDiagnostics.record("Meeting alert window appeared", category: .lifecycle)
    }
  }

  /// Dismisses the alert and releases its window, views, and live timer immediately.
  func dismiss() {
    tickTimer?.invalidate()
    tickTimer = nil
    guard let panel else { return }
    let wasVisible = panel.isVisible
    panel.orderOut(nil)
    panel.contentView = nil
    self.panel = nil
    self.alertView = nil
    if wasVisible {
      DaylineDiagnostics.record("Meeting alert window disappeared", category: .lifecycle)
    }
  }

  private func startTickTimer() {
    tickTimer?.invalidate()
    let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.alertView?.refreshClock()
      }
    }
    timer.tolerance = 1
    RunLoop.main.add(timer, forMode: .common)
    tickTimer = timer
  }

  private static var activeScreen: NSScreen? {
    NSScreen.main ?? NSScreen.screens.first
  }
}

/// Pure AppKit zen full-screen meeting alert view.
@MainActor
private final class MeetingAlertContentView: NSView, NSAccessibilityGroup {
  private let event: CalendarEventItem
  private let timeZone: TimeZone
  private let leadLabel = NSTextField(labelWithString: "")
  private let clockLabel = NSTextField(labelWithString: "")
  private let tintOverlay = NSView()

  init(
    event: CalendarEventItem,
    snoozeMinutes: Int,
    timeZone: TimeZone,
    onJoin: @escaping () -> Void,
    onSnooze: @escaping () -> Void,
    onDismiss: @escaping () -> Void
  ) {
    self.event = event
    self.timeZone = timeZone
    super.init(frame: .zero)
    setAccessibilityIdentifier("meetingAlert.view")

    let backdrop = NSVisualEffectView()
    backdrop.material = .underWindowBackground
    backdrop.blendingMode = .behindWindow
    backdrop.state = .active
    backdrop.translatesAutoresizingMaskIntoConstraints = false

    tintOverlay.wantsLayer = true
    tintOverlay.translatesAutoresizingMaskIntoConstraints = false

    addSubview(backdrop)
    addSubview(tintOverlay)
    NSLayoutConstraint.activate([
      backdrop.topAnchor.constraint(equalTo: topAnchor),
      backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),
      backdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
      backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
      tintOverlay.topAnchor.constraint(equalTo: topAnchor),
      tintOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),
      tintOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
      tintOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
    ])

    let wordmark = DaylineWordmarkView(height: 34)
    wordmark.alphaValue = 0.7

    clockLabel.font = Self.roundedFont(size: 24, weight: .medium, monospacedDigits: true)
    clockLabel.textColor = .secondaryLabelColor
    clockLabel.setAccessibilityElement(true)
    clockLabel.setAccessibilityLabel("Current time")
    clockLabel.translatesAutoresizingMaskIntoConstraints = false

    leadLabel.font = Self.roundedFont(size: 20, weight: .medium)
    leadLabel.textColor = .secondaryLabelColor
    leadLabel.alignment = .center
    leadLabel.translatesAutoresizingMaskIntoConstraints = false

    let titleLabel = AppKitUI.label(
      event.title,
      font: Self.roundedFont(size: 60, weight: .semibold),
      color: .labelColor,
      lineLimit: 3,
      alignment: .center
    )

    let rangeLabel = AppKitUI.label(
      DisplayFormatters.eventTimeRange(start: event.startDate, end: event.endDate, timeZone: timeZone),
      font: Self.roundedFont(size: 24, weight: .regular),
      color: .secondaryLabelColor,
      lineLimit: 1,
      alignment: .center
    )

    var actionButtons: [NSView] = []
    if event.openURL != nil || event.calendarURL != nil {
      let joinTitle = event.hasMeetingLink ? "Join Meeting" : "Open Event"
      let joinBtn = ClosureButton(title: joinTitle, onPress: onJoin)
      joinBtn.controlSize = .large
      joinBtn.keyEquivalent = "\r"
      joinBtn.setAccessibilityLabel(joinTitle)
      joinBtn.setAccessibilityIdentifier("meetingAlert.join")
      actionButtons.append(joinBtn)
    }

    let snoozeTitle = "Snooze \(snoozeMinutes) min"
    let snoozeBtn = ClosureButton(title: snoozeTitle, onPress: onSnooze)
    snoozeBtn.controlSize = .large
    snoozeBtn.setAccessibilityLabel(snoozeTitle)
    snoozeBtn.setAccessibilityIdentifier("meetingAlert.snooze")
    actionButtons.append(snoozeBtn)

    let dismissBtn = ClosureButton(title: "Dismiss", onPress: onDismiss)
    dismissBtn.controlSize = .large
    dismissBtn.keyEquivalent = "\u{1b}"
    dismissBtn.setAccessibilityLabel("Dismiss")
    dismissBtn.setAccessibilityIdentifier("meetingAlert.dismiss")
    actionButtons.append(dismissBtn)

    let buttonRow = NSStackView(views: actionButtons)
    buttonRow.orientation = .horizontal
    buttonRow.spacing = 16
    buttonRow.alignment = .centerY
    buttonRow.translatesAutoresizingMaskIntoConstraints = false

    let centerStack = NSStackView(views: [leadLabel, titleLabel, rangeLabel])
    centerStack.orientation = .vertical
    centerStack.alignment = .centerX
    centerStack.spacing = 14
    centerStack.translatesAutoresizingMaskIntoConstraints = false

    addSubview(wordmark)
    addSubview(clockLabel)
    addSubview(centerStack)
    addSubview(buttonRow)

    NSLayoutConstraint.activate([
      wordmark.topAnchor.constraint(equalTo: topAnchor, constant: 48),
      wordmark.centerXAnchor.constraint(equalTo: centerXAnchor),

      clockLabel.topAnchor.constraint(equalTo: topAnchor, constant: 48),
      clockLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -56),

      centerStack.centerXAnchor.constraint(equalTo: centerXAnchor),
      centerStack.centerYAnchor.constraint(equalTo: centerYAnchor),
      centerStack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 80),
      centerStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -80),

      buttonRow.centerXAnchor.constraint(equalTo: centerXAnchor),
      buttonRow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -72),
    ])

    refreshClock()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var wantsUpdateLayer: Bool { true }

  override func updateLayer() {
    super.updateLayer()
    let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    let color: NSColor = isDark ? .black : .white
    tintOverlay.layer?.backgroundColor = color.withAlphaComponent(0.55).cgColor
  }

  func refreshClock(now: Date = Date()) {
    let secondsUntilStart = event.startDate.timeIntervalSince(now)
    if secondsUntilStart > 30 {
      let minutes = max(1, Int(ceil(secondsUntilStart / 60)))
      leadLabel.stringValue = minutes == 1 ? "Starts in 1 minute" : "Starts in \(minutes) minutes"
    } else {
      leadLabel.stringValue = "Starting now"
    }
    let clockText = DisplayFormatters.clockTime(now, timeZone: timeZone)
    clockLabel.stringValue = clockText
    clockLabel.setAccessibilityValue(clockText)
    clockLabel.cell?.setAccessibilityValue(clockText)
  }

  private static func roundedFont(size: CGFloat, weight: NSFont.Weight, monospacedDigits: Bool = false) -> NSFont {
    let base = monospacedDigits
      ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
      : NSFont.systemFont(ofSize: size, weight: weight)
    if let descriptor = base.fontDescriptor.withDesign(.rounded),
       let rounded = NSFont(descriptor: descriptor, size: size) {
      return rounded
    }
    return base
  }
}
