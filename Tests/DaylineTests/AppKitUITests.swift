import AppKit
import Foundation
import Testing
@testable import Dayline

/// Fast, non-blocking headless AppKit UI integration tests (zero mouse/keyboard hijacking,
/// zero focus stealing, zero extra disk space).
@Suite(.serialized)
@MainActor
struct AppKitUITests {
  init() {
    _ = NSApplication.shared
  }

  @Test func settingsWindowMaintainsProperContentSizeAndIdentifiers() throws {
    let store = StatusStore(mockData: MockData.make())
    let updateService = UpdateService(isMock: true, mockVersion: "9.9.9")
    let controller = SettingsWindowController(
      store: store,
      updateService: updateService,
      appDisplayName: "Dayline Mock",
      onClose: {}
    )
    let window = try #require(controller.window)
    let host = try HeadlessWindowHost(existingWindow: window)
    defer { host.close() }
    #expect(window.identifier?.rawValue == "settings")
    #expect(window.contentRect(forFrameRect: window.frame).height >= 560)
    #expect(window.contentRect(forFrameRect: window.frame).width >= 720)

    let root = host.rootView
    #expect(root.accessibilityIdentifier() == "settings.form")
    #expect(host.findView(identifier: "settings.launchAtLogin") != nil)
    #expect(host.findView(identifier: "settings.refreshCadence") != nil)
    #expect(host.findView(identifier: "settings.automaticUpdates") != nil)
    #expect(host.findView(identifier: "settings.checkForUpdates") != nil)
    #expect(host.findView(identifier: "settings.exportDiagnostics") != nil)
    host.assertLayoutInvariants()
    try host.renderOffscreenSnapshot(named: "dayline-settings-general-light")

    // Sidebar tabs expose keyboard focus, VoiceOver button role, and staticText child.
    let calendarTab = try #require(host.findView(identifier: "settings.tab.calendar"))
    #expect(calendarTab.acceptsFirstResponder)
    #expect(calendarTab.accessibilityRole() == .button)
    #expect(calendarTab.accessibilityLabel() == "Calendar")
    let tabChildren = (calendarTab.accessibilityChildren() as? [NSView]) ?? []
    #expect(tabChildren.contains { ($0 as? NSTextField)?.stringValue == "Calendar" })
    #expect(calendarTab.accessibilityPerformPress())
    #expect(host.findView(identifier: "settings.showsAllDayEvents") != nil)
    host.assertLayoutInvariants()

    host.setAppearance(.darkAqua)
    host.assertLayoutInvariants()
    try host.renderOffscreenSnapshot(named: "dayline-settings-calendar-dark")
  }

  @Test func markdownTaskCheckboxesRenderAndToggleWithUndo() throws {
    let style = DaylineMarkdownStyle.configuration(compact: false, disableSpellChecking: true)
    let tv = MarkdownTextView(style: style, isEditable: true)
    tv.frame = NSRect(x: 0, y: 0, width: 500, height: 320)
    var latestText: String?
    tv.onTextChange = { latestText = $0 }

    tv.setMarkdown("- [ ] Ship AppKit rewrite\n- [x] Drop Sparkle")
    tv.layoutManager?.ensureLayout(for: tv.textContainer!)

    // First task checkbox is unchecked, second is checked.
    let storage = try #require(tv.textStorage)
    #expect((storage.attribute(.taskListCheckbox, at: 2, effectiveRange: nil) as? Bool) == false)
    let boxRect = try #require(tv.checkboxRect(forCharacterAt: 2))
    let clickPoint = NSPoint(x: boxRect.midX, y: boxRect.midY)

    #expect(tv.toggleTaskCheckbox(at: clickPoint))
    #expect(tv.string == "- [x] Ship AppKit rewrite\n- [x] Drop Sparkle")
    #expect(latestText == tv.string)
    #expect((storage.attribute(.taskListCheckbox, at: 2, effectiveRange: nil) as? Bool) == true)

    // Clicking again toggles back to unchecked.
    #expect(tv.toggleTaskCheckbox(at: clickPoint))
    #expect(tv.string == "- [ ] Ship AppKit rewrite\n- [x] Drop Sparkle")

    // Pressing Return at the end of a task line continues with a new unchecked task.
    tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
    tv.insertNewline(nil)
    #expect(tv.string == "- [ ] Ship AppKit rewrite\n- [x] Drop Sparkle\n- [ ] ")
  }

