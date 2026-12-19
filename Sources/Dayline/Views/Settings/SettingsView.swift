import AppKit
import Foundation

/// Pure AppKit Settings window with a System Settings-style sidebar and cross-tab search.
/// Lazily constructed on open and completely released when closed.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSSearchFieldDelegate {
  private static var lastSelectedTab: SettingsTab = .general

  private let store: StatusStore
  private let updateService: UpdateService
  private let onClose: () -> Void

  private var selectedTab: SettingsTab = SettingsWindowController.lastSelectedTab
  private var searchText = ""
  private var storeObserverToken: UUID?
  private var updateObserverToken: UUID?
  private var feedbackSheet: FeedbackSheetController?
  private var activeTabController: SettingsTabController?

  private let searchField = NSSearchField()
  private let sidebarStack = NSStackView()
  private var sidebarButtons: [SettingsTab: SidebarTabButton] = [:]
  private let detailContainer = NSView()
  private let detailScroll = NSScrollView()
  private let detailDoc = FlippedView()

  init(
    store: StatusStore,
    updateService: UpdateService,
    appDisplayName: String,
    onClose: @escaping () -> Void
  ) {
    self.store = store
    self.updateService = updateService
    self.onClose = onClose

    let screenHeight = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.height ?? 900
    let initialHeight = min(720, max(560, floor(screenHeight - 40)))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 800, height: initialHeight),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.title = "\(appDisplayName) Settings"
    window.identifier = NSUserInterfaceItemIdentifier("settings")
    window.minSize = NSSize(width: 720, height: 560)
    window.isReleasedWhenClosed = false
    window.autorecalculatesKeyViewLoop = true
    super.init(window: window)
    window.delegate = self

    buildUI()
    selectTab(selectedTab)
    window.setContentSize(NSSize(width: 800, height: initialHeight))
    window.initialFirstResponder = nil

    storeObserverToken = store.addObserver { [weak self] in
      self?.refreshActiveContent()
    }
    updateObserverToken = updateService.addObserver { [weak self] in
      self?.refreshActiveContent()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  deinit {
    if let token = storeObserverToken {
      let s = store
      Task { @MainActor in s.removeObserver(token) }
    }
    if let token = updateObserverToken {
      let u = updateService
      Task { @MainActor in u.removeObserver(token) }
    }
  }

  func present() {
    window?.center()
    showWindow(nil)
    window?.makeKeyAndOrderFront(nil)
    window?.makeFirstResponder(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  private func buildUI() {
    guard let contentView = window?.contentView else { return }
    contentView.setAccessibilityIdentifier("settings.form")

    let sidebar = NSVisualEffectView()
    sidebar.material = .sidebar
    sidebar.blendingMode = .behindWindow
    sidebar.state = .active
    sidebar.translatesAutoresizingMaskIntoConstraints = false

    searchField.placeholderString = "Search Settings"
    searchField.delegate = self
    searchField.sendsSearchStringImmediately = true
    searchField.translatesAutoresizingMaskIntoConstraints = false

    sidebarStack.orientation = .vertical
    sidebarStack.alignment = .leading
    sidebarStack.spacing = 2
    sidebarStack.translatesAutoresizingMaskIntoConstraints = false

    for tab in SettingsTab.allCases {
      let btn = SidebarTabButton(
        tab: tab,
        onPress: { [weak self] in
          self?.searchText = ""
          self?.searchField.stringValue = ""
          self?.selectTab(tab)
        },
        onMoveSelection: { [weak self] delta in
          self?.moveSidebarSelection(from: tab, by: delta)
        }
      )
      sidebarStack.addArrangedSubview(btn)
      btn.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor).isActive = true
      sidebarButtons[tab] = btn
    }

    sidebar.addSubview(searchField)
    sidebar.addSubview(sidebarStack)

    let divider = NSBox()
    divider.boxType = .separator
    divider.translatesAutoresizingMaskIntoConstraints = false

    detailContainer.translatesAutoresizingMaskIntoConstraints = false
    detailScroll.drawsBackground = false
    detailScroll.borderType = .noBorder
    detailScroll.hasVerticalScroller = true
    detailScroll.hasHorizontalScroller = false
    detailScroll.autohidesScrollers = true
    detailScroll.translatesAutoresizingMaskIntoConstraints = false

    detailDoc.translatesAutoresizingMaskIntoConstraints = false
    detailScroll.documentView = detailDoc
    detailContainer.addSubview(detailScroll)

    contentView.addSubview(sidebar)
    contentView.addSubview(divider)
    contentView.addSubview(detailContainer)

    NSLayoutConstraint.activate([
      sidebar.topAnchor.constraint(equalTo: contentView.topAnchor),
      sidebar.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
      sidebar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      sidebar.widthAnchor.constraint(equalToConstant: 204),
      sidebar.heightAnchor.constraint(greaterThanOrEqualToConstant: 560),

      searchField.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 14),
      searchField.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12),
      searchField.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),

      sidebarStack.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 12),
      sidebarStack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 10),
      sidebarStack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -10),

      divider.topAnchor.constraint(equalTo: contentView.topAnchor),
      divider.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
      divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
      divider.widthAnchor.constraint(equalToConstant: 1),

      detailContainer.topAnchor.constraint(equalTo: contentView.topAnchor),
      detailContainer.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
      detailContainer.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
      detailContainer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

      detailScroll.topAnchor.constraint(equalTo: detailContainer.topAnchor),
      detailScroll.bottomAnchor.constraint(equalTo: detailContainer.bottomAnchor),
      detailScroll.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
      detailScroll.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
      detailDoc.widthAnchor.constraint(equalTo: detailScroll.contentView.widthAnchor),
    ])
  }

  private func selectTab(_ tab: SettingsTab) {
    selectedTab = tab
    Self.lastSelectedTab = tab
    for (candidate, btn) in sidebarButtons {
      btn.isSelectedTab = (candidate == tab && trimmedQuery.isEmpty)
    }
    mountCurrentDetail()
  }

  private var trimmedQuery: String {
    searchText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func mountCurrentDetail() {
    for sub in detailDoc.subviews { sub.removeFromSuperview() }
    activeTabController = nil

    if !trimmedQuery.isEmpty {
      let searchView = buildSearchResultsView(query: trimmedQuery)
      detailDoc.addSubview(searchView)
      NSLayoutConstraint.activate([
        searchView.topAnchor.constraint(equalTo: detailDoc.topAnchor, constant: 20),
        searchView.leadingAnchor.constraint(equalTo: detailDoc.leadingAnchor, constant: 24),
        searchView.trailingAnchor.constraint(equalTo: detailDoc.trailingAnchor, constant: -24),
        searchView.bottomAnchor.constraint(equalTo: detailDoc.bottomAnchor, constant: -24),
      ])
      detailScroll.contentView.scroll(to: .zero)
      return
    }

    let controller: SettingsTabController
    switch selectedTab {
    case .general:
      controller = GeneralSettingsTabController(
        store: store,
        updateService: updateService,
        onPresentFeedback: { [weak self] in self?.presentFeedbackSheet() }
      )
    case .accounts:
      controller = AccountsSettingsTabController(store: store)
    case .calendar:
      controller = CalendarSettingsTabController(store: store)
    case .issues:
      controller = IssuesSettingsTabController(store: store)
    case .notes:
      controller = NotesSettingsTabController(store: store)
    case .shortcuts:
      controller = ShortcutsSettingsTabController(store: store)
    }

    activeTabController = controller
    let tabView = controller.rootView
    tabView.translatesAutoresizingMaskIntoConstraints = false
    detailDoc.addSubview(tabView)
    NSLayoutConstraint.activate([
      tabView.topAnchor.constraint(equalTo: detailDoc.topAnchor, constant: 20),
      tabView.leadingAnchor.constraint(equalTo: detailDoc.leadingAnchor, constant: 24),
      tabView.trailingAnchor.constraint(equalTo: detailDoc.trailingAnchor, constant: -24),
      tabView.bottomAnchor.constraint(equalTo: detailDoc.bottomAnchor, constant: -24),
    ])
    detailScroll.contentView.scroll(to: .zero)
  }

  private func refreshActiveContent() {
    guard trimmedQuery.isEmpty else { return }
    activeTabController?.refresh()
  }

  private func buildSearchResultsView(query: String) -> NSView {
    let matches = SettingsSearchCatalog.items.filter { $0.matches(query) }
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 16
    stack.translatesAutoresizingMaskIntoConstraints = false
    stack.setAccessibilityIdentifier("settings.search.results")

    if matches.isEmpty {
      let empty = AppKitUI.label("No Results for \"\(query)\"", font: .systemFont(ofSize: 14, weight: .medium), color: .secondaryLabelColor)
      stack.addArrangedSubview(empty)
      return stack
    }

    for tab in SettingsTab.allCases {
      let tabMatches = matches.filter { $0.tab == tab }
      guard !tabMatches.isEmpty else { continue }
      let section = GroupedFormSectionView(title: tab.title, systemImage: tab.systemImage)
      for item in tabMatches {
        let btn = SearchResultRowButton(title: item.title, section: item.section, identifier: "settings.search.result.\(item.id)") { [weak self] in
          guard let self else { return }
          self.searchText = ""
          self.searchField.stringValue = ""
          self.selectTab(item.tab)
        }
        section.addRow(btn, insets: NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10))
      }
      stack.addArrangedSubview(section)
      section.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    return stack
  }

  private func moveSidebarSelection(from tab: SettingsTab, by delta: Int) {
    let tabs = SettingsTab.allCases
    guard let index = tabs.firstIndex(of: tab) else { return }
    let nextIndex = (index + delta + tabs.count) % tabs.count
    let nextTab = tabs[nextIndex]
    searchText = ""
    searchField.stringValue = ""
    selectTab(nextTab)
    if let nextButton = sidebarButtons[nextTab] {
      window?.makeFirstResponder(nextButton)
    }
  }

  private func presentFeedbackSheet() {
    guard let window else { return }
    let sheet = FeedbackSheetController { [weak self] in
      self?.feedbackSheet = nil
    }
    feedbackSheet = sheet
    if let sheetWindow = sheet.window {
      window.beginSheet(sheetWindow)
    }
  }

  func controlTextDidChange(_ obj: Notification) {
    searchText = searchField.stringValue
    for (candidate, btn) in sidebarButtons {
      btn.isSelectedTab = (candidate == selectedTab && trimmedQuery.isEmpty)
    }
    mountCurrentDetail()
  }

  func windowWillClose(_ notification: Notification) {
    if let token = storeObserverToken {
      store.removeObserver(token)
      storeObserverToken = nil
    }
    if let token = updateObserverToken {
      updateService.removeObserver(token)
      updateObserverToken = nil
    }
    activeTabController = nil
    feedbackSheet = nil
    onClose()
  }
}

