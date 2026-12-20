import AppKit
import Darwin
import Foundation
import QuartzCore

private let workItemRowHeight: CGFloat = 46
private let eventRowHeight: CGFloat = 48
private let compactEventRowHeight: CGFloat = 36
private let destructiveRevealWidth: CGFloat = 52
private let destructiveButtonSize: CGFloat = 30
private let menuWidth: CGFloat = 400

// MARK: - Status Bar Controller (Lazy Native NSPopover Lifecycle)

/// Owns Dayline's `NSStatusItem` and lazily builds/tears down a standard macOS `NSPopover`
/// so it matches native menu bar sheets while dropping idle memory to bare AppKit when closed.
@MainActor
final class StatusMenuController: NSObject, NSPopoverDelegate {
  private let store: StatusStore
  private let updateService: UpdateService
  private let onOpenSettings: () -> Void
  private let onOpenNote: (NoteEditorRequest) -> Void
  private let onOpenLinearCreator: () -> Void
  private let onOpenGitHubCreator: () -> Void
  private let onOpenReminderCreator: () -> Void

  private let statusItem: NSStatusItem
  private var popover: NSPopover?
  private var menuViewController: StatusMenuViewController?
  private var globalClickMonitor: Any?
  private var localClickMonitor: Any?

  init(
    store: StatusStore,
    updateService: UpdateService,
    onOpenSettings: @escaping () -> Void,
    onOpenNote: @escaping (NoteEditorRequest) -> Void,
    onOpenLinearCreator: @escaping () -> Void,
    onOpenGitHubCreator: @escaping () -> Void,
    onOpenReminderCreator: @escaping () -> Void
  ) {
    self.store = store
    self.updateService = updateService
    self.onOpenSettings = onOpenSettings
    self.onOpenNote = onOpenNote
    self.onOpenLinearCreator = onOpenLinearCreator
    self.onOpenGitHubCreator = onOpenGitHubCreator
    self.onOpenReminderCreator = onOpenReminderCreator

    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    statusItem.isVisible = true
    super.init()

    if let button = statusItem.button {
      button.target = self
      button.action = #selector(toggleMenu)
      button.setAccessibilityIdentifier("dayline.menuBarItem")
    }
    updateStatusItemAppearance()
  }

  deinit {
    if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor) }
    if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
  }

  var isMenuOpen: Bool {
    popover?.isShown == true
  }

  /// Builds the menu view hierarchy offscreen for headless unit tests without opening a window.
  func makeMenuViewForTesting() -> NSView {
    makeMenuViewControllerForTesting().view
  }

  /// Builds the live menu view controller offscreen so headless tests can host it in an offscreen
  /// NSWindow with active window coordinates, store observers, and target/action callbacks.
  func makeMenuViewControllerForTesting() -> NSViewController {
    let vc = StatusMenuViewController(
      store: store,
      updateService: updateService,
      onCloseMenu: {},
      onOpenSettings: onOpenSettings,
      onOpenNote: onOpenNote,
      onOpenLinearCreator: onOpenLinearCreator,
      onOpenGitHubCreator: onOpenGitHubCreator,
      onOpenReminderCreator: onOpenReminderCreator,
      onHeightChanged: {}
    )
    _ = vc.view
    vc.attachObserversForTesting()
    return vc
  }

  /// Exposes swipe row hit-testing in window coordinates for headless regression tests.
  static func swipeableRowIdentifierForTesting(
    in menuViewController: NSViewController,
    atWindowPoint windowPoint: NSPoint
  ) -> String? {
    guard let vc = menuViewController as? StatusMenuViewController,
          let row = vc.swipeableRowForTesting(at: windowPoint) else {
      return nil
    }
    return row.accessibilityIdentifier()
  }

  /// Syncs the status bar item's icon/countdown text and accessibility label.
  func updateStatusItemAppearance() {
    guard let button = statusItem.button else { return }
    if let text = store.menuBarEventText {
      button.image = nil
      button.title = text
    } else {
      button.title = ""
      button.image = AppKitUI.symbolImage(store.menuBarSystemImage, pointSize: 14, weight: .regular)
    }
    button.setAccessibilityLabel(store.menuBarAccessibilityLabel)
    button.setAccessibilityIdentifier("dayline.menuBarItem")
  }

  @objc func toggleMenu() {
    if isMenuOpen {
      closeMenu()
    } else {
      openMenu()
    }
  }

  func openMenu() {
    if isMenuOpen {
      popover?.contentViewController?.view.window?.makeKey()
      return
    }
    guard let button = statusItem.button else { return }

    let vc = StatusMenuViewController(
      store: store,
      updateService: updateService,
      onCloseMenu: { [weak self] in self?.closeMenu() },
      onOpenSettings: { [weak self] in
        self?.closeMenu()
        self?.onOpenSettings()
      },
      onOpenNote: { [weak self] request in
        self?.onOpenNote(request)
      },
      onOpenLinearCreator: { [weak self] in
        self?.onOpenLinearCreator()
      },
      onOpenGitHubCreator: { [weak self] in
        self?.onOpenGitHubCreator()
      },
      onOpenReminderCreator: { [weak self] in
        self?.onOpenReminderCreator()
      },
      onHeightChanged: { [weak self] in
        self?.updatePopoverSize()
      }
    )

    let pop = NSPopover()
    pop.behavior = .applicationDefined
    pop.animates = true
    pop.delegate = self
    pop.contentViewController = vc
    pop.contentSize = vc.preferredContentSize

    self.menuViewController = vc
    self.popover = pop

    store.menuDidOpen()
    pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    if let popoverWindow = vc.view.window {
      popoverWindow.makeKey()
      vc.didAppear(in: popoverWindow)
    }
    installDismissMonitors()
    DaylineDiagnostics.record("Menu bar window appeared", category: .menuBar)
  }

  func closeMenu() {
    guard let pop = popover else { return }
    removeDismissMonitors()
    menuViewController?.willDisappear()
    pop.delegate = nil
    pop.close()
    pop.contentViewController = nil
    self.popover = nil
    self.menuViewController = nil
    store.menuDidClose()
    malloc_zone_pressure_relief(nil, 0)
    DaylineDiagnostics.record("Menu bar window disappeared", category: .menuBar)
  }

  func popoverDidClose(_ notification: Notification) {
    closeMenu()
  }

  private func updatePopoverSize() {
    guard let popover, let vc = menuViewController else { return }
    popover.contentSize = vc.preferredContentSize
  }

  private func isPointInsideStatusItem(_ screenPoint: NSPoint) -> Bool {
    guard let button = statusItem.button, let buttonWindow = button.window else { return false }
    let buttonRectInWindow = button.convert(button.bounds, to: nil)
    let buttonRectOnScreen = buttonWindow.convertToScreen(buttonRectInWindow)
    return buttonRectOnScreen.insetBy(dx: -2, dy: -2).contains(screenPoint)
  }

  private func installDismissMonitors() {
    removeDismissMonitors()
    globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
      let clickLocation = NSEvent.mouseLocation
      Task { @MainActor [weak self] in
        guard let self, self.isMenuOpen else { return }
        if NSApp.modalWindow != nil { return }
        if self.isPointInsideStatusItem(clickLocation) { return }
        self.closeMenu()
      }
    }
    localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
      guard let self, self.isMenuOpen else { return event }
      if event.type == .keyDown, event.keyCode == 53 { // Escape
        if self.menuViewController?.dismissChildPopoverIfShown() == true {
          return nil
        }
        if NSApp.modalWindow == nil {
          self.closeMenu()
          return nil
        }
        return event
      }
      if event.type == .leftMouseDown || event.type == .rightMouseDown {
        if NSApp.modalWindow != nil { return event }
        guard let eventWindow = event.window else { return event }
        if eventWindow === self.popover?.contentViewController?.view.window { return event }
        if eventWindow === self.statusItem.button?.window { return event }
        if self.menuViewController?.ownsWindow(eventWindow) == true { return event }
        // Let clicks on Dayline's other windows pass through while closing the menu.
        self.closeMenu()
      }
      return event
    }
  }

  private func removeDismissMonitors() {
    if let globalClickMonitor {
      NSEvent.removeMonitor(globalClickMonitor)
      self.globalClickMonitor = nil
    }
    if let localClickMonitor {
      NSEvent.removeMonitor(localClickMonitor)
      self.localClickMonitor = nil
    }
  }
}

// MARK: - Menu Content View Controller

@MainActor
private final class StatusMenuViewController: NSViewController, NSPopoverDelegate {
  private let store: StatusStore
  private let updateService: UpdateService
  private let onCloseMenu: () -> Void
  private let onOpenSettings: () -> Void
  private let onOpenNote: (NoteEditorRequest) -> Void
  private let onOpenLinearCreator: () -> Void
  private let onOpenGitHubCreator: () -> Void
  private let onOpenReminderCreator: () -> Void
  private let onHeightChanged: () -> Void

  private let keyboardMonitor = MenuKeyboardMonitor()
  private var storeObserverToken: UUID?
  private var updateObserverToken: UUID?
  private var relativeClockTimer: Timer?
  private var boundsObserver: NSObjectProtocol?

  private let visualEffect = NSView()
  private let updateButton = HoverButton()
  private let scrollMaskContainer = ScrollMaskContainerView()
  private let scrollView = HiddenScrollerScrollView()
  private let documentView = FlippedView()
  private let aboveTabStack = NSStackView()
  private let tabHeaderSpacer = NSView()
  private let pinnedTabHeaderContainer = ScrollForwardingOverlayView()
  private let pinnedTabHeaderContent = NSView()
  private let listContainer = VirtualizedRowListView()

  private var scrollHeightConstraint: NSLayoutConstraint?
  private var tabSpacerHeightConstraint: NSLayoutConstraint?
  private var pinnedTabTopConstraint: NSLayoutConstraint?
  private var listHeightConstraint: NSLayoutConstraint?

  private var rowViewsByKey: [String: NSView] = [:]
  private weak var activeHoveredRow: InteractiveRowContainer?
  private var swipeEngine = SwipeRevealGestureEngine(revealWidth: destructiveRevealWidth)
  private weak var swipeActiveRow: InteractiveRowContainer?
  private weak var swipeRevealedRow: InteractiveRowContainer?
  private var activeChildPopover: NSPopover?
  private var activePopoverKey: String?
  private var lastActiveTab: MenuTab?
  private var lastRenderedSignature: Int?

