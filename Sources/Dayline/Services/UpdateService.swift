import AppKit
import Foundation
import Security

/// Lightweight native updater compatible with Sparkle 2's Ed25519-signed `appcast.xml` feed.
/// Uses ephemeral URLSessions (no WebKit, no persistent Cache.db / HTTPStorages, no idle
/// NSURLConnectionLoader thread) and verifies Ed25519 signatures plus Developer ID signing.
@MainActor
final class UpdateService: NSObject {
  private static let autoDownloadKey = "SUAutomaticallyUpdate"
  private static let lastCheckKey = "SULastCheckTime"
  private static let checkInterval: TimeInterval = 24 * 60 * 60
  private static let retryInterval: TimeInterval = 60 * 60
  private nonisolated static let maxArchiveBytes: Int64 = 50 * 1_024 * 1_024
  private nonisolated static let expectedTeamID = "5S5288W3R7"
  private nonisolated static let expectedBundleID = "de.obermaier.dayline"

  /// Version currently offered to the user, or `nil` when Dayline is current.
  private(set) var availableVersion: String?

  /// Whether updates download in the background and install on quit.
  private(set) var automaticallyInstallsUpdates: Bool

  /// Whether a user-initiated update check can currently begin.
  private(set) var canCheckForUpdates = false

  /// Whether this app bundle includes the configuration required to check for updates.
  var isUpdaterAvailable: Bool {
    hasConfiguredFeed || injectedCheckForUpdatesAction != nil
  }

  private let defaults: UserDefaults
  private let hasConfiguredFeed: Bool
  private var injectedActivateApplicationAction: (() -> Void)?
  private var injectedCheckForUpdatesAction: (() -> Void)?
  private var observers: [UUID: () -> Void] = [:]
  private var scheduleTimer: Timer?
  private var wakeObserver: NSObjectProtocol?
  private var operationInFlight = false
  private var stagedAppURL: URL?
  private var stagedBuild: Int?
  private var stagedVersion: String?
  private var availableItem: AppcastItem?
  private var pendingInstallOnQuitVersion: String?
  private var replacementLaunched = false
  private var activeDialog: UpdateDialogController?

  /// Creates either the production native updater or the isolated mock used for UI testing.
  init(isMock: Bool, mockVersion: String? = nil, defaults: UserDefaults = .standard) {
    self.defaults = defaults
    availableVersion = mockVersion
    if defaults.object(forKey: Self.autoDownloadKey) == nil {
      automaticallyInstallsUpdates = true
    } else {
      automaticallyInstallsUpdates = defaults.bool(forKey: Self.autoDownloadKey)
    }

    let configured = !isMock
      && (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String).flatMap(URL.init(string:)) != nil
      && !(Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? "").isEmpty
    hasConfiguredFeed = configured
    canCheckForUpdates = configured
    super.init()

    if configured {
      observeWake()
      scheduleNextAutomaticCheck()
    }
  }

  /// Creates an isolated updater action for unit tests without performing network checks.
  init(
    canCheckForUpdates: Bool,
    activateApplicationAction: @escaping () -> Void = {},
    checkForUpdatesAction: @escaping () -> Void
  ) {
    defaults = .standard
    hasConfiguredFeed = false
    automaticallyInstallsUpdates = true
    self.canCheckForUpdates = canCheckForUpdates
    injectedActivateApplicationAction = activateApplicationAction
    injectedCheckForUpdatesAction = checkForUpdatesAction
    super.init()
  }