  @Test func previewPopoversExposeAccessibilityGroupAndMarkdownDescription() throws {
    let mock = MockData.make()
    let linearIssue = try #require(mock.issues.first(where: { $0.id == "DAY-104" }))
    let linearVC = PopoverFactory.makeLinearIssuePreview(issue: linearIssue)
    let linearRoot = linearVC.view
    #expect(linearRoot.accessibilityIdentifier() == "linear.preview.DAY-104")
    #expect(linearRoot is NSAccessibilityGroup)
    #expect(findStaticText(in: linearRoot, equalTo: "Description") != nil)

    let ghIssue = try #require(mock.githubIssues.first(where: { $0.id == "mock-gh-1" }))
    let ghVC = PopoverFactory.makeGitHubIssuePreview(issue: ghIssue)
    #expect(ghVC.view.accessibilityIdentifier() == "github.preview.mock-gh-1")
    #expect(ghVC.view is NSAccessibilityGroup)
    #expect(findStaticText(in: ghVC.view, equalTo: "Description") != nil)

    let rem = try #require(mock.appleReminders.first)
    let remVC = PopoverFactory.makeAppleReminderPreview(reminder: rem, timeZone: .autoupdatingCurrent)
    #expect(remVC.view.accessibilityIdentifier() == "reminders.preview.\(rem.id)")
    #expect(remVC.view is NSAccessibilityGroup)
  }

  @Test func markdownEditorFormattingAndListContinuationMatchContract() throws {
    let style = DaylineMarkdownStyle.configuration(compact: false, disableSpellChecking: true)
    let tv = MarkdownTextView(style: style, isEditable: true)
    tv.frame = NSRect(x: 0, y: 0, width: 500, height: 320)

    // Square bracket must not auto-close.
    tv.insertText("[", replacementRange: NSRange(location: 0, length: 0))
    #expect(tv.string == "[")

    // Bold, italic, unordered list, and link formatting.
    tv.setMarkdown("bold italic")
    tv.setSelectedRange(NSRange(location: 5, length: 6))
    tv.performFormatting(.italic)
    #expect(tv.string == "bold *italic*")

    tv.setSelectedRange(NSRange(location: 0, length: 4))
    tv.performFormatting(.bold)
    #expect(tv.string == "**bold** *italic*")

    tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
    tv.insertNewline(nil)
    tv.insertText("list item", replacementRange: tv.selectedRange())
    tv.performFormatting(.unorderedList)
    #expect(tv.string == "**bold** *italic*\n- list item")

    // Pressing Return on a bullet line auto-continues the marker.
    tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
    tv.insertNewline(nil)
    #expect(tv.string == "**bold** *italic*\n- list item\n- ")

    // Link insertion wraps selection.
    tv.insertText("link target", replacementRange: tv.selectedRange())
    let ns = tv.string as NSString
    let targetRange = ns.range(of: "target")
    tv.setSelectedRange(targetRange)
    tv.insertLink(url: "https://example.com")
    #expect(tv.string == "**bold** *italic*\n- list item\n- link [target](https://example.com)")
  }

  @Test func editorWindowsExposeExpectedAccessibilityIdentifiers() throws {
    let store = StatusStore(mockData: MockData.make())

    let linearEditor = LinearIssueEditorWindowController(store: store, onClose: {})
    let linearRoot = try #require(linearEditor.window?.contentView)
    #expect(findView(in: linearRoot, identifier: "linearEditor.title") != nil)
    #expect(findView(in: linearRoot, identifier: "linearEditor.team") != nil)
    #expect(findView(in: linearRoot, identifier: "linearEditor.create") != nil)

    let githubEditor = GitHubIssueEditorWindowController(store: store, onClose: {})
    let githubRoot = try #require(githubEditor.window?.contentView)
    #expect(findView(in: githubRoot, identifier: "githubEditor.title") != nil)
    #expect(findView(in: githubRoot, identifier: "githubEditor.repository") != nil)
    #expect(findView(in: githubRoot, identifier: "githubEditor.create") != nil)

    let remEditor = AppleReminderEditorWindowController(store: store, onClose: {})
    let remRoot = try #require(remEditor.window?.contentView)
    #expect(findView(in: remRoot, identifier: "reminderEditor.title") != nil)
    #expect(findView(in: remRoot, identifier: "reminderEditor.list") != nil)
    #expect(findView(in: remRoot, identifier: "reminderEditor.priority") != nil)

    let calEditor = AppleCalendarEventEditorWindowController(store: store, onClose: {})
    #expect(calEditor.window?.identifier?.rawValue == "appleCalendarEventCreator")
    let calRoot = try #require(calEditor.window?.contentView)
    #expect(findView(in: calRoot, identifier: "calendarEventEditor.title") != nil)
    #expect(findView(in: calRoot, identifier: "calendarEventEditor.start.date") != nil)
    #expect(findView(in: calRoot, identifier: "calendarEventEditor.create") != nil)
  }