  init(
    store: StatusStore,
    updateService: UpdateService,
    onCloseMenu: @escaping () -> Void,
    onOpenSettings: @escaping () -> Void,
    onOpenNote: @escaping (NoteEditorRequest) -> Void,
    onOpenLinearCreator: @escaping () -> Void,
    onOpenGitHubCreator: @escaping () -> Void,
    onOpenReminderCreator: @escaping () -> Void,
    onHeightChanged: @escaping () -> Void
  ) {
    self.store = store
    self.updateService = updateService
    self.onCloseMenu = onCloseMenu
    self.onOpenSettings = onOpenSettings
    self.onOpenNote = onOpenNote
    self.onOpenLinearCreator = onOpenLinearCreator
    self.onOpenGitHubCreator = onOpenGitHubCreator
    self.onOpenReminderCreator = onOpenReminderCreator
    self.onHeightChanged = onHeightChanged
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func loadView() {
    visualEffect.autoresizingMask = [.width, .height]

    let headerBar = buildHeaderBar()

    scrollMaskContainer.translatesAutoresizingMaskIntoConstraints = false
    scrollMaskContainer.onPointerMoved = { [weak self] windowPoint in
      self?.syncHoverToWindowPoint(windowPoint)
    }
    scrollMaskContainer.onPointerExited = { [weak self] in
      self?.setActiveHoveredRow(nil)
    }
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    scrollView.contentView.postsBoundsChangedNotifications = true
    scrollView.scrollWheelInterceptor = { [weak self] event in
      self?.handleScrollWheelForSwipeReveal(event) ?? false
    }
    scrollMaskContainer.addSubview(scrollView)
    NSLayoutConstraint.activate([
      scrollView.topAnchor.constraint(equalTo: scrollMaskContainer.topAnchor),
      scrollView.bottomAnchor.constraint(equalTo: scrollMaskContainer.bottomAnchor),
      scrollView.leadingAnchor.constraint(equalTo: scrollMaskContainer.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: scrollMaskContainer.trailingAnchor),
    ])

    documentView.translatesAutoresizingMaskIntoConstraints = false
    aboveTabStack.orientation = .vertical
    aboveTabStack.alignment = .leading
    aboveTabStack.spacing = 14
    aboveTabStack.translatesAutoresizingMaskIntoConstraints = false

    tabHeaderSpacer.translatesAutoresizingMaskIntoConstraints = false
    let spacerHeight = tabHeaderSpacer.heightAnchor.constraint(equalToConstant: 32)
    tabSpacerHeightConstraint = spacerHeight

    listContainer.translatesAutoresizingMaskIntoConstraints = false
    let lHeight = listContainer.heightAnchor.constraint(equalToConstant: 0)
    listHeightConstraint = lHeight

    pinnedTabHeaderContainer.translatesAutoresizingMaskIntoConstraints = false
    pinnedTabHeaderContainer.targetScrollView = scrollView
    pinnedTabHeaderContent.translatesAutoresizingMaskIntoConstraints = false
    pinnedTabHeaderContainer.addSubview(pinnedTabHeaderContent)
    NSLayoutConstraint.activate([
      pinnedTabHeaderContent.topAnchor.constraint(equalTo: pinnedTabHeaderContainer.topAnchor, constant: 4),
      pinnedTabHeaderContent.bottomAnchor.constraint(equalTo: pinnedTabHeaderContainer.bottomAnchor, constant: -4),
      pinnedTabHeaderContent.leadingAnchor.constraint(equalTo: pinnedTabHeaderContainer.leadingAnchor, constant: 10),
      pinnedTabHeaderContent.trailingAnchor.constraint(equalTo: pinnedTabHeaderContainer.trailingAnchor, constant: -10),
    ])

    documentView.addSubview(aboveTabStack)
    documentView.addSubview(tabHeaderSpacer)
    documentView.addSubview(listContainer)

    NSLayoutConstraint.activate([
      documentView.widthAnchor.constraint(equalToConstant: menuWidth),

      aboveTabStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 6),
      aboveTabStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 10),
      aboveTabStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -10),

      tabHeaderSpacer.topAnchor.constraint(equalTo: aboveTabStack.bottomAnchor, constant: 12),
      tabHeaderSpacer.leadingAnchor.constraint(equalTo: documentView.leadingAnchor),
      tabHeaderSpacer.trailingAnchor.constraint(equalTo: documentView.trailingAnchor),
      spacerHeight,

      listContainer.topAnchor.constraint(equalTo: tabHeaderSpacer.bottomAnchor, constant: 6),
      listContainer.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 10),
      listContainer.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -10),
      listContainer.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -14),
      lHeight,
    ])

    scrollView.documentView = documentView

    visualEffect.addSubview(headerBar)
    visualEffect.addSubview(scrollMaskContainer)
    visualEffect.addSubview(pinnedTabHeaderContainer)

    let sHeight = scrollMaskContainer.heightAnchor.constraint(equalToConstant: scrollContentHeight)
    sHeight.priority = .defaultHigh
    scrollHeightConstraint = sHeight
    let pinnedTop = pinnedTabHeaderContainer.topAnchor.constraint(equalTo: scrollMaskContainer.topAnchor, constant: 0)
    pinnedTabTopConstraint = pinnedTop

    NSLayoutConstraint.activate([
      headerBar.topAnchor.constraint(equalTo: visualEffect.topAnchor),
      headerBar.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
      headerBar.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),

      scrollMaskContainer.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
      scrollMaskContainer.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
      scrollMaskContainer.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
      scrollMaskContainer.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor),
      sHeight,

      pinnedTop,
      pinnedTabHeaderContainer.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
      pinnedTabHeaderContainer.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),

      visualEffect.widthAnchor.constraint(equalToConstant: menuWidth),
    ])

    view = visualEffect
    rebuildAll(force: true)
  }

  func didAppear(in window: NSWindow) {
    keyboardMonitor.start(in: window) { [weak self] characters in
      self?.handleKeyPress(characters) ?? false
    }
    DispatchQueue.main.async { [weak self] in
      self?.keyboardMonitor.makeWindowKeyIfVisible()
    }

    // Observe synchronously on the main thread (queue: nil) so the pinned tab bar,
    // scroll edge fade mask, and single-row hover stay 100% locked to the scroll offset.
    boundsObserver = NotificationCenter.default.addObserver(
      forName: NSView.boundsDidChangeNotification,
      object: scrollView.contentView,
      queue: nil
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.updatePinnedTabHeaderPosition()
        self?.updateVisibleListRows()
        self?.syncHoverToCurrentPointer()
      }
    }

    storeObserverToken = store.addObserver { [weak self] in
      self?.handleStoreDidChange()
    }
    updateObserverToken = updateService.addObserver { [weak self] in
      self?.syncUpdateButton()
    }

    // Single lightweight timer ONLY while menu is open for relative-time & overdue pills.
    let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.refreshRelativeTimeLabels()
      }
    }
    timer.tolerance = 5
    RunLoop.main.add(timer, forMode: .common)
    relativeClockTimer = timer

    scrollView.contentView.scroll(to: .zero)
    scrollView.reflectScrolledClipView(scrollView.contentView)
    updatePinnedTabHeaderPosition()
    updateVisibleListRows()
    syncHoverToCurrentPointer()
  }

  func willDisappear() {
    relativeClockTimer?.invalidate()
    relativeClockTimer = nil
    keyboardMonitor.stop()
    if let boundsObserver {
      NotificationCenter.default.removeObserver(boundsObserver)
      self.boundsObserver = nil
    }
    if let token = storeObserverToken {
      store.removeObserver(token)
      storeObserverToken = nil
    }
    if let token = updateObserverToken {
      updateService.removeObserver(token)
      updateObserverToken = nil
    }
    closeChildPopover(clearStoreState: false)
    setActiveHoveredRow(nil)
    resetSwipeState()
    listContainer.clear()
    rowViewsByKey.removeAll()
  }

  private func resetSwipeState() {
    swipeEngine.reset()
    swipeActiveRow = nil
    swipeRevealedRow = nil
  }

  private func rowContainer(at windowPoint: NSPoint) -> InteractiveRowContainer? {
    let pointInScroll = scrollMaskContainer.convert(windowPoint, from: nil)
    guard scrollMaskContainer.bounds.contains(pointInScroll) else { return nil }
    if !pinnedTabHeaderContainer.isHidden {
      let pointInPinned = pinnedTabHeaderContainer.convert(windowPoint, from: nil)
      if pinnedTabHeaderContainer.bounds.contains(pointInPinned) {
        return nil
      }
    }
    for view in rowViewsByKey.values {
      guard let row = view as? InteractiveRowContainer, row.window != nil else { continue }
      let pointInRow = row.convert(windowPoint, from: nil)
      if row.bounds.contains(pointInRow) {
        return row
      }
    }
    return nil
  }

  func attachObserversForTesting() {
    if storeObserverToken == nil {
      storeObserverToken = store.addObserver { [weak self] in
        self?.handleStoreDidChange()
      }
    }
    if updateObserverToken == nil {
      updateObserverToken = updateService.addObserver { [weak self] in
        self?.syncUpdateButton()
      }
    }
    updatePinnedTabHeaderPosition()
    updateVisibleListRows()
  }

  func swipeableRowForTesting(at windowPoint: NSPoint) -> InteractiveRowContainer? {
    guard let row = rowContainer(at: windowPoint), row.supportsSwipeReveal else {
      return nil
    }
    return row
  }

  private func swipeableRow(at event: NSEvent) -> InteractiveRowContainer? {
    swipeableRowForTesting(at: event.locationInWindow)
  }

  private func handleScrollWheelForSwipeReveal(_ event: NSEvent) -> Bool {
    if event.phase.contains(.mayBegin) || event.phase.contains(.began) {
      swipeActiveRow = swipeableRow(at: event)
    } else if event.phase.isEmpty && event.momentumPhase.isEmpty {
      swipeActiveRow = swipeableRow(at: event)
    }

    let targetRow = swipeActiveRow
    let action = swipeEngine.handle(
      deltaX: event.scrollingDeltaX,
      deltaY: event.scrollingDeltaY,
      phase: event.phase,
      momentumPhase: event.momentumPhase,
      timestamp: event.timestamp,
      hasTargetRow: targetRow != nil,
      currentRowOffset: targetRow?.currentRevealOffset ?? 0,
      hasAnyRevealedRow: (swipeRevealedRow?.currentRevealOffset ?? 0) > 0
    )

    switch action {
    case .forwardToScrollView(let closeRevealed):
      if closeRevealed, let prev = swipeRevealedRow {
        prev.setRevealOffset(0, animated: true)
        swipeRevealedRow = nil
      }
      return false

    case .swallow:
      return true

    case .track(let offset):
      guard let row = targetRow else { return false }
      if let prev = swipeRevealedRow, prev !== row {
        prev.setRevealOffset(0, animated: true)
        swipeRevealedRow = nil
      }
      row.applyInteractiveRevealOffset(offset)
      return true

    case .finish(let targetOffset):
      defer {
        if !event.phase.isEmpty {
          swipeActiveRow = nil
        }
      }
      guard let row = targetRow else { return false }
      if let prev = swipeRevealedRow, prev !== row {
        prev.setRevealOffset(0, animated: true)
        swipeRevealedRow = nil
      }
      row.setRevealOffset(targetOffset, animated: true)
      if targetOffset > 0 {
        swipeRevealedRow = row
      } else if swipeRevealedRow === row {
        swipeRevealedRow = nil
      }
      return true
    }
  }

  func ownsWindow(_ window: NSWindow) -> Bool {
    if let popoverWindow = activeChildPopover?.contentViewController?.view.window, popoverWindow === window {
      return true
    }
    return false
  }

  @discardableResult
  func dismissChildPopoverIfShown() -> Bool {
    guard activeChildPopover?.isShown == true else { return false }
    closeChildPopover(clearStoreState: true)
    return true
  }

  // MARK: - Header

  private func buildHeaderBar() -> NSView {
    let bar = NSView()
    bar.translatesAutoresizingMaskIntoConstraints = false

    let wordmark = DaylineWordmarkView(height: 22, textOverride: AppRuntimeConfig.isDevelopmentInstall ? "Dev" : nil)

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    spacer.translatesAutoresizingMaskIntoConstraints = false

    updateButton.image = AppKitUI.symbolImage("arrow.down.circle", pointSize: 13, color: .systemBlue)
    updateButton.customInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
    updateButton.contentTintColor = .systemBlue
    updateButton.setAccessibilityLabel("Update Dayline")
    updateButton.setAccessibilityIdentifier("dayline.update")
    updateButton.onPress = { [weak self] in
      self?.updateService.checkForUpdates()
    }
    updateButton.onHoverChanged = { [weak self] hovered in
      self?.store.setHoveredControl(hovered ? .update : nil)
    }

    let settingsBtn = HoverButton()
    settingsBtn.image = AppKitUI.symbolImage("gearshape", pointSize: 13)
    settingsBtn.customInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
    settingsBtn.toolTip = "Settings"
    settingsBtn.setAccessibilityLabel("Settings")
    settingsBtn.setAccessibilityHelp("Open Dayline settings")
    settingsBtn.setAccessibilityIdentifier("dayline.settings")
    settingsBtn.onPress = { [weak self] in
      DaylineDiagnostics.record("Settings requested", category: .interaction)
      self?.onOpenSettings()
    }
    settingsBtn.onHoverChanged = { [weak self] hovered in
      self?.store.setHoveredControl(hovered ? .settings : nil)
    }

    let row = NSStackView(views: [wordmark, spacer, updateButton, settingsBtn])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 4
    row.translatesAutoresizingMaskIntoConstraints = false
    bar.addSubview(row)

    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 16),
      row.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -16),
      row.topAnchor.constraint(equalTo: bar.topAnchor, constant: 14),
      row.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -14),
    ])
    return bar
  }

  private func syncUpdateButton() {
    if let version = updateService.availableVersion {
      updateButton.isHidden = false
      updateButton.isEnabled = updateService.canCheckForUpdates
      updateButton.toolTip = "Update to Dayline \(version)"
      updateButton.setAccessibilityHelp("Show installation options for version \(version)")
    } else {
      updateButton.isHidden = true
    }
  }

  // MARK: - State Sync & Structural Rebuilds

  private func handleStoreDidChange() {
    syncUpdateButton()
    rebuildAll(force: false)
    syncChildPopover()
  }

  private func structuralSignature() -> Int {
    var hasher = Hasher()
    hasher.combine(store.isRefreshing)
    hasher.combine(store.hasConnectionSetupItems)
    hasher.combine(store.connectionSetupItems.map { "\($0.provider.rawValue)|\($0.state)|\($0.detail ?? "")" })
    hasher.combine(store.googleAccountsNeedingAttention.map { "\($0.id.uuidString)|\($0.state)|\($0.detail ?? "")" })
    hasher.combine(store.githubDeviceUserCode)
    hasher.combine(store.isCalendarSectionVisible)
    hasher.combine(store.calendarDay)
    hasher.combine(store.showsCalendarSourceNames)
    hasher.combine(store.showsAllDayEvents)
    hasher.combine(store.appleCalendarConnected)
    hasher.combine(store.hasConnectedGoogleCalendar)
    hasher.combine(store.canCreateAppleCalendarEvent)
    hasher.combine(store.calendarWarnings)
    for event in store.events {
      hashCalendarEvent(event, includeHappening: true, into: &hasher)
    }
    for event in store.tomorrowEvents {
      hashCalendarEvent(event, includeHappening: false, into: &hasher)
    }
    for event in store.visibleAllDayEvents {
      hashCalendarEvent(event, includeHappening: false, into: &hasher)
    }
    for event in store.visibleTomorrowAllDayEvents {
      hashCalendarEvent(event, includeHappening: false, into: &hasher)
    }
    hasher.combine(store.copiedEventID)
    hasher.combine(store.availableMenuTabs)
    hasher.combine(store.activeMenuTab)
    hasher.combine(store.canCreateAppleReminder)
    hasher.combine(store.issueRowFields.rawValue)
    hasher.combine(store.issueClickAction)
    hasher.combine(store.issueClickModifier)
    hasher.combine(store.copiedIssueTarget)
    hasher.combine(store.updatingIssueTarget)
    hasher.combine(store.updatingPriorityTarget)
    hasher.combine(store.updatingDueDateTarget)
    hasher.combine(store.linearError)
    hasher.combine(store.githubError)
    hasher.combine(store.appleRemindersError)
    hasher.combine(store.notesError)
    hasher.combine(store.timeZoneSnapshot.identifier)
    hasher.combine(store.timeZoneSnapshot.secondsFromGMT)

    switch store.activeMenuTab {
    case .issues(.linear):
      for issue in store.issues {
        hasher.combine(issue.id)
        hasher.combine(issue.title)
        hasher.combine(issue.url?.absoluteString)
        hasher.combine(issue.stateName)
        hasher.combine(issue.priority)
        hasher.combine(issue.dueDate)
        hasher.combine(issue.assignee?.label)
        hasher.combine(issue.labels.map(\.label))
        hasher.combine(issue.projectName)
      }
    case .issues(.github):
      for issue in store.githubIssues {
        hasher.combine(issue.id)
        hasher.combine(issue.title)
        hasher.combine(issue.url?.absoluteString)
        hasher.combine(issue.assignees.map(\.login))
        hasher.combine(issue.labels.map(\.name))
      }
    case .issues(.reminders):
      for rem in store.appleReminders {
        hasher.combine(rem.id)
        hasher.combine(rem.title)
        hasher.combine(rem.url?.absoluteString)
        hasher.combine(rem.priority.rawValue)
        hasher.combine(rem.dueDate?.date.timeIntervalSince1970)
        hasher.combine(rem.listTitle)
        hasher.combine(rem.allowsModifications)
      }
    case .notes:
      for note in store.notes {
        hasher.combine(note.id)
        hasher.combine(note.title)
        hasher.combine(note.updatedAt.timeIntervalSince1970)
      }
    case nil:
      break
    }
    return hasher.finalize()
  }

  private func hashCalendarEvent(_ event: CalendarEventItem, includeHappening: Bool, into hasher: inout Hasher) {
    hasher.combine(event.id)
    hasher.combine(event.title)
    hasher.combine(event.startDate.timeIntervalSince1970)
    hasher.combine(event.endDate.timeIntervalSince1970)
    hasher.combine(event.isAllDay)
    hasher.combine(event.location)
    hasher.combine(event.calendarURL?.absoluteString)
    hasher.combine(event.meetingURL?.absoluteString)
    hasher.combine(event.openURL?.absoluteString)
    hasher.combine(event.sourceCalendarNames)
    if includeHappening {
      hasher.combine(event.isHappening(at: store.calendarHighlightDate))
    }
  }

  private func currentCalendarEvent(id: String) -> CalendarEventItem? {
    let pool = store.events + store.tomorrowEvents + store.visibleAllDayEvents + store.visibleTomorrowAllDayEvents
    return pool.first(where: { $0.id == id })
  }

  private func rebuildAll(force: Bool) {
    syncUpdateButton()

    let sig = structuralSignature()
    if !force, sig == lastRenderedSignature {
      return
    }
    lastRenderedSignature = sig

    let previousTab = lastActiveTab
    let currentTab = store.activeMenuTab
    let tabChanged = previousTab != nil && currentTab != previousTab
    lastActiveTab = currentTab

    let savedScrollY = scrollView.contentView.bounds.origin.y
    setActiveHoveredRow(nil)
    rowViewsByKey.removeAll()

    for sub in aboveTabStack.arrangedSubviews {
      aboveTabStack.removeArrangedSubview(sub)
      sub.removeFromSuperview()
    }
    for sub in pinnedTabHeaderContent.subviews {
      sub.removeFromSuperview()
    }
    resetSwipeState()
    listContainer.clear()

    if store.hasConnectionSetupItems {
      let setup = buildSetupSection()
      aboveTabStack.addArrangedSubview(setup)
      setup.widthAnchor.constraint(equalTo: aboveTabStack.widthAnchor).isActive = true
    }

    if store.isCalendarSectionVisible {
      let calendar = buildCalendarSection()
      aboveTabStack.addArrangedSubview(calendar)
      calendar.widthAnchor.constraint(equalTo: aboveTabStack.widthAnchor).isActive = true
    }

    if let activeTab = store.activeMenuTab {
      pinnedTabHeaderContainer.isHidden = false
      let headerView = buildMenuTabHeader(activeTab: activeTab)
      pinnedTabHeaderContent.addSubview(headerView)
      NSLayoutConstraint.activate([
        headerView.topAnchor.constraint(equalTo: pinnedTabHeaderContent.topAnchor),
        headerView.bottomAnchor.constraint(equalTo: pinnedTabHeaderContent.bottomAnchor),
        headerView.leadingAnchor.constraint(equalTo: pinnedTabHeaderContent.leadingAnchor),
        headerView.trailingAnchor.constraint(equalTo: pinnedTabHeaderContent.trailingAnchor),
      ])
      tabSpacerHeightConstraint?.constant = 32
      buildActiveTabList(activeTab: activeTab)
    } else {
      pinnedTabHeaderContainer.isHidden = true
      tabSpacerHeightConstraint?.constant = 0
      listHeightConstraint?.constant = 0
    }

    let newScrollHeight = scrollContentHeight
    let oldHeight = scrollHeightConstraint?.constant ?? 0
    scrollHeightConstraint?.constant = newScrollHeight

    visualEffect.layoutSubtreeIfNeeded()
    let totalHeight = 52 + newScrollHeight
    preferredContentSize = NSSize(width: menuWidth, height: totalHeight)
    if abs(oldHeight - newScrollHeight) > 0.5 {
      onHeightChanged()
    }

    documentView.layoutSubtreeIfNeeded()
    let naturalTabY = tabHeaderSpacer.frame.minY
    if tabChanged {
      // When switching tabs while scrolled under the pinned header, reset to the top of the new tab.
      if savedScrollY > naturalTabY {
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: naturalTabY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
      }
    }
    updatePinnedTabHeaderPosition()
    updateVisibleListRows()
    syncHoverToCurrentPointer()
  }

  private func setActiveHoveredRow(_ row: InteractiveRowContainer?) {
    guard activeHoveredRow !== row else { return }
    activeHoveredRow?.setHovered(false)
    activeHoveredRow = row
    row?.setHovered(true)
  }

  private func syncHoverToCurrentPointer() {
    guard let window = view.window else {
      setActiveHoveredRow(nil)
      return
    }
    syncHoverToWindowPoint(window.mouseLocationOutsideOfEventStream)
  }

  private func syncHoverToWindowPoint(_ windowPoint: NSPoint) {
    setActiveHoveredRow(rowContainer(at: windowPoint))
  }

  private func updateVisibleListRows() {
    let visibleInDocument = scrollView.contentView.bounds
    let listOriginY = listContainer.frame.minY
    let visibleInList = NSRect(
      x: 0,
      y: visibleInDocument.origin.y - listOriginY,
      width: listContainer.bounds.width > 0 ? listContainer.bounds.width : (menuWidth - 20),
      height: visibleInDocument.height > 0 ? visibleInDocument.height : scrollContentHeight
    )
    listContainer.updateVisibleRows(in: visibleInList) { [weak self] key, view in
      guard let self else { return }
      if let view {
        self.rowViewsByKey[key] = view
      } else {
        self.rowViewsByKey.removeValue(forKey: key)
      }
    }
  }

  private func updatePinnedTabHeaderPosition() {
    let scrollY = scrollView.contentView.bounds.origin.y
    let viewportHeight = scrollMaskContainer.bounds.height > 0 ? scrollMaskContainer.bounds.height : scrollContentHeight
    let documentHeight = documentView.frame.height
    let naturalY = tabHeaderSpacer.frame.minY
    let tabBarHeight = pinnedTabHeaderContainer.isHidden ? 0 : max(pinnedTabHeaderContainer.frame.height, 34)

    if !pinnedTabHeaderContainer.isHidden {
      pinnedTabTopConstraint?.constant = max(0, naturalY - scrollY)
    }

    let fadeDistance: CGFloat = 20
    let topClear: CGFloat
    let topOpaque: CGFloat
    if !pinnedTabHeaderContainer.isHidden && scrollY > naturalY {
      // List rows dissolve cleanly beneath the transparent pinned tab bar.
      let overshoot = min(scrollY - naturalY, fadeDistance)
      topClear = tabBarHeight
      topOpaque = tabBarHeight + overshoot
    } else if scrollY > 0 {
      // Calendar / setup rows dissolve smoothly at the top of the scroll area.
      topClear = 0
      topOpaque = min(scrollY, fadeDistance)
    } else {
      topClear = 0
      topOpaque = 0
    }

    let remainingBelow = max(0, documentHeight - (scrollY + viewportHeight))
    let bottomFade = min(remainingBelow, fadeDistance)
    scrollMaskContainer.updateMask(
      viewportHeight: viewportHeight,
      topClear: topClear,
      topOpaque: topOpaque,
      bottomFade: bottomFade
    )
  }

  private func refreshRelativeTimeLabels() {
    // Only rebuild if relative timestamps are displayed in the active tab.
    if store.issueRowFields.contains(.updated) || store.activeMenuTab == .issues(.reminders) {
      rebuildAll(force: true)
    }
  }

  private var scrollContentHeight: CGFloat {
    let setupItemCount = store.connectionSetupItems.count + store.googleAccountsNeedingAttention.count
    let setupRows = store.hasConnectionSetupItems ? CGFloat(max(setupItemCount, 1)) * 64 + 44 : 0
    let eventRowEstimate: CGFloat = store.showsCalendarSourceNames ? eventRowHeight : compactEventRowHeight
    let calendarRowCount = max(
      store.events.count + store.visibleAllDayEvents.count,
      store.tomorrowEvents.count + store.visibleTomorrowAllDayEvents.count,
      1
    )
    let calendar = store.isCalendarSectionVisible ? CGFloat(calendarRowCount) * eventRowEstimate + 56 : 0
    let longestTab = store.availableMenuTabs.map { tab -> Int in
      switch tab {
      case .issues(.linear): store.issues.count
      case .issues(.github): store.githubIssues.count
      case .issues(.reminders): store.appleReminders.count
      case .notes: store.notes.count
      }
    }.max() ?? 0
    let tabRows = store.activeMenuTab == nil ? 0 : CGFloat(max(longestTab, 1)) * workItemRowHeight + 52
    let estimated = 24 + setupRows + calendar + tabRows
    let screenVisibleHeight = (visualEffect.window?.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.height ?? 900
    let maxHeight = min(640, max(260, floor(screenVisibleHeight - 110)))
    return min(max(estimated, 220), maxHeight)
  }

  // MARK: - Setup Section

  private func buildSetupSection() -> NSView {
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 8
    stack.translatesAutoresizingMaskIntoConstraints = false

    let title = AppKitUI.label("Setup", font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let recheck = HoverButton()
    recheck.image = AppKitUI.symbolImage("arrow.clockwise", pointSize: 12)
    recheck.customInsets = NSEdgeInsets(top: 5, left: 5, bottom: 5, right: 5)
    recheck.toolTip = "Check again"
    recheck.setAccessibilityLabel("Check account connections again")
    recheck.setAccessibilityIdentifier("setup.checkAgain")
    recheck.onPress = { [weak self] in
      guard let self else { return }
      Task { await self.store.refreshConnectionStatus() }
    }

    let headerRow = NSStackView(views: [title, spacer, recheck])
    headerRow.orientation = .horizontal
    headerRow.alignment = .centerY
    headerRow.translatesAutoresizingMaskIntoConstraints = false
    stack.addArrangedSubview(headerRow)
    headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

    for status in store.connectionSetupItems {
      let row = buildConnectionSetupRow(status)
      stack.addArrangedSubview(row)
      row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
    for account in store.googleAccountsNeedingAttention {
      let row = buildGoogleAttentionRow(account)
      stack.addArrangedSubview(row)
      row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
    return stack
  }

  private func buildConnectionSetupRow(_ status: ConnectionStatus) -> NSView {
    let container = RoundedRowCard()
    container.setAccessibilityIdentifier("setup.\(status.provider.id)")

    let (symbol, color): (String, NSColor) = switch status.state {
    case .checking: ("clock.arrow.circlepath", .secondaryLabelColor)
    case .disconnected: ("person.crop.circle.badge.exclamationmark", .systemYellow)
    case .connecting: ("arrow.triangle.2.circlepath", .systemBlue)
    case .connected: ("checkmark.circle.fill", .systemGreen)
    }

    let icon = NSImageView()
    icon.image = AppKitUI.symbolImage(symbol, pointSize: 13, weight: .semibold, color: color)
    icon.translatesAutoresizingMaskIntoConstraints = false
    icon.widthAnchor.constraint(equalToConstant: 18).isActive = true

    let textStack = NSStackView()
    textStack.orientation = .vertical
    textStack.alignment = .leading
    textStack.spacing = 2
    textStack.addArrangedSubview(AppKitUI.label(status.title, font: .systemFont(ofSize: 12, weight: .medium)))
    if let detail = status.detail, !detail.isEmpty {
      textStack.addArrangedSubview(AppKitUI.label(detail.compactLine(limit: 78), font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2))
    }

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

    var trailing: [NSView] = []
    switch status.state {
    case .checking:
      let spinner = NSProgressIndicator()
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.startAnimation(nil)
      spinner.setAccessibilityLabel("Checking")
      trailing.append(spinner)
    case .connecting:
      if status.provider == .github, let code = store.githubDeviceUserCode {
        trailing.append(CopyCodeControl(code: code, accessibilityIdentifier: "setup.\(status.provider.id).copyCode"))
      }
      let spinner = NSProgressIndicator()
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.startAnimation(nil)
      spinner.setAccessibilityLabel("Connecting")
      trailing.append(spinner)
      let cancel = ClosureButton(title: "Cancel") { [weak self] in
        self?.store.cancelConnect(status.provider)
      }
      cancel.controlSize = .small
      cancel.setAccessibilityIdentifier("setup.\(status.provider.id).cancel")
      trailing.append(cancel)
    case .disconnected:
      let connect = ClosureButton(title: "Connect") { [weak self] in
        guard let self else { return }
        Task { await self.store.connect(status.provider) }
      }
      connect.controlSize = .small
      connect.isEnabled = status.provider.isConfigured
      connect.setAccessibilityIdentifier("setup.\(status.provider.id).connect")
      trailing.append(connect)
      trailing.append(makeDismissProviderButton(provider: status.provider))
    case .connected:
      break
    }

    let row = NSStackView(views: [icon, textStack, spacer] + trailing)
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 8
    row.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
      row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
      row.topAnchor.constraint(equalTo: container.topAnchor, constant: 7),
      row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -7),
    ])
    return container
  }

  private func buildGoogleAttentionRow(_ status: GoogleAccountStatus) -> NSView {
    let container = RoundedRowCard()
    container.setAccessibilityIdentifier("setup.google.\(status.id.uuidString)")

    let icon = NSImageView()
    icon.image = AppKitUI.symbolImage("person.crop.circle.badge.exclamationmark", pointSize: 13, weight: .semibold, color: .systemYellow)
    icon.translatesAutoresizingMaskIntoConstraints = false
    icon.widthAnchor.constraint(equalToConstant: 18).isActive = true

    let textStack = NSStackView()
    textStack.orientation = .vertical
    textStack.alignment = .leading
    textStack.spacing = 2
    textStack.addArrangedSubview(AppKitUI.label("Reconnect \(status.account.label)", font: .systemFont(ofSize: 12, weight: .medium)))
    if let detail = status.detail, !detail.isEmpty {
      textStack.addArrangedSubview(AppKitUI.label(detail.compactLine(limit: 78), font: .systemFont(ofSize: 11), color: .secondaryLabelColor, lineLimit: 2))
    }

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

    var trailing: [NSView] = []
    if status.state == .connecting {
      let spinner = NSProgressIndicator()
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.startAnimation(nil)
      trailing.append(spinner)
      let cancel = ClosureButton(title: "Cancel") { [weak self] in
        self?.store.cancelConnect(.google)
      }
      cancel.controlSize = .small
      cancel.setAccessibilityIdentifier("setup.google.\(status.id.uuidString).cancel")
      trailing.append(cancel)
    } else {
      let reconnect = ClosureButton(title: "Reconnect") { [weak self] in
        guard let self else { return }
        Task { await self.store.reconnectGoogleAccount(status.id) }
      }
      reconnect.controlSize = .small
      reconnect.isEnabled = !store.isGoogleAuthorizationInProgress
      reconnect.setAccessibilityIdentifier("setup.google.\(status.id.uuidString).reconnect")
      trailing.append(reconnect)
      trailing.append(makeDismissProviderButton(provider: .google))
    }

    let row = NSStackView(views: [icon, textStack, spacer] + trailing)
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 8
    row.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
      row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
      row.topAnchor.constraint(equalTo: container.topAnchor, constant: 7),
      row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -7),
    ])
    return container
  }

  private func makeDismissProviderButton(provider: AuthProvider) -> NSView {
    let btn = HoverButton()
    btn.image = AppKitUI.symbolImage("xmark", pointSize: 10, weight: .semibold, color: .secondaryLabelColor)
    btn.customInsets = NSEdgeInsets(top: 5, left: 5, bottom: 5, right: 5)
    btn.toolTip = "Hide \(provider.title) from the menu"
    btn.setAccessibilityLabel("Dismiss \(provider.title)")
    btn.setAccessibilityHelp("Hides \(provider.title) from the menu until you connect it from Settings")
    btn.setAccessibilityIdentifier("setup.\(provider.id).dismiss")
    btn.onPress = { [weak self] in
      self?.store.dismissProvider(provider)
    }
    return btn
  }

  // MARK: - Calendar Section

  private func buildCalendarSection() -> NSView {
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 8
    stack.translatesAutoresizingMaskIntoConstraints = false

    let switcher = SegmentedCapsuleSwitcher<CalendarDay>(
      segments: CalendarDay.allCases.map {
        .init(item: $0, title: $0.label, accessibilityLabel: "Show \($0.label) events", identifier: "calendar.day.\($0.rawValue)")
      },
      active: store.calendarDay
    ) { [weak self] day in
      self?.store.selectCalendarDay(day)
    }

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

    let newBtn = HoverButton()
    newBtn.image = AppKitUI.symbolImage("plus", pointSize: 13)
    newBtn.customInsets = NSEdgeInsets(top: 5, left: 5, bottom: 5, right: 5)
    newBtn.setAccessibilityIdentifier("calendar.new")
    newBtn.onHoverChanged = { [weak self] hovered in
      self?.store.setHoveredControl(hovered ? .newCalendarEvent : nil)
    }

    if store.appleCalendarConnected && store.hasConnectedGoogleCalendar {
      newBtn.toolTip = "Create a calendar event"
      newBtn.setAccessibilityLabel("Create a calendar event")
      newBtn.onPress = { [weak self, weak newBtn] in
        guard let self, let newBtn else { return }
        let menu = NSMenu()
        let appleItem = ClosureMenuItem(title: "New Apple Calendar Event", symbol: "calendar.badge.plus") { [weak self] in
          self?.store.requestAppleCalendarEventCreation()
        }
        appleItem.isEnabled = self.store.canCreateAppleCalendarEvent
        appleItem.setAccessibilityIdentifier("calendar.new.apple")
        menu.addItem(appleItem)

        let googleItem = ClosureMenuItem(title: "Open Google Calendar", symbol: "globe") { [weak self] in
          self?.store.openGoogleCalendar()
        }
        googleItem.setAccessibilityIdentifier("calendar.new.google")
        menu.addItem(googleItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: newBtn.bounds.height + 4), in: newBtn)
      }
    } else {
      let isApple = store.appleCalendarConnected
      newBtn.isEnabled = !isApple || store.canCreateAppleCalendarEvent
      let label = isApple ? "New Apple Calendar event" : "Open Google Calendar"
      newBtn.toolTip = label
      newBtn.setAccessibilityLabel(label)
      newBtn.setAccessibilityHelp("Open the available calendar event creation flow")
      newBtn.onPress = { [weak self] in
        guard let self else { return }
        if self.store.appleCalendarConnected {
          self.store.requestAppleCalendarEventCreation()
        } else {
          self.store.openGoogleCalendar()
        }
      }
    }

    let headerRow = NSStackView(views: [switcher, spacer, newBtn])
    headerRow.orientation = .horizontal
    headerRow.alignment = .centerY
    headerRow.translatesAutoresizingMaskIntoConstraints = false
    stack.addArrangedSubview(headerRow)
    headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

    for warning in store.calendarWarnings.prefix(2) {
      let msg = buildMessageRow(title: "Calendar issue", detail: warning)
      stack.addArrangedSubview(msg)
      msg.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    let (dayEvents, dayAllDayEvents) = store.calendarDay == .today
      ? (store.events, store.visibleAllDayEvents)
      : (store.tomorrowEvents, store.visibleTomorrowAllDayEvents)

    let rowsStack = NSStackView()
    rowsStack.orientation = .vertical
    rowsStack.alignment = .leading
    rowsStack.spacing = 0
    rowsStack.translatesAutoresizingMaskIntoConstraints = false

    if dayEvents.isEmpty && dayAllDayEvents.isEmpty {
      let msg = buildMessageRow(
        title: store.calendarDay == .today ? "No more events today" : "No events tomorrow",
        detail: nil
      )
      rowsStack.addArrangedSubview(msg)
      msg.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
    } else {
      for event in dayAllDayEvents + dayEvents {
        let eventID = event.id
        let row = EventRowView(
          event: event,
          now: store.calendarHighlightDate,
          timeZone: store.displayTimeZone,
          showsSource: store.showsCalendarSourceNames,
          isCopied: store.copiedEventID == event.id,
          onHover: { [weak self] hovered in
            self?.store.setHoveredEvent(hovered ? eventID : nil)
          },
          onClick: { [weak self] in
            if let url = self?.currentCalendarEvent(id: eventID)?.openURL {
              NSWorkspace.shared.open(url)
            }
          }
        )
        rowsStack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
        rowViewsByKey["event:\(event.id)"] = row
      }
    }

    stack.addArrangedSubview(rowsStack)
    rowsStack.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    return stack
  }

  // MARK: - Work Tab Header & List

  private func buildMenuTabHeader(activeTab: MenuTab) -> NSView {
    let leftView: NSView
    if store.availableMenuTabs.count > 1 {
      leftView = SegmentedCapsuleSwitcher<MenuTab>(
        segments: store.availableMenuTabs.map { tab in
          .init(
            item: tab,
            title: tab.label,
            accessibilityLabel: tab == .notes ? "Show notes" : "Show \(tab.label) issues",
            identifier: "issues.source.\(tab.id)"
          )
        },
        active: activeTab
      ) { [weak self] tab in
        self?.store.selectMenuTab(tab)
      }
    } else {
      leftView = AppKitUI.label(activeTab.label, font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
    }

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

    let plusBtn = HoverButton()
    plusBtn.image = AppKitUI.symbolImage("plus", pointSize: 13)
    plusBtn.customInsets = NSEdgeInsets(top: 5, left: 5, bottom: 5, right: 5)
    plusBtn.setAccessibilityHelp("Open the creation window")

    switch activeTab {
    case .issues(.linear):
      plusBtn.toolTip = "New Linear issue"
      plusBtn.setAccessibilityLabel("New Linear issue")
      plusBtn.setAccessibilityIdentifier("linear.new")
      plusBtn.onHoverChanged = { [weak self] h in self?.store.setHoveredControl(h ? .newLinearIssue : nil) }
      plusBtn.onPress = { [weak self] in
        self?.store.requestLinearIssueCreation()
        self?.onOpenLinearCreator()
      }
    case .issues(.github):
      plusBtn.toolTip = "New GitHub issue"
      plusBtn.setAccessibilityLabel("New GitHub issue")
      plusBtn.setAccessibilityIdentifier("github.new")
      plusBtn.onHoverChanged = { [weak self] h in self?.store.setHoveredControl(h ? .newGitHubIssue : nil) }
      plusBtn.onPress = { [weak self] in
        self?.store.requestGitHubIssueCreation()
        self?.onOpenGitHubCreator()
      }
    case .issues(.reminders):
      let help = store.canCreateAppleReminder ? "New Apple Reminder" : "Enable a writable Reminders list in Settings"
      plusBtn.toolTip = help
      plusBtn.setAccessibilityLabel(help)
      plusBtn.setAccessibilityIdentifier("reminders.new")
      plusBtn.isEnabled = store.canCreateAppleReminder
      plusBtn.onHoverChanged = { [weak self] h in self?.store.setHoveredControl(h ? .newAppleReminder : nil) }
      plusBtn.onPress = { [weak self] in
        guard let self, self.store.canCreateAppleReminder else { return }
        self.store.requestAppleReminderCreation()
        self.onOpenReminderCreator()
      }
    case .notes:
      plusBtn.toolTip = "New note"
      plusBtn.setAccessibilityLabel("New note")
      plusBtn.setAccessibilityIdentifier("notes.new")
      plusBtn.onHoverChanged = { [weak self] h in self?.store.setHoveredControl(h ? .newNote : nil) }
      plusBtn.onPress = { [weak self] in
        self?.onOpenNote(.new)
      }
    }

    let row = NSStackView(views: [leftView, spacer, plusBtn])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 10
    row.translatesAutoresizingMaskIntoConstraints = false
    return row
  }

  private func buildActiveTabList(activeTab: MenuTab) {
    switch activeTab {
    case .issues(.linear):
      if let error = store.linearError {
        setStaticListView(buildMessageRow(title: "Linear unavailable", detail: error))
      } else if store.issues.isEmpty {
        setStaticListView(store.isRefreshing
          ? buildLoadingRow(title: "Loading issues...", label: "Loading issues", identifier: "issues.loading")
          : buildMessageRow(title: "No active issues", detail: nil))
      } else {
        let specs: [VirtualizedRowSpec] = store.issues.map { issue in
          let target = IssueActionTarget.linear(issue.id)
          let store = self.store
          let closeMenu = self.onCloseMenu
          return VirtualizedRowSpec(key: "issue:\(target.key)") { [weak self] in
            guard let self else { return NSView() }
            return LinearIssueRowView(
              issue: issue,
              store: self.store,
              isCopied: self.store.copiedIssueTarget == target,
              isUpdating: self.store.updatingIssueTarget == target
                || self.store.updatingPriorityTarget == target
                || self.store.updatingDueDateTarget == target,
              onHover: { [weak self] hovered in
                self?.store.setHoveredIssue(hovered ? target : nil)
              },
              onClick: { [weak self] modifiers in
                self?.store.activateIssue(target, url: issue.url, modifiers: modifiers)
              },
              onBeforeConfirm: closeMenu,
              onCancel: {
                Task { await store.cancelLinearIssue(issueID: issue.id) }
              }
            )
          }
        }
        setVirtualizedRows(specs)
      }

    case .issues(.github):
      if let error = store.githubError {
        setStaticListView(buildMessageRow(title: "GitHub unavailable", detail: error))
      } else if store.githubIssues.isEmpty {
        setStaticListView(store.isRefreshing
          ? buildLoadingRow(title: "Loading issues...", label: "Loading issues", identifier: "issues.loading")
          : buildMessageRow(title: "No open issues", detail: nil))
      } else {
        let specs: [VirtualizedRowSpec] = store.githubIssues.map { issue in
          let target = IssueActionTarget.github(issue.id)
          return VirtualizedRowSpec(key: "issue:\(target.key)") { [weak self] in
            guard let self else { return NSView() }
            return GitHubIssueRowView(
              issue: issue,
              store: self.store,
              isCopied: self.store.copiedIssueTarget == target,
              onHover: { [weak self] hovered in
                self?.store.setHoveredIssue(hovered ? target : nil)
              },
              onClick: { [weak self] modifiers in
                self?.store.activateIssue(target, url: issue.url, modifiers: modifiers)
              }
            )
          }
        }
        setVirtualizedRows(specs)
      }

    case .issues(.reminders):
      if let error = store.appleRemindersError {
        setStaticListView(buildMessageRow(title: "Apple Reminders unavailable", detail: error))
      } else if store.appleReminders.isEmpty {
        setStaticListView(store.isRefreshing
          ? buildLoadingRow(title: "Loading reminders...", label: "Loading reminders", identifier: "reminders.loading")
          : buildMessageRow(title: "No incomplete reminders", detail: nil))
      } else {
        let specs: [VirtualizedRowSpec] = store.appleReminders.map { reminder in
          let target = IssueActionTarget.reminder(reminder.id)
          let store = self.store
          let closeMenu = self.onCloseMenu
          return VirtualizedRowSpec(key: "issue:\(target.key)") { [weak self] in
            guard let self else { return NSView() }
            return AppleReminderRowView(
              reminder: reminder,
              store: self.store,
              onHover: { [weak self] hovered in
                self?.store.setHoveredIssue(hovered ? target : nil)
              },
              onClick: { [weak self] in
                self?.store.setHoveredIssue(target)
                _ = self?.store.presentPreviewForHovered()
              },
              onBeforeConfirm: closeMenu,
              onComplete: {
                Task { await store.completeAppleReminder(id: reminder.id) }
              },
              onDelete: {
                Task { await store.deleteAppleReminder(id: reminder.id) }
              }
            )
          }
        }
        setVirtualizedRows(specs)
      }

    case .notes:
      if let error = store.notesError {
        setStaticListView(buildMessageRow(title: "Notes unavailable", detail: error))
      } else if store.notes.isEmpty {
        setStaticListView(buildMessageRow(title: "No notes", detail: nil))
      } else {
        let specs: [VirtualizedRowSpec] = store.notes.map { note in
          let store = self.store
          let closeMenu = self.onCloseMenu
          return VirtualizedRowSpec(key: "note:\(note.id)") { [weak self] in
            guard let self else { return NSView() }
            return NoteRowView(
              note: note,
              timeZone: self.store.displayTimeZone,
              onHover: { [weak self] hovered in
                self?.store.setHoveredNote(hovered ? note.id : nil)
              },
              onOpen: { [weak self] in
                self?.onOpenNote(.existing(note.id))
              },
              onBeforeConfirm: closeMenu,
              onDelete: {
                store.deleteLocalNote(id: note.id)
              }
            )
          }
        }
        setVirtualizedRows(specs)
      }
    }
  }

  private func setVirtualizedRows(_ specs: [VirtualizedRowSpec]) {
    let totalHeight = CGFloat(specs.count) * workItemRowHeight
    listHeightConstraint?.constant = totalHeight
    listContainer.setRows(specs, rowHeight: workItemRowHeight)
  }

  private func setStaticListView(_ view: NSView) {
    listContainer.setStaticContent(view)
    view.layoutSubtreeIfNeeded()
    let fitting = max(view.fittingSize.height, 28)
    listHeightConstraint?.constant = fitting
  }

  private func buildMessageRow(title: String, detail: String?) -> NSView {
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 3
    stack.translatesAutoresizingMaskIntoConstraints = false
    stack.addArrangedSubview(AppKitUI.label(title, font: .systemFont(ofSize: 12), color: .secondaryLabelColor))
    if let detail, !detail.isEmpty {
      stack.addArrangedSubview(AppKitUI.label(detail.compactLine(limit: 96), font: .systemFont(ofSize: 11), color: .tertiaryLabelColor, lineLimit: 2))
    }
    let wrapper = NSView()
    wrapper.translatesAutoresizingMaskIntoConstraints = false
    wrapper.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 10),
      stack.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -10),
      stack.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 4),
      stack.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -4),
    ])
    return wrapper
  }

  private func buildLoadingRow(title: String, label: String, identifier: String) -> NSView {
    let spinner = NSProgressIndicator()
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.startAnimation(nil)
    let text = AppKitUI.label(title, font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
    let row = NSStackView(views: [spinner, text])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 8
    row.translatesAutoresizingMaskIntoConstraints = false
    let container = NSView()
    container.translatesAutoresizingMaskIntoConstraints = false
    container.setAccessibilityElement(true)
    container.setAccessibilityLabel(label)
    container.setAccessibilityIdentifier(identifier)
    container.addSubview(row)
    NSLayoutConstraint.activate([
      row.centerXAnchor.constraint(equalTo: container.centerXAnchor),
      row.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
      row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
    ])
    return container
  }

  // MARK: - Keyboard Shortcuts

  private func handleKeyPress(_ characters: String) -> Bool {
    if characters == " " {
      return recordHandledShortcut("preview", result: store.presentPreviewForHovered())
    }
    if store.matchesStatusPickerHotkey(characters) {
      return recordHandledShortcut("status", result: store.presentStatusPickerForHoveredIssue())
    }
    if store.matchesPriorityPickerHotkey(characters) {
      return recordHandledShortcut("priority", result: store.presentPriorityPickerForHoveredIssue())
    }
    if store.matchesDueDatePickerHotkey(characters) {
      return recordHandledShortcut("due date", result: store.presentDueDatePickerForHoveredIssue())
    }
    if store.matchesLabelPickerHotkey(characters) {
      return recordHandledShortcut("label", result: store.presentLabelPickerForHoveredIssue())
    }
    if store.matchesAssigneePickerHotkey(characters) {
      return recordHandledShortcut("assignee", result: store.presentAssigneePickerForHoveredIssue())
    }
    if store.matchesCopyIssueHotkey(characters) {
      return recordHandledShortcut("copy", result: store.copyHoveredIssueLink() || store.copyHoveredEventLink())
    }
    return false
  }

  private func recordHandledShortcut(_ action: String, result: Bool) -> Bool {
    if result {
      DaylineDiagnostics.record("Handled \(action) menu shortcut", category: .menuBar)
      syncChildPopover()
    }
    return result
  }

  // MARK: - Single On-Demand Child Popover (Preview & Pickers)

  private func desiredPopoverSpec() -> (key: String, anchorKey: String, vc: NSViewController)? {
    if let target = store.statusPickerTarget {
      switch target {
      case .linear(let id):
        guard let issue = store.issues.first(where: { $0.id == id }) else { return nil }
        let options = issue.workflowStates.map { state -> OptionListPickerViewController.Option in
          let style = AppKitUI.linearStatusStyle(for: state)
          let selected = state.id == issue.stateID
          return .init(
            title: state.name,
            leadingSymbol: selected ? "checkmark" : style.symbol,
            leadingColor: style.color,
            isSelected: selected,
            isDisabled: selected || store.updatingIssueTarget == target,
            accessibilityLabel: state.name,
            accessibilityValue: nil,
            accessibilityHint: "Change issue status",
            identifier: "linear.status.\(state.id)",
            action: { [weak self] in
              guard let self else { return }
              Task { await self.store.changeIssueStatus(issueID: issue.id, state: state) }
            }
          )
        }
        return ("status:linear:\(id)", "issue:\(target.key)", OptionListPickerViewController(heading: "Change Status", subtitle: issue.title, options: options))

      case .github(let id):
        guard let issue = store.githubIssues.first(where: { $0.id == id }) else { return nil }
        let options: [OptionListPickerViewController.Option] = [
          .init(title: "Open", leadingSymbol: "checkmark", leadingColor: .secondaryLabelColor, isSelected: true, isDisabled: true, accessibilityLabel: "Open", accessibilityValue: nil, accessibilityHint: nil, identifier: nil, action: {}),
          .init(title: "Closed", leadingSymbol: "checkmark.circle", leadingColor: .secondaryLabelColor, isSelected: false, isDisabled: store.updatingIssueTarget == target, accessibilityLabel: "Closed", accessibilityValue: nil, accessibilityHint: nil, identifier: "github.status.closed", action: { [weak self] in
            guard let self else { return }
            Task { await self.store.changeGitHubIssueState(issueID: issue.id, isOpen: false) }
          })
        ]
        return ("status:github:\(id)", "issue:\(target.key)", OptionListPickerViewController(heading: "Change Status", subtitle: issue.title, options: options))

      case .reminder(let id):
        guard let rem = store.appleReminders.first(where: { $0.id == id }) else { return nil }
        let options: [OptionListPickerViewController.Option] = [
          .init(title: "Incomplete", leadingSymbol: "checkmark", leadingColor: .secondaryLabelColor, isSelected: true, isDisabled: true, accessibilityLabel: "Incomplete", accessibilityValue: "Selected", accessibilityHint: nil, identifier: "reminders.status.incomplete", action: {}),
          .init(title: "Completed", leadingSymbol: "checkmark.circle.fill", leadingColor: .secondaryLabelColor, isSelected: false, isDisabled: store.updatingIssueTarget == target, accessibilityLabel: "Completed", accessibilityValue: nil, accessibilityHint: nil, identifier: "reminders.status.completed", action: { [weak self] in
            guard let self else { return }
            Task { await self.store.completeAppleReminder(id: rem.id) }
          })
        ]
        return ("status:reminder:\(id)", "issue:\(target.key)", OptionListPickerViewController(heading: "Change Status", subtitle: rem.title, options: options))
      }
    }

    if let target = store.priorityPickerTarget {
      switch target {
      case .linear(let id):
        guard let issue = store.issues.first(where: { $0.id == id }) else { return nil }
        let options = LinearPriorityOption.allCases.map { priority -> OptionListPickerViewController.Option in
          let style = AppKitUI.linearPriorityStyle(for: priority.value)
          let selected = priority.value == issue.priority
          return .init(
            title: priority.label,
            leadingSymbol: selected ? "checkmark" : style.symbol,
            leadingColor: style.color,
            isSelected: selected,
            isDisabled: selected || store.updatingPriorityTarget == target,
            accessibilityLabel: priority.label,
            accessibilityValue: selected ? "Selected" : "Not selected",
            accessibilityHint: "Change issue priority",
            identifier: "linear.priority.\(priority.value)",
            action: { [weak self] in
              guard let self else { return }
              Task { await self.store.changeIssuePriority(issueID: issue.id, priority: priority) }
            }
          )
        }
        return ("priority:linear:\(id)", "issue:\(target.key)", OptionListPickerViewController(heading: "Change Priority", subtitle: issue.title, options: options))

      case .reminder(let id):
        guard let rem = store.appleReminders.first(where: { $0.id == id }) else { return nil }
        let options = AppleReminderPriority.allCases.map { priority -> OptionListPickerViewController.Option in
          let style = AppKitUI.reminderPriorityStyle(for: priority)
          let selected = priority == rem.priority
          return .init(
            title: priority.label,
            leadingSymbol: selected ? "checkmark" : style.symbol,
            leadingColor: style.color,
            isSelected: selected,
            isDisabled: selected || store.updatingPriorityTarget == target,
            accessibilityLabel: priority.label,
            accessibilityValue: selected ? "Selected" : "Not selected",
            accessibilityHint: nil,
            identifier: "reminders.priority.\(priority.rawValue)",
            action: { [weak self] in
              guard let self else { return }
              Task { await self.store.changeAppleReminderPriority(id: rem.id, priority: priority) }
            }
          )
        }
        return ("priority:reminder:\(id)", "issue:\(target.key)", OptionListPickerViewController(heading: "Change Priority", subtitle: rem.title, options: options))

      case .github:
        return nil
      }
    }

    if let target = store.dueDatePickerTarget {
      switch target {
      case .linear(let id):
        guard let issue = store.issues.first(where: { $0.id == id }) else { return nil }
        let initial = Self.parseLinearDueDate(issue.dueDate) ?? Calendar.autoupdatingCurrent.startOfDay(for: Date())
        let vc = DueDatePickerPopoverController(
          title: issue.title,
          initialDate: initial,
          hasDueDate: issue.dueDate != nil,
          isDisabled: store.updatingDueDateTarget == target,
          calendarIdentifier: "linear.dueDate.calendar.\(issue.id)",
          removeIdentifier: "linear.dueDate.remove.\(issue.id)",
          onSelectDate: { [weak self] date in
            guard let self else { return }
            Task { await self.store.changeIssueDueDate(issueID: issue.id, dueDate: date) }
          },
          onRemove: { [weak self] in
            guard let self else { return }
            Task { await self.store.changeIssueDueDate(issueID: issue.id, dueDate: nil) }
          }
        )
        return ("dueDate:linear:\(id)", "issue:\(target.key)", vc)

      case .reminder(let id):
        guard let rem = store.appleReminders.first(where: { $0.id == id }) else { return nil }
        let initial = rem.dueDate?.date ?? Calendar.autoupdatingCurrent.startOfDay(for: Date())
        let vc = DueDatePickerPopoverController(
          title: rem.title,
          initialDate: initial,
          hasDueDate: rem.dueDate != nil,
          isDisabled: store.updatingDueDateTarget == target,
          calendarIdentifier: "reminders.dueDate.calendar.\(rem.id)",
          removeIdentifier: "reminders.dueDate.remove.\(rem.id)",
          onSelectDate: { [weak self] date in
            guard let self else { return }
            Task { await self.store.changeAppleReminderDueDate(id: rem.id, dueDate: date) }
          },
          onRemove: { [weak self] in
            guard let self else { return }
            Task { await self.store.changeAppleReminderDueDate(id: rem.id, dueDate: nil) }
          }
        )
        return ("dueDate:reminder:\(id)", "issue:\(target.key)", vc)

      case .github:
        return nil
      }
    }

    if let target = store.labelPickerTarget {
      let title: String? = switch target {
      case .linear(let id): store.issues.first(where: { $0.id == id })?.title
      case .github(let id): store.githubIssues.first(where: { $0.id == id })?.title
      case .reminder: nil
      }
      guard let title else { return nil }
      let vc = IssueMultiValuePickerViewController(store: store, target: target, title: title, kind: .labels)
      return ("labels:\(target.key)", "issue:\(target.key)", vc)
    }

    if let target = store.assigneePickerTarget {
      let title: String? = switch target {
      case .linear(let id): store.issues.first(where: { $0.id == id })?.title
      case .github(let id): store.githubIssues.first(where: { $0.id == id })?.title
      case .reminder: nil
      }
      guard let title else { return nil }
      let vc = IssueMultiValuePickerViewController(store: store, target: target, title: title, kind: .assignees)
      return ("assignees:\(target.key)", "issue:\(target.key)", vc)
    }

    if let preview = store.previewTarget {
      switch preview {
      case .event(let id):
        let allEvents = store.events + store.tomorrowEvents + store.visibleAllDayEvents + store.visibleTomorrowAllDayEvents
        guard let event = allEvents.first(where: { $0.id == id }) else { return nil }
        return ("preview:event:\(id)", "event:\(id)", PopoverFactory.makeEventPreview(event: event, timeZone: store.displayTimeZone))
      case .issue(let target):
        switch target {
        case .linear(let id):
          guard let issue = store.issues.first(where: { $0.id == id }) else { return nil }
          return ("preview:linear:\(id)", "issue:\(target.key)", PopoverFactory.makeLinearIssuePreview(issue: issue))
        case .github(let id):
          guard let issue = store.githubIssues.first(where: { $0.id == id }) else { return nil }
          return ("preview:github:\(id)", "issue:\(target.key)", PopoverFactory.makeGitHubIssuePreview(issue: issue))
        case .reminder(let id):
          guard let rem = store.appleReminders.first(where: { $0.id == id }) else { return nil }
          return ("preview:reminder:\(id)", "issue:\(target.key)", PopoverFactory.makeAppleReminderPreview(reminder: rem, timeZone: store.displayTimeZone))
        }
      }
    }

    return nil
  }

  private func syncChildPopover() {
    guard let spec = desiredPopoverSpec() else {
      closeChildPopover(clearStoreState: false)
      return
    }
    if activePopoverKey == spec.key, activeChildPopover?.isShown == true {
      return
    }
    closeChildPopover(clearStoreState: false)
    guard let anchor = rowViewsByKey[spec.anchorKey], anchor.window != nil else { return }

    let pop = NSPopover()
    pop.behavior = .transient
    pop.animates = false
    pop.contentViewController = spec.vc
    pop.delegate = self
    activeChildPopover = pop
    activePopoverKey = spec.key
    // Anchor to the persistent root visualEffect view so rebuilding list rows
    // (e.g. toggling a label) never tears down an open child popover.
    let anchorRect = anchor.convert(anchor.bounds, to: visualEffect)
    pop.show(relativeTo: anchorRect, of: visualEffect, preferredEdge: .maxX)
  }

  private func closeChildPopover(clearStoreState: Bool) {
    let pop = activeChildPopover
    activeChildPopover = nil
    activePopoverKey = nil
    pop?.delegate = nil
    pop?.close()
    pop?.contentViewController = nil
    if clearStoreState {
      store.dismissStatusPicker()
      store.dismissPriorityPicker()
      store.dismissDueDatePicker()
      store.dismissLabelPicker()
      store.dismissAssigneePicker()
      store.dismissPreview()
    }
  }

  func popoverDidClose(_ notification: Notification) {
    guard (notification.object as? NSPopover) === activeChildPopover else { return }
    closeChildPopover(clearStoreState: true)
  }

  private static func parseLinearDueDate(_ rawDate: String?) -> Date? {
    guard let rawDate else { return nil }
    let parts = rawDate.split(separator: "-")
    guard parts.count == 3,
          let y = Int(parts[0]),
          let m = Int(parts[1]),
          let d = Int(parts[2]) else { return nil }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = .autoupdatingCurrent
    return cal.date(from: DateComponents(year: y, month: m, day: d))
  }
}