@MainActor
protocol SettingsTabController: AnyObject {
  var rootView: NSView { get }
  func refresh()
}

private final class SidebarTabButton: NSControl {
  private let onPress: () -> Void
  private let onMoveSelection: (Int) -> Void
  private let titleLabel: NSTextField
  private let iconView = NSImageView()
  var isSelectedTab = false {
    didSet {
      needsDisplay = true
      titleLabel.textColor = isSelectedTab ? .white : .labelColor
      iconView.contentTintColor = isSelectedTab ? .white : .secondaryLabelColor
    }
  }

  init(
    tab: SettingsTab,
    onPress: @escaping () -> Void,
    onMoveSelection: @escaping (Int) -> Void
  ) {
    self.onPress = onPress
    self.onMoveSelection = onMoveSelection
    self.titleLabel = AppKitUI.label(tab.title, font: .systemFont(ofSize: 13, weight: .medium))
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    wantsLayer = true
    focusRingType = .default
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(tab.title)
    setAccessibilityIdentifier("settings.tab.\(tab.rawValue)")

    iconView.image = AppKitUI.symbolImage(tab.systemImage, pointSize: 14, weight: .regular)
    iconView.contentTintColor = .secondaryLabelColor
    iconView.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      iconView.widthAnchor.constraint(equalToConstant: 18),
      iconView.heightAnchor.constraint(equalToConstant: 18),
    ])

    let row = NSStackView(views: [iconView, titleLabel])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 8
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
      row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
      row.topAnchor.constraint(equalTo: topAnchor, constant: 7),
      row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var acceptsFirstResponder: Bool { true }
  override var wantsUpdateLayer: Bool { true }
  override var focusRingMaskBounds: NSRect { bounds }

  override func drawFocusRingMask() {
    NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
  }

  override func updateLayer() {
    super.updateLayer()
    layer?.cornerRadius = 7
    layer?.backgroundColor = isSelectedTab ? NSColor.controlAccentColor.cgColor : NSColor.clear.cgColor
  }

  override func mouseDown(with event: NSEvent) {
    // Track press until mouseUp so clicks behave like standard buttons.
  }

  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) {
      onPress()
    }
  }

  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 49, 36, 76: // Space, Return, Keypad Enter
      onPress()
    case 126: // Up arrow
      onMoveSelection(-1)
    case 125: // Down arrow
      onMoveSelection(1)
    default:
      super.keyDown(with: event)
    }
  }

  override func accessibilityChildren() -> [Any]? {
    [titleLabel]
  }

  override func accessibilityValue() -> Any? {
    isSelectedTab ? 1 : 0
  }

  override func accessibilityPerformPress() -> Bool {
    onPress()
    return true
  }
}