  private func withRestoredTabDefaults(_ body: () async throws -> Void) async rethrows {
    let defaults = UserDefaults.standard
    let previousIssueSource = defaults.object(forKey: "issueSource")
    let previousNotesSelected = defaults.object(forKey: "notesTabSelected")
    defer {
      if let previousIssueSource {
        defaults.set(previousIssueSource, forKey: "issueSource")
      } else {
        defaults.removeObject(forKey: "issueSource")
      }
      if let previousNotesSelected {
        defaults.set(previousNotesSelected, forKey: "notesTabSelected")
      } else {
        defaults.removeObject(forKey: "notesTabSelected")
      }
    }
    try await body()
  }

  @Test func statusMenuHeaderUsesMinimalIconOnlyControlsWithoutFooter() async throws {
    try await withRestoredTabDefaults {
    let store = StatusStore(mockData: MockData.make())
    store.selectMenuTab(.issues(.linear))
    let updateService = UpdateService(isMock: true, mockVersion: "9.9.9")
    let controller = StatusMenuController(
      store: store,
      updateService: updateService,
      onOpenSettings: {},
      onOpenNote: { _ in },
      onOpenLinearCreator: {},
      onOpenGitHubCreator: {},
      onOpenReminderCreator: {}
    )
    let menuVC = controller.makeMenuViewControllerForTesting()
    let host = HeadlessWindowHost(viewController: menuVC, size: NSSize(width: 400, height: 600))
    defer { host.close() }
    let contentView = host.rootView
    #expect(contentView.window === host.window)

    let settings = try #require(host.findView(identifier: "dayline.settings") as? NSButton)
    #expect(settings.title.isEmpty)
    #expect(settings.image != nil)
    #expect(settings.imagePosition == .imageOnly)
    #expect(settings.toolTip == "Settings")

    let update = try #require(host.findView(identifier: "dayline.update") as? NSButton)
    #expect(update.title.isEmpty)
    #expect(update.image != nil)
    #expect(update.imagePosition == .imageOnly)
    #expect(update.toolTip == "Update to Dayline 9.9.9")
    #expect(!update.isHidden)

    #expect(host.findView(identifier: "dayline.refresh") == nil)
    #expect(host.findView(identifier: "dayline.quit") == nil)

    // Selected segmented tab must hit-test to itself (never obscured by its NSGlassEffectView).
    host.assertLayoutInvariants()
    let linearTab = try #require(host.findView(identifier: "issues.source.linear"))
    let tabCenterInSuperview = NSPoint(x: linearTab.frame.midX, y: linearTab.frame.midY)
    #expect(linearTab.hitTest(tabCenterInSuperview) === linearTab)

    // Linear issue rows should not display hover tooltips (only icon-only buttons have tooltips).
    let linearRowContent = try #require(host.findView(identifier: "linear.issue.DAY-112"))
    #expect(linearRowContent.toolTip == nil)
    #expect(linearRowContent.superview?.toolTip == nil)

    // Window-backed swipe hit-testing resolves the exact swipeable row container and ignores header chrome.
    let rowWindowPoint = host.windowCenter(of: linearRowContent)
    let hitSwipeID = StatusMenuController.swipeableRowIdentifierForTesting(in: menuVC, atWindowPoint: rowWindowPoint)
    #expect(hitSwipeID != nil, "Swipeable Linear row must hit-test inside an offscreen window")
    let headerWindowPoint = host.windowCenter(of: settings)
    #expect(StatusMenuController.swipeableRowIdentifierForTesting(in: menuVC, atWindowPoint: headerWindowPoint) == nil)

    try host.renderOffscreenSnapshot(named: "dayline-menu-linear-light")
    host.setAppearance(.darkAqua)
    try host.renderOffscreenSnapshot(named: "dayline-menu-linear-dark")
    }
  }