private extension IssueActionTarget {
  var key: String {
    switch self {
    case .linear(let id): "linear:\(id)"
    case .github(let id): "github:\(id)"
    case .reminder(let id): "reminder:\(id)"
    }
  }
}

// MARK: - Helper Views for Menu Rows

/// Non-flipped container applying a single GPU `CAGradientLayer` mask to fade scrolled
/// content at the top (or beneath the pinned tab bar) and bottom edges without per-row gradients.
private final class ScrollMaskContainerView: NSView {
  var onPointerMoved: ((NSPoint) -> Void)?
  var onPointerExited: (() -> Void)?

  private let maskLayer = CAGradientLayer()
  private var trackingArea: NSTrackingArea?
  private var lastViewportHeight: CGFloat = 0
  private var lastTopClear: CGFloat = 0
  private var lastTopOpaque: CGFloat = 0
  private var lastBottomFade: CGFloat = 0

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    maskLayer.startPoint = CGPoint(x: 0.5, y: 1.0) // Top edge in non-flipped CALayer coordinates
    maskLayer.endPoint = CGPoint(x: 0.5, y: 0.0)   // Bottom edge
    layer?.mask = maskLayer
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingArea { removeTrackingArea(trackingArea) }
    let area = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(area)
    trackingArea = area
  }

  override func mouseEntered(with event: NSEvent) {
    onPointerMoved?(event.locationInWindow)
  }

  override func mouseMoved(with event: NSEvent) {
    onPointerMoved?(event.locationInWindow)
  }

  override func mouseExited(with event: NSEvent) {
    onPointerExited?()
  }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    maskLayer.frame = bounds
    CATransaction.commit()
    if bounds.height > 0 {
      applyMask(
        viewportHeight: bounds.height,
        topClear: lastTopClear,
        topOpaque: lastTopOpaque,
        bottomFade: lastBottomFade
      )
    }
  }

  func updateMask(viewportHeight: CGFloat, topClear: CGFloat, topOpaque: CGFloat, bottomFade: CGFloat) {
    lastViewportHeight = viewportHeight
    lastTopClear = topClear
    lastTopOpaque = topOpaque
    lastBottomFade = bottomFade
    applyMask(viewportHeight: viewportHeight, topClear: topClear, topOpaque: topOpaque, bottomFade: bottomFade)
  }

  private func applyMask(viewportHeight: CGFloat, topClear: CGFloat, topOpaque: CGFloat, bottomFade: CGFloat) {
    let height = max(viewportHeight, 1)
    let clearColor = NSColor.clear.cgColor
    let opaqueColor = NSColor.black.cgColor

    let hasTopFade = topClear > 0.5 || topOpaque > 0.5
    let hasBottomFade = bottomFade > 0.5

    let topClearLoc = min(max(topClear / height, 0), 1)
    let topOpaqueLoc = min(max(topOpaque / height, topClearLoc), 1)
    let bottomOpaqueLoc = min(max((height - bottomFade) / height, topOpaqueLoc), 1)

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    maskLayer.frame = bounds
    if !hasTopFade && !hasBottomFade {
      maskLayer.colors = [opaqueColor, opaqueColor]
      maskLayer.locations = [0, 1]
    } else {
      let topEdgeColor = hasTopFade ? clearColor : opaqueColor
      let bottomEdgeColor = hasBottomFade ? clearColor : opaqueColor
      if topClearLoc > 0.001 {
        maskLayer.colors = [clearColor, clearColor, opaqueColor, opaqueColor, bottomEdgeColor]
        maskLayer.locations = [
          0 as NSNumber,
          topClearLoc as NSNumber,
          topOpaqueLoc as NSNumber,
          bottomOpaqueLoc as NSNumber,
          1 as NSNumber,
        ]
      } else {
        maskLayer.colors = [topEdgeColor, opaqueColor, opaqueColor, bottomEdgeColor]
        maskLayer.locations = [
          0 as NSNumber,
          topOpaqueLoc as NSNumber,
          bottomOpaqueLoc as NSNumber,
          1 as NSNumber,
        ]
      }
    }
    CATransaction.commit()
  }
}