  deinit {
    scheduleTimer?.invalidate()
    if let wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
    }
  }

  @discardableResult
  func addObserver(_ handler: @escaping () -> Void) -> UUID {
    let token = UUID()
    observers[token] = handler
    return token
  }

  func removeObserver(_ token: UUID) {
    observers.removeValue(forKey: token)
  }

  /// Persists the user's automatic-install preference.
  func setAutomaticallyInstallsUpdates(_ isEnabled: Bool) {
    automaticallyInstallsUpdates = isEnabled
    defaults.set(isEnabled, forKey: Self.autoDownloadKey)
    if !isEnabled {
      clearStagedUpdate()
      availableVersion = availableItem?.shortVersion
    }
    notify()
  }

  /// Runs a user-initiated update check on the next main-loop turn.
  func checkForUpdates() {
    guard canCheckForUpdates else { return }

    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      if let injectedActivateApplicationAction {
        injectedActivateApplicationAction()
      } else {
        NSApplication.shared.activate(ignoringOtherApps: true)
      }

      if let injectedCheckForUpdatesAction {
        injectedCheckForUpdatesAction()
      } else if let item = self.availableItem, let publicKey = self.publicKeyBase64 {
        self.promptForUpdate(item: item, publicKey: publicKey)
      } else {
        self.performCheck(userInitiated: true)
      }
    }
  }

  /// Re-verifies and applies any background-staged update when Dayline quits normally.
  func installStagedUpdateOnQuit() {
    guard automaticallyInstallsUpdates else {
      clearStagedUpdate()
      return
    }
    guard !replacementLaunched,
          let stagedAppURL,
          let stagedBuild,
          FileManager.default.fileExists(atPath: stagedAppURL.path) else { return }
    do {
      try Self.verifyInstalledApp(at: stagedAppURL, expectedBuild: stagedBuild)
      _ = launchReplacementHelper(stagedApp: stagedAppURL, expectedBuild: stagedBuild, relaunch: false)
    } catch {
      DaylineDiagnostics.record("Refusing to install unverified staged update on quit", category: .lifecycle)
      clearStagedUpdate()
    }
  }

  /// Keeps the footer reminder for an update staged to install on quit.
  func recordPendingInstallOnQuit(version: String) {
    pendingInstallOnQuitVersion = version
    availableVersion = version
    notify()
  }

  /// Removes staged state when installation is cancelled or skipped.
  func clearPendingInstallOnQuit(version: String) {
    guard pendingInstallOnQuitVersion == version else { return }
    pendingInstallOnQuitVersion = nil
    availableVersion = nil
    notify()
  }

  /// Finishes an update session by keeping only an update still staged to install on quit.
  func finishUpdateSession() {
    availableVersion = pendingInstallOnQuitVersion
    notify()
  }

  private func notify() {
    for handler in observers.values {
      handler()
    }
  }

  private func observeWake() {
    guard wakeObserver == nil else { return }
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.scheduleNextAutomaticCheck()
      }
    }
  }

  private func scheduleNextAutomaticCheck(retryAfterFailure: Bool = false) {
    scheduleTimer?.invalidate()
    scheduleTimer = nil
    guard hasConfiguredFeed else { return }

    let delay: TimeInterval
    if retryAfterFailure {
      delay = Self.retryInterval
    } else {
      let lastCheck = defaults.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
      let remaining = Self.checkInterval - Date().timeIntervalSince(lastCheck)
      delay = max(30, remaining)
    }

    let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.performCheck(userInitiated: false)
      }
    }
    timer.tolerance = min(900, delay * 0.1)
    RunLoop.main.add(timer, forMode: .common)
    scheduleTimer = timer
  }

  private func setOperationInFlight(_ inFlight: Bool) {
    operationInFlight = inFlight
    canCheckForUpdates = hasConfiguredFeed && !inFlight
    notify()
  }

  private func clearStagedUpdate() {
    if let existing = stagedAppURL {
      try? FileManager.default.removeItem(at: existing.deletingLastPathComponent())
    }
    stagedAppURL = nil
    stagedBuild = nil
    stagedVersion = nil
    pendingInstallOnQuitVersion = nil
  }

  private var feedURL: URL? {
    (Bundle.main.infoDictionary?["SUFeedURL"] as? String).flatMap(URL.init(string:))
  }

  private var publicKeyBase64: String? {
    Bundle.main.infoDictionary?["SUPublicEDKey"] as? String
  }

  private var currentBuild: Int {
    Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
  }

  private var currentVersion: String {
    Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
  }

  private var canReplaceCurrentBundle: Bool {
    let currentApp = Bundle.main.bundleURL
    let parentDir = currentApp.deletingLastPathComponent().path
    return currentApp.pathExtension == "app"
      && FileManager.default.isWritableFile(atPath: parentDir)
      && FileManager.default.isWritableFile(atPath: currentApp.path)
  }

  private func performCheck(userInitiated: Bool) {
    guard !operationInFlight else {
      if !userInitiated {
        scheduleNextAutomaticCheck(retryAfterFailure: true)
      }
      return
    }
    guard let feedURL, let publicKey = publicKeyBase64, !publicKey.isEmpty else {
      if userInitiated {
        presentDialog(
          title: "Update check unavailable",
          message: "This build of Dayline is not configured with a signed update feed.",
          primaryTitle: "OK"
        )
      }
      return
    }
    setOperationInFlight(true)

    let currentBuild = self.currentBuild
    let osVersion = ProcessInfo.processInfo.operatingSystemVersion
    Task.detached(priority: userInitiated ? .userInitiated : .utility) { [weak self] in
      guard let self else { return }
      do {
        let data = try await Self.fetchEphemeral(url: feedURL, maxBytes: 512 * 1_024)
        guard let verifiedXML = AppcastVerifier.verifiedFeedBytes(data, publicKeyBase64: publicKey) else {
          throw UpdateError.invalidSignature("The update feed signature could not be verified.")
        }
        let items = try AppcastParser.parse(verifiedXML)
        let latest = AppcastParser.latestEligibleItem(
          in: items,
          currentBuild: currentBuild,
          osVersion: osVersion
        )
        await MainActor.run {
          self.defaults.set(Date(), forKey: Self.lastCheckKey)
          self.scheduleNextAutomaticCheck()
          self.handleCheckResult(latest, publicKey: publicKey, userInitiated: userInitiated)
        }
      } catch {
        await MainActor.run {
          DaylineDiagnostics.record("Update check failed: \(error.localizedDescription)", category: .lifecycle)
          self.setOperationInFlight(false)
          self.scheduleNextAutomaticCheck(retryAfterFailure: !userInitiated)
          if userInitiated {
            self.presentDialog(
              title: "Could not check for updates",
              message: error.localizedDescription,
              primaryTitle: "OK"
            )
          }
        }
      }
    }
  }

  private func handleCheckResult(_ item: AppcastItem?, publicKey: String, userInitiated: Bool) {
    guard let item else {
      availableItem = nil
      availableVersion = pendingInstallOnQuitVersion
      setOperationInFlight(false)
      if userInitiated {
        presentDialog(
          title: "You’re up to date!",
          message: "Dayline \(currentVersion) is currently the newest version available.",
          primaryTitle: "OK"
        )
      }
      return
    }

    availableItem = item
    availableVersion = item.shortVersion

    if !userInitiated {
      // Gentle reminder: never interrupt the active app; show the footer Update button instead.
      if automaticallyInstallsUpdates, canReplaceCurrentBundle {
        if stagedBuild == item.build,
           let existing = stagedAppURL,
           FileManager.default.fileExists(atPath: existing.path) {
          recordPendingInstallOnQuit(version: item.shortVersion)
          setOperationInFlight(false)
          return
        }
        downloadAndStage(item: item, publicKey: publicKey, relaunchAfter: false)
        return
      }
      setOperationInFlight(false)
      return
    }

    setOperationInFlight(false)
    promptForUpdate(item: item, publicKey: publicKey)
  }

  private func promptForUpdate(item: AppcastItem, publicKey: String) {
    let notes = item.releaseNotes.isEmpty ? "" : "\n\nWhat’s new:\n\(item.releaseNotes)"
    if !canReplaceCurrentBundle {
      presentDialog(
        title: "A new version of Dayline is available",
        message: "Dayline \(item.shortVersion) is available (you have \(currentVersion)). Move Dayline to Applications for automatic installs, or download the update directly.\(notes)",
        primaryTitle: "Download Update",
        secondaryTitle: "Later",
        onPrimary: {
          NSWorkspace.shared.open(item.downloadURL)
        }
      )
      return
    }

    presentDialog(
      title: "A new version of Dayline is available",
      message: "Dayline \(item.shortVersion) is available (you have \(currentVersion)).\(notes)",
      primaryTitle: "Install and Relaunch",
      secondaryTitle: "Later",
      onPrimary: { [weak self] in
        guard let self, !self.operationInFlight else { return }
        if let stagedAppURL = self.stagedAppURL,
           self.stagedBuild == item.build,
           FileManager.default.fileExists(atPath: stagedAppURL.path),
           (try? Self.verifyInstalledApp(at: stagedAppURL, expectedBuild: item.build)) != nil {
          if self.launchReplacementHelper(stagedApp: stagedAppURL, expectedBuild: item.build, relaunch: true) {
            NSApp.terminate(nil)
          } else {
            self.presentUnwritableBundleDialog(downloadURL: item.downloadURL)
          }
        } else {
          self.setOperationInFlight(true)
          self.downloadAndStage(item: item, publicKey: publicKey, relaunchAfter: true)
        }
      }
    )
  }

  private func downloadAndStage(item: AppcastItem, publicKey: String, relaunchAfter: Bool) {
    clearStagedUpdate()
    Task.detached(priority: relaunchAfter ? .userInitiated : .utility) { [weak self] in
      guard let self else { return }
      do {
        let staged = try await Self.fetchVerifyAndStage(item: item, publicKey: publicKey)
        await MainActor.run {
          if !relaunchAfter && !self.automaticallyInstallsUpdates {
            try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
            self.clearStagedUpdate()
            self.availableVersion = self.availableItem?.shortVersion
            self.setOperationInFlight(false)
            return
          }
          self.stagedAppURL = staged
          self.stagedBuild = item.build
          self.stagedVersion = item.shortVersion
          if relaunchAfter {
            self.setOperationInFlight(false)
            if self.launchReplacementHelper(stagedApp: staged, expectedBuild: item.build, relaunch: true) {
              NSApp.terminate(nil)
            } else {
              self.clearStagedUpdate()
              self.presentUnwritableBundleDialog(downloadURL: item.downloadURL)
            }
          } else {
            self.recordPendingInstallOnQuit(version: item.shortVersion)
            self.setOperationInFlight(false)
          }
        }
      } catch {
        await MainActor.run {
          DaylineDiagnostics.record("Update staging failed: \(error.localizedDescription)", category: .lifecycle)
          self.clearStagedUpdate()
          self.setOperationInFlight(false)
          if relaunchAfter {
            self.presentDialog(
              title: "Update could not be installed",
              message: error.localizedDescription,
              primaryTitle: "OK"
            )
          } else {
            self.scheduleNextAutomaticCheck(retryAfterFailure: true)
          }
        }
      }
    }
  }

  private nonisolated static func fetchVerifyAndStage(item: AppcastItem, publicKey: String) async throws -> URL {
    guard item.downloadURL.scheme?.lowercased() == "https" else {
      throw UpdateError.unsafeURL
    }
    let archiveData = try await fetchEphemeral(url: item.downloadURL, maxBytes: maxArchiveBytes)
    guard AppcastVerifier.verifyArchiveData(archiveData, signatureBase64: item.edSignature, publicKeyBase64: publicKey) else {
      throw UpdateError.invalidSignature("The downloaded update archive failed Ed25519 signature verification.")
    }

    let fm = FileManager.default
    let stagingBase = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(expectedBundleID, isDirectory: true)
      .appendingPathComponent("staged-update", isDirectory: true)
    try fm.createDirectory(at: stagingBase, withIntermediateDirectories: true)

    let attemptDir = stagingBase.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: attemptDir, withIntermediateDirectories: true)
    var succeeded = false
    defer {
      if !succeeded {
        try? fm.removeItem(at: attemptDir)
      }
    }

    let ext = item.downloadURL.pathExtension.lowercased()
    let stagedApp = attemptDir.appendingPathComponent("Dayline.app")
    if ext == "zip" {
      let zipURL = attemptDir.appendingPathComponent("update.zip")
      let extractDir = attemptDir.appendingPathComponent("extracted", isDirectory: true)
      try archiveData.write(to: zipURL, options: .atomic)
      defer {
        try? fm.removeItem(at: zipURL)
        try? fm.removeItem(at: extractDir)
      }
      try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
      try runProcess("/usr/bin/ditto", arguments: ["-x", "-k", zipURL.path, extractDir.path])
      let extractedApp = extractDir.appendingPathComponent("Dayline.app")
      guard fm.fileExists(atPath: extractedApp.path) else {
        throw UpdateError.malformedArchive("The update archive does not contain Dayline.app.")
      }
      try verifyInstalledApp(at: extractedApp, expectedBuild: item.build)
      try fm.moveItem(at: extractedApp, to: stagedApp)
    } else {
      let dmgURL = attemptDir.appendingPathComponent("update.dmg")
      try archiveData.write(to: dmgURL, options: .atomic)
      defer { try? fm.removeItem(at: dmgURL) }

      let mountPoint = try mountDMG(at: dmgURL)
      defer { unmountDMG(mountPoint: mountPoint) }

      let sourceApp = mountPoint.appendingPathComponent("Dayline.app")
      guard fm.fileExists(atPath: sourceApp.path) else {
        throw UpdateError.malformedArchive("The update image does not contain Dayline.app.")
      }
      try verifyInstalledApp(at: sourceApp, expectedBuild: item.build)
      try runProcess("/usr/bin/ditto", arguments: [sourceApp.path, stagedApp.path])
    }

    try verifyInstalledApp(at: stagedApp, expectedBuild: item.build)

    if let siblings = try? fm.contentsOfDirectory(at: stagingBase, includingPropertiesForKeys: nil) {
      for sibling in siblings where sibling != attemptDir {
        try? fm.removeItem(at: sibling)
      }
    }
    succeeded = true
    return stagedApp
  }

  private nonisolated static func mountDMG(at url: URL) throws -> URL {
    let output = try runProcessOutput(
      "/usr/bin/hdiutil",
      arguments: ["attach", "-nobrowse", "-readonly", "-plist", url.path]
    )
    guard let plist = try PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any],
          let entities = plist["system-entities"] as? [[String: Any]],
          let mountPath = entities.compactMap({ $0["mount-point"] as? String }).first else {
      throw UpdateError.malformedArchive("Could not mount the update disk image.")
    }
    return URL(fileURLWithPath: mountPath)
  }

  private nonisolated static func unmountDMG(mountPoint: URL) {
    _ = try? runProcess("/usr/bin/hdiutil", arguments: ["detach", "-quiet", mountPoint.path])
  }

  nonisolated static func installedBuildNumber(at appURL: URL) -> Int? {
    let infoPlistURL = appURL
      .appendingPathComponent("Contents", isDirectory: true)
      .appendingPathComponent("Info.plist")
    guard let data = try? Data(contentsOf: infoPlistURL),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let buildString = plist["CFBundleVersion"] as? String else {
      return nil
    }
    return Int(buildString)
  }

  private nonisolated static func verifyInstalledApp(at appURL: URL, expectedBuild: Int) throws {
    var staticCode: SecStaticCode?
    guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &staticCode) == errSecSuccess,
          let staticCode else {
      throw UpdateError.invalidSignature("Could not read code signature of update.")
    }
    let requirementString = """
      anchor apple generic and identifier "\(expectedBundleID)" \
      and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
      and certificate leaf[field.1.2.840.113635.100.6.1.13] exists \
      and certificate leaf[subject.OU] = "\(expectedTeamID)"
      """
    var requirement: SecRequirement?
    guard SecRequirementCreateWithString(requirementString as CFString, [], &requirement) == errSecSuccess,
          let requirement else {
      throw UpdateError.invalidSignature("Internal signature requirement error.")
    }
    let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
    let status = SecStaticCodeCheckValidity(staticCode, flags, requirement)
    guard status == errSecSuccess else {
      throw UpdateError.invalidSignature("Update failed macOS code-signature verification (\(status)).")
    }
    guard let actualBuild = installedBuildNumber(at: appURL),
          actualBuild == expectedBuild else {
      throw UpdateError.invalidSignature("Update bundle build number does not match the signed feed.")
    }
  }

  /// Verifies the staged bundle and confirms the destination is still strictly older
  /// immediately before swapping the bundles on disk.
  @discardableResult
  nonisolated static func applyVerifiedUpdate(
    stagedAppURL: URL,
    destinationAppURL: URL,
    stageDirURL: URL,
    expectedBuild: Int,
    verifyApp: (URL, Int) throws -> Void = verifyInstalledApp(at:expectedBuild:)
  ) -> Bool {
    let fm = FileManager.default
    guard fm.fileExists(atPath: stagedAppURL.path) else {
      try? fm.removeItem(at: stageDirURL)
      return false
    }

    do {
      try verifyApp(stagedAppURL, expectedBuild)
    } catch {
      try? fm.removeItem(at: stageDirURL)
      return false
    }

    if let destinationBuild = installedBuildNumber(at: destinationAppURL),
       destinationBuild >= expectedBuild {
      try? fm.removeItem(at: stageDirURL)
      return false
    }

    let swapResult = stagedAppURL.path.withCString { srcCStr in
      destinationAppURL.path.withCString { dstCStr in
        renamex_np(srcCStr, dstCStr, UInt32(RENAME_SWAP))
      }
    }
    if swapResult == 0 {
      try? fm.removeItem(at: stageDirURL)
      return true
    }

    guard let tempDir = try? fm.url(
      for: .itemReplacementDirectory,
      in: .userDomainMask,
      appropriateFor: destinationAppURL,
      create: true
    ) else {
      return false
    }
    defer { try? fm.removeItem(at: tempDir) }

    let sameVolCopy = tempDir.appendingPathComponent(destinationAppURL.lastPathComponent)
    let ditto = Process()
    ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    ditto.arguments = [stagedAppURL.path, sameVolCopy.path]
    ditto.standardOutput = FileHandle.nullDevice
    ditto.standardError = FileHandle.nullDevice
    do {
      try ditto.run()
      ditto.waitUntilExit()
      guard ditto.terminationStatus == 0 else { return false }
      try verifyApp(sameVolCopy, expectedBuild)
    } catch {
      try? fm.removeItem(at: stageDirURL)
      return false
    }

    if let destinationBuild = installedBuildNumber(at: destinationAppURL),
       destinationBuild >= expectedBuild {
      try? fm.removeItem(at: stageDirURL)
      return false
    }

    let sameVolSwap = sameVolCopy.path.withCString { s in
      destinationAppURL.path.withCString { d in
        renamex_np(s, d, UInt32(RENAME_SWAP))
      }
    }
    if sameVolSwap == 0 || (try? fm.replaceItemAt(destinationAppURL, withItemAt: sameVolCopy)) != nil {
      try? fm.removeItem(at: stageDirURL)
      return true
    }
    return false
  }

  /// Self-contained native update applier executed before `NSApplication` starts when invoked
  /// with `--apply-update <pid> <srcApp> <dstApp> <stageDir> <relaunch> <expectedBuild>`.
  nonisolated static func runApplierIfRequested(arguments: [String]) -> Bool {
    guard arguments.count == 8,
          arguments[1] == "--apply-update",
          let pid = pid_t(arguments[2]),
          let expectedBuild = Int(arguments[7]) else { return false }

    let srcURL = URL(fileURLWithPath: arguments[3])
    let dstURL = URL(fileURLWithPath: arguments[4])
    let stageDirURL = URL(fileURLWithPath: arguments[5])
    let relaunch = arguments[6] == "1"

    var exited = false
    for _ in 0..<200 {
      if kill(pid, 0) != 0 && errno == ESRCH {
        exited = true
        break
      }
      usleep(50_000)
    }

    if exited {
      _ = applyVerifiedUpdate(
        stagedAppURL: srcURL,
        destinationAppURL: dstURL,
        stageDirURL: stageDirURL,
        expectedBuild: expectedBuild
      )
    }

    if relaunch {
      let openProc = Process()
      openProc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
      openProc.arguments = [dstURL.path]
      openProc.standardInput = FileHandle.nullDevice
      openProc.standardOutput = FileHandle.nullDevice
      openProc.standardError = FileHandle.nullDevice
      try? openProc.run()
    }
    return true
  }

  @discardableResult
  private func launchReplacementHelper(stagedApp: URL, expectedBuild: Int, relaunch: Bool) -> Bool {
    guard !replacementLaunched,
          canReplaceCurrentBundle,
          let executableURL = Bundle.main.executableURL else { return false }
    let currentApp = Bundle.main.bundleURL
    let pid = ProcessInfo.processInfo.processIdentifier

    let process = Process()
    process.executableURL = executableURL
    process.arguments = [
      "--apply-update",
      "\(pid)",
      stagedApp.path,
      currentApp.path,
      stagedApp.deletingLastPathComponent().path,
      relaunch ? "1" : "0",
      "\(expectedBuild)",
    ]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
      replacementLaunched = true
      stagedAppURL = nil
      stagedBuild = nil
      stagedVersion = nil
      pendingInstallOnQuitVersion = nil
      return true
    } catch {
      DaylineDiagnostics.record("Failed to launch updater helper: \(error.localizedDescription)", category: .lifecycle)
      return false
    }
  }

  private func presentUnwritableBundleDialog(downloadURL: URL) {
    presentDialog(
      title: "Move Dayline to Applications to auto-update",
      message: "Dayline cannot replace itself at \(Bundle.main.bundleURL.path). You can download the latest release directly instead.",
      primaryTitle: "Download Update",
      secondaryTitle: "Cancel",
      onPrimary: { NSWorkspace.shared.open(downloadURL) }
    )
  }

  private func presentDialog(
    title: String,
    message: String,
    primaryTitle: String,
    secondaryTitle: String? = nil,
    onPrimary: (() -> Void)? = nil
  ) {
    activeDialog?.close()
    let dialog = UpdateDialogController(
      title: title,
      message: message,
      primaryTitle: primaryTitle,
      secondaryTitle: secondaryTitle,
      onPrimary: onPrimary,
      onClose: { [weak self] in self?.activeDialog = nil }
    )
    activeDialog = dialog
    dialog.window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  private nonisolated static func runProcess(_ path: String, arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw UpdateError.malformedArchive("System tool failed (\(path), status \(process.terminationStatus)).")
    }
  }

  private nonisolated static func runProcessOutput(_ path: String, arguments: [String]) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw UpdateError.malformedArchive("System tool failed (\(path), status \(process.terminationStatus)).")
    }
    return data
  }

  private nonisolated static func fetchEphemeral(url: URL, maxBytes: Int64) async throws -> Data {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieAcceptPolicy = .never
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 15
    config.timeoutIntervalForResource = 60

    var request = URLRequest(url: url)
    request.setValue("Dayline", forHTTPHeaderField: "User-Agent")

    return try await BoundedURLFetcher.fetch(request: request, configuration: config, maxBytes: maxBytes)
  }
}