  @Test func statusMenuSwitchesWorkTabsAndPreservesLayoutInvariants() async throws {
    try await withRestoredTabDefaults {
    let store = StatusStore(mockData: MockData.make())
    store.selectMenuTab(.issues(.linear))
    let updateService = UpdateService(isMock: true, mockVersion: "9.9.9")
    let controller = StatusMenuController(
      store: store,
      updateService: updateService,
      onOpenSettings: {},
      onOpenNote: { _ in },
      onOpenLinearCreator: {},
      onOpenGitHubCreator: {},
      onOpenReminderCreator: {}
    )
    let menuVC = controller.makeMenuViewControllerForTesting()
    let host = HeadlessWindowHost(viewController: menuVC, size: NSSize(width: 400, height: 600))
    defer { host.close() }

    // Switch to GitHub tab via button click on the live offscreen controller.
    #expect(try await host.press(identifier: "issues.source.github"))
    host.assertLayoutInvariants()
    #expect(host.findView(identifier: "github.new") != nil)
    #expect(host.findView(identifier: "github.issue.mock-gh-1") != nil)

    // Switch to Reminders tab.
    #expect(try await host.press(identifier: "issues.source.reminders"))
    host.assertLayoutInvariants()
    #expect(host.findView(identifier: "reminders.new") != nil)

    // Switch to Notes tab.
    #expect(try await host.press(identifier: "issues.source.notes"))
    host.assertLayoutInvariants()
    #expect(host.findView(identifier: "notes.new") != nil)
    try host.renderOffscreenSnapshot(named: "dayline-menu-notes-light")
    }
  }

  @Test func noteEditorWindowHostsOffscreenAndUpdatesSaveState() throws {
    let store = StatusStore(mockData: MockData.make())
    let editor = NoteEditorWindowController(store: store, request: .new, onClose: {})
    let window = try #require(editor.window)
    let host = try HeadlessWindowHost(existingWindow: window)
    defer { host.close() }

    let saveButton = try #require(host.findView(identifier: "noteEditor.save") as? NSButton)
    let cancelButton = try #require(host.findView(identifier: "noteEditor.cancel") as? NSButton)
    #expect(!saveButton.isEnabled)
    #expect(cancelButton.isEnabled)

    editor.textView.setMarkdown("# Quick check\n- [ ] Offscreen host works")
    editor.textView.onTextChange?(editor.textView.string)
    #expect(saveButton.isEnabled)
    host.assertLayoutInvariants()
    try host.renderOffscreenSnapshot(named: "dayline-note-editor-light")
  }

  @Test func swipeRevealLocksDiagonalLeftSwipeAndSwallowsVerticalWobbleAndMomentum() {
    var engine = SwipeRevealGestureEngine(revealWidth: 52)
    var currentOffset: CGFloat = 0

    // Touch down lets scroll view halt any previous momentum.
    #expect(
      engine.handle(
        deltaX: 0,
        deltaY: 0,
        phase: .mayBegin,
        momentumPhase: [],
        timestamp: 1.00,
        hasTargetRow: true,
        currentRowOffset: currentOffset,
        hasAnyRevealedRow: false
      ) == .forwardToScrollView(closeRevealed: false)
    )

