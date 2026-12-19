import AppKit
import Carbon.HIToolbox

// MARK: - Core Layout Helpers

/// Top-down flipped container view for natural AppKit stacking.
class FlippedView: NSView {
  override var isFlipped: Bool { true }
}

/// Flipped clip view so scroll views anchor content to the top-left.
final class FlippedClipView: NSClipView {
  override var isFlipped: Bool { true }
}

/// Scroll view that suppresses horizontal and vertical scrollbars cleanly even
/// when `AppleShowScrollBars=Always` is active in macOS or XCUITest.
final class HiddenScrollerScrollView: NSScrollView {
  /// Optional hook that can intercept and consume scroll-wheel events (e.g. horizontal row swipe).
  var scrollWheelInterceptor: ((NSEvent) -> Bool)?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    drawsBackground = false
    borderType = .noBorder
    hasVerticalScroller = false
    hasHorizontalScroller = false
    autohidesScrollers = true
    horizontalScrollElasticity = .none
    verticalScrollElasticity = .allowed
    let clip = FlippedClipView()
    clip.drawsBackground = false
    contentView = clip
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func scrollWheel(with event: NSEvent) {
    if scrollWheelInterceptor?(event) == true {
      return
    }
    super.scrollWheel(with: event)
  }

  override func tile() {
    super.tile()
    horizontalScroller?.isHidden = true
    verticalScroller?.isHidden = true
  }
}

/// Axis-locking state machine for smooth horizontal swipe-to-reveal inside a vertical scroll view.
/// Isolates gesture disambiguation, rubber-banding, snap velocity, and post-swipe momentum suppression
/// so sloppy diagonal swipes never jitter the vertical list.
struct SwipeRevealGestureEngine {
  enum Axis: Equatable {
    case undecided
    case horizontal
    case vertical
  }

  enum Action: Equatable {
    /// Forward the scroll event to the enclosing vertical `NSScrollView`.
    case forwardToScrollView(closeRevealed: Bool)
    /// Swallow the event (e.g. undecided deadzone jitter or post-horizontal momentum).
    case swallow
    /// Update the active swipeable row's offset live during finger tracking.
    case track(offset: CGFloat)
    /// Animate the active swipeable row to its final resting offset (`0` or `revealWidth`).
    case finish(targetOffset: CGFloat)
  }

  let revealWidth: CGFloat
  private(set) var axis: Axis = .undecided
  private(set) var lastLockedAxis: Axis = .undecided
  private var accumX: CGFloat = 0
  private var accumY: CGFloat = 0
  private var dragStartOffset: CGFloat = 0
  private var dragTotalX: CGFloat = 0
  private var lastDeltaX: CGFloat = 0
  private var lastMovementTimestamp: TimeInterval = 0

  /// Deadzone before locking gesture direction (points).
  private let lockDistance: CGFloat = 4.5
  /// Horizontal-to-vertical ratio threshold (~54 deg cone) so natural left swipes win cleanly.
  private let horizontalBiasRatio: CGFloat = 0.72
  /// Fraction of `revealWidth` required to snap open without a fast flick.
  private let openThresholdFraction: CGFloat = 0.35
  /// Final deltaX velocity threshold for quick flick open/close.
  private let flickVelocityThreshold: CGFloat = 2.2
  /// Maximum age (seconds) for a movement sample to count as a release flick.
  private let flickRecencyWindow: TimeInterval = 0.08

  init(revealWidth: CGFloat = 52) {
    self.revealWidth = revealWidth
  }

  mutating func reset() {
    axis = .undecided
    lastLockedAxis = .undecided
    accumX = 0
    accumY = 0
    dragStartOffset = 0
    dragTotalX = 0
    lastDeltaX = 0
    lastMovementTimestamp = 0
  }

  /// Applies gentle rubber-band damping beyond `[0, revealWidth]`.
  func rubberBandOffset(for rawOffset: CGFloat) -> CGFloat {
    if rawOffset <= 0 { return 0 }
    if rawOffset <= revealWidth { return rawOffset }
    let over = rawOffset - revealWidth
    return revealWidth + min(14, over * 0.28)
  }