/// Transparent overlay hosting the pinned tab bar above the masked scroll view while
/// forwarding scroll-wheel gestures over empty bar space straight to the scroll view.
private final class ScrollForwardingOverlayView: NSView {
  weak var targetScrollView: NSScrollView?

  override func scrollWheel(with event: NSEvent) {
    targetScrollView?.scrollWheel(with: event)
  }
}

private final class RoundedRowCard: NSView {
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    translatesAutoresizingMaskIntoConstraints = false
    wantsLayer = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var wantsUpdateLayer: Bool { true }

  override func updateLayer() {
    super.updateLayer()
    layer?.cornerRadius = 8
    layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
  }
}

@MainActor
private final class ClosureMenuItem: NSMenuItem {
  private let handler: () -> Void

  init(title: String, symbol: String? = nil, handler: @escaping () -> Void) {
    self.handler = handler
    super.init(title: title, action: #selector(invoke), keyEquivalent: "")
    self.target = self
    if let symbol {
      self.image = AppKitUI.symbolImage(symbol, pointSize: 13)
    }
  }

  @available(*, unavailable)
  required init(coder: NSCoder) { fatalError() }

  @objc private func invoke() {
    handler()
  }
}

@MainActor
private func makeMetadataPill(title: String, symbol: String, color: NSColor) -> NSView {
  let icon = NSImageView()
  icon.image = AppKitUI.symbolImage(symbol, pointSize: 10, weight: .semibold)
  icon.contentTintColor = color
  icon.translatesAutoresizingMaskIntoConstraints = false
  let text = AppKitUI.label(title, font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
  let stack = NSStackView(views: [icon, text])
  stack.orientation = .horizontal
  stack.alignment = .centerY
  stack.spacing = 4
  stack.translatesAutoresizingMaskIntoConstraints = false
  return stack
}

private struct VirtualizedRowSpec {
  let key: String
  let makeView: () -> NSView
}

/// Viewport-virtualized list container using manual frame layout (zero AutoLayout constraints
/// per row) so long Linear/Reminders lists materialize only the ~16 visible rows.
@MainActor
private final class VirtualizedRowListView: NSView {
  private var specs: [VirtualizedRowSpec] = []
  private var rowHeight: CGFloat = workItemRowHeight
  private var materialized: [Int: NSView] = [:]
  private var staticView: NSView?
  private let overscanPoints: CGFloat = 200

  override var isFlipped: Bool { true }

  func clear() {
    specs.removeAll()
    for view in materialized.values {
      view.removeFromSuperview()
    }
    materialized.removeAll()
    staticView?.removeFromSuperview()
    staticView = nil
  }

  func setRows(_ rows: [VirtualizedRowSpec], rowHeight: CGFloat) {
    clear()
    self.specs = rows
    self.rowHeight = rowHeight
  }

  func setStaticContent(_ view: NSView) {
    clear()
    view.translatesAutoresizingMaskIntoConstraints = false
    addSubview(view)
    NSLayoutConstraint.activate([
      view.topAnchor.constraint(equalTo: topAnchor),
      view.leadingAnchor.constraint(equalTo: leadingAnchor),
      view.trailingAnchor.constraint(equalTo: trailingAnchor),
      view.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
    staticView = view
  }

  func updateVisibleRows(in visibleRect: NSRect, onRowChange: (String, NSView?) -> Void) {
    guard !specs.isEmpty, rowHeight > 0 else { return }
    let width = bounds.width > 0 ? bounds.width : visibleRect.width
    let minY = max(0, visibleRect.minY - overscanPoints)
    let maxY = max(minY, visibleRect.maxY + overscanPoints)
    let startIndex = max(0, Int(floor(minY / rowHeight)))
    let endIndex = min(specs.count - 1, Int(ceil(maxY / rowHeight)))

    guard startIndex <= endIndex else { return }
    let desiredRange = startIndex...endIndex

    for (index, view) in materialized where !desiredRange.contains(index) {
      view.removeFromSuperview()
      materialized.removeValue(forKey: index)
      if index < specs.count {
        onRowChange(specs[index].key, nil)
      }
    }

    for index in desiredRange {
      let frame = NSRect(x: 0, y: CGFloat(index) * rowHeight, width: width, height: rowHeight)
      if let existing = materialized[index] {
        if existing.frame != frame {
          existing.frame = frame
        }
      } else {
        let view = specs[index].makeView()
        view.translatesAutoresizingMaskIntoConstraints = true
        view.frame = frame
        addSubview(view)
        materialized[index] = view
        onRowChange(specs[index].key, view)
      }
    }
  }

  override func layout() {
    super.layout()
    let width = bounds.width
    guard width > 0 else { return }
    for (index, view) in materialized {
      let frame = NSRect(x: 0, y: CGFloat(index) * rowHeight, width: width, height: rowHeight)
      if view.frame != frame {
        view.frame = frame
      }
    }
  }
}

private struct MetadataPillSpec {
  let title: String
  let symbol: String
  let color: NSColor
  var trailing: Bool = false
}

/// Zero-subview row surface that directly draws a single-line title plus metadata pills
/// (or a note timestamp subtitle), avoiding nested `NSStackView` / AutoLayout overhead.
private final class PressableContentHost: NSView {
  var onAccessibilityPress: (() -> Void)?
  var drawnTitle: String? {
    didSet { needsDisplay = true }
  }
  var drawnSubtitle: String? {
    didSet { needsDisplay = true }
  }
  var drawnPills: [MetadataPillSpec] = [] {
    didSet { needsDisplay = true }
  }

  private static let titleParagraphStyle: NSParagraphStyle = {
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byTruncatingTail
    return style
  }()
  private static let titleFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
  private static let pillFont = NSFont.systemFont(ofSize: 11, weight: .regular)
  private static let subtitleFont = NSFont.systemFont(ofSize: 10, weight: .regular)

  override var isFlipped: Bool { true }

  override func accessibilityPerformPress() -> Bool {
    guard let onAccessibilityPress else { return false }
    onAccessibilityPress()
    return true
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard let title = drawnTitle else { return }

    let leftInset: CGFloat = 10
    let rightEdge = bounds.width - 10
    let maxWidth = max(0, rightEdge - leftInset)

    let titleAttrs: [NSAttributedString.Key: Any] = [
      .font: Self.titleFont,
      .foregroundColor: NSColor.labelColor,
      .paragraphStyle: Self.titleParagraphStyle,
    ]
    (title as NSString).draw(
      in: NSRect(x: leftInset, y: 7, width: maxWidth, height: 16),
      withAttributes: titleAttrs
    )

    if let subtitle = drawnSubtitle {
      let subAttrs: [NSAttributedString.Key: Any] = [
        .font: Self.subtitleFont,
        .foregroundColor: NSColor.tertiaryLabelColor,
        .paragraphStyle: Self.titleParagraphStyle,
      ]
      (subtitle as NSString).draw(
        in: NSRect(x: leftInset, y: 26, width: maxWidth, height: 14),
        withAttributes: subAttrs
      )
      return
    }

    guard !drawnPills.isEmpty else { return }
    let pillAttrs: [NSAttributedString.Key: Any] = [
      .font: Self.pillFont,
      .foregroundColor: NSColor.secondaryLabelColor,
      .paragraphStyle: Self.titleParagraphStyle,
    ]

    let rowY: CGFloat = 25
    let rowHeight: CGFloat = 14
    let iconGap: CGFloat = 4
    let pillGap: CGFloat = 7

    var leadingLimit = rightEdge
    for pill in drawnPills where pill.trailing {
      let textSize = (pill.title as NSString).size(withAttributes: pillAttrs)
      let icon = AppKitUI.symbolImage(pill.symbol, pointSize: 10, weight: .semibold, color: pill.color)
      let iconW = icon?.size.width ?? 0
      let totalW = iconW + (iconW > 0 ? iconGap : 0) + ceil(textSize.width)
      let startX = leadingLimit - totalW
      guard startX >= leftInset else { break }
      drawPill(pill, icon: icon, atX: startX, y: rowY, height: rowHeight, maxTextWidth: ceil(textSize.width), attrs: pillAttrs)
      leadingLimit = startX - pillGap
    }

    var cursorX = leftInset
    for pill in drawnPills where !pill.trailing {
      let remaining = leadingLimit - cursorX
      guard remaining > 16 else { break }
      let icon = AppKitUI.symbolImage(pill.symbol, pointSize: 10, weight: .semibold, color: pill.color)
      let iconW = icon?.size.width ?? 0
      let textSize = (pill.title as NSString).size(withAttributes: pillAttrs)
      let availText = max(0, remaining - iconW - (iconW > 0 ? iconGap : 0))
      let drawW = min(ceil(textSize.width), availText)
      drawPill(pill, icon: icon, atX: cursorX, y: rowY, height: rowHeight, maxTextWidth: drawW, attrs: pillAttrs)
      cursorX += iconW + (iconW > 0 ? iconGap : 0) + drawW + pillGap
    }
  }

  private func drawPill(
    _ pill: MetadataPillSpec,
    icon: NSImage?,
    atX x: CGFloat,
    y: CGFloat,
    height: CGFloat,
    maxTextWidth: CGFloat,
    attrs: [NSAttributedString.Key: Any]
  ) {
    var textX = x
    if let icon {
      let iconSize = icon.size
      let iconY = y + round((height - iconSize.height) / 2)
      icon.draw(in: NSRect(x: x, y: iconY, width: iconSize.width, height: iconSize.height))
      textX += iconSize.width + 4
    }
    if maxTextWidth > 0 {
      (pill.title as NSString).draw(
        in: NSRect(x: textX, y: y, width: maxTextWidth, height: height),
        withAttributes: attrs
      )
    }
  }
}

/// Interactive menu row base with zero-allocation hover highlight, manual frame layout
/// (no AutoLayout solver overhead), optional swipe-to-reveal destructive button, and context menu.
private class InteractiveRowContainer: NSView {
  var onHoverChanged: ((Bool) -> Void)?
  var onClick: ((NSEvent.ModifierFlags) -> Void)?
  var contextMenuProvider: (() -> NSMenu?)?

  let contentHost = PressableContentHost()
  private var revealButton: NSView?
  private var revealOffset: CGFloat = 0
  private var revealAnimationGeneration: Int = 0
  private var lastLaidOutBoundsSize: NSSize = .zero
  private var hoverTint: NSColor = NSColor.labelColor.withAlphaComponent(0.06)
  private var baseBackground: NSColor = .clear
  private(set) var isHovered = false

  var supportsSwipeReveal: Bool { revealActionBuilder != nil }
  var currentRevealOffset: CGFloat {
    if let presentation = contentHost.layer?.presentation() {
      return max(0, -presentation.frame.origin.x)
    }
    return revealOffset
  }

  func setHovered(_ hovered: Bool) {
    guard isHovered != hovered else { return }
    isHovered = hovered
    updateRowFill()
    onHoverChanged?(isHovered)
  }
  private let isClickable: Bool
  private let revealActionBuilder: (() -> NSView)?

  init(
    height: CGFloat,
    useAutoLayout: Bool = false,
    isClickable: Bool = true,
    baseBackground: NSColor = .clear,
    hoverTint: NSColor = NSColor.labelColor.withAlphaComponent(0.06),
    revealActionBuilder: (() -> NSView)? = nil
  ) {
    self.isClickable = isClickable
    self.baseBackground = baseBackground
    self.hoverTint = hoverTint
    self.revealActionBuilder = revealActionBuilder
    super.init(frame: NSRect(x: 0, y: 0, width: menuWidth - 20, height: height))
    translatesAutoresizingMaskIntoConstraints = !useAutoLayout
    wantsLayer = true
    layer?.masksToBounds = true

    contentHost.translatesAutoresizingMaskIntoConstraints = true
    contentHost.wantsLayer = true
    contentHost.layer?.cornerRadius = 8
    contentHost.onAccessibilityPress = { [weak self] in
      guard let self, self.isClickable else { return }
      self.onClick?([])
    }
    addSubview(contentHost)

    if useAutoLayout {
      heightAnchor.constraint(equalToConstant: height).isActive = true
    }
    updateRowFill()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    guard bounds.size != lastLaidOutBoundsSize else { return }
    lastLaidOutBoundsSize = bounds.size
    positionSwipeViews(offset: revealOffset)
  }

  func updateRowFill() {
    contentHost.layer?.backgroundColor = (isHovered ? hoverTint : baseBackground).cgColor
  }

  override func mouseUp(with event: NSEvent) {
    guard isClickable else { return }
    let point = convert(event.locationInWindow, from: nil)
    if let revealButton, revealButton.frame.contains(point) { return }
    if bounds.contains(point) {
      if revealOffset > 0 {
        setRevealOffset(0, animated: true)
        return
      }
      onClick?(event.modifierFlags)
    }
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    contextMenuProvider?()
  }

  /// Tracks a live two-finger swipe frame-by-frame with zero AutoLayout churn.
  func applyInteractiveRevealOffset(_ offset: CGFloat) {
    revealAnimationGeneration += 1
    contentHost.layer?.removeAllAnimations()
    revealButton?.layer?.removeAllAnimations()

    let clamped = max(0, offset)
    revealOffset = clamped

    if clamped > 0 {
      ensureRevealButtonMounted(initialOffset: clamped)
    }
    positionSwipeViews(offset: clamped)
    if clamped == 0, let btn = revealButton {
      btn.removeFromSuperview()
      revealButton = nil
    }
  }

  /// Smoothly snaps the row to `0` (closed) or `destructiveRevealWidth` (open).
  func setRevealOffset(_ offset: CGFloat, animated: Bool) {
    let target = min(max(offset, 0), destructiveRevealWidth)
    let visibleStart = currentRevealOffset
    revealAnimationGeneration += 1
    let generation = revealAnimationGeneration

    contentHost.layer?.removeAllAnimations()
    revealButton?.layer?.removeAllAnimations()
    positionSwipeViews(offset: visibleStart)

    if target > 0 {
      ensureRevealButtonMounted(initialOffset: visibleStart)
    }
    revealOffset = target

    guard animated && (abs(target - visibleStart) > 0.25 || (target == 0 && revealButton != nil)) else {
      positionSwipeViews(offset: target)
      if target == 0, let btn = revealButton {
        btn.removeFromSuperview()
        revealButton = nil
      }
      return
    }

    let targetContentFrame = NSRect(x: -target, y: 0, width: bounds.width, height: bounds.height)
    let targetRevealFrame = revealButtonFrame(for: target)
    let targetAlpha: CGFloat = target > 0 ? 1 : 0

    NSAnimationContext.runAnimationGroup({ context in
      context.duration = 0.22
      context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
      context.allowsImplicitAnimation = true
      self.contentHost.animator().frame = targetContentFrame
      if let btn = self.revealButton {
        btn.animator().frame = targetRevealFrame
        btn.animator().alphaValue = targetAlpha
      }
    }, completionHandler: { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.revealAnimationGeneration == generation else { return }
        if self.revealOffset == 0, let btn = self.revealButton {
          btn.removeFromSuperview()
          self.revealButton = nil
        }
      }
    })
  }

  private func ensureRevealButtonMounted(initialOffset: CGFloat) {
    guard revealButton == nil, let builder = revealActionBuilder else { return }
    let btn = builder()
    btn.translatesAutoresizingMaskIntoConstraints = true
    btn.wantsLayer = true
    btn.frame = revealButtonFrame(for: initialOffset)
    btn.alphaValue = min(max(initialOffset / destructiveRevealWidth, 0), 1)
    addSubview(btn, positioned: .below, relativeTo: contentHost)
    btn.layoutSubtreeIfNeeded()
    revealButton = btn
  }

  private func revealButtonFrame(for offset: CGFloat) -> NSRect {
    let laneX: CGFloat
    if offset <= destructiveRevealWidth {
      laneX = bounds.width - offset
    } else {
      let extra = offset - destructiveRevealWidth
      laneX = bounds.width - destructiveRevealWidth - extra * 0.5
    }
    return NSRect(x: laneX, y: 0, width: destructiveRevealWidth, height: bounds.height)
  }

  private func positionSwipeViews(offset: CGFloat) {
    contentHost.frame = NSRect(x: -offset, y: 0, width: bounds.width, height: bounds.height)
    if let revealButton {
      revealButton.frame = revealButtonFrame(for: offset)
      revealButton.alphaValue = min(max(offset / destructiveRevealWidth, 0), 1)
    }
  }

  override func accessibilityPerformPress() -> Bool {
    guard isClickable else { return false }
    onClick?([])
    return true
  }
}

@MainActor
private func makeCompactDestructiveActionButton(
  systemImage: String,
  accessibilityLabel: String,
  accessibilityHint: String,
  accessibilityIdentifier: String,
  confirmationTitle: String,
  confirmationMessage: String,
  onBeforeConfirm: @escaping () -> Void,
  action: @escaping () -> Void
) -> NSView {
  let circle = NSView()
  circle.wantsLayer = true
  circle.layer?.backgroundColor = NSColor.systemRed.cgColor
  circle.layer?.cornerRadius = destructiveButtonSize / 2
  circle.translatesAutoresizingMaskIntoConstraints = false

  let icon = NSImageView()
  icon.image = AppKitUI.symbolImage(systemImage, pointSize: 13, weight: .semibold, color: .white)
  icon.translatesAutoresizingMaskIntoConstraints = false
  circle.addSubview(icon)

  let actionBtn = ClosureButton(title: "") {
    onBeforeConfirm()
    DispatchQueue.main.async {
      AppKitUI.confirmDestructiveAction(
        title: confirmationTitle,
        message: confirmationMessage,
        confirmationLabel: accessibilityLabel,
        action: action
      )
    }
  }
  actionBtn.isBordered = false
  actionBtn.title = ""
  actionBtn.toolTip = accessibilityLabel
  actionBtn.setAccessibilityLabel(accessibilityLabel)
  actionBtn.setAccessibilityHelp(accessibilityHint)
  actionBtn.setAccessibilityIdentifier(accessibilityIdentifier)
  actionBtn.addSubview(circle)

  NSLayoutConstraint.activate([
    circle.widthAnchor.constraint(equalToConstant: destructiveButtonSize),
    circle.heightAnchor.constraint(equalToConstant: destructiveButtonSize),
    circle.centerXAnchor.constraint(equalTo: actionBtn.centerXAnchor),
    circle.centerYAnchor.constraint(equalTo: actionBtn.centerYAnchor),
    icon.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
    icon.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
  ])
  return actionBtn
}

// MARK: - Event Row

private final class EventRowView: InteractiveRowContainer {
  init(
    event: CalendarEventItem,
    now: Date,
    timeZone: TimeZone,
    showsSource: Bool,
    isCopied: Bool,
    onHover: @escaping (Bool) -> Void,
    onClick: @escaping () -> Void
  ) {
    let showsSourceLabel = showsSource && event.sourceLabel != nil
    let height = showsSourceLabel ? eventRowHeight : compactEventRowHeight
    let isCurrent = !event.isAllDay && event.isHappening(at: now)
    let baseBG: NSColor = isCurrent ? NSColor.systemGreen.withAlphaComponent(0.10) : .clear
    let hoverBG: NSColor = isCurrent
      ? NSColor.systemGreen.withAlphaComponent(0.16)
      : NSColor.labelColor.withAlphaComponent(0.06)

    super.init(height: height, useAutoLayout: true, isClickable: event.openURL != nil, baseBackground: baseBG, hoverTint: hoverBG)
    self.onHoverChanged = onHover
    self.onClick = { _ in onClick() }

    let timeText = event.isAllDay
      ? "All day"
      : DisplayFormatters.eventTimeRange(start: event.startDate, end: event.endDate, now: now, timeZone: timeZone)

    let timeLabel = AppKitUI.label(
      timeText,
      font: .monospacedDigitSystemFont(ofSize: 11, weight: .regular),
      color: .secondaryLabelColor
    )
    timeLabel.widthAnchor.constraint(equalToConstant: 112).isActive = true

    let titleStack = NSStackView()
    titleStack.orientation = .vertical
    titleStack.alignment = .leading
    titleStack.spacing = 2
    titleStack.translatesAutoresizingMaskIntoConstraints = false
    titleStack.addArrangedSubview(AppKitUI.label(
      event.title,
      font: .systemFont(ofSize: 12, weight: .medium),
      color: .labelColor,
      lineLimit: showsSourceLabel ? 2 : 1
    ))
    if showsSource, let sourceLabel = event.sourceLabel {
      titleStack.addArrangedSubview(AppKitUI.label(sourceLabel, font: .systemFont(ofSize: 11), color: .secondaryLabelColor))
    }

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

    var views: [NSView] = [timeLabel, titleStack, spacer]
    if isCopied {
      views.append(makeMetadataPill(title: "Copied", symbol: "checkmark", color: .systemGreen))
    }

    let row = NSStackView(views: views)
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 10
    row.translatesAutoresizingMaskIntoConstraints = false
    contentHost.addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 10),
      row.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -10),
      row.centerYAnchor.constraint(equalTo: contentHost.centerYAnchor),
    ])

