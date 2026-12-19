import CryptoKit
import Dispatch
import Foundation
import Testing
@testable import Dayline

@MainActor
struct UpdateServiceTests {
  @Test func defaultMockUpdaterRemainsUnavailable() {
    let service = UpdateService(isMock: true, mockVersion: "9.9.9")

    #expect(!service.isUpdaterAvailable)
    #expect(!service.canCheckForUpdates)
    #expect(service.availableVersion == "9.9.9")
  }

  @Test(.timeLimit(.minutes(1)))
  func enabledInjectedUpdaterActivatesThenChecksOnNextMainLoopTurn() async {
    var actions: [String] = []
    let (checkEvents, checkEventContinuation) = AsyncStream<Void>.makeStream()
    let service = UpdateService(
      canCheckForUpdates: true,
      activateApplicationAction: {
        actions.append("activate")
      },
      checkForUpdatesAction: {
        actions.append("check")
        checkEventContinuation.yield()
      }
    )

    #expect(service.isUpdaterAvailable)
    service.checkForUpdates()
    #expect(actions.isEmpty)

    let receivedCheck = await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        var iterator = checkEvents.makeAsyncIterator()
        return await iterator.next() != nil
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(1))
        return false
      }
      let result = await group.next() ?? false
      group.cancelAll()
      checkEventContinuation.finish()
      return result
    }

    #expect(receivedCheck)
    #expect(actions == ["activate", "check"])
  }

  @Test(.timeLimit(.minutes(1)))
  func disabledInjectedUpdaterDoesNotInvokeConfiguredCheckAction() async {
    var invocationCount = 0
    let service = UpdateService(canCheckForUpdates: false) {
      invocationCount += 1
    }

    #expect(service.isUpdaterAvailable)
    service.checkForUpdates()
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async {
        continuation.resume()
      }
    }
    #expect(invocationCount == 0)
  }

  @Test func finishingSessionClearsReminderWithoutPendingInstall() {
    let service = UpdateService(isMock: true, mockVersion: "9.9.9")

    service.finishUpdateSession()

    #expect(service.availableVersion == nil)
  }

  @Test func finishingSessionKeepsReminderForPendingInstallOnQuit() {
    let service = UpdateService(isMock: true)

    service.recordPendingInstallOnQuit(version: "9.9.9")
    service.finishUpdateSession()

    #expect(service.availableVersion == "9.9.9")
  }

  @Test func canceledPendingInstallNoLongerKeepsReminder() {
    let service = UpdateService(isMock: true)
    service.recordPendingInstallOnQuit(version: "9.9.9")

    service.clearPendingInstallOnQuit(version: "9.9.9")
    service.finishUpdateSession()

    #expect(service.availableVersion == nil)
  }

  @Test func cancelingAnotherVersionDoesNotClearPendingInstall() {
    let service = UpdateService(isMock: true)
    service.recordPendingInstallOnQuit(version: "9.9.9")

    service.clearPendingInstallOnQuit(version: "9.9.8")
    service.finishUpdateSession()

    #expect(service.availableVersion == "9.9.9")
  }
}

@MainActor
struct AppcastUpdaterTests {
  @Test func verifiesSignedFeedAndParsesHighestEligibleItem() throws {
    let privateKey = Curve25519.Signing.PrivateKey()
    let publicKeyBase64 = privateKey.publicKey.rawRepresentation.base64EncodedString()
    let archiveBytes = Data("dayline-update-payload".utf8)
    let archiveSig = try privateKey.signature(for: archiveBytes).base64EncodedString()

    let xml = """
    <?xml version="1.0" encoding="utf-8"?>
    <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
      <channel>
        <item>
          <title>0.3.0</title>
          <sparkle:version>150</sparkle:version>
          <sparkle:shortVersionString>0.3.0</sparkle:shortVersionString>
          <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
          <enclosure url="https://github.com/robin-liquidium/dayline/releases/download/v0.3.0/Dayline-0.3.0.app.zip" length="1234" type="application/octet-stream" sparkle:edSignature="\(archiveSig)"/>
        </item>
        <item>
          <title>0.4.0</title>
          <sparkle:version>200</sparkle:version>
          <sparkle:shortVersionString>0.4.0</sparkle:shortVersionString>
          <sparkle:minimumSystemVersion>99.0</sparkle:minimumSystemVersion>
          <enclosure url="https://github.com/robin-liquidium/dayline/releases/download/v0.4.0/Dayline-0.4.0.app.zip" length="1234" type="application/octet-stream" sparkle:edSignature="\(archiveSig)"/>
        </item>
      </channel>
    </rss>
    """
    let xmlData = Data(xml.utf8)
    let feedSig = try privateKey.signature(for: xmlData).base64EncodedString()
    let signedFeed = xml + "<!-- sparkle-signatures:\nedSignature: \(feedSig)\nlength: \(xmlData.count)\n-->"

    let verified = try #require(AppcastVerifier.verifiedFeedBytes(Data(signedFeed.utf8), publicKeyBase64: publicKeyBase64))
    let items = try AppcastParser.parse(verified)
    #expect(items.count == 2)

    let latest = AppcastParser.latestEligibleItem(
      in: items,
      currentBuild: 138,
      osVersion: OperatingSystemVersion(majorVersion: 26, minorVersion: 2, patchVersion: 0)
    )
    #expect(latest?.shortVersion == "0.3.0")
    #expect(latest?.build == 150)
    #expect(AppcastVerifier.verifyArchiveData(archiveBytes, signatureBase64: archiveSig, publicKeyBase64: publicKeyBase64))
    #expect(!AppcastVerifier.verifyFeed(Data((signedFeed + "tampered").utf8), publicKeyBase64: publicKeyBase64))
  }