  /// Processes one scroll-wheel event and returns the action to perform.
  mutating func handle(
    deltaX: CGFloat,
    deltaY: CGFloat,
    phase: NSEvent.Phase,
    momentumPhase: NSEvent.Phase,
    timestamp: TimeInterval,
    hasTargetRow: Bool,
    currentRowOffset: CGFloat,
    hasAnyRevealedRow: Bool
  ) -> Action {
    // 1. Momentum phase after fingers lift: swallow completely if the gesture was horizontal.
    if !momentumPhase.isEmpty {
      if lastLockedAxis == .horizontal {
        if momentumPhase.contains(.ended) || momentumPhase.contains(.cancelled) {
          lastLockedAxis = .undecided
        }
        return .swallow
      }
      return .forwardToScrollView(closeRevealed: false)
    }

    // 2. Discrete scroll wheel / synthetic test scroll (no trackpad phases).
    if phase.isEmpty {
      if hasTargetRow && abs(deltaX) > abs(deltaY) && abs(deltaX) > 0.5 {
        let target: CGFloat = deltaX < 0 ? revealWidth : 0
        return .finish(targetOffset: target)
      }
      return .forwardToScrollView(closeRevealed: hasAnyRevealedRow && abs(deltaY) > 0.5)
    }

    // 3. Fingers touched trackpad: reset state and let NSScrollView halt any active vertical momentum.
    if phase.contains(.mayBegin) {
      axis = .undecided
      accumX = 0
      accumY = 0
      dragTotalX = 0
      lastDeltaX = 0
      lastMovementTimestamp = 0
      return .forwardToScrollView(closeRevealed: false)
    }

    if phase.contains(.began) {
      axis = .undecided
      accumX = 0
      accumY = 0
      dragStartOffset = currentRowOffset
      dragTotalX = 0
      lastDeltaX = 0
      lastMovementTimestamp = 0
    }

    // 4. Gesture ended or cancelled.
    if phase.contains(.ended) || phase.contains(.cancelled) {
      let wasHorizontal = (axis == .horizontal)
      axis = .undecided
      accumX = 0
      accumY = 0
      if wasHorizontal {
        let hasFreshFlick = lastMovementTimestamp > 0 && (timestamp - lastMovementTimestamp) <= flickRecencyWindow
        let effectiveFlickX = hasFreshFlick ? lastDeltaX : 0
        let shouldOpen: Bool
        if phase.contains(.cancelled) {
          shouldOpen = currentRowOffset >= revealWidth * 0.5
        } else if effectiveFlickX < -flickVelocityThreshold {
          shouldOpen = true
        } else if effectiveFlickX > flickVelocityThreshold {
          shouldOpen = false
        } else {
          shouldOpen = currentRowOffset >= revealWidth * openThresholdFraction
        }
        return .finish(targetOffset: shouldOpen ? revealWidth : 0)
      }
      return .forwardToScrollView(closeRevealed: false)
    }

    // 5. Active movement (.began / .changed).
    switch axis {
    case .vertical:
      return .forwardToScrollView(closeRevealed: false)

    case .horizontal:
      dragTotalX += deltaX
      if abs(deltaX) > 0.1 {
        lastDeltaX = deltaX
        lastMovementTimestamp = timestamp
      } else if lastMovementTimestamp > 0 && (timestamp - lastMovementTimestamp) > flickRecencyWindow {
        lastDeltaX = 0
      }
      return .track(offset: rubberBandOffset(for: dragStartOffset - dragTotalX))

    case .undecided:
      accumX += deltaX
      accumY += deltaY

      guard hasTargetRow else {
        if abs(accumX) >= 3 || abs(accumY) >= 3 {
          axis = .vertical
          lastLockedAxis = .vertical
          return .forwardToScrollView(closeRevealed: hasAnyRevealedRow)
        }
        return .forwardToScrollView(closeRevealed: false)
      }

      if hypot(accumX, accumY) < lockDistance {
        return .swallow
      }

      let isHorizontalIntent = abs(accumX) >= abs(accumY) * horizontalBiasRatio
      let hasHorizontalMeaning = accumX < 0 || currentRowOffset > 0
      if isHorizontalIntent && hasHorizontalMeaning {
        axis = .horizontal
        lastLockedAxis = .horizontal
        dragStartOffset = currentRowOffset
        dragTotalX = accumX
        lastDeltaX = abs(deltaX) > 0.1 ? deltaX : accumX
        lastMovementTimestamp = timestamp
        return .track(offset: rubberBandOffset(for: dragStartOffset - dragTotalX))
      }

      axis = .vertical
      lastLockedAxis = .vertical
      return .forwardToScrollView(closeRevealed: hasAnyRevealedRow)
    }
  }
}

// MARK: - SF Symbols & Typography

enum AppKitUI {
  private struct SymbolCacheKey: Hashable {
    let name: String
    let pointSizeTenths: Int
    let weightRaw: CGFloat
  }

  private struct TintedSymbolCacheKey: Hashable {
    let symbol: SymbolCacheKey
    let color: NSColor
  }

  @MainActor
  private static var templateSymbolCache: [SymbolCacheKey: NSImage] = [:]

  @MainActor
  private static var tintedSymbolCache: [TintedSymbolCacheKey: NSImage] = [:]