    var a11yLabel = "\(event.title), \(timeText)"
    if let source = event.accessibilitySourceLabel {
      a11yLabel += ", \(source)"
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(a11yLabel)
    setAccessibilityHelp(
      event.openURL == nil
        ? "No openable link is available. Press Space to preview while hovering."
        : "Open meeting link, location link, or calendar event. Press Space to preview while hovering."
    )
    setAccessibilityEnabled(event.openURL != nil)
    setAccessibilityIdentifier("calendar.event.\(event.id)")
  }
}

// MARK: - Linear Issue Row

@MainActor
private final class LinearIssueRowView: InteractiveRowContainer {
  init(
    issue: LinearIssueItem,
    store: StatusStore,
    isCopied: Bool,
    isUpdating: Bool,
    onHover: @escaping (Bool) -> Void,
    onClick: @escaping (NSEvent.ModifierFlags) -> Void,
    onBeforeConfirm: @escaping () -> Void,
    onCancel: @escaping () -> Void
  ) {
    super.init(
      height: workItemRowHeight,
      revealActionBuilder: {
        makeCompactDestructiveActionButton(
          systemImage: "trash",
          accessibilityLabel: "Cancel Linear issue",
          accessibilityHint: "Moves this Linear issue to its canceled state",
          accessibilityIdentifier: "linear.cancel.\(issue.id)",
          confirmationTitle: "Cancel issue?",
          confirmationMessage: "Move \(issue.id) to its canceled Linear state.",
          onBeforeConfirm: onBeforeConfirm,
          action: onCancel
        )
      }
    )
    self.onHoverChanged = onHover
    self.onClick = onClick
    self.contextMenuProvider = {
      let menu = NSMenu()
      let item = ClosureMenuItem(title: "Cancel Issue", symbol: "xmark.circle") {
        onBeforeConfirm()
        DispatchQueue.main.async {
          AppKitUI.confirmDestructiveAction(
            title: "Cancel issue?",
            message: "Move \(issue.id) to its canceled Linear state.",
            confirmationLabel: "Cancel Linear issue",
            action: onCancel
          )
        }
      }
      item.setAccessibilityIdentifier("linear.cancelContext.\(issue.id)")
      menu.addItem(item)
      return menu
    }

    let statusStyle = AppKitUI.linearStatusStyle(stateName: issue.stateName)
    let prioStyle = AppKitUI.linearPriorityStyle(for: issue.priority)

    var pills: [MetadataPillSpec] = [
      MetadataPillSpec(title: issue.stateName, symbol: statusStyle.symbol, color: statusStyle.color),
      MetadataPillSpec(title: issue.priorityLabel, symbol: prioStyle.symbol, color: prioStyle.color),
    ]
    if let assignee = issue.assignee, store.issueRowFields.contains(.assignee) {
      pills.append(MetadataPillSpec(title: assignee.label, symbol: "person", color: .secondaryLabelColor))
    }
    if !issue.labels.isEmpty, store.issueRowFields.contains(.labels) {
      let summary = issue.labels.count > 1 ? "\(issue.labels[0].label) +\(issue.labels.count - 1)" : issue.labels[0].label
      pills.append(MetadataPillSpec(title: summary, symbol: "tag", color: .secondaryLabelColor))
    }
    if let project = issue.projectName, !project.isEmpty, store.issueRowFields.contains(.project) {
      pills.append(MetadataPillSpec(title: project, symbol: "folder", color: .secondaryLabelColor))
    }
    if let updatedAt = issue.updatedAt, store.issueRowFields.contains(.updated) {
      let rel = DisplayFormatters.relative.localizedString(for: updatedAt, relativeTo: Date())
      pills.append(MetadataPillSpec(title: "Updated \(rel)", symbol: "clock", color: .secondaryLabelColor))
    }
    if let dueDate = issue.dueDate, !dueDate.isEmpty, store.issueRowFields.contains(.dueDate) {
      pills.append(MetadataPillSpec(title: DisplayFormatters.linearDueDate(dueDate), symbol: "calendar", color: .secondaryLabelColor))
    }
    if isCopied {
      pills.append(MetadataPillSpec(title: "Copied", symbol: "checkmark", color: .systemGreen, trailing: true))
    } else if isUpdating {
      pills.append(MetadataPillSpec(title: "Updating", symbol: "clock.arrow.circlepath", color: .secondaryLabelColor, trailing: true))
    }

    contentHost.drawnTitle = issue.title.compactLine(limit: 72)
    contentHost.drawnPills = pills

    var labelParts = [issue.title, issue.stateName, issue.priorityLabel]
    if let dueDate = issue.dueDate, !dueDate.isEmpty, store.issueRowFields.contains(.dueDate) {
      labelParts.append("Due \(DisplayFormatters.linearDueDate(dueDate))")
    }
    // Keep accessibility on contentHost so swipe-revealed delete button remains a distinct sibling element.
    contentHost.setAccessibilityElement(true)
    contentHost.setAccessibilityRole(.button)
    contentHost.setAccessibilityLabel(labelParts.joined(separator: ", "))
    contentHost.setAccessibilityIdentifier("linear.issue.\(issue.id)")
  }
}

