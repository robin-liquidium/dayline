import AppKit
import SwiftUI

/// Handles process-level macOS behavior for the menu-bar-only app.
final class AppDelegate: NSObject, NSApplicationDelegate {
  /// Configures the app as an accessory process so it intentionally has no Dock icon.
  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.accessory)
    DockIconVisibilityController.shared.start()
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown"
    DaylineDiagnostics.record("App launched version \(version) build \(build)", category: .lifecycle)
  }

  func applicationWillTerminate(_ notification: Notification) {
    DaylineDiagnostics.record("App will terminate normally", category: .lifecycle)
  }

  /// Forwards OAuth redirect URLs from the system browser back into the auth flow.
  func application(_ application: NSApplication, open urls: [URL]) {
    for url in urls {
      _ = BrowserOAuthCoordinator.shared.handleOpenURL(url)
    }
  }
}

/// The application entry point that owns the shared status store and scenes.
@main
struct DaylineApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
  @State private var store: StatusStore
  @StateObject private var updateService: UpdateService
  private let appDisplayName: String

  init() {
    // Dayline only talks to JSON APIs whose answers must be fresh; an HTTP
    // cache would just hold stale payloads in memory and on disk.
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
    _store = State(initialValue: StatusStore(mockData: mockData))
    _updateService = StateObject(wrappedValue: UpdateService(
      isMock: isMock,
      mockVersion: mockData?.availableUpdateVersion
    ))
    appDisplayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Dayline"
  }

  /// Declares the menu bar extra, editor windows, and native settings window.
  var body: some Scene {
    MenuBarExtra {
      StatusMenuView()
        .environment(store)
        .environmentObject(updateService)
    } label: {
      MenuBarLabelView()
        .environment(store)
    }
    .menuBarExtraStyle(.window)

    WindowGroup("Note", for: NoteEditorRequest.self) { $request in
      NoteEditorView(request: request ?? .new)
        .environment(store)
    }
    .defaultSize(width: 500, height: 420)
    // OAuth redirects use the dayline:// scheme; do not let them open editor windows.
    .handlesExternalEvents(matching: [])
    .commands {
      NoteFormattingCommands()
    }

    Window("New Linear Issue", id: "linearIssueCreator") {
      LinearIssueEditorView()
        .environment(store)
    }
    .defaultSize(width: 620, height: 600)
    .handlesExternalEvents(matching: [])

    Window("New GitHub Issue", id: "githubIssueCreator") {
      GitHubIssueEditorView()
        .environment(store)
    }
    .defaultSize(width: 620, height: 520)
    .handlesExternalEvents(matching: [])

    Window("New Apple Reminder", id: "appleReminderCreator") {
      AppleReminderEditorView()
        .environment(store)
    }
    .defaultSize(width: 580, height: 540)
    .handlesExternalEvents(matching: [])

    Window("New Apple Calendar Event", id: "appleCalendarEventCreator") {
      AppleCalendarEventEditorView()
        .environment(store)
    }
    .defaultSize(width: 560, height: 440)
    .handlesExternalEvents(matching: [])

    Window("\(appDisplayName) Settings", id: "settings") {
      SettingsView()
        .environment(store)
        .environmentObject(updateService)
    }
    .defaultSize(width: 800, height: 720)
    .windowResizability(.contentMinSize)
    .handlesExternalEvents(matching: [])
  }
}

/// Always-mounted menu bar label that also handles app-level window requests.
private struct MenuBarLabelView: View {
  @Environment(StatusStore.self) private var store
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Group {
      if let menuBarEventText = store.menuBarEventText {
        Text(menuBarEventText)
          .lineLimit(1)
      } else {
        Label("Today", systemImage: store.menuBarSystemImage)
      }
    }
    .accessibilityLabel(store.menuBarAccessibilityLabel)
    .accessibilityIdentifier("dayline.menuBarItem")
    .onChange(of: store.settingsPresentationRequestID) {
      openWindow(id: "settings")
      SettingsWindowPresenter.bringSettingsToFront()
    }
    .onChange(of: store.noteCreationRequestID) {
      openWindow(value: NoteEditorRequest.new)
      WindowPresenterSupport.bringWindowToFront(titled: ["Note", "New Note"])
    }
    .onChange(of: store.linearIssueCreationRequestID) {
      openWindow(id: "linearIssueCreator")
      WindowPresenterSupport.bringWindowToFront(titled: ["New Linear Issue"])
    }
    .onChange(of: store.githubIssueCreationRequestID) {
      openWindow(id: "githubIssueCreator")
      WindowPresenterSupport.bringWindowToFront(titled: ["New GitHub Issue"])
    }
    .onChange(of: store.appleReminderCreationRequestID) {
      openWindow(id: "appleReminderCreator")
      WindowPresenterSupport.bringWindowToFront(titled: ["New Apple Reminder"])
    }
    .onChange(of: store.appleCalendarEventCreationRequestID) {
      openWindow(id: "appleCalendarEventCreator")
      WindowPresenterSupport.bringWindowToFront(titled: ["New Apple Calendar Event"])
    }
    .onChange(of: store.meetingAlertEvent, initial: true) {
      updateMeetingAlertWindow()
    }
    .onChange(of: store.timeZoneSnapshot) {
      guard store.meetingAlertEvent != nil else { return }
      updateMeetingAlertWindow()
    }
  }

  /// Syncs the full-screen meeting alert panel with the active event and time zone.
  private func updateMeetingAlertWindow() {
    if let event = store.meetingAlertEvent {
      let snoozeMinutes = store.meetingAlertSnoozeMinutes
      MeetingAlertWindowController.shared.show(
        event: event,
        snoozeMinutes: snoozeMinutes,
        timeZone: store.displayTimeZone,
        onJoin: { store.joinMeetingAlert() },
        onSnooze: { store.snoozeMeetingAlert(minutes: snoozeMinutes) },
        onDismiss: { store.dismissMeetingAlert() }
      )
    } else {
      MeetingAlertWindowController.shared.dismiss()
    }
  }
}