private final class BoundedURLFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let maxBytes: Int64
  private var buffer = Data()
  private var failure: Error?
  private var continuation: CheckedContinuation<Data, Error>?

  private init(maxBytes: Int64) {
    self.maxBytes = maxBytes
  }

  static func fetch(
    request: URLRequest,
    configuration: URLSessionConfiguration,
    maxBytes: Int64
  ) async throws -> Data {
    let fetcher = BoundedURLFetcher(maxBytes: maxBytes)
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 1
    let session = URLSession(configuration: configuration, delegate: fetcher, delegateQueue: queue)
    defer { session.finishTasksAndInvalidate() }
    return try await withCheckedThrowingContinuation { continuation in
      fetcher.continuation = continuation
      session.dataTask(with: request).resume()
    }
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard let http = response as? HTTPURLResponse,
          (200...299).contains(http.statusCode),
          http.url?.scheme?.lowercased() == "https" else {
      failure = UpdateError.network("Server returned an unexpected status.")
      completionHandler(.cancel)
      return
    }
    if response.expectedContentLength > maxBytes {
      failure = UpdateError.network("Downloaded payload exceeded size limit.")
      completionHandler(.cancel)
      return
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    if Int64(buffer.count) + Int64(data.count) > maxBytes {
      failure = UpdateError.network("Downloaded payload exceeded size limit.")
      buffer.removeAll(keepingCapacity: false)
      dataTask.cancel()
      return
    }
    buffer.append(data)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let continuation else { return }
    self.continuation = nil
    if let failure {
      continuation.resume(throwing: failure)
    } else if let error {
      continuation.resume(throwing: error)
    } else {
      continuation.resume(returning: buffer)
    }
  }
}