  @MainActor
  static func symbolImage(
    _ name: String,
    pointSize: CGFloat = 13,
    weight: NSFont.Weight = .regular,
    color: NSColor? = nil
  ) -> NSImage? {
    let key = SymbolCacheKey(
      name: name,
      pointSizeTenths: Int((pointSize * 10).rounded()),
      weightRaw: weight.rawValue
    )
    let configured: NSImage
    if let cached = templateSymbolCache[key] {
      configured = cached
    } else {
      guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
        return nil
      }
      let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
      let styled = base.withSymbolConfiguration(config) ?? base
      styled.isTemplate = true
      if templateSymbolCache.count > 128 {
        templateSymbolCache.removeAll(keepingCapacity: true)
      }
      templateSymbolCache[key] = styled
      configured = styled
    }
    guard let color else {
      return configured
    }
    let tintedKey = TintedSymbolCacheKey(symbol: key, color: color)
    if let cachedTinted = tintedSymbolCache[tintedKey] {
      return cachedTinted
    }
    // Preserve monochrome SF Symbol cutouts (e.g. play.circle.fill, exclamationmark.square.fill)
    // by tinting the template alpha mask instead of using 1-color paletteColors (which fills cutouts).
    let size = configured.size
    guard size.width > 0, size.height > 0 else { return configured }
    let tinted = NSImage(size: size, flipped: false) { rect in
      configured.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
      color.setFill()
      rect.fill(using: .sourceAtop)
      return true
    }
    tinted.isTemplate = false
    if tintedSymbolCache.count > 256 {
      tintedSymbolCache.removeAll(keepingCapacity: true)
    }
    tintedSymbolCache[tintedKey] = tinted
    return tinted
  }

  static func label(
    _ text: String,
    font: NSFont = .systemFont(ofSize: 13),
    color: NSColor = .labelColor,
    lineLimit: Int = 1,
    alignment: NSTextAlignment = .left
  ) -> NSTextField {
    let field = lineLimit == 1
      ? NSTextField(labelWithString: text)
      : NSTextField(wrappingLabelWithString: text)
    field.font = font
    field.textColor = color
    field.alignment = alignment
    field.maximumNumberOfLines = lineLimit
    field.lineBreakMode = lineLimit == 1 ? .byTruncatingTail : .byWordWrapping
    field.cell?.truncatesLastVisibleLine = true
    if lineLimit != 1 {
      field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    field.translatesAutoresizingMaskIntoConstraints = false
    return field
  }

  static func separator() -> NSBox {
    let box = NSBox()
    box.boxType = .separator
    box.translatesAutoresizingMaskIntoConstraints = false
    return box
  }

  static func confirmDestructiveAction(
    title: String,
    message: String,
    confirmationLabel: String,
    action: @escaping () -> Void
  ) {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = message
    alert.addButton(withTitle: confirmationLabel)
    alert.addButton(withTitle: "Cancel")
    // Ensure confirmation alerts appear cleanly above menu bar NSPopover windows.
    alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
    if alert.runModal() == .alertFirstButtonReturn {
      action()
    }
  }

  static func linearStatusStyle(for state: LinearWorkflowState) -> (symbol: String, color: NSColor) {
    switch state.type {
    case "completed": ("checkmark.circle.fill", .systemBlue)
    case "started": ("play.circle.fill", .systemYellow)
    case "canceled": ("xmark.circle.fill", .systemRed)
    case "backlog": ("ellipsis.circle", .secondaryLabelColor)
    default: ("circle", .secondaryLabelColor)
    }
  }

  static func linearStatusStyle(stateName: String) -> (symbol: String, color: NSColor) {
    let state = stateName.lowercased()
    if state.contains("progress") { return ("play.circle.fill", .systemYellow) }
    if state.contains("review") { return ("checkmark.circle.fill", .systemGreen) }
    if state.contains("done") || state.contains("complete") { return ("checkmark.circle.fill", .systemBlue) }
    if state.contains("cancel") { return ("xmark.circle.fill", .systemRed) }
    if state.contains("backlog") { return ("ellipsis.circle", .secondaryLabelColor) }
    return ("circle", .secondaryLabelColor)
  }

  static func linearPriorityStyle(for priority: Int) -> (symbol: String, color: NSColor) {
    switch priority {
    case 1: ("exclamationmark.square.fill", .systemOrange)
    case 2: ("arrow.up.circle.fill", .systemOrange)
    case 3: ("equal.circle.fill", .systemYellow)
    case 4: ("arrow.down.circle.fill", .secondaryLabelColor)
    default: ("ellipsis.circle", .secondaryLabelColor)
    }
  }

  static func reminderPriorityStyle(for priority: AppleReminderPriority) -> (symbol: String, color: NSColor) {
    switch priority {
    case .high: ("exclamationmark.circle.fill", .systemOrange)
    case .medium: ("equal.circle.fill", .systemYellow)
    case .low: ("arrow.down.circle.fill", .secondaryLabelColor)
    case .none: ("ellipsis.circle", .secondaryLabelColor)
    }
  }
}

// MARK: - Closure Buttons & Hover Highlights

/// Borderless hover-highlighted button used across the menu chrome and pickers.
final class HoverButton: NSButton {
  var onPress: (() -> Void)?
  var onHoverChanged: ((Bool) -> Void)?
  var cornerRadius: CGFloat = 8
  var hoverFillColor: NSColor = NSColor.labelColor.withAlphaComponent(0.06)
  var customInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
  private var trackingArea: NSTrackingArea?
  private(set) var isHovered = false {
    didSet {
      guard oldValue != isHovered else { return }
      needsDisplay = true
      onHoverChanged?(isHovered)
    }
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    title = ""
    imagePosition = .imageOnly
    isBordered = false
    bezelStyle = .regularSquare
    setButtonType(.momentaryChange)
    wantsLayer = true
    layer?.cornerRadius = cornerRadius
    target = self
    action = #selector(handlePress)
    translatesAutoresizingMaskIntoConstraints = false
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var intrinsicContentSize: NSSize {
    let base = super.intrinsicContentSize
    return NSSize(
      width: base.width + customInsets.left + customInsets.right,
      height: base.height + customInsets.top + customInsets.bottom
    )
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingArea { removeTrackingArea(trackingArea) }
    let area = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(area)
    trackingArea = area
  }

  override func mouseEntered(with event: NSEvent) {
    super.mouseEntered(with: event)
    isHovered = true
  }

  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    isHovered = false
  }