// MARK: - GitHub Issue Row

@MainActor
private final class GitHubIssueRowView: InteractiveRowContainer {
  init(
    issue: GitHubIssueItem,
    store: StatusStore,
    isCopied: Bool,
    onHover: @escaping (Bool) -> Void,
    onClick: @escaping (NSEvent.ModifierFlags) -> Void
  ) {
    super.init(height: workItemRowHeight)
    self.onHoverChanged = onHover
    self.onClick = onClick

    var pills: [MetadataPillSpec] = [
      MetadataPillSpec(title: issue.reference, symbol: "smallcircle.filled.circle", color: .systemGreen)
    ]
    if !issue.assignees.isEmpty, store.issueRowFields.contains(.assignee) {
      let first = issue.assignees[0].login
      let summary = issue.assignees.count > 1 ? "\(first) +\(issue.assignees.count - 1)" : first
      pills.append(MetadataPillSpec(title: summary, symbol: "person", color: .secondaryLabelColor))
    }
    if !issue.labels.isEmpty, store.issueRowFields.contains(.labels) {
      let first = issue.labels[0].name
      let summary = issue.labels.count > 1 ? "\(first) +\(issue.labels.count - 1)" : first
      pills.append(MetadataPillSpec(title: summary, symbol: "tag", color: .secondaryLabelColor))
    }
    if let updatedAt = issue.updatedAt, store.issueRowFields.contains(.updated) {
      let rel = DisplayFormatters.relative.localizedString(for: updatedAt, relativeTo: Date())
      pills.append(MetadataPillSpec(title: "Updated \(rel)", symbol: "clock", color: .secondaryLabelColor))
    }
    if isCopied {
      pills.append(MetadataPillSpec(title: "Copied", symbol: "checkmark", color: .systemGreen, trailing: true))
    }

    contentHost.drawnTitle = issue.title.compactLine(limit: 72)
    contentHost.drawnPills = pills

    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel("\(issue.title), \(issue.reference)")
    setAccessibilityIdentifier("github.issue.\(issue.id)")
  }
}