  @Test func exactClockTransitionReturnsNilWhenNoEventsPending() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let next = StatusStore.nextClockTransitionDate(
      after: now,
      events: [],
      alertPool: [],
      isCalendarSectionVisible: true,
      menuBarLeadMinutes: 15,
      meetingAlertEnabled: true,
      meetingAlertLeadMinutes: 0,
      meetingAlertRequiresMeetingLink: false,
      dismissedAlertIDs: [],
      snoozedAlertUntilByID: [:],
      isMenuOpen: false
    )
    #expect(next == nil)
  }

  @Test func exactClockTransitionSleepsUntilLeadWindowThenStepsPerMinute() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let eventStart = now.addingTimeInterval(3 * 60 * 60) // 3 hours out
    let event = CalendarEventItem(
      id: "ev-1",
      title: "Standup",
      startDate: eventStart,
      endDate: eventStart.addingTimeInterval(30 * 60),
      location: nil,
      isAllDay: false,
      calendarURL: nil,
      meetingURL: nil,
      openURL: nil
    )

    // 3 hours before: single wakeup at T-15m (lead window start), zero wakeups in between.
    let firstWake = StatusStore.nextClockTransitionDate(
      after: now,
      events: [event],
      alertPool: [event],
      isCalendarSectionVisible: true,
      menuBarLeadMinutes: 15,
      meetingAlertEnabled: true,
      meetingAlertLeadMinutes: 0,
      meetingAlertRequiresMeetingLink: false,
      dismissedAlertIDs: [],
      snoozedAlertUntilByID: [:],
      isMenuOpen: false
    )
    #expect(firstWake == eventStart.addingTimeInterval(-15 * 60))

    // Inside lead window (10m 20s before start -> "in 11m"): next wake is at T-10m ("in 10m").
    let insideLead = eventStart.addingTimeInterval(-(10 * 60 + 20))
    let secondWake = StatusStore.nextClockTransitionDate(
      after: insideLead,
      events: [event],
      alertPool: [event],
      isCalendarSectionVisible: true,
      menuBarLeadMinutes: 15,
      meetingAlertEnabled: true,
      meetingAlertLeadMinutes: 0,
      meetingAlertRequiresMeetingLink: false,
      dismissedAlertIDs: [],
      snoozedAlertUntilByID: [:],
      isMenuOpen: false
    )
    #expect(secondWake == eventStart.addingTimeInterval(-10 * 60))
  }

  @Test func exactClockTransitionSchedulesSnoozedAlertExpiryPastOriginalGrace() {
    let eventStart = Date(timeIntervalSince1970: 1_800_000_000)
    let event = CalendarEventItem(
      id: "ev-snoozed",
      title: "Architecture Sync",
      startDate: eventStart,
      endDate: eventStart.addingTimeInterval(30 * 60),
      location: nil,
      isAllDay: false,
      calendarURL: nil,
      meetingURL: URL(string: "https://meet.google.com/abc-defg-hij"),
      openURL: URL(string: "https://meet.google.com/abc-defg-hij")
    )
    // Snoozed 5 minutes past start, which is past the default 3-minute post-start grace.
    let snoozedUntil = eventStart.addingTimeInterval(5 * 60)
    let now = snoozedUntil.addingTimeInterval(30) // Alert is currently showing after snooze woke up.
    let expectedExpiry = StatusStore.meetingAlertEligibilityEnd(for: event, snoozedUntil: snoozedUntil)
    #expect(expectedExpiry > now)

    let nextWake = StatusStore.nextClockTransitionDate(
      after: now,
      events: [],
      alertPool: [event],
      isCalendarSectionVisible: false,
      menuBarLeadMinutes: 15,
      meetingAlertEnabled: true,
      meetingAlertLeadMinutes: 0,
      meetingAlertRequiresMeetingLink: true,
      dismissedAlertIDs: [],
      snoozedAlertUntilByID: ["ev-snoozed": snoozedUntil],
      isMenuOpen: false
    )
    #expect(nextWake == expectedExpiry)
  }

  @Test func disablingAutomaticUpdatesClearsPendingInstallOnQuit() {
    let suite = "dayline.tests.auto-update.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    let service = UpdateService(isMock: true, defaults: defaults)
    service.recordPendingInstallOnQuit(version: "0.9.0")
    #expect(service.availableVersion == "0.9.0")

    service.setAutomaticallyInstallsUpdates(false)
    #expect(!service.automaticallyInstallsUpdates)
    service.finishUpdateSession()
    #expect(service.availableVersion == nil)
  }

  @Test func helperVerificationRefusesUnverifiedBundleAndNewerDestination() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("dayline-updater-test-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    func makeFakeApp(at url: URL, build: Int) throws {
      let contents = url.appendingPathComponent("Contents", isDirectory: true)
      try fm.createDirectory(at: contents, withIntermediateDirectories: true)
      let plist: [String: Any] = ["CFBundleVersion": "\(build)"]
      let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
      try data.write(to: contents.appendingPathComponent("Info.plist"))
    }

    // Case 1: Helper rejects unverified staged bundle and removes staging directory.
    let stage1 = root.appendingPathComponent("stage1", isDirectory: true)
    let staged1 = stage1.appendingPathComponent("Dayline.app", isDirectory: true)
    let dst1 = root.appendingPathComponent("Dayline1.app", isDirectory: true)
    try makeFakeApp(at: staged1, build: 200)
    try makeFakeApp(at: dst1, build: 100)
    let failedSig = UpdateService.applyVerifiedUpdate(
      stagedAppURL: staged1,
      destinationAppURL: dst1,
      stageDirURL: stage1,
      expectedBuild: 200,
      verifyApp: { _, _ in throw NSError(domain: "test", code: 1) }
    )
    #expect(!failedSig)
    #expect(UpdateService.installedBuildNumber(at: dst1) == 100)
    #expect(!fm.fileExists(atPath: stage1.path))

    // Case 2: Helper refuses to overwrite an equal or newer installed app.
    let stage2 = root.appendingPathComponent("stage2", isDirectory: true)
    let staged2 = stage2.appendingPathComponent("Dayline.app", isDirectory: true)
    let dst2 = root.appendingPathComponent("Dayline2.app", isDirectory: true)
    try makeFakeApp(at: staged2, build: 200)
    try makeFakeApp(at: dst2, build: 205)
    let skippedDowngrade = UpdateService.applyVerifiedUpdate(
      stagedAppURL: staged2,
      destinationAppURL: dst2,
      stageDirURL: stage2,
      expectedBuild: 200,
      verifyApp: { _, _ in }
    )
    #expect(!skippedDowngrade)
    #expect(UpdateService.installedBuildNumber(at: dst2) == 205)
    #expect(!fm.fileExists(atPath: stage2.path))

    // Case 3: Helper swaps atomically when verified and strictly newer.
    let stage3 = root.appendingPathComponent("stage3", isDirectory: true)
    let staged3 = stage3.appendingPathComponent("Dayline.app", isDirectory: true)
    let dst3 = root.appendingPathComponent("Dayline3.app", isDirectory: true)
    try makeFakeApp(at: staged3, build: 200)
    try makeFakeApp(at: dst3, build: 150)
    let swapped = UpdateService.applyVerifiedUpdate(
      stagedAppURL: staged3,
      destinationAppURL: dst3,
      stageDirURL: stage3,
      expectedBuild: 200,
      verifyApp: { _, _ in }
    )
    #expect(swapped)
    #expect(UpdateService.installedBuildNumber(at: dst3) == 200)
    #expect(!fm.fileExists(atPath: stage3.path))
  }
}