  override func updateLayer() {
    super.updateLayer()
    layer?.cornerRadius = cornerRadius
    if isHovered && isEnabled {
      layer?.backgroundColor = hoverFillColor.cgColor
    } else {
      layer?.backgroundColor = NSColor.clear.cgColor
    }
  }

  override var wantsUpdateLayer: Bool { true }

  @objc private func handlePress() {
    onPress?()
  }
}

/// Standard push button with a closure handler.
final class ClosureButton: NSButton {
  var onPress: (() -> Void)?

  convenience init(title: String, onPress: @escaping () -> Void) {
    self.init(frame: .zero)
    self.title = title
    self.onPress = onPress
    bezelStyle = .rounded
    target = self
    action = #selector(handlePress)
    translatesAutoresizingMaskIntoConstraints = false
  }

  convenience init(image: NSImage, title: String = "", onPress: @escaping () -> Void) {
    self.init(frame: .zero)
    self.image = image
    self.title = title
    self.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
    self.onPress = onPress
    bezelStyle = .rounded
    target = self
    action = #selector(handlePress)
    translatesAutoresizingMaskIntoConstraints = false
  }

  @objc private func handlePress() {
    onPress?()
  }
}

/// Standard switch/checkbox control with a closure handler.
final class ClosureToggle: NSButton {
  var onToggle: ((Bool) -> Void)?

  convenience init(title: String, style: NSButton.ButtonType = .switch, isOn: Bool, onToggle: @escaping (Bool) -> Void) {
    self.init(frame: .zero)
    self.title = title
    self.setButtonType(style)
    self.state = isOn ? .on : .off
    self.onToggle = onToggle
    target = self
    action = #selector(handleToggle)
    translatesAutoresizingMaskIntoConstraints = false
  }

  @objc private func handleToggle() {
    onToggle?(state == .on)
  }
}

/// Native macOS NSSwitch with closure callback.
final class ClosureSwitch: NSSwitch {
  var onToggle: ((Bool) -> Void)?

  convenience init(isOn: Bool, onToggle: @escaping (Bool) -> Void) {
    self.init(frame: .zero)
    self.state = isOn ? .on : .off
    self.onToggle = onToggle
    controlSize = .small
    target = self
    action = #selector(handleToggle)
    translatesAutoresizingMaskIntoConstraints = false
  }

  @objc private func handleToggle() {
    onToggle?(state == .on)
  }
}

// MARK: - Wordmark

/// Vector Dayline wordmark rendered from `DaylineWordmark.pdf` (or plain `"Dev"` label).
final class DaylineWordmarkView: NSView {
  private static let cachedWordmarkImage: NSImage? = {
    guard let url = Bundle.main.url(forResource: "DaylineWordmark", withExtension: "pdf"),
          let image = NSImage(contentsOf: url) else {
      return nil
    }
    image.isTemplate = true
    return image
  }()