private final class UpdateDialogController: NSWindowController, NSWindowDelegate {
  private let onPrimary: (() -> Void)?
  private let onClose: () -> Void

  init(
    title: String,
    message: String,
    primaryTitle: String,
    secondaryTitle: String?,
    onPrimary: (() -> Void)?,
    onClose: @escaping () -> Void
  ) {
    self.onPrimary = onPrimary
    self.onClose = onClose

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    window.title = "Dayline Updates"
    window.isReleasedWhenClosed = false
    super.init(window: window)
    window.delegate = self

    let root = NSView()
    let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage(named: NSImage.applicationIconName) ?? NSImage())
    icon.imageScaling = .scaleProportionallyUpOrDown
    icon.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      icon.widthAnchor.constraint(equalToConstant: 48),
      icon.heightAnchor.constraint(equalToConstant: 48),
    ])

    let titleField = NSTextField(wrappingLabelWithString: title)
    titleField.font = .systemFont(ofSize: 14, weight: .bold)
    let messageField = NSTextField(wrappingLabelWithString: message)
    messageField.font = .systemFont(ofSize: 12)
    messageField.textColor = .secondaryLabelColor

    let textStack = NSStackView(views: [titleField, messageField])
    textStack.orientation = .vertical
    textStack.alignment = .leading
    textStack.spacing = 6

    let bodyRow = NSStackView(views: [icon, textStack])
    bodyRow.orientation = .horizontal
    bodyRow.alignment = .top
    bodyRow.spacing = 14

    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    var buttons: [NSView] = [spacer]
    if let secondaryTitle {
      let secondary = NSButton(title: secondaryTitle, target: self, action: #selector(secondaryTapped))
      secondary.keyEquivalent = "\u{1b}"
      buttons.append(secondary)
    }
    let primary = NSButton(title: primaryTitle, target: self, action: #selector(primaryTapped))
    primary.keyEquivalent = "\r"
    buttons.append(primary)

    let buttonRow = NSStackView(views: buttons)
    buttonRow.orientation = .horizontal
    buttonRow.spacing = 8

    let stack = NSStackView(views: [bodyRow, buttonRow])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 16
    stack.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
      stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
      stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
      stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
      root.widthAnchor.constraint(equalToConstant: 420),
      bodyRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
      buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
    ])

    window.contentView = root
    root.layoutSubtreeIfNeeded()
    let size = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 420, height: root.fittingSize.height)).size
    window.setFrame(NSRect(origin: .zero, size: size), display: false)
    window.center()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func windowWillClose(_ notification: Notification) {
    onClose()
  }

  @objc private func primaryTapped() {
    let action = onPrimary
    window?.close()
    action?()
  }

  @objc private func secondaryTapped() {
    window?.close()
  }
}

private enum UpdateError: LocalizedError {
  case unsafeURL
  case network(String)
  case invalidSignature(String)
  case malformedArchive(String)

  var errorDescription: String? {
    switch self {
    case .unsafeURL: "Update URL must use HTTPS."
    case .network(let msg): msg
    case .invalidSignature(let msg): msg
    case .malformedArchive(let msg): msg
    }
  }
}