// MARK: - Apple Reminder Row

@MainActor
private final class AppleReminderRowView: InteractiveRowContainer {
  init(
    reminder: AppleReminderItem,
    store: StatusStore,
    onHover: @escaping (Bool) -> Void,
    onClick: @escaping () -> Void,
    onBeforeConfirm: @escaping () -> Void,
    onComplete: @escaping () -> Void,
    onDelete: @escaping () -> Void
  ) {
    let target = IssueActionTarget.reminder(reminder.id)
    super.init(
      height: workItemRowHeight,
      revealActionBuilder: reminder.allowsModifications ? {
        makeCompactDestructiveActionButton(
          systemImage: "trash",
          accessibilityLabel: "Delete Apple Reminder",
          accessibilityHint: "Permanently deletes this reminder",
          accessibilityIdentifier: "reminders.delete.\(reminder.id)",
          confirmationTitle: "Delete reminder?",
          confirmationMessage: "Delete \(reminder.title.compactLine(limit: 64)) from Apple Reminders.",
          onBeforeConfirm: onBeforeConfirm,
          action: onDelete
        )
      } : nil
    )
    self.onHoverChanged = onHover
    self.onClick = { _ in onClick() }
    if reminder.allowsModifications {
      self.contextMenuProvider = {
        let menu = NSMenu()
        let completeItem = ClosureMenuItem(title: "Mark Completed", symbol: "checkmark.circle", handler: onComplete)
        completeItem.setAccessibilityIdentifier("reminders.completeContext.\(reminder.id)")
        menu.addItem(completeItem)

        let deleteItem = ClosureMenuItem(title: "Delete Reminder", symbol: "trash") {
          onBeforeConfirm()
          DispatchQueue.main.async {
            AppKitUI.confirmDestructiveAction(
              title: "Delete reminder?",
              message: "Delete \(reminder.title.compactLine(limit: 64)) from Apple Reminders.",
              confirmationLabel: "Delete Apple Reminder",
              action: onDelete
            )
          }
        }
        deleteItem.setAccessibilityIdentifier("reminders.deleteContext.\(reminder.id)")
        menu.addItem(deleteItem)
        return menu
      }
    }

    let prioStyle = AppKitUI.reminderPriorityStyle(for: reminder.priority)
    var pills: [MetadataPillSpec] = [
      MetadataPillSpec(title: "Incomplete", symbol: "circle", color: .secondaryLabelColor),
      MetadataPillSpec(title: reminder.priority.label, symbol: prioStyle.symbol, color: prioStyle.color),
      MetadataPillSpec(title: reminder.listTitle, symbol: "list.bullet", color: .secondaryLabelColor),
    ]
    if let dueDate = reminder.dueDate, store.issueRowFields.contains(.dueDate) {
      let overdue = dueDate.isOverdue(at: Date(), timeZone: store.displayTimeZone)
      pills.append(MetadataPillSpec(
        title: DisplayFormatters.appleReminderDueDate(dueDate, timeZone: store.displayTimeZone),
        symbol: "calendar",
        color: overdue ? .systemRed : .secondaryLabelColor
      ))
    }
    if reminder.isRecurring {
      pills.append(MetadataPillSpec(title: "Repeats", symbol: "repeat", color: .secondaryLabelColor))
    }
    if !reminder.allowsModifications {
      pills.append(MetadataPillSpec(title: "Read-only", symbol: "lock", color: .secondaryLabelColor))
    }
    if store.copiedIssueTarget == target {
      pills.append(MetadataPillSpec(title: "Copied", symbol: "checkmark", color: .systemGreen, trailing: true))
    }

    contentHost.drawnTitle = reminder.title.compactLine(limit: 72)
    contentHost.drawnPills = pills

    var parts = [reminder.title, "Incomplete", reminder.priority.label, reminder.listTitle]
    if let dueDate = reminder.dueDate {
      parts.append("Due \(DisplayFormatters.appleReminderDueDate(dueDate, timeZone: store.displayTimeZone))")
    }
    if !reminder.allowsModifications { parts.append("Read-only") }
    contentHost.setAccessibilityElement(true)
    contentHost.setAccessibilityRole(.button)
    contentHost.setAccessibilityLabel(parts.joined(separator: ", "))
    contentHost.setAccessibilityIdentifier("reminders.issue.\(reminder.id)")
    if reminder.allowsModifications {
      var actions: [NSAccessibilityCustomAction] = [
        NSAccessibilityCustomAction(name: "Change priority") {
          store.setHoveredIssue(target)
          return store.presentPriorityPickerForHoveredIssue()
        }
      ]
      if !reminder.isRecurring {
        actions.append(NSAccessibilityCustomAction(name: "Change due date") {
          store.setHoveredIssue(target)
          return store.presentDueDatePickerForHoveredIssue()
        })
      }
      contentHost.setAccessibilityCustomActions(actions)
    }
  }
}