  init(height: CGFloat = 22, textOverride: String? = nil) {
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
    setAccessibilityLabel(textOverride ?? "Dayline")

    if let textOverride {
      let label = AppKitUI.label(
        textOverride,
        font: NSFont.systemFont(ofSize: height * 0.8, weight: .semibold),
        color: .labelColor
      )
      addSubview(label)
      NSLayoutConstraint.activate([
        label.leadingAnchor.constraint(equalTo: leadingAnchor),
        label.trailingAnchor.constraint(equalTo: trailingAnchor),
        label.topAnchor.constraint(equalTo: topAnchor),
        label.bottomAnchor.constraint(equalTo: bottomAnchor),
      ])
    } else if let image = Self.cachedWordmarkImage {
      let imageView = NSImageView(image: image)
      imageView.imageScaling = .scaleProportionallyDown
      imageView.contentTintColor = .labelColor
      imageView.translatesAutoresizingMaskIntoConstraints = false
      addSubview(imageView)
      let aspect = image.size.height > 0 ? image.size.width / image.size.height : 3.5
      NSLayoutConstraint.activate([
        imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
        imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
        imageView.topAnchor.constraint(equalTo: topAnchor),
        imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
        imageView.heightAnchor.constraint(equalToConstant: height),
        imageView.widthAnchor.constraint(equalToConstant: ceil(height * aspect)),
      ])
    } else {
      let label = AppKitUI.label("Dayline", font: .systemFont(ofSize: height * 0.8, weight: .semibold))
      addSubview(label)
      NSLayoutConstraint.activate([
        label.leadingAnchor.constraint(equalTo: leadingAnchor),
        label.trailingAnchor.constraint(equalTo: trailingAnchor),
        label.topAnchor.constraint(equalTo: topAnchor),
        label.bottomAnchor.constraint(equalTo: bottomAnchor),
      ])
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
}

// MARK: - Segmented Capsule Switcher

/// Capsule tab switcher matching Dayline's compact rounded pill tabs.
final class SegmentedCapsuleSwitcher<Item: Hashable>: NSView {
  struct Segment {
    let item: Item
    let title: String
    let accessibilityLabel: String
    let identifier: String
  }

  private let stack = NSStackView()
  private var buttons: [(Item, SegmentPillButton)] = []
  private let onSelect: (Item) -> Void
  private var activeItem: Item

  init(segments: [Segment], active: Item, onSelect: @escaping (Item) -> Void) {
    self.activeItem = active
    self.onSelect = onSelect
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    wantsLayer = true

    stack.orientation = .horizontal
    stack.spacing = 2
    stack.alignment = .centerY
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
      stack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
    ])

    for segment in segments {
      let button = SegmentPillButton(title: segment.title)
      button.setAccessibilityLabel(segment.accessibilityLabel)
      button.setAccessibilityIdentifier(segment.identifier)
      button.isSelectedSegment = (segment.item == active)
      button.onPress = { [weak self] in
        self?.select(segment.item)
      }
      stack.addArrangedSubview(button)
      buttons.append((segment.item, button))
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var wantsUpdateLayer: Bool { true }

  override func updateLayer() {
    super.updateLayer()
    layer?.cornerRadius = bounds.height / 2
    layer?.cornerCurve = .continuous
    layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
  }

  override func layout() {
    super.layout()
    layer?.cornerRadius = bounds.height / 2
  }

  func setActive(_ item: Item) {
    activeItem = item
    for (candidate, button) in buttons {
      button.isSelectedSegment = (candidate == item)
    }
  }

  private func select(_ item: Item) {
    guard item != activeItem else { return }
    setActive(item)
    onSelect(item)
  }
}

private final class SegmentPillButton: NSButton {
  var onPress: (() -> Void)?
  var isSelectedSegment = false {
    didSet {
      updateAppearance()
    }
  }
  private let labelText: String
  private let labelField: NSTextField
  private var glassBackground: NSView?

  init(title: String) {
    self.labelText = title
    self.labelField = AppKitUI.label(title, font: .systemFont(ofSize: 11, weight: .medium), color: .secondaryLabelColor, alignment: .center)
    super.init(frame: .zero)
    self.title = ""
    isBordered = false
    bezelStyle = .regularSquare
    setButtonType(.momentaryChange)
    wantsLayer = true
    target = self
    action = #selector(handlePress)
    translatesAutoresizingMaskIntoConstraints = false

    if #available(macOS 26, *) {
      let glass = NSGlassEffectView()
      glass.style = .regular
      glass.translatesAutoresizingMaskIntoConstraints = false
      glass.isHidden = true
      addSubview(glass)
      NSLayoutConstraint.activate([
        glass.leadingAnchor.constraint(equalTo: leadingAnchor),
        glass.trailingAnchor.constraint(equalTo: trailingAnchor),
        glass.topAnchor.constraint(equalTo: topAnchor),
        glass.bottomAnchor.constraint(equalTo: bottomAnchor),
      ])
      glassBackground = glass
    }

    addSubview(labelField)
    NSLayoutConstraint.activate([
      labelField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
      labelField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
      labelField.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])

    updateAppearance()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var intrinsicContentSize: NSSize {
    let textSize = labelField.intrinsicContentSize
    return NSSize(width: ceil(textSize.width) + 22, height: 22)
  }

  override var wantsUpdateLayer: Bool { true }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !isHidden, alphaValue > 0 else { return nil }
    let local = convert(point, from: superview)
    return bounds.contains(local) ? self : nil
  }

  override func updateLayer() {
    super.updateLayer()
    layer?.cornerRadius = bounds.height / 2
    layer?.cornerCurve = .continuous
    if glassBackground != nil {
      layer?.backgroundColor = NSColor.clear.cgColor
      layer?.borderWidth = 0
    } else if isSelectedSegment {
      layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
      layer?.borderWidth = 0.5
      layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.18).cgColor
    } else {
      layer?.backgroundColor = NSColor.clear.cgColor
      layer?.borderWidth = 0
    }
  }

  override func layout() {
    super.layout()
    layer?.cornerRadius = bounds.height / 2
    if #available(macOS 26, *), let glass = glassBackground as? NSGlassEffectView {
      glass.cornerRadius = bounds.height / 2
    }
  }

  private func updateAppearance() {
    glassBackground?.isHidden = !isSelectedSegment
    labelField.textColor = isSelectedSegment ? .labelColor : .secondaryLabelColor
    setAccessibilityTitle(labelText)
    setAccessibilitySelected(isSelectedSegment)
    needsDisplay = true
  }

  @objc private func handlePress() {
    onPress?()
  }
}

// MARK: - Colored PopUp Picker

struct ColoredMenuPickerItem: Identifiable, Equatable {
  let tag: String
  let title: String
  let symbolName: String?
  let color: NSColor

  var id: String { tag }
}