    // Initial tiny touch jitter (< 4.5pt) is swallowed so vertical scroll never twitches.
    #expect(
      engine.handle(
        deltaX: -1.5,
        deltaY: 2.0,
        phase: .began,
        momentumPhase: [],
        timestamp: 1.01,
        hasTargetRow: true,
        currentRowOffset: currentOffset,
        hasAnyRevealedRow: false
      ) == .swallow
    )

    // Diagonal left swipe (more horizontal than 0.72 * vertical) locks to horizontal and tracks live.
    let lockAction = engine.handle(
      deltaX: -4.5,
      deltaY: 4.0,
      phase: .changed,
      momentumPhase: [],
      timestamp: 1.02,
      hasTargetRow: true,
      currentRowOffset: currentOffset,
      hasAnyRevealedRow: false
    )
    #expect(engine.axis == .horizontal)
    #expect(lockAction == .track(offset: 6.0))
    currentOffset = 6.0

    // Subsequent vertical wobble mid-swipe stays locked to horizontal and never scrolls vertically.
    let wobbleAction = engine.handle(
      deltaX: -18.0,
      deltaY: 30.0,
      phase: .changed,
      momentumPhase: [],
      timestamp: 1.03,
      hasTargetRow: true,
      currentRowOffset: currentOffset,
      hasAnyRevealedRow: false
    )
    #expect(wobbleAction == .track(offset: 24.0))
    currentOffset = 24.0

    // Over-dragging past 52pt applies rubber-band damping instead of jumping unbounded.
    let overDragAction = engine.handle(
      deltaX: -50.0,
      deltaY: 0,
      phase: .changed,
      momentumPhase: [],
      timestamp: 1.04,
      hasTargetRow: true,
      currentRowOffset: currentOffset,
      hasAnyRevealedRow: false
    )
    if case .track(let rubberOffset) = overDragAction {
      #expect(rubberOffset > 52)
      #expect(rubberOffset <= 66)
      currentOffset = rubberOffset
    } else {
      Issue.record("Expected live .track action on over-drag")
    }

    // Lifting fingers snaps cleanly to 52pt.
    #expect(
      engine.handle(
        deltaX: 0,
        deltaY: 0,
        phase: .ended,
        momentumPhase: [],
        timestamp: 1.05,
        hasTargetRow: true,
        currentRowOffset: currentOffset,
        hasAnyRevealedRow: false
      ) == .finish(targetOffset: 52)
    )

    // Post-swipe momentum is swallowed so the vertical list stays rock solid.
    #expect(
      engine.handle(
        deltaX: -2.0,
        deltaY: 14.0,
        phase: [],
        momentumPhase: .changed,
        timestamp: 1.06,
        hasTargetRow: true,
        currentRowOffset: 52,
        hasAnyRevealedRow: true
      ) == .swallow
    )
    #expect(
      engine.handle(
        deltaX: 0,
        deltaY: 0,
        phase: [],
        momentumPhase: .ended,
        timestamp: 1.08,
        hasTargetRow: true,
        currentRowOffset: 52,
        hasAnyRevealedRow: true
      ) == .swallow
    )
  }

  @Test func swipeRevealExpiresFlickVelocityAfterPauseBeforeRelease() {
    var engine = SwipeRevealGestureEngine(revealWidth: 52)

    // Fast initial nudge of 6pt (< 35% of 52pt).
    let track = engine.handle(
      deltaX: -6.0,
      deltaY: 0,
      phase: .began,
      momentumPhase: [],
      timestamp: 2.00,
      hasTargetRow: true,
      currentRowOffset: 0,
      hasAnyRevealedRow: false
    )
    #expect(track == .track(offset: 6.0))

    // User pauses fingers for 200ms without moving before releasing.
    _ = engine.handle(
      deltaX: 0,
      deltaY: 0,
      phase: .changed,
      momentumPhase: [],
      timestamp: 2.20,
      hasTargetRow: true,
      currentRowOffset: 6.0,
      hasAnyRevealedRow: false
    )

    // Stale flick velocity must expire, falling back to the 35% distance threshold -> snap closed.
    #expect(
      engine.handle(
        deltaX: 0,
        deltaY: 0,
        phase: .ended,
        momentumPhase: [],
        timestamp: 2.22,
        hasTargetRow: true,
        currentRowOffset: 6.0,
        hasAnyRevealedRow: false
      ) == .finish(targetOffset: 0)
    )
  }

  @Test func swipeRevealVerticalScrollClosesOpenRowAndDiscreteScrollWorks() {
    var engine = SwipeRevealGestureEngine(revealWidth: 52)

    // Predominantly vertical gesture locks vertical and asks caller to close any revealed row.
    _ = engine.handle(
      deltaX: 0,
      deltaY: -10,
      phase: .began,
      momentumPhase: [],
      timestamp: 3.00,
      hasTargetRow: true,
      currentRowOffset: 0,
      hasAnyRevealedRow: true
    )
    #expect(engine.axis == .vertical)
    #expect(
      engine.handle(
        deltaX: -2,
        deltaY: -12,
        phase: .changed,
        momentumPhase: [],
        timestamp: 3.01,
        hasTargetRow: true,
        currentRowOffset: 0,
        hasAnyRevealedRow: false
      ) == .forwardToScrollView(closeRevealed: false)
    )

    // Discrete horizontal scroll (mouse wheel / XCUITest) toggles directly with animation target.
    #expect(
      engine.handle(
        deltaX: -200,
        deltaY: 0,
        phase: [],
        momentumPhase: [],
        timestamp: 3.02,
        hasTargetRow: true,
        currentRowOffset: 0,
        hasAnyRevealedRow: false
      ) == .finish(targetOffset: 52)
    )
    #expect(
      engine.handle(
        deltaX: 200,
        deltaY: 0,
        phase: [],
        momentumPhase: [],
        timestamp: 3.03,
        hasTargetRow: true,
        currentRowOffset: 52,
        hasAnyRevealedRow: true
      ) == .finish(targetOffset: 0)
    )
  }

  private func findView(in root: NSView, identifier: String) -> NSView? {
    if root.accessibilityIdentifier() == identifier {
      return root
    }
    for sub in root.subviews {
      if let found = findView(in: sub, identifier: identifier) {
        return found
      }
    }
    return nil
  }

  private func findStaticText(in root: NSView, equalTo value: String) -> NSTextField? {
    if let tf = root as? NSTextField, tf.stringValue == value {
      return tf
    }
    for sub in root.subviews {
      if let found = findStaticText(in: sub, equalTo: value) {
        return found
      }
    }
    return nil
  }
}