private final class SearchResultRowButton: NSControl {
  private let onPress: () -> Void
  private var trackingArea: NSTrackingArea?
  private var isHovered = false {
    didSet {
      guard oldValue != isHovered else { return }
      needsDisplay = true
    }
  }

  init(title: String, section: String, identifier: String, onPress: @escaping () -> Void) {
    self.onPress = onPress
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    wantsLayer = true
    focusRingType = .default
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel("\(title), \(section)")
    setAccessibilityIdentifier(identifier)

    let stack = NSStackView(views: [
      AppKitUI.label(title, font: .systemFont(ofSize: 13), color: .labelColor),
      AppKitUI.label(section, font: .systemFont(ofSize: 11), color: .secondaryLabelColor),
    ])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 2
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var acceptsFirstResponder: Bool { true }
  override var wantsUpdateLayer: Bool { true }
  override var focusRingMaskBounds: NSRect { bounds }

  override func drawFocusRingMask() {
    NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
  }

  override func updateLayer() {
    super.updateLayer()
    layer?.cornerRadius = 6
    layer?.backgroundColor = isHovered ? NSColor.labelColor.withAlphaComponent(0.06).cgColor : NSColor.clear.cgColor
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingArea { removeTrackingArea(trackingArea) }
    let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
    addTrackingArea(area)
    trackingArea = area
  }

  override func mouseEntered(with event: NSEvent) { isHovered = true }
  override func mouseExited(with event: NSEvent) { isHovered = false }

  override func mouseDown(with event: NSEvent) {}

  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress() }
  }

  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 49, 36, 76: // Space, Return, Keypad Enter
      onPress()
    default:
      super.keyDown(with: event)
    }
  }

  override func accessibilityPerformPress() -> Bool {
    onPress()
    return true
  }
}