/// Native `NSPopUpButton` whose menu items render colored SF Symbols.
final class ColoredPopUpButton: NSPopUpButton {
  var onSelectionChange: ((String) -> Void)?
  private var items: [ColoredMenuPickerItem] = []

  init(items: [ColoredMenuPickerItem] = [], selectedTag: String = "", onSelectionChange: ((String) -> Void)? = nil) {
    self.onSelectionChange = onSelectionChange
    super.init(frame: .zero, pullsDown: false)
    translatesAutoresizingMaskIntoConstraints = false
    controlSize = .regular
    target = self
    action = #selector(handleSelection)
    configure(items: items, selectedTag: selectedTag)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(items: [ColoredMenuPickerItem], selectedTag: String) {
    self.items = items
    removeAllItems()
    let menu = NSMenu()
    for item in items {
      let menuItem = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
      menuItem.representedObject = item.tag
      if let symbolName = item.symbolName {
        menuItem.image = AppKitUI.symbolImage(symbolName, pointSize: 13, weight: .medium, color: item.color)
      }
      menu.addItem(menuItem)
    }
    self.menu = menu
    if let index = items.firstIndex(where: { $0.tag == selectedTag }) {
      selectItem(at: index)
    } else if !items.isEmpty {
      selectItem(at: 0)
    }
  }

  var selectedTag: String? {
    selectedItem?.representedObject as? String
  }

  @objc private func handleSelection() {
    guard let tag = selectedTag else { return }
    onSelectionChange?(tag)
  }
}

// MARK: - Calendar Date Picker Field

/// Textual date button that opens a graphical `NSDatePicker` popover, with optional remove button.
final class CalendarDatePickerFieldControl: NSView, NSPopoverDelegate {
  var date: Date {
    didSet { updateDateButtonTitle() }
  }
  var onDateChange: ((Date) -> Void)?
  var onRemove: (() -> Void)?

  private let dateButton: ClosureButton
  private var removeButton: ClosureButton?
  private var popover: NSPopover?
  private let calendarIdentifier: String

  private static let displayFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateStyle = .medium
    f.timeStyle = .none
    return f
  }()

  init(
    date: Date,
    fieldIdentifier: String,
    calendarIdentifier: String,
    removeIdentifier: String? = nil,
    removeHelp: String = "Remove due date",
    onDateChange: @escaping (Date) -> Void,
    onRemove: (() -> Void)? = nil
  ) {
    self.date = date
    self.calendarIdentifier = calendarIdentifier
    self.onDateChange = onDateChange
    self.onRemove = onRemove
    self.dateButton = ClosureButton(title: Self.displayFormatter.string(from: date), onPress: {})
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false

    dateButton.setAccessibilityIdentifier(fieldIdentifier)
    dateButton.onPress = { [weak self] in
      self?.toggleCalendarPopover()
    }

    var views: [NSView] = [dateButton]
    if let onRemove {
      let remove = ClosureButton(
        image: AppKitUI.symbolImage("xmark.circle.fill", pointSize: 13, color: .secondaryLabelColor) ?? NSImage(),
        onPress: { [weak self] in
          self?.popover?.close()
          onRemove()
        }
      )
      remove.isBordered = false
      remove.toolTip = removeHelp
      remove.setAccessibilityLabel(removeHelp)
      if let removeIdentifier {
        remove.setAccessibilityIdentifier(removeIdentifier)
      }
      self.removeButton = remove
      views.append(remove)
    }

    let stack = NSStackView(views: views)
    stack.orientation = .horizontal
    stack.spacing = 6
    stack.alignment = .centerY
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor),
      stack.topAnchor.constraint(equalTo: topAnchor),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func presentCalendarPopover() {
    if popover?.isShown == true { return }
    toggleCalendarPopover()
  }

  private func updateDateButtonTitle() {
    dateButton.title = Self.displayFormatter.string(from: date)
  }

  private func toggleCalendarPopover() {
    if let popover, popover.isShown {
      popover.close()
      return
    }
    let vc = GraphicalCalendarPopoverController(
      date: date,
      calendarIdentifier: calendarIdentifier,
      onChange: { [weak self] newDate in
        guard let self else { return }
        self.date = newDate
        self.onDateChange?(newDate)
        self.popover?.close()
      }
    )
    let pop = NSPopover()
    pop.behavior = .transient
    pop.contentViewController = vc
    pop.delegate = self
    popover = pop
    pop.show(relativeTo: dateButton.bounds, of: dateButton, preferredEdge: .maxY)
  }

  func popoverDidClose(_ notification: Notification) {
    popover?.contentViewController = nil
    popover = nil
  }
}

private final class GraphicalCalendarPopoverController: NSViewController {
  private let initialDate: Date
  private let calendarIdentifier: String
  private let onChange: (Date) -> Void
  private let picker = NSDatePicker()