// MARK: - Local Note Row

private final class NoteRowView: InteractiveRowContainer {
  init(
    note: LocalNoteItem,
    timeZone: TimeZone,
    onHover: @escaping (Bool) -> Void,
    onOpen: @escaping () -> Void,
    onBeforeConfirm: @escaping () -> Void,
    onDelete: @escaping () -> Void
  ) {
    super.init(
      height: workItemRowHeight,
      revealActionBuilder: {
        makeCompactDestructiveActionButton(
          systemImage: "trash",
          accessibilityLabel: "Delete note",
          accessibilityHint: "Deletes this local note",
          accessibilityIdentifier: "notes.delete.\(note.id)",
          confirmationTitle: "Delete note?",
          confirmationMessage: "Delete \(note.title.compactLine(limit: 64)) from local notes.",
          onBeforeConfirm: onBeforeConfirm,
          action: onDelete
        )
      }
    )
    self.onHoverChanged = onHover
    self.onClick = { _ in onOpen() }
    self.contextMenuProvider = {
      let menu = NSMenu()
      let item = ClosureMenuItem(title: "Delete Note", symbol: "trash") {
        onBeforeConfirm()
        DispatchQueue.main.async {
          AppKitUI.confirmDestructiveAction(
            title: "Delete note?",
            message: "Delete \(note.title.compactLine(limit: 64)) from local notes.",
            confirmationLabel: "Delete note",
            action: onDelete
          )
        }
      }
      item.setAccessibilityIdentifier("notes.deleteContext.\(note.id)")
      menu.addItem(item)
      return menu
    }

    let dateText = DisplayFormatters.noteDate(note.updatedAt, timeZone: timeZone)
    contentHost.drawnTitle = note.title.compactLine(limit: 64)
    contentHost.drawnSubtitle = dateText

    contentHost.setAccessibilityElement(true)
    contentHost.setAccessibilityRole(.button)
    contentHost.setAccessibilityLabel("\(note.title), updated \(dateText)")
    contentHost.setAccessibilityHelp("Open note editor")
    contentHost.setAccessibilityIdentifier("notes.note.\(note.id)")
  }
}
