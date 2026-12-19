import AppKit
import Foundation

/// Process-level AppKit entry point owning the status store, native updater,
/// lazy menu bar controller, and lazily allocated editor/settings windows.
@MainActor
final class DaylineAppDelegate: NSObject, NSApplicationDelegate {
  private let store: StatusStore
  private let updateService: UpdateService
  private let appDisplayName: String

  private var statusMenuController: StatusMenuController?
  private var settingsController: SettingsWindowController?
  private var noteControllers: [UUID: NoteEditorWindowController] = [:]
  private var existingNoteControllers: [LocalNoteItem.ID: NoteEditorWindowController] = [:]
  private var linearCreatorController: LinearIssueEditorWindowController?
  private var githubCreatorController: GitHubIssueEditorWindowController?
  private var reminderCreatorController: AppleReminderEditorWindowController?
  private var calendarEventCreatorController: AppleCalendarEventEditorWindowController?

  override init() {
    // Dayline only talks to live APIs; disable shared URLCache memory and disk storage.
    URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0)

    let arguments = ProcessInfo.processInfo.arguments
    let isMockBundle = Bundle.main.bundleIdentifier == "build.local.DaylineMock"
    let isMock = arguments.contains("--mock") || isMockBundle
    if isMock,
       arguments.contains("--ui-testing"),
       let bundleIdentifier = Bundle.main.bundleIdentifier,
       isMockBundle {
      UserDefaults.standard.removePersistentDomain(forName: bundleIdentifier)
    }
    let mockIssueSources = arguments
      .first(where: { $0.hasPrefix("--mock-issue-providers=") })
      .map { argument in
        Set(argument
          .split(separator: "=", maxSplits: 1)
          .last?
          .split(separator: ",")
          .compactMap { IssueSource(rawValue: String($0)) } ?? [])
      }
      ?? Set(IssueSource.allCases)
    let mockData = isMock
      ? MockData.make(issueSources: mockIssueSources, longLists: arguments.contains("--mock-long-lists"))
      : nil