  init(date: Date, calendarIdentifier: String, onChange: @escaping (Date) -> Void) {
    self.initialDate = date
    self.calendarIdentifier = calendarIdentifier
    self.onChange = onChange
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func loadView() {
    let container = NSView()
    picker.datePickerStyle = .clockAndCalendar
    picker.datePickerElements = .yearMonthDay
    picker.dateValue = initialDate
    picker.target = self
    picker.action = #selector(datePicked)
    picker.setAccessibilityIdentifier(calendarIdentifier)
    picker.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(picker)
    NSLayoutConstraint.activate([
      picker.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
      picker.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
      picker.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
      picker.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
    ])
    view = container
  }

  @objc private func datePicked() {
    onChange(picker.dateValue)
  }
}

// MARK: - Copy Code Button

/// Button that copies the GitHub device confirmation code to the pasteboard.
final class CopyCodeControl: NSButton {
  private let code: String
  private var resetTask: Task<Void, Never>?

  init(code: String, accessibilityIdentifier: String, controlSize: NSControl.ControlSize = .small) {
    self.code = code
    super.init(frame: .zero)
    bezelStyle = .rounded
    self.controlSize = controlSize
    font = .monospacedSystemFont(ofSize: 11, weight: .regular)
    imagePosition = .imageLeading
    toolTip = "Copy code"
    setAccessibilityLabel("Copy code \(code)")
    setAccessibilityIdentifier(accessibilityIdentifier)
    target = self
    action = #selector(copyCode)
    translatesAutoresizingMaskIntoConstraints = false
    setCopied(false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  deinit {
    resetTask?.cancel()
  }

  private func setCopied(_ copied: Bool) {
    title = code
    image = AppKitUI.symbolImage(copied ? "checkmark" : "doc.on.doc", pointSize: 11, weight: .regular)
  }

  @objc private func copyCode() {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(code, forType: .string)
    setCopied(true)
    resetTask?.cancel()
    resetTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(1.5))
      guard !Task.isCancelled else { return }
      self?.setCopied(false)
    }
  }
}

// MARK: - Shortcut Recorder Control

/// Native AppKit global shortcut recorder matching Dayline's accessibility contract.
final class ShortcutRecorderControl: NSView {
  private var shortcut: GlobalShortcut
  private let defaultShortcut: GlobalShortcut
  private let onRecord: (GlobalShortcut) -> Void

  private let recordButton = NSButton()
  private let auxiliaryButton = NSButton()
  private let captureView = ShortcutCaptureNSView()
  private var isRecording = false

  init(
    shortcut: GlobalShortcut,
    defaultShortcut: GlobalShortcut,
    accessibilityLabel: String,
    identifier: String,
    onRecord: @escaping (GlobalShortcut) -> Void
  ) {
    self.shortcut = shortcut
    self.defaultShortcut = defaultShortcut
    self.onRecord = onRecord
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    setAccessibilityIdentifier(identifier)

    recordButton.bezelStyle = .rounded
    recordButton.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    recordButton.target = self
    recordButton.action = #selector(toggleRecording)
    recordButton.setAccessibilityLabel(accessibilityLabel)
    recordButton.translatesAutoresizingMaskIntoConstraints = false

    auxiliaryButton.bezelStyle = .rounded
    auxiliaryButton.target = self
    auxiliaryButton.action = #selector(auxiliaryTapped)
    auxiliaryButton.translatesAutoresizingMaskIntoConstraints = false

    captureView.translatesAutoresizingMaskIntoConstraints = false
    captureView.setAccessibilityElement(false)
    captureView.onKeyDown = { [weak self] event in
      self?.handleKeyDown(event)
    }

    let stack = NSStackView(views: [recordButton, auxiliaryButton])
    stack.orientation = .horizontal
    stack.spacing = 8
    stack.alignment = .centerY
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    addSubview(captureView)

    NSLayoutConstraint.activate([
      recordButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
      stack.leadingAnchor.constraint(equalTo: leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor),
      stack.topAnchor.constraint(equalTo: topAnchor),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor),
      captureView.widthAnchor.constraint(equalToConstant: 0),
      captureView.heightAnchor.constraint(equalToConstant: 0),
    ])

    updateDisplay()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func updateShortcut(_ newShortcut: GlobalShortcut) {
    shortcut = newShortcut
    updateDisplay()
  }

  private func updateDisplay() {
    let display = isRecording ? "Type shortcut…" : shortcut.displayString
    recordButton.title = display
    recordButton.setAccessibilityValue(isRecording ? "Recording" : shortcut.displayString)
    recordButton.setAccessibilityHelp(
      isRecording ? "Type the new shortcut, or press Escape to cancel" : "Record a new shortcut"
    )
    recordButton.toolTip = isRecording ? "Press Escape to cancel" : "Click to record a shortcut"
    captureView.isRecording = isRecording

    if isRecording {
      auxiliaryButton.title = "Cancel"
      auxiliaryButton.isHidden = false
    } else if shortcut != defaultShortcut {
      auxiliaryButton.title = "Reset"
      auxiliaryButton.isHidden = false
    } else {
      auxiliaryButton.isHidden = true
    }
  }

  @objc private func toggleRecording() {
    isRecording.toggle()
    updateDisplay()
  }

  @objc private func auxiliaryTapped() {
    if isRecording {
      isRecording = false
      updateDisplay()
    } else {
      onRecord(defaultShortcut)
    }
  }

  private func handleKeyDown(_ event: NSEvent) {
    if event.keyCode == UInt16(kVK_Escape) {
      isRecording = false
      updateDisplay()
    } else if let recorded = GlobalShortcut(event: event) {
      isRecording = false
      updateDisplay()
      onRecord(recorded)
    }
  }
}

final class ShortcutCaptureNSView: NSView {
  var onKeyDown: ((NSEvent) -> Void)?
  var isRecording = false {
    didSet {
      guard oldValue != isRecording else { return }
      updateFirstResponder()
    }
  }

  override var acceptsFirstResponder: Bool { isRecording }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    updateFirstResponder()
  }

  private func updateFirstResponder() {
    if isRecording {
      window?.makeFirstResponder(self)
    } else if window?.firstResponder === self {
      window?.makeFirstResponder(nil)
    }
  }

  override func keyDown(with event: NSEvent) {
    guard isRecording else {
      super.keyDown(with: event)
      return
    }
    onKeyDown?(event)
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard isRecording else { return super.performKeyEquivalent(with: event) }
    keyDown(with: event)
    return true
  }
}

// MARK: - Grouped Settings / Form Card Builder

/// Native-looking grouped form section with icon header, rounded card rows, and optional footer.
final class GroupedFormSectionView: NSView {
  private let rowsStack = NSStackView()
  private let card = NSView()

  init(title: String, systemImage: String, footer: String? = nil, footerView: NSView? = nil) {
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false

    let headerIcon = NSImageView()
    headerIcon.image = AppKitUI.symbolImage(systemImage, pointSize: 12, weight: .semibold, color: .secondaryLabelColor)
    headerIcon.translatesAutoresizingMaskIntoConstraints = false

    let headerLabel = AppKitUI.label(title, font: .systemFont(ofSize: 12, weight: .semibold), color: .secondaryLabelColor)
    let headerRow = NSStackView(views: [headerIcon, headerLabel])
    headerRow.orientation = .horizontal
    headerRow.spacing = 6
    headerRow.alignment = .centerY
    headerRow.translatesAutoresizingMaskIntoConstraints = false

    card.wantsLayer = true
    card.translatesAutoresizingMaskIntoConstraints = false

    rowsStack.orientation = .vertical
    rowsStack.alignment = .leading
    rowsStack.spacing = 0
    rowsStack.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(rowsStack)

    NSLayoutConstraint.activate([
      rowsStack.topAnchor.constraint(equalTo: card.topAnchor),
      rowsStack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
      rowsStack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
      rowsStack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
    ])

    let outer = NSStackView(views: [headerRow, card])
    outer.orientation = .vertical
    outer.alignment = .leading
    outer.spacing = 6
    outer.translatesAutoresizingMaskIntoConstraints = false

    if let footerView {
      outer.addArrangedSubview(footerView)
      footerView.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
    } else if let footer, !footer.isEmpty {
      let footerField = AppKitUI.label(footer, font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 0)
      outer.addArrangedSubview(footerField)
      footerField.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
    }

    addSubview(outer)
    NSLayoutConstraint.activate([
      outer.topAnchor.constraint(equalTo: topAnchor),
      outer.bottomAnchor.constraint(equalTo: bottomAnchor),
      outer.leadingAnchor.constraint(equalTo: leadingAnchor),
      outer.trailingAnchor.constraint(equalTo: trailingAnchor),
      card.widthAnchor.constraint(equalTo: outer.widthAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var wantsUpdateLayer: Bool { true }

  override func updateLayer() {
    super.updateLayer()
    card.layer?.cornerRadius = 10
    card.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.55).cgColor
    card.layer?.borderWidth = 0.5
    card.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.5).cgColor
  }

  func addRow(_ rowView: NSView, insets: NSEdgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)) {
    if !rowsStack.arrangedSubviews.isEmpty {
      let sep = AppKitUI.separator()
      rowsStack.addArrangedSubview(sep)
      sep.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
    }
    let wrapper = NSView()
    wrapper.translatesAutoresizingMaskIntoConstraints = false
    rowView.translatesAutoresizingMaskIntoConstraints = false
    wrapper.addSubview(rowView)
    NSLayoutConstraint.activate([
      rowView.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: insets.top),
      rowView.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -insets.bottom),
      rowView.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: insets.left),
      rowView.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -insets.right),
    ])
    rowsStack.addArrangedSubview(wrapper)
    wrapper.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
  }

  func addLabeledRow(_ labelText: String, control: NSView) {
    let titleField = AppKitUI.label(labelText, font: .systemFont(ofSize: 13), color: .labelColor)
    titleField.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    spacer.translatesAutoresizingMaskIntoConstraints = false

    let row = NSStackView(views: [titleField, spacer, control])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 12
    addRow(row)
  }

  func addToggleRow(
    _ title: String,
    isOn: Bool,
    isEnabled: Bool = true,
    identifier: String,
    onToggle: @escaping (Bool) -> Void
  ) -> ClosureSwitch {
    let toggle = ClosureSwitch(isOn: isOn, onToggle: onToggle)
    toggle.isEnabled = isEnabled
    toggle.setAccessibilityLabel(title)
    toggle.setAccessibilityIdentifier(identifier)
    addLabeledRow(title, control: toggle)
    return toggle
  }
}