    store = StatusStore(mockData: mockData)
    updateService = UpdateService(isMock: isMock, mockVersion: mockData?.availableUpdateVersion)
    appDisplayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Dayline"
    super.init()
  }

  func applicationWillFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.accessory)
    installMainMenu()
    statusMenuController = StatusMenuController(
      store: store,
      updateService: updateService,
      onOpenSettings: { [weak self] in self?.openSettings() },
      onOpenNote: { [weak self] request in self?.openNoteEditor(request) },
      onOpenLinearCreator: { [weak self] in self?.openLinearIssueCreator() },
      onOpenGitHubCreator: { [weak self] in self?.openGitHubIssueCreator() },
      onOpenReminderCreator: { [weak self] in self?.openAppleReminderCreator() }
    )
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    DockIconVisibilityController.shared.start()

    store.onMenuBarTitleChanged = { [weak self] in
      self?.statusMenuController?.updateStatusItemAppearance()
    }
    store.onMeetingAlertChanged = { [weak self] in
      self?.syncMeetingAlertWindow()
    }
    store.onOpenSettings = { [weak self] in
      self?.openSettings()
    }
    store.onOpenNoteCreator = { [weak self] in
      self?.openNoteEditor(.new)
    }
    store.onOpenLinearCreator = { [weak self] in
      self?.openLinearIssueCreator()
    }
    store.onOpenGitHubCreator = { [weak self] in
      self?.openGitHubIssueCreator()
    }
    store.onOpenReminderCreator = { [weak self] in
      self?.openAppleReminderCreator()
    }
    store.onOpenCalendarEventCreator = { [weak self] in
      self?.openAppleCalendarEventCreator()
    }

    syncMeetingAlertWindow()

    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown"
    DaylineDiagnostics.record("App launched version \(version) build \(build)", category: .lifecycle)
  }

  func applicationWillTerminate(_ notification: Notification) {
    updateService.installStagedUpdateOnQuit()
    DaylineDiagnostics.record("App will terminate normally", category: .lifecycle)
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    for url in urls {
      _ = BrowserOAuthCoordinator.shared.handleOpenURL(url)
    }
  }

  // MARK: - Main Menu (Edit, Format, Window shortcuts)

  private func installMainMenu() {
    let mainMenu = NSMenu()

    let appMenuItem = NSMenuItem()
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "Settings…", action: #selector(openSettingsMenuAction), keyEquivalent: ",")
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: "Quit \(appDisplayName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appMenuItem.submenu = appMenu
    mainMenu.addItem(appMenuItem)

    let editMenuItem = NSMenuItem()
    let editMenu = NSMenu(title: "Edit")
    editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    let redoItem = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
    redoItem.keyEquivalentModifierMask = [.command, .shift]
    editMenu.addItem(.separator())
    editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editMenuItem.submenu = editMenu
    mainMenu.addItem(editMenuItem)

    mainMenu.addItem(NoteFormattingMenuBuilder.makeFormatMenuItem())

    let windowMenuItem = NSMenuItem()
    let windowMenu = NSMenu(title: "Window")
    windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    windowMenuItem.submenu = windowMenu
    mainMenu.addItem(windowMenuItem)

    NSApp.mainMenu = mainMenu
  }

  @objc private func openSettingsMenuAction() {
    openSettings()
  }

  // MARK: - Lazy Window Presenters (Released on Close)

  private func openSettings() {
    statusMenuController?.closeMenu()
    if settingsController == nil {
      settingsController = SettingsWindowController(
        store: store,
        updateService: updateService,
        appDisplayName: appDisplayName,
        onClose: { [weak self] in self?.settingsController = nil }
      )
    }
    settingsController?.present()
  }

  private func openNoteEditor(_ request: NoteEditorRequest) {
    DaylineDiagnostics.record(
      request.isExisting ? "Existing note editor requested" : "New note editor requested",
      category: .interaction
    )
    statusMenuController?.closeMenu()

    if case .existing(let noteID) = request {
      if let existing = existingNoteControllers[noteID] {
        existing.showWindow(nil)
        existing.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return
      }
      let controller = NoteEditorWindowController(store: store, request: request) { [weak self] in
        self?.existingNoteControllers.removeValue(forKey: noteID)
      }
      existingNoteControllers[noteID] = controller
      controller.window?.center()
      controller.showWindow(nil)
      controller.window?.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
      return
    }

    let token = UUID()
    let controller = NoteEditorWindowController(store: store, request: .new) { [weak self] in
      self?.noteControllers.removeValue(forKey: token)
    }
    noteControllers[token] = controller
    controller.window?.center()
    controller.showWindow(nil)
    controller.window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  private func openLinearIssueCreator() {
    statusMenuController?.closeMenu()
    if let existing = linearCreatorController {
      existing.resetDraft()
      existing.showWindow(nil)
      existing.window?.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
      return
    }
    let controller = LinearIssueEditorWindowController(store: store) { [weak self] in
      self?.linearCreatorController = nil
    }
    linearCreatorController = controller
    controller.window?.center()
    controller.showWindow(nil)
    controller.window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  private func openGitHubIssueCreator() {
    statusMenuController?.closeMenu()
    if let existing = githubCreatorController {
      existing.resetDraft()
      existing.showWindow(nil)
      existing.window?.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
      return
    }
    let controller = GitHubIssueEditorWindowController(store: store) { [weak self] in
      self?.githubCreatorController = nil
    }
    githubCreatorController = controller
    controller.window?.center()
    controller.showWindow(nil)
    controller.window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  private func openAppleReminderCreator() {
    statusMenuController?.closeMenu()
    if let existing = reminderCreatorController {
      existing.resetDraft()
      existing.showWindow(nil)
      existing.window?.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
      return
    }
    let controller = AppleReminderEditorWindowController(store: store) { [weak self] in
      self?.reminderCreatorController = nil
    }
    reminderCreatorController = controller
    controller.window?.center()
    controller.showWindow(nil)
    controller.window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  private func openAppleCalendarEventCreator() {
    statusMenuController?.closeMenu()
    if let existing = calendarEventCreatorController {
      existing.resetDraft()
      existing.showWindow(nil)
      existing.window?.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
      return
    }
    let controller = AppleCalendarEventEditorWindowController(store: store) { [weak self] in
      self?.calendarEventCreatorController = nil
    }
    calendarEventCreatorController = controller
    controller.window?.center()
    controller.showWindow(nil)
    controller.window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  private func syncMeetingAlertWindow() {
    if let event = store.meetingAlertEvent {
      let snoozeMinutes = store.meetingAlertSnoozeMinutes
      MeetingAlertWindowController.shared.show(
        event: event,
        snoozeMinutes: snoozeMinutes,
        timeZone: store.displayTimeZone,
        onJoin: { [weak self] in self?.store.joinMeetingAlert() },
        onSnooze: { [weak self] in self?.store.snoozeMeetingAlert(minutes: snoozeMinutes) },
        onDismiss: { [weak self] in self?.store.dismissMeetingAlert() }
      )
    } else {
      MeetingAlertWindowController.shared.dismiss()
    }
  }
}

if UpdateService.runApplierIfRequested(arguments: CommandLine.arguments) {
  exit(0)
}

MainActor.assumeIsolated {
  let application = NSApplication.shared
  let delegate = DaylineAppDelegate()
  application.delegate = delegate
  application.run()
}
