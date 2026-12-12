import CoreGraphics
import Darwin
import Foundation
import XCTest

@testable import WallpaperMachine

final class LockScreenWallpaperServiceTests: XCTestCase {
  private var root: URL!
  private var defaults: UserDefaults!
  private var defaultsSuite: String!
  private var timers: [Timer] = []
  private let preference = "WallpaperMachineAnimateLockScreen"
  private var store: URL { root.appendingPathComponent("Index.plist") }
  private var journal: URL { root.appendingPathComponent("journal.plist") }
  private var exchange: URL { root.appendingPathComponent("Exchange") }
  private var project: URL { root.appendingPathComponent("Project") }
  private var home: URL { root.appendingPathComponent("Home") }
  private var previousHome: String?

  override func setUpWithError() throws {
    (defaults, defaultsSuite) = try TemporaryDefaults.make(for: self)
    // Keep the system-temp alias in play so asset publication cannot regress
    // to subtracting differently resolved absolute path spellings.
    root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "lock-screen-service-tests-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: exchange, withIntermediateDirectories: true)
    // The managed user-asset store lives under the support root; every test that
    // publishes one has to land in a throwaway home, not the user's own.
    previousHome = ProcessInfo.processInfo.environment["WALLPAPER_MACHINE_HOME"]
    setenv("WALLPAPER_MACHINE_HOME", home.path, 1)
    try Data(#"{"type":"video","title":"t","file":"a.mp4"}"#.utf8).write(
      to: project.appendingPathComponent("project.json"))
    try Data([0x00]).write(to: project.appendingPathComponent("a.mp4"))
    try write(fixture())
  }
  override func tearDownWithError() throws {
    timers.forEach { $0.invalidate() }
    timers.removeAll()
    try FileManager.default.removeItem(at: root)
    if let previousHome {
      setenv("WALLPAPER_MACHINE_HOME", previousHome, 1)
    } else {
      unsetenv("WALLPAPER_MACHINE_HOME")
    }
  }

  @MainActor
  private func scheduleMonitor(_ callback: @escaping @MainActor () -> Void) -> Timer {
    // A real Timer, deliberately never registered with a run loop.
    let timer = Timer(timeInterval: 2, repeats: true) { _ in
      MainActor.assumeIsolated { callback() }
    }
    timers.append(timer)
    return timer
  }

  private func choice(_ name: String) -> [String: Any] {
    [
      "Content": [
        "Choices": [["Provider": name, "Configuration": Data(name.utf8), "Files": [String]()]],
        "Shuffle": "$null",
      ], "LastSet": Date(timeIntervalSince1970: 1),
    ]
  }
  private func node(_ name: String) -> [String: Any] {
    [
      "Desktop": choice(name + "-desktop"), "Idle": choice(name + "-idle"), "Type": "individual",
      "Unrelated": name,
    ]
  }
  private func fixture() -> [String: Any] {
    [
      "AllSpacesAndDisplays": node("global"), "SystemDefault": node("system"),
      "Displays": ["one": node("display-one"), "two": node("display-two")],
      "Spaces": [
        "space-a": [
          "Default": node("default-a"),
          "Displays": ["one": node("space-one"), "two": node("space-two")],
        ]
      ],
      "Unrelated": "keep",
    ]
  }
  private func write(_ value: [String: Any]) throws {
    try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0).write(
      to: store, options: .atomic)
  }

  private func scene(propertiesJSON: String? = nil) -> BridgeLockScreenScene {
    BridgeLockScreenScene(
      displayId: CGMainDisplayID(), wallpaperId: "2001", title: "t",
      projectPath: project.appendingPathComponent("project.json").path,
      assetsPath: project.path, fps: 30, scalingMode: .fill, scalingFactor: 1,
      framing: .centered, propertiesJson: propertiesJSON, paused: false,
      engineOptions: nil, sceneQuality: nil, borderColor: nil)
  }

  @MainActor
  func testOnlyFollowingScenesRequestLayerChoicesFromTheirOwnDesktop() async throws {
    try Data(#"{"type":"scene","file":"scene.json"}"#.utf8).write(to: project.appendingPathComponent("project.json"))
    var first = scene()
    first.displayId = 1
    var second = first
    second.displayId = 2
    let records = [first, second]
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { records }, wallpaperScenes: { _ in records },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { $0 == 1 ? "one" : "two" }, onlineDisplayIDs: { [1, 2] })
    service.setUsesPerDisplay(true, lockScreen: false)
    service.setSource(.wallpaper(first.wallpaperId), lockScreen: false, displayUUID: "two")
    let responder = readinessResponder()
    defer { responder.cancel() }
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("desktop-following and independent scenes") { !service.isBusy }

    let file = exchange.appendingPathComponent(LockScreenConfiguration.fileName)
    let configuration = try JSONDecoder().decode(LockScreenConfiguration.self, from: Data(contentsOf: file))
    func source(_ content: LockScreenContent, _ id: UInt32, revision: String? = nil) -> String? {
      service.desktopLayerStateWallpaperID(for: .init(
        token: UUID(), revision: revision ?? configuration.revision, displayID: id, content: content))
    }
    XCTAssertEqual(source(.lockScreen, 2), second.wallpaperId)
    XCTAssertEqual(source(.screenSaver, 1), first.wallpaperId)
    XCTAssertNil(source(.screenSaver, 2), "an independent choice of even the same wallpaper starts independently")
    XCTAssertNil(source(.screenSaver, 3))
    XCTAssertNil(source(.lockScreen, 1, revision: "superseded"))
    XCTAssertNil(source(.desktop, 1))
    try await service.shutdown()
  }

  @MainActor
  func testIndependentSaverWorksWithoutDesktopAssignmentAndPersistsItsChoice() async throws {
    let original = fixture()
    try write(original)
    var desktopRecords: [BridgeLockScreenScene] = []
    var saver = scene()
    saver.title = "Independent saver"
    saver.wallpaperId = "saver"
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { desktopRecords },
      wallpaperScenes: { _ in [saver] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor, displayUUID: { _ in "one" })
    service.setWallpaper("saver", lockScreen: false)
    service.setScreenSaverEnabled(true)
    await waitFor("independent saver selection") { !service.isBusy }
    XCTAssertTrue(service.screenSaverEnabled, service.screenSaverError ?? service.screenSaverStatus)
    let file = exchange.appendingPathComponent(LockScreenConfiguration.fileName)
    let configuration = try JSONDecoder().decode(LockScreenConfiguration.self, from: Data(contentsOf: file))
    XCTAssertTrue(configuration.scenes.isEmpty)
    XCTAssertEqual(configuration.scenes(for: .screenSaver).map(\.title), ["Independent saver"])
    let storeValue = try XCTUnwrap(
      PropertyListSerialization.propertyList(from: Data(contentsOf: store), format: nil) as? [String: Any])
    let display = try XCTUnwrap((storeValue["Displays"] as? [String: [String: Any]])?["one"])
    XCTAssertEqual(display["Desktop"] as? NSDictionary, node("display-one")["Desktop"] as? NSDictionary)
    XCTAssertFalse(service.ownsDesktopProvider)
    desktopRecords = [scene()]
    service.refresh()
    await waitFor("desktop change with independent saver") { !service.isBusy }
    XCTAssertEqual(
      try JSONDecoder().decode(LockScreenConfiguration.self, from: Data(contentsOf: file)).revision,
      configuration.revision)
    try await service.shutdown()
    let restarted = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { desktopRecords },
      wallpaperScenes: { _ in [saver] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor, displayUUID: { _ in "one" })
    try await restarted.start()
    restarted.refresh()
    await waitFor("persisted saver selection") { !restarted.isBusy }
    XCTAssertTrue(restarted.screenSaverEnabled)
    XCTAssertEqual(restarted.screenSaverWallpaperID, "saver")
    restarted.setWallpaper(nil, lockScreen: false)
    await waitFor("returning saver to desktop") { !restarted.isBusy }
    let following = try JSONDecoder().decode(LockScreenConfiguration.self, from: Data(contentsOf: file))
    XCTAssertNil(following.screenSaverScenes)
    XCTAssertEqual(following.scenes(for: .screenSaver).map(\.title), ["t"])
    try await restarted.shutdown()
  }

  @MainActor
  func testThreeSourcesPublishIndependentAssetsAndDisablingLockKeepsSaver() async throws {
    var desktop = scene()
    desktop.displayId = 1
    let lockProject = root.appendingPathComponent("LockProject")
    let saverProject = root.appendingPathComponent("SaverProject")
    try FileManager.default.copyItem(at: project, to: lockProject)
    try FileManager.default.copyItem(at: project, to: saverProject)
    var lock = desktop
    lock.wallpaperId = "lock"
    lock.title = "Lock"
    lock.projectPath = lockProject.appendingPathComponent("project.json").path
    var saver = desktop
    saver.wallpaperId = "saver"
    saver.title = "Saver"
    saver.projectPath = saverProject.appendingPathComponent("project.json").path
    var secondSaver = saver
    secondSaver.displayId = 2
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [desktop] },
      wallpaperScenes: { $0 == "lock" ? [lock] : [saver, secondSaver] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { $0 == 1 ? "one" : "two" })
    let responder = readinessResponder()
    defer { responder.cancel() }
    service.setWallpaper("lock", lockScreen: true)
    service.setWallpaper("saver", lockScreen: false)
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("three independently published sources") { !service.isBusy }
    XCTAssertTrue(service.isEnabled, service.errorMessage ?? service.status)
    XCTAssertTrue(service.screenSaverEnabled)
    let file = exchange.appendingPathComponent(LockScreenConfiguration.fileName)
    let configuration = try JSONDecoder().decode(LockScreenConfiguration.self, from: Data(contentsOf: file))
    XCTAssertEqual(configuration.scenes.map(\.title), ["t"])
    XCTAssertEqual(configuration.lockScreenScenes?.map(\.title), ["Lock"])
    XCTAssertEqual(configuration.screenSaverScenes?.map(\.displayID), [1, 2])
    let paths = configuration.scenes + (configuration.lockScreenScenes ?? []) + (configuration.screenSaverScenes ?? [])
    XCTAssertEqual(Set(paths.map(\.projectPath)).count, 3)
    for scene in paths {
      XCTAssertTrue(FileManager.default.fileExists(atPath: exchange.appendingPathComponent(scene.projectPath).path))
    }
    service.setEnabled(false)
    await waitFor("independent lock disable") { !service.isBusy }
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertTrue(service.screenSaverEnabled)
    let remaining = try JSONDecoder().decode(LockScreenConfiguration.self, from: Data(contentsOf: file))
    XCTAssertEqual(remaining.scenes(for: .screenSaver).map(\.title), ["Saver", "Saver"])
    XCTAssertEqual(service.lockScreenWallpaperID, "lock")
    try await service.shutdown()
  }

  @MainActor
  func testUnavailableIndependentSourceNeverSilentlyUsesDesktop() async throws {
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [self.scene()] },
      wallpaperScenes: { _ in throw LockScreenWallpaperFailure(message: "Wallpaper unavailable") },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor, displayUUID: { _ in "one" })
    service.setWallpaper("deleted", lockScreen: false)
    service.setScreenSaverEnabled(true)
    await waitFor("missing independent wallpaper error") { !service.isBusy }
    XCTAssertFalse(service.screenSaverEnabled)
    XCTAssertNotNil(service.screenSaverError)
    XCTAssertEqual(service.screenSaverWallpaperID, "deleted")
    service.setWallpaper(nil, lockScreen: false)
    await waitFor("recovering the saver source") { !service.isBusy }
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertNil(service.screenSaverError)
    try await service.shutdown()
  }

  @MainActor
  func testSaverReadinessCannotConfirmLockButLockedContentCan() async throws {
    var content = LockScreenContent.screenSaver
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {
        do {
          let configuration = try JSONDecoder().decode(
            LockScreenConfiguration.self,
            from: Data(contentsOf: self.exchange.appendingPathComponent(LockScreenConfiguration.fileName)))
          for scene in configuration.scenes(for: content) {
            try JSONEncoder().encode(LockScreenReadiness(
              revision: configuration.revision, displayID: scene.displayID, content: content))
              .write(to: self.exchange.appendingPathComponent(
                LockScreenReadiness.fileName(displayID: scene.displayID, content: content)), options: .atomic)
          }
        } catch { XCTFail(error.localizedDescription) }
      }, scenes: { [self.scene()] },
      wallpaperScenes: { _ in [self.scene()] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" }, runningExtensionBundles: { [] }, readinessTimeout: 0.2)
    service.setWallpaper("lock", lockScreen: true)
    service.setWallpaper("saver", lockScreen: false)
    service.setScreenSaverEnabled(true)
    service.setEnabled(true)
    await waitFor("lock readiness to reject the saver frame") { !service.isBusy }
    XCTAssertFalse(service.isEnabled)
    XCTAssertNotNil(service.errorMessage)
    XCTAssertTrue(service.screenSaverEnabled)
    content = .lockScreen
    service.retry(lockScreen: true)
    await waitFor("lock readiness from locked content") { !service.isBusy }
    XCTAssertTrue(service.isEnabled, service.errorMessage ?? service.status)
    XCTAssertNil(service.errorMessage)
    XCTAssertTrue(service.screenSaverEnabled)
    try await service.shutdown()
  }

  @MainActor
  func testRefreshWithoutDisplayUUIDRemembersSelectedSaverBeforeLockScreenReadiness() async throws {
    var record = scene()
    record.displayId = 1
    var uuid: String? = "one"
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in uuid }, runningExtensionBundles: { [] })
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("both selections before the first lock-screen frame") {
      service.isBusy && (try? self.selectedProvider("Desktop")) == LockScreenConfiguration.extensionIdentifier
        && (try? self.selectedProvider("Idle")) == LockScreenConfiguration.extensionIdentifier
    }

    uuid = nil
    service.refresh()
    await waitFor("refresh with the display unavailable") { !service.isBusy }
    XCTAssertEqual(try selectedProvider("Idle"), LockScreenConfiguration.extensionIdentifier)
    XCTAssertTrue(defaults.bool(forKey: "WallpaperMachineUseWallpaperAsScreenSaver"))
    XCTAssertFalse(defaults.bool(forKey: preference))
    XCTAssertFalse(service.isEnabled)
    try await service.shutdown()
  }

  @MainActor
  func testSaverDisableBeforeInitialReadinessDoesNotWaitForDisplayUUID() async throws {
    try await checkDisableBeforeReadiness(lockScreen: false)
  }

  @MainActor
  func testLockDisableBeforeInitialReadinessKeepsIndependentSaverWithoutDisplayUUID() async throws {
    try await checkDisableBeforeReadiness(lockScreen: true)
  }

  @MainActor
  private func checkDisableBeforeReadiness(lockScreen: Bool) async throws {
    var uuid: String? = "one"
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      wallpaperScenes: { id in
        var source = record
        source.wallpaperId = id
        source.title = id
        return [source]
      },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in uuid }, readinessTimeout: 5)
    service.setWallpaper("lock", lockScreen: true)
    service.setWallpaper("saver", lockScreen: false)
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("both native selections before their first frame") {
      service.isBusy && (try? self.selectedProvider("Desktop")) == LockScreenConfiguration.extensionIdentifier
        && (try? self.selectedProvider("Idle")) == LockScreenConfiguration.extensionIdentifier
    }
    XCTAssertFalse(service.isEnabled)
    uuid = nil
    if lockScreen { service.setEnabled(false) }
    else { service.setScreenSaverEnabled(false) }
    await waitFor("disable without a display UUID") { !service.isBusy }
    let configuration = try publishedConfiguration()
    XCTAssertEqual(configuration.lockScreenEnabled, !lockScreen)
    XCTAssertEqual(configuration.screenSaverEnabled, lockScreen)
    XCTAssertEqual(try selectedProvider("Desktop"), lockScreen ? "display-one-desktop" : LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(try selectedProvider("Idle"), lockScreen ? LockScreenConfiguration.extensionIdentifier : "display-one-idle")
    XCTAssertFalse(service.isEnabled, "a surviving Desktop selection is not confirmed before a frame")
    XCTAssertEqual(service.screenSaverEnabled, lockScreen)
    XCTAssertFalse(defaults.bool(forKey: preference))
    XCTAssertEqual(defaults.bool(forKey: "WallpaperMachineUseWallpaperAsScreenSaver"), lockScreen,
      "a selected saver must survive relaunch even before the display UUID returns")
    XCTAssertNil(service.errorMessage)
    XCTAssertNil(service.screenSaverError)
    uuid = "one"
    let responder = readinessResponder()
    defer { responder.cancel() }
    service.refresh()
    await waitFor("healthy mode after the display UUID returns") { !service.isBusy }
    XCTAssertEqual(service.isEnabled, !lockScreen)
    XCTAssertEqual(service.screenSaverEnabled, lockScreen)
    try await service.shutdown()
  }

  @MainActor
  func testDisablingCustomSaverKeepsTheOriginalDeadlineAfterUUIDRecovery() async throws {
    try await checkDisabledSourceRecovery(lockScreen: false)
  }

  @MainActor
  func testDisablingCustomLockDoesNotRepublishTheSurvivingSaverAfterUUIDRecovery() async throws {
    try await checkDisabledSourceRecovery(lockScreen: true)
  }

  @MainActor
  private func checkDisabledSourceRecovery(lockScreen: Bool) async throws {
    var uuid: String? = "one"
    var reloads = 0
    var lockPublications: [String] = []
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      wallpaperScenes: { id in
        var source = record
        source.wallpaperId = id
        source.title = id
        return [source]
      },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: { reloads += 1 }),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor, displayUUID: { _ in uuid },
      persistConfiguration: { file, data in
        try data.write(to: file, options: .atomic)
        let configuration = try JSONDecoder().decode(LockScreenConfiguration.self, from: data)
        if !configuration.scenes(for: .lockScreen).isEmpty { lockPublications.append(configuration.revision) }
      }, runningExtensionBundles: { [] }, readinessTimeout: 2)
    service.setWallpaper("lock", lockScreen: true)
    service.setWallpaper("saver", lockScreen: false)
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("both selections with their first frame withheld") {
      service.isBusy && (try? self.selectedProvider("Desktop")) == LockScreenConfiguration.extensionIdentifier
        && (try? self.selectedProvider("Idle")) == LockScreenConfiguration.extensionIdentifier
    }
    try await Task.sleep(for: .milliseconds(100))
    uuid = nil
    if lockScreen { service.setEnabled(false) }
    else { service.setScreenSaverEnabled(false) }
    await waitFor("partial disable before the first frame") { !service.isBusy }
    let revision = try publishedRevision()
    let reloadsAfterDisable = reloads
    let publicationsAfterDisable = lockPublications
    try XCTUnwrap(timers.last).fire()
    await waitFor("monitor with an unavailable UUID") { !service.isBusy }
    XCTAssertEqual(try publishedRevision(), revision)
    XCTAssertEqual(reloads, reloadsAfterDisable)
    if !lockScreen { try await Task.sleep(for: .milliseconds(2300)) }
    uuid = "one"
    service.refresh()
    await Task.yield()
    service.refresh()
    await waitFor("UUID recovery without restarting the surviving activation", timeout: 1) { !service.isBusy }
    XCTAssertEqual(lockPublications, publicationsAfterDisable)
    XCTAssertFalse(service.isEnabled)
    XCTAssertEqual(service.screenSaverEnabled, lockScreen)
    if lockScreen {
      XCTAssertEqual(try publishedRevision(), revision)
      XCTAssertEqual(reloads, reloadsAfterDisable)
      XCTAssertNil(service.errorMessage)
      service.retry(lockScreen: false)
      await waitFor("retry of an unchanged independent saver") { !service.isBusy }
      XCTAssertEqual(try publishedRevision(), revision)
      XCTAssertEqual(reloads, reloadsAfterDisable)
      XCTAssertEqual(try selectedProvider("Idle"), LockScreenConfiguration.extensionIdentifier)
    } else {
      XCTAssertNotNil(service.errorMessage, "the original readiness deadline has already expired")
      XCTAssertEqual(reloads, reloadsAfterDisable + 1, "only the timeout restoration reload is needed")
      XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
      XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")
      let responder = readinessResponder()
      defer { responder.cancel() }
      service.retry(lockScreen: true)
      await waitFor("an explicit retry starts a new activation") { !service.isBusy }
      XCTAssertTrue(service.isEnabled, service.errorMessage ?? service.status)
      XCTAssertNil(service.errorMessage)
      XCTAssertFalse(service.screenSaverEnabled)
    }
    try await service.shutdown()
  }

  @MainActor
  func testUnavailableLockSourceKeepsIndependentSaverRunning() async throws {
    try await checkIndependentSourceFailure(lockScreen: true)
  }

  @MainActor
  func testUnavailableSaverSourceKeepsIndependentLockRunning() async throws {
    try await checkIndependentSourceFailure(lockScreen: false)
  }

  @MainActor
  private func checkIndependentSourceFailure(lockScreen: Bool) async throws {
    let failedID = lockScreen ? "lock" : "saver"
    var unavailable: String? = failedID
    var fps: UInt32 = 30
    var online = true
    var away = false
    var desktop = scene()
    desktop.displayId = 1
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { online ? [desktop] : [] },
      wallpaperScenes: { id in
        if id == unavailable { throw LockScreenWallpaperFailure(message: "Wallpaper unavailable") }
        if !online { return [] }
        var record = desktop
        record.wallpaperId = id
        record.title = id
        record.fps = fps
        return [record]
      },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in online ? "one" : nil }, displaysAreAway: { away })
    let responder = readinessResponder()
    defer { responder.cancel() }
    service.setWallpaper("lock", lockScreen: true)
    service.setWallpaper("saver", lockScreen: false)
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("healthy mode starting despite an unavailable source") { !service.isBusy }
    XCTAssertEqual(service.isEnabled, !lockScreen)
    XCTAssertEqual(service.screenSaverEnabled, lockScreen)
    XCTAssertEqual(service.errorMessage != nil, lockScreen)
    XCTAssertEqual(service.screenSaverError != nil, !lockScreen)
    XCTAssertTrue(service.canRefreshAutomatically)
    unavailable = nil
    service.retry(lockScreen: lockScreen)
    await waitFor("both sources available") { !service.isBusy }
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(service.screenSaverEnabled)

    unavailable = failedID
    service.refresh()
    await waitFor("one source removed while both modes run") { !service.isBusy }
    XCTAssertEqual(service.isEnabled, !lockScreen)
    XCTAssertEqual(service.screenSaverEnabled, lockScreen)
    XCTAssertEqual(service.ownsDesktopProvider, !lockScreen)
    XCTAssertEqual(service.errorMessage != nil, lockScreen)
    XCTAssertEqual(service.screenSaverError != nil, !lockScreen)
    XCTAssertEqual(service.lockScreenWallpaperID, "lock")
    XCTAssertEqual(service.screenSaverWallpaperID, "saver")
    XCTAssertEqual(try selectedProvider("Desktop"), lockScreen ? "display-one-desktop" : LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(try selectedProvider("Idle"), lockScreen ? LockScreenConfiguration.extensionIdentifier : "display-one-idle")
    XCTAssertTrue(service.canRefreshAutomatically)
    fps = 24
    try XCTUnwrap(timers.last).fire()
    await waitFor("healthy source still refreshing") { !service.isBusy }
    let configuration = try publishedConfiguration()
    XCTAssertEqual(configuration.scenes(for: lockScreen ? .screenSaver : .lockScreen).map(\.fps), [24])
    XCTAssertTrue(configuration.scenes(for: lockScreen ? .lockScreen : .screenSaver).isEmpty)
    online = false
    away = true
    service.refresh()
    await waitFor("healthy source held while displays sleep") { !service.isBusy }
    XCTAssertEqual(service.isEnabled, !lockScreen)
    XCTAssertEqual(service.screenSaverEnabled, lockScreen)
    XCTAssertEqual(service.errorMessage != nil, lockScreen)
    XCTAssertEqual(service.screenSaverError != nil, !lockScreen)
    online = true
    away = false
    unavailable = nil
    service.retry(lockScreen: lockScreen)
    await waitFor("the missing source recovering on retry") { !service.isBusy }
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertNil(service.errorMessage)
    XCTAssertNil(service.screenSaverError)
    try await service.shutdown()
  }

  /// The managed store as the app writes it, isolated per test through
  /// `WALLPAPER_MACHINE_HOME`.
  @discardableResult
  private func writeManagedAsset(
    propertyId: String, fileName: String, bytes: String, kind: String = "file"
  ) throws -> URL {
    let store = ClientPaths.userAssetsURL.appendingPathComponent("2001", isDirectory: true)
    let digest = "d" + String(bytes.hashValue, radix: 16, uppercase: false)
    let directory = store.appendingPathComponent("\(propertyId)/\(digest)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent(fileName)
    try Data(bytes.utf8).write(to: file)
    let manifest = """
      {"version":1,"wallpaperId":"2001","properties":{"\(propertyId)":{"kind":"\(kind)",\
      "sourcePath":"/Users/someone/\(fileName)","truncated":false,"migratedLegacyPaths":[],\
      "assets":[{"assetId":"\(digest)","fileName":"\(fileName)",\
      "sourcePath":"/Users/someone/\(fileName)","size":\(bytes.utf8.count),\
      "modified":"2024-01-01T00:00:00Z","digest":"\(digest)"}]}}}
      """
    try Data(manifest.utf8).write(to: store.appendingPathComponent("manifest.json"))
    return file
  }

  @MainActor
  private func waitFor(
    _ description: String, timeout: TimeInterval = 10,
    condition: @MainActor () -> Bool
  ) async {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return }
      try? await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("Timed out waiting for \(description)")
  }

  /// Answers the extension's readiness files like the real lock-screen renderer, as process
  /// `processID` when given. A replacement started by a reload cannot acknowledge the revision
  /// from before that reload; `afterRevision` keeps the fake from doing so while the app stages.
  private func readinessResponder(
    held: String? = nil, processID: Int32? = nil, afterRevision: String? = nil
  ) -> Task<Void, Never> {
    let exchange = self.exchange
    return Task.detached {
      while !Task.isCancelled {
        let file = exchange.appendingPathComponent(LockScreenConfiguration.fileName)
        if let data = try? Data(contentsOf: file),
          let configuration = try? JSONDecoder().decode(LockScreenConfiguration.self, from: data),
          configuration.revision != afterRevision
        {
          for scene in configuration.scenes {
            let readiness = LockScreenReadiness(
              revision: configuration.revision, displayID: scene.displayID, error: nil, held: held,
              processID: processID)
            try? JSONEncoder().encode(readiness).write(
              to: exchange.appendingPathComponent("ready-\(scene.displayID).json"),
              options: .atomic)
          }
        }
        try? await Task.sleep(for: .milliseconds(50))
      }
    }
  }

  /// A scene the extension holds because Native Metal is the only renderer and could not draw it is not an
  /// activation failure: the surface exists and shows its picture, so the lock screen stays on it, and the
  /// extension's own words about why ride on the status instead of an error that would restore the original.
  @MainActor
  func testAHeldSceneKeepsTheLockScreenOnAndShowsTheExtensionsNote() async throws {
    try XCTSkipIf(CGDisplayIsOnline(CGMainDisplayID()) == 0, "No online main display")
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [self.scene()] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    let note = "Native Metal can't draw this wallpaper: it uses something Native Metal can't draw."
    let responder = readinessResponder(held: note)
    defer { responder.cancel() }
    service.setEnabled(true)
    await waitFor("the lock screen to enable on the held scene") { service.isEnabled }
    XCTAssertNil(service.errorMessage, "a held scene is not an activation failure")
    XCTAssertTrue(service.status.hasPrefix("Enabled for 1 display"), service.status)
    XCTAssertTrue(service.status.hasSuffix(note), service.status)
    XCTAssertTrue(service.ownsDesktopProvider, "the lock screen stays on the held surface")
  }

  @MainActor
  func testCancelledDesktopHandoffCannotPublishNativeSelection() async throws {
    let original = try Data(contentsOf: store)
    let sleeper = ManualSleeper()
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [self.scene()] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" })
    service.beforeActivation = { try await sleeper.sleep(.seconds(1)) }
    service.setEnabled(true)
    await sleeper.waitUntilPending()
    XCTAssertEqual(try Data(contentsOf: store), original)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    service.setEnabled(false)
    await waitFor("cancelled native handoff") { !service.isBusy }
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertEqual(try Data(contentsOf: store), original)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    try await service.shutdown()
  }

  @MainActor
  func testActivationFailureKeepsPostersSuspendedWhenRestorationFails() async throws {
    try XCTSkipIf(CGDisplayIsOnline(CGMainDisplayID()) == 0, "No online main display")
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [self.scene()] },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal,
      reload: { throw LockScreenWallpaperFailure(message: "agent missing") }),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    var before = 0
    var after = 0
    service.beforeActivation = { before += 1 }
    service.afterDeactivation = { after += 1 }
    service.setEnabled(true)
    await waitFor("the failed activation to settle") { !service.isBusy }
    XCTAssertEqual(before, 1)
    XCTAssertEqual(after, 0)
    XCTAssertTrue(service.ownsDesktopProvider)
    XCTAssertFalse(service.isEnabled)
    XCTAssertNotNil(service.errorMessage)
  }

  @MainActor
  func testDisableWithFailedRestorationHandsDesktopBackOnlyAfterRetry() async throws {
    try XCTSkipIf(CGDisplayIsOnline(CGMainDisplayID()) == 0, "No online main display")
    var failReload = false
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [self.scene()] },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal,
      reload: {
        if failReload { throw LockScreenWallpaperFailure(message: "agent missing") }
      }),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    var before = 0
    var after = 0
    service.beforeActivation = { before += 1 }
    service.afterDeactivation = { after += 1 }
    let responder = readinessResponder()
    defer { responder.cancel() }
    service.setEnabled(true)
    await waitFor("the lock screen provider to enable") { service.isEnabled }
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(service.ownsDesktopProvider)
    XCTAssertTrue(service.claimsDesktopPicture)
    XCTAssertTrue(service.locksDesktopPictureChoice)
    XCTAssertEqual(before, 1)
    failReload = true
    service.setEnabled(false)
    await waitFor("deactivation to finish") { !service.isBusy }
    XCTAssertEqual(after, 0)
    XCTAssertTrue(service.ownsDesktopProvider)
    XCTAssertNotNil(service.errorMessage)
    XCTAssertTrue(service.claimsDesktopPicture)
    XCTAssertTrue(service.locksDesktopPictureChoice)

    failReload = false
    service.setEnabled(false)
    await waitFor("restoration retry to finish") { !service.isBusy }
    XCTAssertEqual(after, 1)
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertFalse(service.claimsDesktopPicture)
    XCTAssertFalse(service.locksDesktopPictureChoice)
    XCTAssertNil(service.errorMessage)
  }

  @MainActor
  func testRacedRestorationKeepsNativeDesktopAndOriginalsUntilRetry() async throws {
    var record = scene()
    record.displayId = 1
    var raceRestoration = false
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {},
      persistJournal: { url, data in
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
        if raceRestoration {
          var root = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(contentsOf: self.store), format: nil)
              as? [String: Any])
          root["Unrelated"] = UUID().uuidString
          try self.write(root)
        }
      })
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: selection, exchange: exchange, defaults: defaults,
      scheduleMonitor: scheduleMonitor, displayUUID: { _ in "one" })
    var handedBack = false
    service.afterDeactivation = {
      XCTAssertEqual(try self.selectedProvider("Desktop"), "display-one-desktop")
      handedBack = true
    }
    let responder = readinessResponder()
    defer { responder.cancel() }
    service.setEnabled(true)
    await waitFor("native desktop activation") { service.isEnabled && !service.isBusy }
    // macOS copied the native choice into a new Space. Restoring it must extend
    // the recovery journal before the store write, where the competing writer runs.
    var active = try XCTUnwrap(
      PropertyListSerialization.propertyList(from: Data(contentsOf: store), format: nil)
        as? [String: Any])
    var spaces = try XCTUnwrap(active["Spaces"] as? [String: Any])
    spaces["created-after-activation"] = ["Displays": try XCTUnwrap(active["Displays"])]
    active["Spaces"] = spaces
    try write(active)
    raceRestoration = true
    service.setEnabled(false)
    await waitFor("raced native restoration") { !service.isBusy }
    XCTAssertEqual(try selectedProvider("Desktop"), LockScreenConfiguration.extensionIdentifier)
    XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
    XCTAssertTrue(service.claimsDesktopPicture)
    XCTAssertFalse(handedBack)
    XCTAssertNotNil(service.errorMessage)

    raceRestoration = false
    service.setEnabled(false)
    await waitFor("native restoration retry") { !service.isBusy }
    XCTAssertTrue(handedBack)
    XCTAssertFalse(service.claimsDesktopPicture)
    XCTAssertNil(service.errorMessage)
  }

  /// Any snapshot refreshes the service, so refreshes arrive while the first frame is awaited.
  /// They must not report the lock screen enabled before the extension renders, nor publish
  /// the activation again; once a frame arrives it is enabled and the choice is saved.
  @MainActor
  func testRefreshWhileAwaitingTheFirstFrameNeitherClaimsEnabledNorRepublishes() async throws {
    try XCTSkipIf(CGDisplayIsOnline(CGMainDisplayID()) == 0, "No online main display")
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [self.scene()] },
    selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    service.beforeActivation = {}
    service.afterDeactivation = {}
    let file = exchange.appendingPathComponent(LockScreenConfiguration.fileName)
    func publishedRevision() throws -> String {
      try JSONDecoder().decode(LockScreenConfiguration.self, from: Data(contentsOf: file)).revision
    }
    service.setEnabled(true)
    await waitFor("the activation to be published") { FileManager.default.fileExists(atPath: file.path) }
    let revision = try publishedRevision()
    service.refresh()
    try await Task.sleep(for: .milliseconds(200))
    service.refresh()
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertFalse(service.isEnabled, "nothing has rendered yet")
    XCTAssertTrue(service.isBusy)
    XCTAssertEqual(try publishedRevision(), revision, "the activation a refresh interrupted is not published again")
    XCTAssertFalse(defaults.bool(forKey: preference))
    let responder = readinessResponder()
    defer { responder.cancel() }
    await waitFor("the lock screen to enable") { service.isEnabled && !service.isBusy }
    XCTAssertTrue(defaults.bool(forKey: preference))
  }

  @MainActor
  func testNoAppliedWallpaperReleasesDesktopProvider() async throws {
    try XCTSkipIf(CGDisplayIsOnline(CGMainDisplayID()) == 0, "No online main display")
    var scenes = [scene()]
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { scenes },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    var after = 0
    service.beforeActivation = {}
    service.afterDeactivation = { after += 1 }
    let responder = readinessResponder()
    defer { responder.cancel() }
    service.setEnabled(true)
    await waitFor("the lock screen provider to enable") { service.isEnabled }
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(service.ownsDesktopProvider)
    scenes = []
    service.refresh()
    await waitFor("the provider release to settle") { !service.isBusy }
    XCTAssertEqual(after, 1)
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertNil(service.errorMessage)
  }

  @MainActor
  func testDisplayTopologyChangesDoNotClearSurvivingLockScreens() async throws {
    var builtIn = scene()
    builtIn.displayId = 1
    var external = builtIn
    external.displayId = 2
    // The external display is first (primary); display identity is not array order.
    var records = [external, builtIn]
    var publications: [LockScreenConfiguration] = []
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { records },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { [1: "one", 2: "two"][$0] },
    persistConfiguration: { url, bytes in
      try bytes.write(to: url, options: .atomic)
      publications.append(try JSONDecoder().decode(
        LockScreenConfiguration.self, from: Data(contentsOf: url)))
    })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("both lock screens ready") { service.isEnabled && !service.isBusy }

    for next in [[builtIn], [external, builtIn], [external]] {
      publications.removeAll()
      records = next
      service.refresh()
      await waitFor("display topology publication") { service.isEnabled && !service.isBusy }
      let expected = Set(next.map(\.displayId))
      XCTAssertEqual(Set(try XCTUnwrap(publications.last).scenes.map(\.displayID)), expected)
      for publication in publications {
        XCTAssertTrue(expected.isSubset(of: Set(publication.scenes.map(\.displayID))),
          "A surviving display must never receive an empty manifest while another display changes")
      }
    }

    publications.removeAll()
    records = [builtIn, external]
    service.refresh()
    await waitFor("both displays return") { service.isEnabled && !service.isBusy }
    let stable = try XCTUnwrap(publications.last)
    publications.removeAll()
    records = [external, builtIn]
    service.refresh()
    await waitFor("primary ordering change") { !service.isBusy }
    XCTAssertTrue(publications.isEmpty, "Reordering displays must not republish their wallpapers")
    let onDisk = try JSONDecoder().decode(LockScreenConfiguration.self,
      from: Data(contentsOf: exchange.appendingPathComponent(LockScreenConfiguration.fileName)))
    XCTAssertEqual(onDisk, stable)

    service.setEnabled(false)
    await waitFor("explicit disable clears every display") { !service.isBusy }
    XCTAssertEqual(try XCTUnwrap(publications.last).scenes, [])
    XCTAssertFalse(service.ownsDesktopProvider)
  }

  @MainActor
  func testWakeDisplayLookupGapPreservesCommittedWallpapersAndRecovers() async throws {
    var builtIn = scene()
    builtIn.displayId = 1
    var external = builtIn
    external.displayId = 2
    var records = [external, builtIn]
    var online: Set<UInt32> = [1, 2]
    var reloads = 0
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { records },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 }),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { online.contains($0) ? [1: "one", 2: "two"][$0] : nil })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("external-primary lock screens ready") { service.isEnabled && !service.isBusy }
    let manifest = exchange.appendingPathComponent(LockScreenConfiguration.fileName)
    let committed = try Data(contentsOf: manifest)
    let selected = try Data(contentsOf: store)
    let initialReloads = reloads

    // Core Graphics can temporarily report either or both screens offline
    // before the bridge publishes the settled topology.
    for visible: Set<UInt32> in [[2], [], [1, 2]] {
      online = visible
      service.refresh()
      await waitFor("wake lookup settles") { !service.isBusy }
      XCTAssertTrue(service.isEnabled)
      XCTAssertTrue(service.ownsDesktopProvider)
      XCTAssertNil(service.errorMessage)
      XCTAssertEqual(try Data(contentsOf: manifest), committed)
      XCTAssertEqual(try Data(contentsOf: store), selected)
      XCTAssertEqual(reloads, initialReloads, "A lookup gap must not restart WallpaperAgent")
      XCTAssertTrue(timers.last?.isValid == true, "The existing monitor must keep checking topology")
    }

    online = [2]
    records = [external]
    service.refresh()
    await waitFor("settled external-only topology") { service.isEnabled && !service.isBusy }
    let configuration = try JSONDecoder().decode(LockScreenConfiguration.self,
      from: Data(contentsOf: manifest))
    XCTAssertEqual(configuration.scenes.map(\.displayID), [2])

    // A real removal, unlike an offline lookup, must still release ownership.
    records = []
    service.refresh()
    await waitFor("last wallpaper removed") { !service.isBusy }
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertEqual(try JSONDecoder().decode(LockScreenConfiguration.self,
      from: Data(contentsOf: manifest)).scenes, [])
  }

  @MainActor
  func testMonitorTimerLetsTheSystemCoalesceItsWakeups() {
    let timer = LockScreenWallpaperService.scheduleMonitorTimer {}
    defer { timer.invalidate() }
    XCTAssertEqual(timer.timeInterval, 2, "the cadence stays two seconds")
    XCTAssertTrue(timer.isValid)
    XCTAssertGreaterThanOrEqual(timer.tolerance, timer.timeInterval / 2)
  }

  @MainActor
  func testMonitorExistsOnlyWhileRequestedAndDoesNotRescheduleWhileBusy() async throws {
    var calls = 0
    var pending: CheckedContinuation<[BridgeLockScreenScene], Never>?
    var suspend = false
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: {
      calls += 1
      if suspend { return await withCheckedContinuation { pending = $0 } }
      return []
    },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    try await service.start()
    XCTAssertTrue(timers.isEmpty)
    service.refresh()
    await waitFor("off refresh") { !service.isBusy }
    XCTAssertEqual(calls, 0)
    XCTAssertTrue(timers.isEmpty)
    service.setEnabled(true)
    await waitFor("requested empty scene refresh") { !service.isBusy }
    XCTAssertTrue(service.isRequested)
    XCTAssertFalse(service.isEnabled)
    XCTAssertEqual(timers.count, 1, "Empty scenes still need monitoring for a future wallpaper")
    let timer = try XCTUnwrap(timers.first)
    XCTAssertTrue(timer.isValid)
    suspend = true
    timer.fire()
    await waitFor("suspended scene request") { pending != nil }
    let busyCalls = calls
    timer.fire()
    XCTAssertEqual(calls, busyCalls)
    XCTAssertEqual(timers.count, 1)
    suspend = false
    pending?.resume(returning: [])
    pending = nil
    await waitFor("busy refresh") { !service.isBusy }
    service.refresh()
    await waitFor("explicit refresh") { !service.isBusy }
    XCTAssertEqual(timers.count, 1)
    service.setEnabled(false)
    XCTAssertFalse(timer.isValid, "Disable must stop monitoring before asynchronous restoration")
    await waitFor("disable") { !service.isBusy }
    XCTAssertFalse(defaults.bool(forKey: preference))
    service.setEnabled(true)
    await waitFor("reenable empty scenes") { !service.isBusy }
    XCTAssertEqual(timers.count, 2)
    try await service.shutdown()
    XCTAssertTrue(timers.allSatisfy { !$0.isValid })
    service.setEnabled(true)
    XCTAssertEqual(timers.count, 2)
  }

  @MainActor
  func testPersistedRequestStartsOneMonitorAndErrorsRequireExplicitRetry() async throws {
    defaults.set(true, forKey: preference)
    var fail = true
    var calls = 0
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: {
      calls += 1
      if fail { throw LockScreenWallpaperFailure(message: "scene lookup failed") }
      return []
    },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    try await service.start()
    XCTAssertTrue(service.isRequested)
    XCTAssertEqual(timers.count, 1)
    let first = try XCTUnwrap(timers.first)
    first.fire()
    await waitFor("failed polling refresh") { !service.isBusy }
    XCTAssertNotNil(service.errorMessage)
    XCTAssertFalse(first.isValid)
    XCTAssertEqual(calls, 1)
    fail = false
    service.refresh()
    await waitFor("explicit retry") { !service.isBusy }
    XCTAssertNil(service.errorMessage)
    XCTAssertEqual(timers.count, 2)
    XCTAssertTrue(try XCTUnwrap(timers.last).isValid)
    try await service.shutdown()
    XCTAssertTrue(timers.allSatisfy { !$0.isValid })
  }

  /// The poster sync stays away from the desktop picture exactly while the lock screen is asked
  /// for and able to take it; the Settings switch stays locked from the ask until the handback.
  @MainActor
  func testTheLockScreenClaimsTheDesktopPictureOnlyWhileItCanTakeIt() async throws {
    func makeService() -> LockScreenWallpaperService {
      LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [] },
        selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
        exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    }
    let off = makeService()
    XCTAssertFalse(off.claimsDesktopPicture, "Off, the posters keep the desktop")
    XCTAssertFalse(off.locksDesktopPictureChoice)
    try await off.start()
    XCTAssertFalse(off.claimsDesktopPicture)
    XCTAssertFalse(off.locksDesktopPictureChoice)

    defaults.set(true, forKey: preference)
    let requested = makeService()
    try await requested.start()
    XCTAssertTrue(requested.isRequested)
    XCTAssertTrue(requested.claimsDesktopPicture, "Asked for and able to start: posters wait for it")
    XCTAssertTrue(requested.locksDesktopPictureChoice)

    try Data("invalid journal".utf8).write(to: journal)
    let failed = makeService()
    await XCTAssertThrowsErrorAsync(try await failed.start())
    XCTAssertNotNil(failed.errorMessage)
    XCTAssertFalse(failed.claimsDesktopPicture, "A lock screen that could not start leaves the desktop to the posters")
    XCTAssertTrue(failed.locksDesktopPictureChoice, "but the choice stays locked until it is turned off")
  }

  @MainActor
  func testRecoveryFailureDoesNotStartMonitorAndRefreshCanRecover() async throws {
    defaults.set(true, forKey: preference)
    try Data("invalid journal".utf8).write(to: journal)
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [] },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    await XCTAssertThrowsErrorAsync(try await service.start())
    XCTAssertTrue(timers.isEmpty)
    XCTAssertNotNil(service.errorMessage)
    try FileManager.default.removeItem(at: journal)
    service.refresh()
    await waitFor("successful recovery retry") { !service.isBusy }
    XCTAssertNil(service.errorMessage)
    XCTAssertEqual(timers.count, 1)
    try await service.shutdown()
  }

  @MainActor
  func testDisableCancelsReadinessBeforeEnabledPreferenceCanCommit() async throws {
    try XCTSkipIf(CGDisplayIsOnline(CGMainDisplayID()) == 0, "No online main display")
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [self.scene()] },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    try await service.start()
    service.setEnabled(true)
    await waitFor("published scene awaiting readiness") {
      service.ownsDesktopProvider && FileManager.default.fileExists(atPath: self.journal.path)
    }
    XCTAssertTrue(service.isBusy)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(defaults.bool(forKey: preference))
    let timer = try XCTUnwrap(timers.last)
    service.setEnabled(false)
    XCTAssertFalse(timer.isValid)
    try answerPublishedReadiness()
    await waitFor("cancelled readiness and restoration") { !service.isBusy }
    XCTAssertFalse(service.isRequested)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertFalse(defaults.bool(forKey: preference))
    XCTAssertNil(service.errorMessage)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testNewGenerationCannotCommitPreviousReadiness() async throws {
    try XCTSkipIf(CGDisplayIsOnline(CGMainDisplayID()) == 0, "No online main display")
    var records = [scene()]
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { records },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    try await service.start()
    service.setEnabled(true)
    await waitFor("first generation awaiting readiness") {
      service.ownsDesktopProvider && FileManager.default.fileExists(atPath: self.journal.path)
    }
    records = []
    service.refresh()
    try answerPublishedReadiness()
    await waitFor("replacement generation") { !service.isBusy }
    XCTAssertTrue(service.isRequested)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertFalse(defaults.bool(forKey: preference))
    XCTAssertNil(service.errorMessage)
    XCTAssertEqual(timers.count, 1)
    try await service.shutdown()
  }

  @MainActor
  func testShutdownStopsMonitorBeforeWaitingAndKeepsItStoppedOnFailure() async throws {
    try XCTSkipIf(CGDisplayIsOnline(CGMainDisplayID()) == 0, "No online main display")
    var failReload = false
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [self.scene()] },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal,
      reload: {
        if failReload { throw LockScreenWallpaperFailure(message: "restoration failed") }
      }),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    try await service.start()
    service.setEnabled(true)
    await waitFor("activation waiting for readiness") {
      service.ownsDesktopProvider && FileManager.default.fileExists(atPath: self.journal.path)
    }
    let timer = try XCTUnwrap(timers.last)
    failReload = true
    let shutdown = Task { try await service.shutdown() }
    await waitFor("shutdown monitor cancellation") { !timer.isValid }
    do {
      try await shutdown.value
      XCTFail("Expected failed restoration")
    } catch {
      XCTAssertNotNil(service.errorMessage)
    }
    XCTAssertFalse(timer.isValid)
    XCTAssertFalse(service.isBusy)
    XCTAssertEqual(timers.count, 1)
    XCTAssertFalse(defaults.bool(forKey: preference))
    failReload = false
    service.setEnabled(false)
    await waitFor("explicit restoration retry") { !service.isBusy }
    XCTAssertNil(service.errorMessage)
    XCTAssertTrue(timers.allSatisfy { !$0.isValid })
  }

  @MainActor
  func testShutdownRestoresNativeChoicesBeforeWaitingForDesktopRestoration() async throws {
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("both native modes enabled") { service.isEnabled && service.screenSaverEnabled }
    var pending: CheckedContinuation<Void, Never>?
    var finished = false
    let shutdown = Task {
      try await service.shutdown {
        XCTAssertEqual(try self.selectedProvider("Desktop"), "display-one-desktop")
        XCTAssertEqual(try self.selectedProvider("Idle"), "display-one-idle")
        XCTAssertFalse(service.ownsDesktopProvider)
        await withCheckedContinuation { pending = $0 }
      }
      finished = true
    }
    await waitFor("desktop restoration pending") { pending != nil }
    XCTAssertFalse(finished, "Do not exit between native and PNG-original restoration")
    XCTAssertTrue(timers.allSatisfy { !$0.isValid })
    pending?.resume()
    try await shutdown.value
    XCTAssertTrue(finished)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.screenSaverEnabled)
  }

  @MainActor
  func testFailedDesktopRestorationLeavesQuitCancelledAndAllowsExplicitRetry() async throws {
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    try await service.start()
    do {
      try await service.shutdown {
        throw CocoaError(.fileWriteNoPermission)
      }
      XCTFail("A failed desktop restoration must cancel quit")
    } catch {
      XCTAssertNotNil(service.errorMessage)
    }
    // A cancelled quit must not leave the native service permanently stopping.
    service.setEnabled(true)
    await waitFor("retry after cancelled quit") { !service.isBusy }
    XCTAssertTrue(service.isRequested)
    XCTAssertNil(service.errorMessage)
    var restored = false
    try await service.shutdown { restored = true }
    XCTAssertTrue(restored)
  }

  /// An unchanged monitor tick must not disable or republish. After a lookup gap,
  /// that same timer — not another scene or preference change — retries the
  /// committed mapping once the display UUID resolves.
  private func publishedRevision() throws -> String {
    let data = try Data(contentsOf: exchange.appendingPathComponent(LockScreenConfiguration.fileName))
    return try JSONDecoder().decode(LockScreenConfiguration.self, from: data).revision
  }

  private func storeOwnsDisplayOne() throws -> Bool {
    let root = try XCTUnwrap(
      PropertyListSerialization.propertyList(from: Data(contentsOf: store), format: nil)
        as? [String: Any])
    let node = (root["Displays"] as? [String: Any])?["one"] as? [String: Any]
    let choices = ((node?["Desktop"] as? [String: Any])?["Content"] as? [String: Any])?["Choices"]
      as? [[String: Any]]
    return choices?.first?["Provider"] as? String == LockScreenConfiguration.extensionIdentifier
  }

  /// macOS keeps a lock-screen renderer whose process died as its wallpaper and never loads it
  /// again, so the lock screen stays black. The app publishes again, which makes it reload.
  @MainActor
  func testRendererExitRepublishesSoMacOSLoadsItAgain() async throws {
    var record = scene()
    record.displayId = 1
    var reloads = 0
    var watches: [Int32: @MainActor () -> Void] = [:]
    var cancelled: [Int32] = []
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: { reloads += 1 }),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { [1: "one"][$0] },
      watchProcessExit: { pid, exited in
        watches[pid] = exited
        return { cancelled.append(pid) }
      })
    var responder = readinessResponder(processID: 999_901)
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("lock screen ready") { service.isEnabled && !service.isBusy }
    let first = try publishedRevision()
    let firstReloads = reloads
    let exited = try XCTUnwrap(watches[999_901], "The process that drew the frame is watched")

    responder.cancel()
    responder = readinessResponder(processID: 999_902, afterRevision: first)
    exited()
    await waitFor("a new publication") {
      !service.isBusy && (try? self.publishedRevision()) != first && watches[999_902] != nil
    }
    XCTAssertTrue(service.isEnabled)
    XCTAssertNil(service.errorMessage)
    XCTAssertGreaterThan(reloads, firstReloads, "WallpaperAgent is made to load the renderer again")
    XCTAssertTrue(try storeOwnsDisplayOne())
    XCTAssertEqual(cancelled, [999_901])
    try await service.shutdown()
    XCTAssertEqual(cancelled, [999_901, 999_902])
  }

  @MainActor
  func testAnExitedRoleIsNotRearmedWhileAnotherRoleStillServesTheDisplay() async throws {
    try await checkIndependentRendererExit(replaced: false)
  }

  @MainActor
  func testALiveReplacementOfTheSameContentRoleAvoidsUnnecessaryRepublication() async throws {
    try await checkIndependentRendererExit(replaced: true)
  }

  @MainActor
  private func checkIndependentRendererExit(replaced: Bool) async throws {
    let ended: Int32 = 999_920
    let survivor = getpid()
    var watches: [Int32: @MainActor () -> Void] = [:]
    var armed: [Int32: Int] = [:]
    var cancelled: [Int32] = []
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {
        do {
          let configuration = try self.publishedConfiguration()
          let contents: [LockScreenContent] = [.desktop, .lockScreen]
          for content in contents {
            for scene in configuration.scenes(for: content) {
              let state = LockScreenReadiness(
                revision: configuration.revision, displayID: scene.displayID,
                processID: content == .desktop ? survivor : ended, content: content)
              try JSONEncoder().encode(state).write(to: self.exchange.appendingPathComponent(
                LockScreenReadiness.fileName(displayID: scene.displayID, content: content)), options: .atomic)
            }
          }
        } catch { XCTFail(error.localizedDescription) }
      }, scenes: { [record] }, wallpaperScenes: { _ in [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor, displayUUID: { _ in "one" },
      readinessTimeout: 1, watchProcessExit: { pid, callback in
        armed[pid, default: 0] += 1
        watches[pid] = callback
        return { cancelled.append(pid) }
      })
    service.setWallpaper("independent", lockScreen: true)
    service.setEnabled(true)
    await waitFor("initial desktop-backed readiness") { !service.isBusy }
    XCTAssertTrue(service.isEnabled, service.errorMessage ?? service.status)
    let revision = try publishedRevision()
    let lockedFile = exchange.appendingPathComponent(
      LockScreenReadiness.fileName(displayID: 1, content: .lockScreen))
    let exited = try XCTUnwrap(watches[ended])
    XCTAssertEqual(armed[ended], 1)
    if replaced {
      let locked = LockScreenReadiness(revision: revision, displayID: 1, processID: survivor, content: .lockScreen)
      try JSONEncoder().encode(locked).write(to: lockedFile, options: .atomic)
    }
    exited()
    await waitFor("renderer exit handled") { !service.isBusy }
    XCTAssertEqual(armed[ended], 1, "a retained acknowledgement must not re-arm an already handled exit")
    XCTAssertTrue(service.isEnabled, service.errorMessage ?? service.status)
    XCTAssertNil(service.errorMessage)
    XCTAssertEqual(try publishedRevision(), revision)
    XCTAssertEqual(cancelled, [ended])
    XCTAssertEqual(armed[survivor], 1)
    let settled = try publishedRevision()
    exited()
    XCTAssertFalse(service.isBusy)
    XCTAssertEqual(try publishedRevision(), settled)
    try await service.shutdown()
  }

  /// A renderer that keeps dying is not restarted for ever: past the limit the lock screen is
  /// handed back to macOS with an error and a Retry, as for any other failure.
  @MainActor
  func testRendererThatKeepsExitingRestoresTheSystemWallpaperWithAnError() async throws {
    var record = scene()
    record.displayId = 1
    var watches: [Int32: @MainActor () -> Void] = [:]
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { [1: "one"][$0] },
      watchProcessExit: { pid, exited in
        watches[pid] = exited
        return {}
      })
    var pid: Int32 = 999_910
    var responder = readinessResponder(processID: pid)
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("lock screen ready") { service.isEnabled && !service.isBusy }
    for recovery in 1...LockScreenWallpaperService.rendererRecoveryLimit {
      let exited = try XCTUnwrap(watches[pid])
      pid += 1
      responder.cancel()
      responder = readinessResponder(processID: pid, afterRevision: try publishedRevision())
      exited()
      await waitFor("recovery \(recovery)") { !service.isBusy && watches[pid] != nil }
      XCTAssertTrue(service.isEnabled)
      XCTAssertNil(service.errorMessage)
    }
    try XCTUnwrap(watches[pid])()
    await waitFor("the failure") { !service.isBusy && service.errorMessage != nil }
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(try storeOwnsDisplayOne())
  }

  /// Applying another wallpaper selects a new revision, which reloads WallpaperAgent, and that ends
  /// the renderer process that drew the previous one. However often the wallpaper changes, that is
  /// not a renderer failing and does not hand the lock screen back to macOS.
  @MainActor
  func testSwitchingWallpapersIsNotCountedAsTheRendererFailing() async throws {
    @MainActor final class Renderers {
      var watches: [Int32: @MainActor () -> Void] = [:]
      var serving: Int32 = 999_930
      var ended: [Int32] = []
    }
    let renderers = Renderers()
    var record = scene()
    record.displayId = 1
    var records = [record]
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { records },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {
        // The reload ends the process serving the old revision a moment later.
        let ending = renderers.serving
        Task { @MainActor in
          renderers.ended.append(ending)
          renderers.watches[ending]?()
        }
      }),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { [1: "one"][$0] },
      watchProcessExit: { pid, exited in
        renderers.watches[pid] = exited
        return {}
      })
    var responder = readinessResponder(processID: renderers.serving)
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("lock screen ready") { service.isEnabled && !service.isBusy }
    for change in 1...(LockScreenWallpaperService.rendererRecoveryLimit + 2) {
      let previous = renderers.serving
      let first = try publishedRevision()
      responder.cancel()
      responder = readinessResponder(processID: previous + 1, afterRevision: first)
      record.fps = 30 + UInt32(change)
      records = [record]
      service.refresh()
      await waitFor("wallpaper change \(change)") {
        !service.isBusy && (try? self.publishedRevision()) != first && renderers.ended.contains(previous)
          && renderers.watches[previous + 1] != nil
      }
      renderers.serving = previous + 1
      // Let a miscounted exit's republication run before checking.
      try await Task.sleep(for: .milliseconds(200))
      await waitFor("settled after change \(change)") { !service.isBusy }
      XCTAssertTrue(service.isEnabled, "change \(change)")
      XCTAssertNil(service.errorMessage, "change \(change)")
    }
    XCTAssertTrue(try storeOwnsDisplayOne())
  }

  /// The old process can draw the published revision before WallpaperAgent's asynchronous
  /// reload ends it. Its acknowledgement must not re-arm the watch we just cancelled.
  @MainActor
  func testAcknowledgementFromRetiringRendererDoesNotCompleteWallpaperSwitch() async throws {
    try await checkRetiringRendererAcknowledgement(interrupt: false)
  }

  @MainActor
  func testRefreshDuringSwitchStillRejectsRetiringRendererAcknowledgement() async throws {
    try await checkRetiringRendererAcknowledgement(interrupt: true)
  }

  @MainActor
  private func checkRetiringRendererAcknowledgement(interrupt: Bool) async throws {
    weak var updatingService: LockScreenWallpaperService?
    var publications = 0
    var record = scene()
    record.displayId = 1
    var pid: Int32 = 999_950
    var watches: [Int32: @MainActor () -> Void] = [:]
    var watched: [Int32] = []
    var switching = false
    var reloadFinished = false
    func acknowledge() throws {
      let data = try Data(contentsOf: exchange.appendingPathComponent(LockScreenConfiguration.fileName))
      let configuration = try JSONDecoder().decode(LockScreenConfiguration.self, from: data)
      let readiness = LockScreenReadiness(
        revision: configuration.revision, displayID: 1, error: nil, processID: pid)
      try JSONEncoder().encode(readiness).write(
        to: exchange.appendingPathComponent("ready-1.json"), options: .atomic)
    }
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {
        publications += 1
        try! acknowledge()
      }, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {
        guard switching else { return }
        switching = false
        Task { @MainActor in
          let ending = pid
          if interrupt { updatingService?.refresh() }
          pid += 1
          try acknowledge()
          watches[ending]?()
          reloadFinished = true
        }
      }),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { [1: "one"][$0] },
      watchProcessExit: { process, exited in
        watched.append(process)
        watches[process] = exited
        return { watches.removeValue(forKey: process) }
      })
    updatingService = service
    try await service.start()
    service.setScreenSaverEnabled(true)
    service.setEnabled(true)
    await waitFor("initial frame") { !service.isBusy && service.isEnabled }
    XCTAssertEqual(watched, [999_950])

    switching = true
    record.fps += 1
    service.refresh()
    await waitFor("replacement renderer") { reloadFinished && !service.isBusy && watches[pid] != nil }
    XCTAssertEqual(watched, [999_950, 999_951], "A retiring process must never acknowledge the replacement")
    XCTAssertEqual(publications, 2, "Our own reload must not trigger another recovery")
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertNil(service.errorMessage)
    XCTAssertNil(service.screenSaverError)
    try await service.shutdown()
  }

  /// While the Mac is unlocked macOS closes its connections to the renderer and then ends the
  /// process, minutes apart and with nothing wrong. Each is published again, and more of them
  /// than the limit for other exits do not restore the system wallpaper. A renderer that keeps
  /// dying after its connections closed still reaches a limit of its own.
  @MainActor
  func testRendererThatMacOSEndsAfterClosingItsConnectionsKeepsTheLockScreen() async throws {
    var record = scene()
    record.displayId = 1
    var watches: [Int32: @MainActor () -> Void] = [:]
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { [1: "one"][$0] },
      watchProcessExit: { pid, exited in
        watches[pid] = exited
        return {}
      })
    var pid: Int32 = 999_920
    var responder = readinessResponder(processID: pid)
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("lock screen ready") { service.isEnabled && !service.isBusy }
    let endings =
      LockScreenWallpaperService.rendererReleaseLimit + LockScreenWallpaperService.rendererRecoveryLimit
    for ending in 1...endings {
      let exited = try XCTUnwrap(watches[pid])
      let marker = exchange.appendingPathComponent(LockScreenHostRelease.fileName(processID: pid))
      XCTAssertTrue(FileManager.default.createFile(atPath: marker.path, contents: nil))
      let first = try publishedRevision()
      pid += 1
      responder.cancel()
      responder = readinessResponder(processID: pid, afterRevision: first)
      exited()
      await waitFor("ending \(ending)") {
        !service.isBusy && watches[pid] != nil && (try? self.publishedRevision()) != first
      }
      XCTAssertTrue(service.isEnabled)
      XCTAssertNil(service.errorMessage)
      XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
    XCTAssertTrue(try storeOwnsDisplayOne())
    let marker = exchange.appendingPathComponent(LockScreenHostRelease.fileName(processID: pid))
    XCTAssertTrue(FileManager.default.createFile(atPath: marker.path, contents: nil))
    try XCTUnwrap(watches[pid])()
    await waitFor("the failure") { !service.isBusy && service.errorMessage != nil }
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(try storeOwnsDisplayOne())
  }

  /// Core Graphics lists no sleeping display, and an external one can drop off while it sleeps.
  /// While the Mac is locked or dark that keeps the committed lock screen; awake, it applies.
  @MainActor
  func testDisplaysThatLeaveWhileAwayKeepTheirLockScreen() async throws {
    var record = scene()
    record.displayId = 1
    var records = [record]
    var away = true
    var sceneReads = 0
    var publications = 0
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: {
      sceneReads += 1
      return records
    },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { [1: "one"][$0] },
      persistConfiguration: { url, bytes in
        try bytes.write(to: url, options: .atomic)
        publications += 1
      },
      displaysAreAway: { away })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("lock screen ready") { service.isEnabled && !service.isBusy }
    let selected = try Data(contentsOf: store)
    let published = publications
    let timer = try XCTUnwrap(timers.last)

    records = []
    let reads = sceneReads
    timer.fire()
    await waitFor("a tick with no displays") { sceneReads > reads && !service.isBusy }
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(service.ownsDesktopProvider)
    XCTAssertNil(service.errorMessage)
    XCTAssertEqual(publications, published)
    XCTAssertEqual(try Data(contentsOf: store), selected)

    away = false
    timer.fire()
    await waitFor("the departure to apply") { !service.isBusy && !service.isEnabled }
    XCTAssertFalse(try storeOwnsDisplayOne())
    XCTAssertNil(service.errorMessage)
  }

  /// Asking whether the Mac is locked or dark is a window-server round trip. The monitor's
  /// ticks that find every committed display still named do not ask it; only a tick where a
  /// display left does.
  @MainActor
  func testSteadyMonitorTicksDoNotAskWhetherTheDisplaysAreAway() async throws {
    var record = scene()
    record.displayId = 1
    var records = [record]
    var sceneReads = 0
    var awayChecks = 0
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: {
      sceneReads += 1
      return records
    },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { [1: "one"][$0] },
      displaysAreAway: {
        awayChecks += 1
        return true
      })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("lock screen ready") { service.isEnabled && !service.isBusy }
    let timer = try XCTUnwrap(timers.last)

    for _ in 0..<5 {
      let reads = sceneReads
      timer.fire()
      await waitFor("a steady tick") { sceneReads > reads && !service.isBusy }
    }
    XCTAssertEqual(awayChecks, 0, "every display is still named, so nothing is asked")

    records = []
    let reads = sceneReads
    timer.fire()
    await waitFor("a tick with no displays") { sceneReads > reads && !service.isBusy }
    XCTAssertEqual(awayChecks, 1, "a display left: is the Mac locked or dark?")
    XCTAssertTrue(service.isEnabled, "it is, so the committed lock screen stays")
  }

  /// WallpaperAgent between its restart and relaunch fails one attempt; the committed selection
  /// stays on the lock screen and the next monitor tick publishes again.
  @MainActor
  func testTransientFailureKeepsTheCommittedSelectionAndRetries() async throws {
    var record = scene()
    record.displayId = 1
    var failReload = false
    var reloads = 0
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(
        storeURL: store, journalURL: journal,
        reload: {
          reloads += 1
          if failReload {
            throw LockScreenWallpaperFailure(message: "agent relaunching", reason: .transient)
          }
        }),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { [1: "one"][$0] })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("lock screen ready") { service.isEnabled && !service.isBusy }
    let timer = try XCTUnwrap(timers.last)

    failReload = true
    record.propertiesJson = #"{"speed":2}"#
    let failedReloads = reloads
    timer.fire()
    await waitFor("the failed publication") { !service.isBusy && reloads > failedReloads }
    XCTAssertNil(service.errorMessage)
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(service.ownsDesktopProvider)
    XCTAssertTrue(try storeOwnsDisplayOne(), "The lock screen is not handed back to macOS")
    XCTAssertTrue(timer.isValid)

    failReload = false
    let failed = try publishedRevision()
    timer.fire()
    await waitFor("the retry") { !service.isBusy && (try? self.publishedRevision()) != failed }
    XCTAssertNil(service.errorMessage)
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(try storeOwnsDisplayOne())
  }

  /// Retries back off and end: after the last one the failure is reported and the system
  /// wallpaper restored, as before.
  @MainActor
  func testTransientFailuresBackOffAndThenRestoreWithAnError() async throws {
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { [1: "one"][$0] }, runningExtensionBundles: { [] }, readinessTimeout: 1)
    let responder = readinessResponder()
    try await service.start()
    service.setEnabled(true)
    await waitFor("lock screen ready") { service.isEnabled && !service.isBusy }
    let timer = try XCTUnwrap(timers.last)

    // No renderer answers from here on, so every publication times out.
    responder.cancel()
    try await Task.sleep(for: .milliseconds(100))
    record.propertiesJson = #"{"speed":2}"#
    var attempts = 0
    var revision = try publishedRevision()
    func tick() async {
      timer.fire()
      await waitFor("a tick") { !service.isBusy }
      if let next = try? publishedRevision(), next != revision {
        attempts += 1
        revision = next
      }
    }
    // The first attempt and its retries after 1, 2, 4, 8 and 16 ticks.
    let retries = LockScreenWallpaperService.transientRetrySkips
    for _ in 0..<(1 + retries.dropLast().reduce(0) { $0 + $1 + 1 }) {
      await tick()
      XCTAssertNil(service.errorMessage)
      XCTAssertTrue(try storeOwnsDisplayOne())
    }
    XCTAssertEqual(attempts, retries.count)
    for _ in 0..<(retries.last ?? 0) { await tick() }
    XCTAssertNil(service.errorMessage, "The last retry waits out its back-off")
    await tick()
    XCTAssertNotNil(service.errorMessage)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(try storeOwnsDisplayOne())
  }

  /// Rapidly switching desktop wallpapers while previous updates hit transient store races must
  /// supersede the older retry instead of sharing its failure budget and disabling both modes.
  @MainActor
  func testSwitchingWallpapersResetsTransientRetryBudgetAndSupersedesPendingRetry() async throws {
    var record = scene()
    record.displayId = 1
    var failReload = false
    var reloads = 0
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(
        storeURL: store, journalURL: journal,
        reload: {
          reloads += 1
          if failReload {
            throw LockScreenWallpaperFailure(
              message: "The system wallpaper changed during native selection. Please retry; no concurrent changes were overwritten.",
              reason: .transient)
          }
        }),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { [1: "one"][$0] })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("both modes enabled") { service.isEnabled && service.screenSaverEnabled && !service.isBusy }

    failReload = true
    for step in 1...(LockScreenWallpaperService.transientRetrySkips.count + 2) {
      record.propertiesJson = #"{"step":\#(step)}"#
      let before = reloads
      service.refresh()
      await waitFor("switch \(step) transient failure") { !service.isBusy && reloads > before }
      XCTAssertNil(service.errorMessage, "switch \(step) must not disable lock screen")
      XCTAssertNil(service.screenSaverError, "switch \(step) must not disable screen saver")
      XCTAssertTrue(service.isEnabled)
      XCTAssertTrue(service.screenSaverEnabled)
    }

    failReload = false
    let failedRevision = try publishedRevision()
    try XCTUnwrap(timers.last).fire()
    await waitFor("final wallpaper settled") { !service.isBusy && (try? self.publishedRevision()) != failedRevision }
    XCTAssertNil(service.errorMessage)
    XCTAssertNil(service.screenSaverError)
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertTrue(try storeOwnsDisplayOne())
  }

  /// Unrelated snapshot refreshes with the same desired scenes must not bypass transient back-off
  /// and burn through the retry budget ahead of the monitor's schedule.
  @MainActor
  func testUnrelatedRefreshDuringTransientBackoffDoesNotBurnRetryBudget() async throws {
    var record = scene()
    record.displayId = 1
    var failReload = false
    var reloads = 0
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(
        storeURL: store, journalURL: journal,
        reload: {
          reloads += 1
          if failReload {
            throw LockScreenWallpaperFailure(message: "agent relaunching", reason: .transient)
          }
        }),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { [1: "one"][$0] })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("lock screen ready") { service.isEnabled && !service.isBusy }
    let timer = try XCTUnwrap(timers.last)

    failReload = true
    record.propertiesJson = #"{"speed":2}"#
    let initialReloads = reloads
    service.refresh()
    await waitFor("first transient failure") { !service.isBusy && reloads == initialReloads + 1 }

    // Unrelated snapshot refreshes while awaiting the monitor's retry must not burn attempts.
    for _ in 0..<(LockScreenWallpaperService.transientRetrySkips.count + 2) {
      service.refresh()
      await waitFor("unrelated refresh settled") { !service.isBusy }
    }
    XCTAssertEqual(reloads, initialReloads + 1, "unrelated refreshes must wait for the monitor's back-off")
    XCTAssertNil(service.errorMessage)
    XCTAssertTrue(service.isEnabled)

    // The monitor's scheduled retry still runs and recovers once the transient condition clears.
    failReload = false
    timer.fire()
    await waitFor("monitor retry succeeded") { !service.isBusy && reloads == initialReloads + 2 }
    XCTAssertNil(service.errorMessage)
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(try storeOwnsDisplayOne())
  }

  /// An activation that exhausts its immediate store-race attempts wrote nothing, so it is
  /// retried by the monitor like a committed one. Errors on both rows must not stop that monitor.
  @MainActor
  func testFirstActivationRetriesAStoreRaceInsteadOfFailing() async throws {
    var record = scene()
    record.displayId = 1
    var external = fixture()
    external["Unrelated"] = "WallpaperAgent wrote this"
    var failScenes = true
    var races = 0
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {},
      scenes: {
        if failScenes { throw LockScreenWallpaperFailure(message: "not ready") }
        return [record]
      },
      selection: LockScreenWallpaperSelection(
        storeURL: store, journalURL: journal, reload: {},
        persistJournal: { url, data in
          try LockScreenWallpaperSelection.persistJournalFile(url, data)
          if races < 3 {
            races += 1
            external["Unrelated"] = "WallpaperAgent write \(races)"
            try self.write(external)
          }
        }),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { [1: "one"][$0] })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("both rows failed") {
      service.errorMessage != nil && service.screenSaverError != nil && !service.isBusy
    }
    failScenes = false
    service.retry(lockScreen: true)
    await waitFor("the exhausted immediate attempts") { races == 3 && !service.isBusy }
    XCTAssertNil(service.errorMessage)
    XCTAssertNil(service.screenSaverError)
    XCTAssertFalse(service.isEnabled, "the raced attempt wrote nothing")
    XCTAssertFalse(try storeOwnsDisplayOne())
    try XCTUnwrap(timers.last).fire()
    await waitFor("lock screen ready") { service.isEnabled && !service.isBusy }
    XCTAssertNil(service.errorMessage)
    XCTAssertTrue(try storeOwnsDisplayOne())
  }

  /// Turning a committed mode off is not retried: a race there reports and restores at once, so
  /// the switched-off mode does not stay selected through the back-off.
  @MainActor
  func testTurningAModeOffDuringAStoreRaceStillRestoresAtOnce() async throws {
    var record = scene()
    record.displayId = 1
    var raceReload = false
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(
        storeURL: store, journalURL: journal,
        reload: {
          if raceReload {
            raceReload = false
            throw LockScreenWallpaperFailure(message: "agent relaunching", reason: .transient)
          }
        }),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { [1: "one"][$0] })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("both modes on") { service.isEnabled && service.screenSaverEnabled && !service.isBusy }
    raceReload = true
    service.setScreenSaverEnabled(false)
    await waitFor("the raced switch") { !raceReload && !service.isBusy }
    XCTAssertNotNil(service.errorMessage)
    XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")
  }

  @MainActor
  func testDisablingSaverBeforeFirstFrameDoesNotDeferExhaustedStoreRaces() async throws {
    var record = scene()
    record.displayId = 1
    var raceNextWrite = false
    var races = 0
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {},
      scenes: { [record] },
      selection: LockScreenWallpaperSelection(
        storeURL: store, journalURL: journal, reload: {},
        persistJournal: { url, data in
          try LockScreenWallpaperSelection.persistJournalFile(url, data)
          if raceNextWrite {
            races += 1
            if races == 3 { raceNextWrite = false }
            var current = try XCTUnwrap(PropertyListSerialization.propertyList(
              from: Data(contentsOf: self.store), format: nil) as? [String: Any])
            current["Unrelated"] = "WallpaperAgent write \(races)"
            try self.write(current)
          }
        }),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { [1: "one"][$0] })
    try await service.start()
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("selection awaiting its first frame") {
      service.isBusy && (try? self.selectedProvider("Idle")) == LockScreenConfiguration.extensionIdentifier
    }
    XCTAssertFalse(service.isEnabled)
    // New global metadata requires updating the recovery union before the disable writes.
    var current = try XCTUnwrap(PropertyListSerialization.propertyList(
      from: Data(contentsOf: store), format: nil) as? [String: Any])
    current["AllSpacesAndDisplays"] = ["Type": "individual", "Unrelated": "new-metadata"]
    try write(current)
    raceNextWrite = true
    service.setScreenSaverEnabled(false)
    await waitFor("the raced disable") { races == 3 && !service.isBusy }
    XCTAssertNotNil(service.errorMessage)
    XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")
    XCTAssertFalse(service.screenSaverEnabled)
    try await service.shutdown()
  }

  @MainActor
  func testUnchangedMonitorTickDoesNotRepublishAndResolvedUUIDRecovers() async throws {
    var builtIn = scene()
    builtIn.displayId = 1
    var online: Set<UInt32> = [1]
    var publications = 0
    var reloads = 0
    var sceneReads = 0
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: {
      sceneReads += 1
      return [builtIn]
    },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 }),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { online.contains($0) ? [1: "one"][$0] : nil },
    persistConfiguration: { url, bytes in
      try bytes.write(to: url, options: .atomic)
      publications += 1
    })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("lock screen ready") { service.isEnabled && !service.isBusy }
    let manifest = exchange.appendingPathComponent(LockScreenConfiguration.fileName)
    let committed = try Data(contentsOf: manifest)
    let publishedCount = publications
    let reloadCount = reloads
    let timer = try XCTUnwrap(timers.last)
    XCTAssertTrue(timer.isValid)

    let unchangedReads = sceneReads
    timer.fire()
    await waitFor("unchanged monitor tick") { sceneReads > unchangedReads && !service.isBusy }
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(service.ownsDesktopProvider)
    XCTAssertNil(service.errorMessage)
    XCTAssertEqual(publications, publishedCount)
    XCTAssertEqual(reloads, reloadCount)
    XCTAssertEqual(try Data(contentsOf: manifest), committed)
    let enabledStatus = service.status
    let selected = try Data(contentsOf: store)

    online = []
    timer.fire()
    await waitFor("pending topology") { !service.isBusy }
    XCTAssertTrue(service.isEnabled)
    XCTAssertNil(service.errorMessage)
    XCTAssertEqual(publications, publishedCount)
    XCTAssertEqual(try Data(contentsOf: manifest), committed)
    XCTAssertEqual(try Data(contentsOf: store), selected)
    XCTAssertTrue(timer.isValid)

    online = [1]
    timer.fire()
    await waitFor("monitor recovery") { !service.isBusy }
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(service.ownsDesktopProvider)
    XCTAssertNil(service.errorMessage)
    XCTAssertEqual(publications, publishedCount, "Resolving the same mapping must not republish")
    XCTAssertEqual(reloads, reloadCount, "Recovery must not restart WallpaperAgent")
    XCTAssertEqual(try Data(contentsOf: manifest), committed)
    XCTAssertEqual(try Data(contentsOf: store), selected)
    XCTAssertEqual(service.status, enabledStatus)
    XCTAssertEqual(timers.count, 1)
  }

  @MainActor
  func testContentRefreshAtTheSamePathRebuildsPublishedWebBytesOnlyWhenChanged() async throws {
    try Data(#"{"type":"web","title":"t","file":"index.html"}"#.utf8).write(
      to: project.appendingPathComponent("project.json"))
    try Data("<html>first</html>".utf8).write(to: project.appendingPathComponent("index.html"))
    var record = scene()
    record.displayId = 1
    var contentRevision: UInt64 = 0
    var publications = 0
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" }, persistConfiguration: { url, bytes in
        try bytes.write(to: url, options: .atomic)
        publications += 1
      }, contentRevision: { contentRevision })
    try await service.start()
    service.setScreenSaverEnabled(true)
    await waitFor("initial web publication") { !service.isBusy }
    let initial = try publishedConfiguration()
    let count = publications
    contentRevision += 1
    service.refresh()
    await waitFor("unchanged source check") { !service.isBusy }
    XCTAssertEqual(publications, count)
    XCTAssertEqual(try publishedConfiguration(), initial)
    try Data("<html>replacement content</html>".utf8).write(
      to: project.appendingPathComponent("index.html"), options: .atomic)
    contentRevision += 1
    service.refresh()
    await waitFor("changed source publication") { !service.isBusy }
    let changed = try publishedConfiguration()
    XCTAssertNotEqual(changed.scenes.first?.projectPath, initial.scenes.first?.projectPath)
    let published = exchange.appendingPathComponent(try XCTUnwrap(changed.scenes.first?.projectPath))
      .deletingLastPathComponent().appendingPathComponent("index.html")
    XCTAssertEqual(try String(contentsOf: published, encoding: .utf8), "<html>replacement content</html>")
    service.setScreenSaverEnabled(false)
    await waitFor("web publication stopped") { !service.isBusy }
  }

  /// A compatibility failure still rolls back to disabled. A later lookup gap must
  /// not erase that error or restart the monitor, and must not touch the selection.
  @MainActor
  func testPendingTopologyKeepsEarlierCompatibilityError() async throws {
    var builtIn = scene()
    builtIn.displayId = 1
    var online: Set<UInt32> = [1]
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [builtIn] },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { online.contains($0) ? [1: "one"][$0] : nil })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("lock screen ready") { service.isEnabled && !service.isBusy }
    try setGlobalWallpaperLinked()
    builtIn.fps = 24
    service.refresh()
    await waitFor("compatibility rollback") { !service.isBusy }
    let manifest = exchange.appendingPathComponent(LockScreenConfiguration.fileName)
    let error = try XCTUnwrap(service.errorMessage)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    let errorStatus = service.status
    XCTAssertEqual(
      try JSONDecoder().decode(LockScreenConfiguration.self, from: Data(contentsOf: manifest)).scenes,
      [])
    let timer = try XCTUnwrap(timers.last)
    XCTAssertFalse(timer.isValid)
    let failedStore = try Data(contentsOf: store)
    let failedManifest = try Data(contentsOf: manifest)
    let timerCount = timers.count

    online = []
    service.refresh()
    await waitFor("pending retry") { !service.isBusy }
    XCTAssertEqual(service.errorMessage, error)
    XCTAssertEqual(service.status, errorStatus)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertEqual(try Data(contentsOf: store), failedStore)
    XCTAssertEqual(try Data(contentsOf: manifest), failedManifest)
    XCTAssertEqual(timers.count, timerCount)
    XCTAssertFalse(timer.isValid, "A preserved error must not restart the monitor")
  }

  /// Replacing a committed mapping keeps isEnabled until the new frame is
  /// acknowledged. A readiness failure still rolls back to disabled.
  @MainActor
  func testReplacementStagingKeepsEnabledUntilReadinessFailureRollsBack() async throws {
    var builtIn = scene()
    builtIn.displayId = 1
    var external = builtIn
    external.displayId = 2
    var records = [builtIn]
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { records },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { [1: "one", 2: "two"][$0] })
    try await service.start()
    service.setEnabled(true)
    await waitFor("first publication") {
      service.ownsDesktopProvider && FileManager.default.fileExists(atPath: self.journal.path)
    }
    try answerPublishedReadiness()
    await waitFor("first mapping enabled") { service.isEnabled && !service.isBusy }
    let manifest = exchange.appendingPathComponent(LockScreenConfiguration.fileName)

    records = [builtIn, external]
    service.refresh()
    await waitFor("replacement published") {
      guard service.isBusy else { return false }
      guard let data = try? Data(contentsOf: manifest),
        let configuration = try? JSONDecoder().decode(LockScreenConfiguration.self, from: data)
      else { return false }
      return configuration.scenes.count == 2
    }
    XCTAssertTrue(service.isEnabled, "Staging must not clear the committed enabled state")
    XCTAssertTrue(service.ownsDesktopProvider)
    try failPublishedReadiness("renderer failed")
    await waitFor("readiness rollback") { !service.isBusy }
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertEqual(
      try JSONDecoder().decode(LockScreenConfiguration.self, from: Data(contentsOf: manifest)).scenes,
      [])
    XCTAssertTrue(service.errorMessage?.contains("renderer failed") == true)
  }

  // MARK: - Managed user assets

  /// The extension can only read the exchange directory, so a property pointing at the
  /// app's managed store has to be republished there and the value
  /// rewritten. Only the assets this wallpaper references may travel.
  @MainActor
  func testReferencedUserAssetsArePublishedIntoTheExchangeAndNothingElseIs() async throws {
    try XCTSkipIf(CGDisplayIsOnline(CGMainDisplayID()) == 0, "No online main display")
    try writeManagedAsset(propertyId: "cover", fileName: "a b+c.png", bytes: "cover-bytes")
    // A second wallpaper's import, which this one must not carry into the exchange.
    let other = ClientPaths.userAssetsURL.appendingPathComponent(
      "9999/cover/abc", isDirectory: true)
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    try Data("other-wallpaper".utf8).write(to: other.appendingPathComponent("other.png"))

    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [self.scene(propertiesJSON: #"{"cover":"/Users/someone/a b+c.png"}"#)] },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("enabled with published assets") { service.isEnabled }

    let configuration = try JSONDecoder().decode(
      LockScreenConfiguration.self,
      from: Data(contentsOf: exchange.appendingPathComponent(LockScreenConfiguration.fileName)))
    let json = try XCTUnwrap(XCTUnwrap(configuration.scenes.first).propertiesJSON)
    let root = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: XCTUnwrap(json.data(using: .utf8))) as? [String: Any])
    let value = try XCTUnwrap(root["cover"] as? String)

    XCTAssertTrue(
      value.hasPrefix(exchange.path + "/revisions/"),
      "the extension cannot read the app's own store, so the value must name the exchange copy")
    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: value)), Data("cover-bytes".utf8))
    let published = try FileManager.default.subpathsOfDirectory(atPath: exchange.path)
    XCTAssertFalse(
      published.contains { $0.hasSuffix("other.png") },
      "another wallpaper's imports are not this wallpaper's to publish")

    try await service.shutdown()
  }

  /// Republishing the same selection must not copy it again, and must not leave the
  /// revision it replaced behind for good — there was no collection at all before.
  @MainActor
  func testRepublishingReusesTheRevisionAndCollectsOnlyUnreferencedOnes() async throws {
    try XCTSkipIf(CGDisplayIsOnline(CGMainDisplayID()) == 0, "No online main display")
    try writeManagedAsset(propertyId: "cover", fileName: "first.png", bytes: "first-bytes")
    var properties = #"{"cover":"/Users/someone/first.png"}"#
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [self.scene(propertiesJSON: properties)] },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor)
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("first publication") { service.isEnabled }

    let revisions = exchange.appendingPathComponent("revisions", isDirectory: true)
    let firstNames = try Set(FileManager.default.contentsOfDirectory(atPath: revisions.path))
    let assetRevision = try XCTUnwrap(
      publishedAssetRevision(), "the first publication must name an asset revision")
    let inode = try XCTUnwrap(try? FileManager.default.attributesOfItem(
      atPath: assetRevision.path)[.systemFileNumber] as? NSNumber)

    // A stale revision of exactly the shape earlier activations left behind.
    let orphan = revisions.appendingPathComponent(String(repeating: "a", count: 64), isDirectory: true)
    try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
    try Data("stale".utf8).write(to: orphan.appendingPathComponent("stale.png"))

    // Off and on again republishes the same selection from scratch, which is the
    // path that would copy the assets a second time if the fingerprint were unstable.
    service.setEnabled(false)
    await waitFor("deactivated") { !service.isBusy && !service.isEnabled }
    service.setEnabled(true)
    await waitFor("second publication") { service.isEnabled && !service.isBusy }

    XCTAssertEqual(
      try XCTUnwrap(try? FileManager.default.attributesOfItem(
        atPath: assetRevision.path)[.systemFileNumber] as? NSNumber), inode,
      "an unchanged selection must reuse its revision rather than copy it again")
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: orphan.path),
      "an unreferenced revision is a leak; there was no collection before this")
    let afterNames = try Set(FileManager.default.contentsOfDirectory(atPath: revisions.path))
    XCTAssertTrue(
      firstNames.isSubset(of: afterNames),
      "a revision the published configuration still names must never be collected")

    // Now change the selection: the old asset revision becomes unreferenced.
    try writeManagedAsset(propertyId: "cover", fileName: "second.png", bytes: "second-bytes")
    properties = #"{"cover":"/Users/someone/second.png"}"#
    service.refresh()
    await waitFor("third publication") { service.isEnabled && !service.isBusy }

    XCTAssertFalse(
      FileManager.default.fileExists(atPath: assetRevision.path),
      "the replaced asset revision is unreferenced and must be collected")
    let replacement = try XCTUnwrap(publishedAssetRevision())
    XCTAssertEqual(
      try Data(contentsOf: replacement.appendingPathComponent("cover/second.png")),
      Data("second-bytes".utf8))

    try await service.shutdown()
  }


  @MainActor
  func testScreenSaverOnlySelectsIdleWithoutWaitingForAnActiveSurface() async throws {
    var record = scene()
    record.displayId = 1
    var native = fixture()
    native["AllSpacesAndDisplays"] = ["Type": "idle", "Idle": choice("default")]
    try write(native)
    let original = try PropertyListSerialization.propertyList(
      from: Data(contentsOf: store), format: nil) as! NSDictionary
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { _ in "one" })
    service.beforeActivation = { XCTFail("Saver-only selection must not take the desktop") }
    try await service.start()
    service.setScreenSaverEnabled(true)
    await waitFor("idle selection without a readiness responder") { !service.isBusy }
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    let configuration = try publishedConfiguration()
    XCTAssertFalse(configuration.lockScreenEnabled)
    XCTAssertTrue(configuration.screenSaverEnabled)
    XCTAssertEqual(configuration.scenes.map(\.displayID), [1])
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    XCTAssertEqual(try selectedProvider("Idle"), LockScreenConfiguration.extensionIdentifier)
    let selected = try PropertyListSerialization.propertyList(
      from: Data(contentsOf: store), format: nil) as! [String: Any]
    XCTAssertNil(selected["AllSpacesAndDisplays"],
      "Selected must mean the default global screen saver no longer overrides the display")

    service.setScreenSaverEnabled(false)
    await waitFor("idle restoration") { !service.isBusy }
    XCTAssertFalse(service.screenSaverEnabled)
    XCTAssertEqual(try PropertyListSerialization.propertyList(
      from: Data(contentsOf: store), format: nil) as? NSDictionary, original)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testUnrecoverableManualDesktopDoesNotDisableTheScreenSaver() async throws {
    var native = fixture()
    let manual = choice(LockScreenConfiguration.extensionIdentifier)
    native["AllSpacesAndDisplays"] = [String: Any]()
    native["SystemDefault"] = ["Type": "individual", "Desktop": manual, "Idle": choice("system-idle")]
    native["Spaces"] = [String: Any]()
    native["Displays"] = ["one": ["Type": "individual", "Desktop": manual, "Idle": choice("display-idle")]]
    try write(native)
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" })
    try await service.start()
    service.setScreenSaverEnabled(true)
    await waitFor("screen saver selected") { !service.isBusy }
    service.setEnabled(true)
    await waitFor("lock-screen failure with retained screen saver") { !service.isBusy }

    XCTAssertFalse(service.isEnabled)
    XCTAssertNotNil(service.errorMessage)
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertNil(service.screenSaverError)
    XCTAssertFalse(try publishedConfiguration().lockScreenEnabled)
    XCTAssertTrue(try publishedConfiguration().screenSaverEnabled)
    XCTAssertEqual(try selectedProvider("Desktop"), LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(try selectedProvider("Idle"), LockScreenConfiguration.extensionIdentifier)

    let monitor = try XCTUnwrap(timers.last)
    monitor.fire()
    await waitFor("screen saver refresh after desktop failure") { !service.isBusy }
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertNotNil(service.errorMessage)
    service.retry(lockScreen: true)
    await waitFor("explicit retry keeps screen saver") { !service.isBusy }
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertNotNil(service.errorMessage)

    service.setScreenSaverEnabled(false)
    await waitFor("screen saver restored") { !service.isBusy }
    XCTAssertEqual(try selectedProvider("Idle"), "display-idle")
    XCTAssertEqual(try selectedProvider("Desktop"), LockScreenConfiguration.extensionIdentifier)
  }

  @MainActor
  func testSavedNativeModesActivateAfterRecoveringAnOrphanedDesktop() async throws {
    let picture = root.appendingPathComponent("system.heic")
    try Data("system picture".utf8).write(to: picture)
    let orphan: [String: Any] = ["Content": ["Choices": [[
      "Provider": LockScreenConfiguration.extensionIdentifier,
      "Configuration": Data("current:old-process".utf8),
    ]]]]
    let original: [String: Any] = ["SystemDefault": ["Type": "individual",
      "Desktop": orphan, "Idle": choice("system-idle")], "Spaces": [String: Any](),
      "Displays": ["one": ["Type": "individual", "Desktop": orphan, "Idle": choice("display-idle")]]]
    try write(original)
    defaults.set(true, forKey: preference)
    defaults.set(true, forKey: "WallpaperMachineUseWallpaperAsScreenSaver")
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(
        storeURL: store, journalURL: journal, reload: {}, systemDefaultPicture: picture),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    XCTAssertEqual(try selectedProvider("Desktop"), "com.apple.wallpaper.choice.image")
    let recovered = try PropertyListSerialization.propertyList(from: Data(contentsOf: store), format: nil) as? NSDictionary

    service.refresh()
    await waitFor("saved modes activate after orphan recovery") { !service.isBusy }
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertNil(service.errorMessage)
    XCTAssertNil(service.screenSaverError)
    XCTAssertTrue(service.ownsDesktopProvider)

    try await service.shutdown()
    XCTAssertEqual(try PropertyListSerialization.propertyList(from: Data(contentsOf: store), format: nil) as? NSDictionary,
      recovered)
  }

  @MainActor
  func testSystemDefaultLinkedWallpaperActivatesBothModesAndRestoresOnShutdown() async throws {
    for saverOnly in [false, true] {
      var record = scene()
      record.displayId = 1
      let linked: [String: Any] = ["Type": "linked", "Linked": choice("default")]
      let original: [String: Any] = [
        "AllSpacesAndDisplays": linked, "SystemDefault": linked,
        "Displays": [String: Any](), "Spaces": [String: Any](),
      ]
      try write(original)
      defaults.removePersistentDomain(forName: defaultsSuite)
      let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
        selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
        exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
        displayUUID: { _ in "one" })
      let responder = readinessResponder()
      try await service.start()
      service.setScreenSaverEnabled(true)
      if !saverOnly { service.setEnabled(true) }
      await waitFor("native default wallpaper activation") { !service.isBusy }
      XCTAssertNil(service.errorMessage)
      XCTAssertNil(service.screenSaverError)
      XCTAssertEqual(service.isEnabled, !saverOnly)
      XCTAssertTrue(service.screenSaverEnabled)
      XCTAssertEqual(try selectedProvider("Idle"), LockScreenConfiguration.extensionIdentifier)
      XCTAssertEqual(try selectedProvider("Desktop"),
        saverOnly ? "default" : LockScreenConfiguration.extensionIdentifier)
      try await service.shutdown()
      responder.cancel()
      await responder.value
      XCTAssertEqual(try PropertyListSerialization.propertyList(
        from: Data(contentsOf: store), format: nil) as? NSDictionary, original as NSDictionary)
      XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    }
  }

  @MainActor
  func testDisablingEitherPresentationPreservesTheOtherInBothOrders() async throws {
    for (disableLockFirst, displayOnline) in [(true, true), (false, true), (true, false), (false, false)] {
      var online = true
      var record = scene()
      record.displayId = 1
      let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(
        storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in online ? "one" : nil })
      let responder = readinessResponder()
      try await service.start()
      service.setScreenSaverEnabled(true)
      await waitFor("saver selected") { !service.isBusy }
      service.setEnabled(true)
      await waitFor("both presentations selected") { !service.isBusy }
      XCTAssertTrue(service.isEnabled)
      XCTAssertTrue(service.screenSaverEnabled)
      online = displayOnline
      if disableLockFirst { service.setEnabled(false) }
      else { service.setScreenSaverEnabled(false) }
      await waitFor("one presentation restored") { !service.isBusy }
      let configuration = try publishedConfiguration()
      XCTAssertEqual(configuration.lockScreenEnabled, !disableLockFirst)
      XCTAssertEqual(configuration.screenSaverEnabled, disableLockFirst)
      XCTAssertEqual(service.isEnabled, !disableLockFirst)
      XCTAssertEqual(service.screenSaverEnabled, disableLockFirst)
      XCTAssertEqual(service.ownsDesktopProvider, !disableLockFirst)
      XCTAssertEqual(try selectedProvider(disableLockFirst ? "Idle" : "Desktop"),
        LockScreenConfiguration.extensionIdentifier)
      XCTAssertEqual(try selectedProvider(disableLockFirst ? "Desktop" : "Idle"),
        disableLockFirst ? "display-one-desktop" : "display-one-idle")
      if !displayOnline {
        if disableLockFirst { service.setEnabled(true) }
        else { service.setScreenSaverEnabled(true) }
        await waitFor("re-enable deferred by topology") { !service.isBusy }
      }
      if disableLockFirst { service.setScreenSaverEnabled(false) }
      else { service.setEnabled(false) }
      await waitFor("both restored") { !service.isBusy }
      responder.cancel()
      try await service.shutdown()
      XCTAssertTrue(try publishedConfiguration().scenes.isEmpty)
      XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
      XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")
    }
  }

  @MainActor
  func testWebSaverPublishesEntryAndManagedPropertiesWithoutTakingLockScreen() async throws {
    try Data(#"{"type":"web","title":"still","file":"pages/index.html"}"#.utf8).write(
      to: project.appendingPathComponent("project.json"))
    try FileManager.default.createDirectory(at: project.appendingPathComponent("pages"),
      withIntermediateDirectories: true)
    try Data("<html><body>local</body></html>".utf8).write(
      to: project.appendingPathComponent("pages/index.html"))
    try writeManagedAsset(propertyId: "cover", fileName: "a b.png", bytes: "cover-content")
    let manifestURL = ClientPaths.userAssetsURL.appendingPathComponent("2001/manifest.json")
    var manifest = try XCTUnwrap(try JSONSerialization.jsonObject(
      with: Data(contentsOf: manifestURL)) as? [String: Any])
    var entries = try XCTUnwrap(manifest["properties"] as? [String: Any])
    entries["empty"] = ["kind": "directory", "sourcePath": "/old/empty",
      "truncated": false, "migratedLegacyPaths": [], "assets": []] as [String: Any]
    manifest["properties"] = entries
    try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
    var record = scene(propertiesJSON:
      #"{"cover":{"type":"file","value":"/old/a b.png"},"empty":{"type":"directory","value":"/old/empty"},"color":{"type":"color","value":"1 0 0"}}"#)
    record.displayId = 1
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { _ in "one" })
    try await service.start()
    service.setScreenSaverEnabled(true)
    await waitFor("web saver selected") { !service.isBusy }
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    let configuration = try publishedConfiguration()
    let published = try XCTUnwrap(configuration.scenes.first)
    XCTAssertEqual(published.webEntryFile, "pages/index.html")
    let rootURL = exchange.appendingPathComponent(published.projectPath).deletingLastPathComponent()
    XCTAssertEqual(try String(contentsOf: rootURL.appendingPathComponent("pages/index.html"),
      encoding: .utf8), "<html><body>local</body></html>")
    let properties = try XCTUnwrap(try JSONSerialization.jsonObject(
      with: Data(try XCTUnwrap(published.propertiesJSON).utf8)) as? [String: [String: Any]])
    let value = try XCTUnwrap(properties["cover"]?["value"] as? String)
    let url = try XCTUnwrap(URL(string: value))
    XCTAssertTrue(url.isFileURL)
    XCTAssertTrue(url.path.hasPrefix(rootURL.path + "/"),
      "The web read grant must not expose other projects or their imports")
    XCTAssertEqual(try Data(contentsOf: url), Data("cover-content".utf8))
    XCTAssertEqual(properties["cover"]?["type"] as? String, "file")
    XCTAssertEqual(properties["color"]?["value"] as? String, "1 0 0")
    let emptyURL = try XCTUnwrap(URL(string: try XCTUnwrap(properties["empty"]?["value"] as? String)))
    XCTAssertTrue(emptyURL.path.hasPrefix(rootURL.path + "/"))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: emptyURL.path), [])
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    try await service.shutdown()
  }

  /// A web wallpaper animates the lock screen like a scene or a video (issue 155): it takes the
  /// Desktop selection, and turning the screen saver off leaves it there.
  @MainActor
  func testAWebWallpaperTakesTheLockScreenAndKeepsItWhenTheScreenSaverTurnsOff() async throws {
    try Data(#"{"type":"web","title":"t","file":"index.html"}"#.utf8).write(
      to: project.appendingPathComponent("project.json"))
    try Data("<html></html>".utf8).write(to: project.appendingPathComponent("index.html"))
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("web lock screen and saver") {
      service.isEnabled && service.screenSaverEnabled && !service.isBusy
    }
    XCTAssertNil(service.errorMessage)
    XCTAssertTrue(service.ownsDesktopProvider)
    XCTAssertEqual(try selectedProvider("Desktop"), LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(try selectedProvider("Idle"), LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(try publishedConfiguration().scenes.first?.webEntryFile, "index.html")

    service.setScreenSaverEnabled(false)
    await waitFor("saver off") { !service.screenSaverEnabled && !service.isBusy }
    let published = try publishedConfiguration()
    XCTAssertTrue(published.lockScreenEnabled)
    XCTAssertFalse(published.screenSaverEnabled)
    XCTAssertEqual(published.scenes.first?.webEntryFile, "index.html")
    XCTAssertTrue(service.isEnabled)
    XCTAssertEqual(try selectedProvider("Desktop"), LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")
    try await service.shutdown()
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
  }

  @MainActor
  func testEscapingWebEntryLeavesNativeSelectionsUntouched() async throws {
    try Data(#"{"type":"web","file":"../outside.html"}"#.utf8).write(
      to: project.appendingPathComponent("project.json"))
    try Data("outside".utf8).write(to: root.appendingPathComponent("outside.html"))
    let original = try Data(contentsOf: store)
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { _ in "one" })
    try await service.start()
    service.setScreenSaverEnabled(true)
    await waitFor("rejected web entry") { !service.isBusy }
    XCTAssertFalse(service.screenSaverEnabled)
    XCTAssertNotNil(service.screenSaverError)
    XCTAssertEqual(try Data(contentsOf: store), original)
  }

  @MainActor
  func testIdleRendererFailureRestoresSelectionAndStopsAutomaticRetries() async throws {
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { _ in "one" })
    try await service.start()
    service.setScreenSaverEnabled(true)
    await waitFor("saver selected") { !service.isBusy }
    XCTAssertTrue(service.screenSaverEnabled)
    let timer = try XCTUnwrap(timers.last)
    try failPublishedReadiness("native renderer could not load")
    timer.fire()
    await waitFor("failed idle renderer restored") { !service.isBusy }
    XCTAssertFalse(service.screenSaverEnabled)
    XCTAssertNotNil(service.screenSaverError)
    XCTAssertFalse(timer.isValid)
    XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    XCTAssertTrue(try publishedConfiguration().scenes.isEmpty)
  }

  @MainActor
  func testCancellingLockActivationDoesNotCancelAnAlreadySelectedSaver() async throws {
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
    selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { _ in "one" })
    try await service.start()
    service.setScreenSaverEnabled(true)
    await waitFor("saver selected") { !service.isBusy }
    service.setEnabled(true)
    await waitFor("lock waiting for its first frame") {
      service.ownsDesktopProvider && (try? self.selectedProvider("Desktop"))
        == LockScreenConfiguration.extensionIdentifier
    }
    service.setEnabled(false)
    await waitFor("lock cancelled while saver remains selected") { !service.isBusy }
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertNil(service.screenSaverError)
    let configuration = try publishedConfiguration()
    XCTAssertTrue(configuration.screenSaverEnabled)
    XCTAssertFalse(configuration.lockScreenEnabled)
    XCTAssertEqual(try selectedProvider("Idle"), LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    try await service.shutdown()
  }

  @MainActor
  func testRestoredLockTimeoutKeepsSaverSelectedUntilExplicitLockRetry() async throws {
    defaults.set(true, forKey: preference)
    defaults.set(true, forKey: "WallpaperMachineUseWallpaperAsScreenSaver")
    var record = scene()
    record.displayId = 1
    var answerLock = false
    var desktopReturned = false
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {
      if answerLock { try? self.answerPublishedReadiness() }
    }, scenes: { [record] }, selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { _ in "one" }, runningExtensionBundles: { [] }, readinessTimeout: 0.2)
    service.afterDeactivation = { desktopReturned = true }
    try await service.start()
    service.refresh()
    await waitFor("restored lock activation timeout") { !service.isBusy }
    XCTAssertTrue(service.isRequested)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertTrue(desktopReturned)
    let lockError = try XCTUnwrap(service.errorMessage)
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertNil(service.screenSaverError)
    XCTAssertTrue(defaults.bool(forKey: preference))
    XCTAssertTrue(defaults.bool(forKey: "WallpaperMachineUseWallpaperAsScreenSaver"))
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    XCTAssertEqual(try selectedProvider("Idle"), LockScreenConfiguration.extensionIdentifier)
    let fallback = try publishedConfiguration()
    XCTAssertFalse(fallback.lockScreenEnabled)
    XCTAssertTrue(fallback.screenSaverEnabled)
    XCTAssertEqual(fallback.scenes.map(\.displayID), [1])

    let monitor = try XCTUnwrap(timers.last)
    XCTAssertTrue(monitor.isValid)
    monitor.fire()
    await waitFor("saver monitoring after lock timeout") { !service.isBusy }
    XCTAssertEqual(try publishedConfiguration(), fallback)
    XCTAssertEqual(service.errorMessage, lockError)
    XCTAssertTrue(service.screenSaverEnabled)

    record.paused = true
    service.refresh()
    await waitFor("saver pause update without retrying lock") { !service.isBusy }
    let paused = try publishedConfiguration()
    XCTAssertFalse(paused.lockScreenEnabled)
    XCTAssertTrue(paused.screenSaverEnabled)
    XCTAssertEqual(paused.scenes.first?.paused, true)
    XCTAssertEqual(service.errorMessage, lockError)
    XCTAssertNil(service.screenSaverError)

    answerLock = true
    service.retry(lockScreen: true)
    await waitFor("explicit lock retry") { !service.isBusy }
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertNil(service.errorMessage)
    XCTAssertNil(service.screenSaverError)
    XCTAssertEqual(try selectedProvider("Desktop"), LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(try selectedProvider("Idle"), LockScreenConfiguration.extensionIdentifier)
    try await service.shutdown()
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testSaverDisableDuringLockRetryWithMissingDisplayUUIDRestoresIdleImmediately() async throws {
    var record = scene()
    record.displayId = 1
    var online = true
    var answerLock = false
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {
      if answerLock { try? self.answerPublishedReadiness() }
    }, scenes: { [record] }, selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { _ in online ? "one" : nil }, runningExtensionBundles: { [] },
    readinessTimeout: 0.2)
    try await service.start()
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("lock timeout retaining saver") { !service.isBusy }
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertNotNil(service.errorMessage)
    let retained = try publishedConfiguration()

    online = false
    service.retry(lockScreen: true)
    await waitFor("lock retry waiting for display identity") { !service.isBusy }
    XCTAssertEqual(try publishedConfiguration(), retained)
    XCTAssertFalse(service.isEnabled)
    XCTAssertTrue(service.screenSaverEnabled)

    service.setScreenSaverEnabled(false)
    await waitFor("saver restored before display identity returns") { !service.isBusy }
    XCTAssertTrue(service.isRequested)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.screenSaverRequested)
    XCTAssertFalse(service.screenSaverEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertNil(service.screenSaverError)
    XCTAssertFalse(defaults.bool(forKey: "WallpaperMachineUseWallpaperAsScreenSaver"))
    XCTAssertFalse(try publishedConfiguration().screenSaverEnabled)
    XCTAssertTrue(try publishedConfiguration().scenes.isEmpty)
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))

    online = true
    answerLock = true
    try XCTUnwrap(timers.last).fire()
    await waitFor("pending lock retry after display identity returns") { !service.isBusy }
    XCTAssertTrue(service.isEnabled)
    XCTAssertFalse(service.screenSaverEnabled)
    XCTAssertNil(service.errorMessage)
    XCTAssertEqual(try selectedProvider("Desktop"), LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")
    try await service.shutdown()
  }

  @MainActor
  func testSharedExtensionFailureStillRollsBackBothModes() async throws {
    let bundle = root.appendingPathComponent("extension.appex")
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {
      _ = try? LockScreenExtensionStatus.loadConfiguration(
        exchange: self.exchange, bundleURL: bundle, supportedVersion: 1,
        reportWriteFailure: { XCTFail("\($0)") })
    }, scenes: { [record] }, selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { _ in "one" }, expectedExtensionBundle: bundle,
    runningExtensionBundles: { [] }, readinessTimeout: 0.2)
    try await service.start()
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("shared extension rejection") { !service.isBusy }
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.screenSaverEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertNotNil(service.errorMessage)
    XCTAssertNotNil(service.screenSaverError)
    XCTAssertFalse(try XCTUnwrap(timers.last).isValid)
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")
    XCTAssertTrue(try publishedConfiguration().scenes.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    try await service.shutdown()
  }

  @MainActor
  func testSaverCanStopAndRestartAfterLockTimeoutAndRejectsItsOwnRendererFailure() async throws {
    var record = scene()
    record.displayId = 1
    var lockRevision: String?
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {
      if let configuration = try? self.publishedConfiguration(), configuration.lockScreenEnabled,
        !configuration.scenes.isEmpty {
        lockRevision = configuration.revision
      }
    }, scenes: { [record] }, selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { _ in "one" }, runningExtensionBundles: { [] }, readinessTimeout: 0)
    try await service.start()
    service.setScreenSaverEnabled(true)
    await waitFor("initial saver selection") { !service.isBusy }
    service.setEnabled(true)
    await waitFor("lock timeout while saver was selected") { !service.isBusy }
    XCTAssertTrue(service.screenSaverEnabled)
    let lockError = try XCTUnwrap(service.errorMessage)
    let stale = LockScreenReadiness(
      revision: try XCTUnwrap(lockRevision), displayID: 1, error: "old desktop failure")
    try JSONEncoder().encode(stale).write(
      to: exchange.appendingPathComponent("ready-1.json"), options: .atomic)
    try XCTUnwrap(timers.last).fire()
    await waitFor("ignoring departed desktop readiness") { !service.isBusy }
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertNil(service.screenSaverError)

    service.setScreenSaverEnabled(false)
    await waitFor("saver disabled with failed lock still requested") { !service.isBusy }
    XCTAssertTrue(service.isRequested)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.screenSaverEnabled)
    XCTAssertEqual(service.errorMessage, lockError)
    XCTAssertFalse(try XCTUnwrap(timers.last).isValid)
    XCTAssertTrue(try publishedConfiguration().scenes.isEmpty)
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")

    service.setScreenSaverEnabled(true)
    await waitFor("saver restarted independently") { !service.isBusy }
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertFalse(try publishedConfiguration().lockScreenEnabled)
    XCTAssertEqual(service.errorMessage, lockError)
    XCTAssertEqual(try selectedProvider("Idle"), LockScreenConfiguration.extensionIdentifier)
    try failPublishedReadiness("current saver renderer failed")
    try XCTUnwrap(timers.last).fire()
    await waitFor("current saver failure rollback") { !service.isBusy }
    XCTAssertFalse(service.screenSaverEnabled)
    XCTAssertNotNil(service.screenSaverError)
    XCTAssertFalse(try XCTUnwrap(timers.last).isValid)
    XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")
    XCTAssertTrue(try publishedConfiguration().scenes.isEmpty)
    try await service.shutdown()
  }

  @MainActor
  func testFailedSaverOnlyPublicationRestoresBothSelections() async throws {
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
    selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { _ in "one" }, persistConfiguration: { url, data in
      let configuration = try JSONDecoder().decode(LockScreenConfiguration.self, from: data)
      if configuration.screenSaverEnabled && !configuration.lockScreenEnabled {
        throw CocoaError(.fileWriteOutOfSpace)
      }
      try data.write(to: url, options: .atomic)
    }, runningExtensionBundles: { [] }, readinessTimeout: 0)
    try await service.start()
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("failed saver-only fallback") { !service.isBusy }
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.screenSaverEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertNotNil(service.errorMessage)
    XCTAssertNotNil(service.screenSaverError)
    XCTAssertFalse(try XCTUnwrap(timers.last).isValid)
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")
    XCTAssertTrue(try publishedConfiguration().scenes.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    try await service.shutdown()
  }

  /// The scene the app publishes for one display showing a project of `type` at `framing`.
  @MainActor
  private func publishedScene(
    type: String, framing: BridgeFraming, edit: (inout BridgeLockScreenScene) -> Void = { _ in }
  ) async throws -> LockScreenScene {
    try Data(#"{"type":"\#(type)","title":"t","file":"index.html"}"#.utf8).write(
      to: project.appendingPathComponent("project.json"))
    try Data("<html></html>".utf8).write(to: project.appendingPathComponent("index.html"))
    var record = scene()
    record.displayId = 1
    record.framing = framing
    edit(&record)
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("\(type) published") { service.isEnabled && !service.isBusy }
    let published = try XCTUnwrap(publishedConfiguration().scenes.first)
    try await service.shutdown()
    return published
  }

  @MainActor
  func testPublishedVideoCarriesItsEngineOptionsFilterAndBorder() async throws {
    let lut = project.appendingPathComponent("materials/lut", isDirectory: true)
    try FileManager.default.createDirectory(at: lut, withIntermediateDirectories: true)
    try Data("TEXV0005".utf8).write(to: lut.appendingPathComponent("amber.tex"))
    let options = BridgeSnapshotFixtures.engineOptionValues(
      imageFilter: "amber", flipHorizontal: true, playbackRate: 150)
    let video = try await publishedScene(type: "video", framing: .centered) {
      $0.engineOptions = options
      $0.sceneQuality = BridgeSceneQuality(
        msaa: .x4, shadows: .high, volumetrics: .low, reflections: false, postProcessing: .ultra)
      $0.borderColor = BridgeRgb(red: 1, green: 0, blue: 0.5)
    }
    XCTAssertEqual(video.engineOptions, WallpaperEngineOptions(options))
    XCTAssertNil(video.sceneQuality, "a video has no scene quality")
    XCTAssertEqual(video.borderColor, [1, 0, 0.5])
    let file = try XCTUnwrap(video.lutFile)
    XCTAssertTrue(file.hasSuffix("/amber.tex"))
    let copy = exchange.appendingPathComponent(file)
    XCTAssertEqual(try Data(contentsOf: copy), Data("TEXV0005".utf8), "the filter is published into the exchange")

    let scene = try await publishedScene(type: "scene", framing: .centered) {
      $0.engineOptions = options
      $0.sceneQuality = BridgeSceneQuality(
        msaa: .x4, shadows: .high, volumetrics: .low, reflections: false, postProcessing: .ultra)
    }
    XCTAssertEqual(scene.sceneQuality, SceneQualitySettings(msaa: 4, shadows: 3, volumetrics: 1, reflection: false, postProcessing: 4))
    XCTAssertEqual(scene.engineOptions?.imageFilter, "amber")
    XCTAssertNil(scene.lutFile, "a scene reads its filter from the published shared assets")
    XCTAssertNil(scene.borderColor)
  }

  func testEngineOptionsQualityFilterAndBorderEachReplaceTheRenderer() {
    let base = LockScreenScene(
      displayID: 1, title: "t", projectPath: "p/project.json", assetsPath: "a", previewPath: nil, fps: 30,
      scalingMode: 2, scalingFactor: 1, propertiesJSON: nil, paused: false)
    XCTAssertTrue(base.sharesRenderer(with: base))
    var options = base
    options.engineOptions = .identity
    options.engineOptions?.playbackRate = 150
    var quality = base
    quality.sceneQuality = .wallpaperEngineDefault
    var filter = base
    filter.lutFile = "r/amber.tex"
    var border = base
    border.borderColor = [1, 0, 0]
    for changed in [options, quality, filter, border] {
      XCTAssertFalse(changed.sharesRenderer(with: base))
    }
  }

  @MainActor
  func testASceneAndAVideoPublishTheirPositionButAWebPageDoesNot() async throws {
    let position = BridgeFraming(panX: 0.2, panY: 0.8)
    for type in ["video", "scene"] {
      let published = try await publishedScene(type: type, framing: position)
      XCTAssertEqual(
        published.framing, LockScreenFraming(panX: 0.2, panY: 0.8), "a \(type) is positioned")
      XCTAssertNil(published.webEntryFile)
    }
    let web = try await publishedScene(type: "web", framing: position)
    XCTAssertEqual(web.webEntryFile, "index.html")
    XCTAssertNil(web.framing, "a web page fills its window, so it carries no position")
  }

  /// A scene's saved script storage reaches the lock screen as a copy taken at publish time,
  /// with the key of its display's screen file; a video carries none (plan decision I3).
  @MainActor
  func testPublishedSceneCarriesStorageSnapshot() async throws {
    let folder = ClientPaths.sceneStorageURL.appendingPathComponent("2001", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(#"{"version":1,"entries":{"k":"1"}}"#.utf8).write(to: folder.appendingPathComponent("global.json"))
    try Data(#"{"version":1,"entries":{"pos":"2"}}"#.utf8)
      .write(to: folder.appendingPathComponent("screen-uuid-one.json"))
    defer { try? FileManager.default.removeItem(at: folder) }

    let scene = try await publishedScene(type: "scene", framing: .centered)
    let path = try XCTUnwrap(scene.sceneStoragePath)
    XCTAssertEqual(scene.sceneStorageScreenKey, "uuid-one")
    let copy = exchange.appendingPathComponent(path, isDirectory: true)
    XCTAssertEqual(
      try Data(contentsOf: copy.appendingPathComponent("screen-uuid-one.json")),
      Data(#"{"version":1,"entries":{"pos":"2"}}"#.utf8))
    XCTAssertTrue(FileManager.default.fileExists(atPath: copy.appendingPathComponent("global.json").path))
    XCTAssertFalse(copy.path.hasPrefix(ClientPaths.sceneStorageURL.path), "the extension reads only the exchange")

    let video = try await publishedScene(type: "video", framing: .centered)
    XCTAssertNil(video.sceneStoragePath)
  }

  /// Moving a wallpaper on its display has to reach the extension. It publishes a new
  /// revision, which the extension answers by replacing its renderer, and a position
  /// that did not change publishes nothing.
  @MainActor
  func testMovingAWallpaperRepublishesOnlyWhenItsPositionChanges() async throws {
    var record = scene()
    record.displayId = 1
    record.framing = BridgeFraming(panX: 0.2, panY: 0.8)
    var publications = 0
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" },
      persistConfiguration: { url, bytes in
        try bytes.write(to: url, options: .atomic)
        publications += 1
      })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("first publication") { service.isEnabled && !service.isBusy }
    let first = try publishedConfiguration()
    XCTAssertEqual(first.scenes.first?.framing, LockScreenFraming(panX: 0.2, panY: 0.8))
    let count = publications

    service.refresh()
    await waitFor("unchanged refresh") { !service.isBusy }
    XCTAssertEqual(publications, count, "the same position publishes nothing")
    XCTAssertEqual(try publishedConfiguration().revision, first.revision)

    record.framing = BridgeFraming(panX: 0.7, panY: 0.8)
    service.refresh()
    await waitFor("moved publication") {
      publications > count && service.isEnabled && !service.isBusy
    }
    let moved = try publishedConfiguration()
    XCTAssertNotEqual(moved.revision, first.revision, "the extension reloads on a new revision")
    XCTAssertEqual(moved.scenes.first?.framing, LockScreenFraming(panX: 0.7, panY: 0.8))
    XCTAssertEqual(moved.scenes.first?.projectPath, first.scenes.first?.projectPath,
      "only the position moved, so the published project is reused")
    let extensionView = try XCTUnwrap(first.scenes.first)
    XCTAssertFalse(
      extensionView.sharesRenderer(with: try XCTUnwrap(moved.scenes.first)),
      "the extension replaces its renderer to move the picture")
    try await service.shutdown()
  }

  private func publishedConfiguration() throws -> LockScreenConfiguration {
    try JSONDecoder().decode(LockScreenConfiguration.self,
      from: Data(contentsOf: exchange.appendingPathComponent(LockScreenConfiguration.fileName)))
  }

  @MainActor
  func testRegistrationRunsForActivationButNotSteadyRefreshOrDisable() async throws {
    var record = scene()
    record.displayId = 1
    var registrations = 0
    let service = LockScreenWallpaperService(prepareExtension: { registrations += 1 },
      notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" })
    let responder = readinessResponder()
    defer { responder.cancel() }
    service.setEnabled(true)
    await waitFor("activation") { !service.isBusy }
    XCTAssertTrue(service.isEnabled)
    XCTAssertEqual(registrations, 1)
    service.refresh()
    await waitFor("unchanged refresh") { !service.isBusy }
    service.setEnabled(false)
    await waitFor("disable") { !service.isBusy }
    XCTAssertEqual(registrations, 1)
    service.setScreenSaverEnabled(true)
    await waitFor("saver activation") { !service.isBusy }
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertEqual(registrations, 2, "The screen saver also uses the registered extension")
    service.setEnabled(true)
    await waitFor("lock screen alongside saver") { !service.isBusy }
    XCTAssertTrue(service.isEnabled)
    XCTAssertEqual(registrations, 3)
    try await service.shutdown()
    XCTAssertEqual(registrations, 3)
  }

  @MainActor
  func testRegistrationFailureDoesNotSelectOrPersistNativePresentation() async throws {
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(prepareExtension: {
      throw LockScreenWallpaperFailure(message: "registration unavailable")
    }, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" })
    service.beforeActivation = { XCTFail("Registration must finish before native selection") }
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("registration failure") { !service.isBusy }
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.screenSaverEnabled)
    XCTAssertNotNil(service.errorMessage)
    XCTAssertNotNil(service.screenSaverError)
    XCTAssertFalse(defaults.bool(forKey: preference))
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    try await service.shutdown()
  }

  @MainActor
  func testDisableDuringRegistrationCannotPublishOrSelectTheCancelledActivation() async throws {
    var record = scene()
    record.displayId = 1
    var finishRegistration: CheckedContinuation<Void, Never>?
    let service = LockScreenWallpaperService(prepareExtension: {
      await withCheckedContinuation { finishRegistration = $0 }
    }, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" })
    service.beforeActivation = { XCTFail("A cancelled activation must not own the desktop") }
    service.setEnabled(true)
    await waitFor("registration started") { finishRegistration != nil }
    XCTAssertFalse(service.isEnabled)
    service.setEnabled(false)
    finishRegistration?.resume()
    await waitFor("cancelled activation") { !service.isBusy }
    XCTAssertFalse(service.isEnabled)
    XCTAssertNil(service.errorMessage)
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    XCTAssertFalse(FileManager.default.fileExists(atPath: exchange.appendingPathComponent(LockScreenConfiguration.fileName).path))
    try await service.shutdown()
  }

  @MainActor
  func testRefreshDuringRegistrationSharesTheWorkAndStillWaitsForPixels() async throws {
    var record = scene()
    record.displayId = 1
    var preparations = 0
    var finishRegistration: CheckedContinuation<Void, Never>?
    let service = LockScreenWallpaperService(prepareExtension: {
      preparations += 1
      await withCheckedContinuation { finishRegistration = $0 }
    }, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" })
    service.setEnabled(true)
    await waitFor("registration started") { finishRegistration != nil }
    service.refresh()
    service.refresh()
    finishRegistration?.resume()
    await waitFor("publication after registration") {
      FileManager.default.fileExists(atPath: self.exchange.appendingPathComponent(LockScreenConfiguration.fileName).path)
    }
    XCTAssertEqual(preparations, 1)
    XCTAssertTrue(service.isBusy)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(defaults.bool(forKey: preference))
    let responder = readinessResponder()
    defer { responder.cancel() }
    await waitFor("first frame") { !service.isBusy }
    XCTAssertTrue(service.isEnabled)
    XCTAssertEqual(preparations, 1)
    try await service.shutdown()
  }

  @MainActor
  func testWrongCopyIsAutomaticallyRepairedAndRetriedWithANewRevision() async throws {
    let bundle = root.appendingPathComponent("intended.appex")
    var record = scene()
    record.displayId = 1
    var registrations = 0
    var revisions: [String] = []
    let service = LockScreenWallpaperService(prepareExtension: { registrations += 1 },
      notifyConfigurationChanged: {
        guard let configuration = try? self.publishedConfiguration(), !configuration.scenes.isEmpty else { return }
        revisions.append(configuration.revision)
        let first = revisions.count == 1
        let report = LockScreenExtensionStatus(revision: configuration.revision,
          bundlePath: first ? self.root.appendingPathComponent("old.appex").path : bundle.path,
          supportedVersion: first ? 1 : LockScreenConfiguration.supportedVersion, error: nil)
        try? JSONEncoder().encode(report).write(to: self.exchange.appendingPathComponent(LockScreenExtensionStatus.fileName))
      }, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" }, expectedExtensionBundle: bundle)
    let responder = readinessResponder()
    defer { responder.cancel() }
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("copy conflict recovery") { !service.isBusy }
    XCTAssertTrue(service.isEnabled)
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertNil(service.errorMessage)
    XCTAssertNil(service.screenSaverError)
    XCTAssertEqual(registrations, 2)
    XCTAssertEqual(Set(revisions).count, 2)
    XCTAssertTrue(defaults.bool(forKey: preference))
    XCTAssertEqual(try selectedProvider("Desktop"), LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(try selectedProvider("Idle"), LockScreenConfiguration.extensionIdentifier)
    try await service.shutdown()
  }

  @MainActor
  func testPersistentWrongCopyStopsAfterOneAutomaticRetryAndRestoresSelection() async throws {
    var record = scene()
    record.displayId = 1
    var registrations = 0
    var activations = 0
    let service = LockScreenWallpaperService(prepareExtension: { registrations += 1 },
      notifyConfigurationChanged: {
        guard let configuration = try? self.publishedConfiguration(), !configuration.scenes.isEmpty else { return }
        activations += 1
        let report = LockScreenExtensionStatus(revision: configuration.revision,
          bundlePath: self.root.appendingPathComponent("old.appex").path,
          supportedVersion: LockScreenConfiguration.supportedVersion, error: nil)
        try? JSONEncoder().encode(report).write(to: self.exchange.appendingPathComponent(LockScreenExtensionStatus.fileName))
      }, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" }, expectedExtensionBundle: root.appendingPathComponent("intended.appex"))
    service.setEnabled(true)
    await waitFor("bounded copy recovery") { !service.isBusy }
    XCTAssertEqual(registrations, 2)
    XCTAssertEqual(activations, 2)
    XCTAssertFalse(service.isEnabled)
    XCTAssertNotNil(service.errorMessage)
    XCTAssertFalse(service.canRefreshAutomatically)
    XCTAssertFalse(defaults.bool(forKey: preference))
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    XCTAssertTrue(try publishedConfiguration().scenes.isEmpty)
    try await service.shutdown()
  }

  @MainActor
  func testRefreshDuringCopyRecoveryCannotResetTheAutomaticRetryLimit() async throws {
    var record = scene()
    record.displayId = 1
    var preparations = 0
    var finishRepair: CheckedContinuation<Void, Never>?
    let service = LockScreenWallpaperService(prepareExtension: {
      preparations += 1
      if preparations == 2 { await withCheckedContinuation { finishRepair = $0 } }
    }, notifyConfigurationChanged: {
      guard let configuration = try? self.publishedConfiguration(), !configuration.scenes.isEmpty else { return }
      let report = LockScreenExtensionStatus(revision: configuration.revision,
        bundlePath: self.root.appendingPathComponent("old.appex").path,
        supportedVersion: LockScreenConfiguration.supportedVersion, error: nil)
      try? JSONEncoder().encode(report).write(to: self.exchange.appendingPathComponent(LockScreenExtensionStatus.fileName))
    }, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" }, expectedExtensionBundle: root.appendingPathComponent("intended.appex"))
    service.setEnabled(true)
    await waitFor("repair started") { finishRepair != nil }
    service.refresh()
    finishRepair?.resume()
    await waitFor("bounded repair after refresh") { !service.isBusy }
    XCTAssertEqual(preparations, 2)
    XCTAssertFalse(service.isEnabled)
    XCTAssertNotNil(service.errorMessage)
    XCTAssertFalse(service.canRefreshAutomatically)
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    service.retry(lockScreen: true)
    await waitFor("explicit retry") { !service.isBusy }
    XCTAssertEqual(preparations, 4, "An explicit retry allows one new recovery attempt")
    XCTAssertFalse(service.isEnabled)
    try await service.shutdown()
  }

  private func switchedOff(_ message: String = "the renderer is switched off") -> LockScreenWallpaperFailure {
    LockScreenWallpaperFailure(message: message, reason: .extensionTurnedOff)
  }

  @MainActor
  private func electionService(
    prepare: @escaping () async throws -> Void, enable: @escaping () async throws -> Void,
    scenes: @escaping () async throws -> [BridgeLockScreenScene]
  ) -> LockScreenWallpaperService {
    LockScreenWallpaperService(prepareExtension: prepare, enableExtension: enable,
      notifyConfigurationChanged: {}, scenes: scenes,
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" })
  }

  @MainActor
  func testRetryRepairsAnIgnoredExtensionButNothingElseDoes() async throws {
    // A saved request, as after a relaunch: the first activation is the monitor's.
    defaults.set(true, forKey: preference)
    var record = scene()
    record.displayId = 1
    var off = true
    var events: [String] = []
    let service = electionService(prepare: {
      events.append("prepare")
      if off { throw self.switchedOff() }
    }, enable: {
      events.append("enable")
      off = false
    }, scenes: { [record] })
    try await service.start()
    let monitor = try XCTUnwrap(timers.first)
    monitor.fire()
    await waitFor("activation stopped by the switched-off renderer") { !service.isBusy }
    XCTAssertEqual(service.errorMessage, "the renderer is switched off")
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.canRefreshAutomatically)
    XCTAssertFalse(monitor.isValid, "No steady refresh runs while the error stands")
    XCTAssertEqual(events, ["prepare"], "Activation alone never changes an election")
    XCTAssertFalse(FileManager.default.fileExists(
      atPath: exchange.appendingPathComponent(LockScreenConfiguration.fileName).path),
      "Nothing is published for a renderer macOS will not run")
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")

    let responder = readinessResponder()
    defer { responder.cancel() }
    service.retry(lockScreen: true)
    await waitFor("Retry") { !service.isBusy }
    XCTAssertEqual(events, ["prepare", "enable", "prepare"], "The election is repaired first, once")
    XCTAssertTrue(service.isEnabled)
    XCTAssertNil(service.errorMessage)

    service.refresh()
    await waitFor("steady refresh") { !service.isBusy }
    service.retry(lockScreen: true)
    await waitFor("another Retry") { !service.isBusy }
    XCTAssertEqual(events.filter { $0 == "enable" }.count, 1, "Only a stopped activation is repaired")
    try await service.shutdown()
  }

  @MainActor
  func testScreenSaverRetryRepairsOncePerClickAndKeepsReportingAStubbornElection() async throws {
    var record = scene()
    record.displayId = 1
    var enables = 0
    var stubborn = true
    let service = electionService(prepare: {
      if enables == 0 { throw self.switchedOff() }
    }, enable: {
      enables += 1
      if stubborn { throw self.switchedOff("the renderer stayed switched off") }
    }, scenes: { [record] })
    try await service.start()
    service.setScreenSaverEnabled(true)
    await waitFor("activation stopped") { !service.isBusy }
    XCTAssertEqual(service.screenSaverError, "the renderer is switched off")
    XCTAssertEqual(enables, 0)

    service.retry(lockScreen: false)
    await waitFor("first Retry") { !service.isBusy }
    XCTAssertEqual(enables, 1)
    XCTAssertEqual(service.screenSaverError, "the renderer stayed switched off")
    XCTAssertFalse(service.screenSaverEnabled)
    XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle", "A failed repair leaves the selection restored")
    service.retry(lockScreen: false)
    await waitFor("second Retry") { !service.isBusy }
    XCTAssertEqual(enables, 2, "Every click tries again; nothing retries on its own")

    stubborn = false
    service.retry(lockScreen: false)
    await waitFor("Retry after the user switched it on") { !service.isBusy }
    XCTAssertEqual(enables, 3)
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertNil(service.screenSaverError)
    try await service.shutdown()
  }

  @MainActor
  func testOtherFailuresAreNeverRepairedByRetry() async throws {
    var record = scene()
    record.displayId = 1
    var failures = [switchedOff(), LockScreenWallpaperFailure(message: "registration unavailable")]
    var enables = 0
    let service = electionService(prepare: {
      if !failures.isEmpty { throw failures.removeFirst() }
      throw LockScreenWallpaperFailure(message: "still unavailable")
    }, enable: { enables += 1 }, scenes: { [record] })
    service.setEnabled(true)
    await waitFor("switched-off failure") { !service.isBusy }
    XCTAssertEqual(service.errorMessage, "the renderer is switched off")
    service.retry(lockScreen: true)
    await waitFor("Retry that repairs, then fails differently") { !service.isBusy }
    XCTAssertEqual(enables, 1)
    XCTAssertEqual(service.errorMessage, "registration unavailable")
    for _ in 0..<2 {
      service.retry(lockScreen: true)
      await waitFor("Retry after another failure") { !service.isBusy }
    }
    XCTAssertEqual(enables, 1, "Retry repairs only the failure it was offered for")
    XCTAssertEqual(service.errorMessage, "still unavailable")
    try await service.shutdown()
  }

  @MainActor
  func testSwitchingModesOffAndOnNeverRepairsAnElectionOnlyRetryMay() async throws {
    var record = scene()
    record.displayId = 1
    var events: [String] = []
    let service = electionService(prepare: {
      events.append("prepare")
      throw self.switchedOff()
    }, enable: { events.append("enable") }, scenes: { [record] })
    service.setEnabled(true)
    await waitFor("switched-off failure") { !service.isBusy }
    XCTAssertEqual(service.errorMessage, "the renderer is switched off")

    // The user answers the message with the switch instead of Retry: the offer is withdrawn
    // with the request, and the next request is a new one, not a Retry.
    service.setEnabled(false)
    await waitFor("switched off") { !service.isBusy }
    XCTAssertNil(service.errorMessage)
    service.setEnabled(true)
    await waitFor("switched on again") { !service.isBusy }
    XCTAssertEqual(events, ["prepare", "prepare"], "A switch never changes the election")
    XCTAssertEqual(service.errorMessage, "the renderer is switched off", "The failure is reported afresh")

    service.retry(lockScreen: true)
    await waitFor("Retry") { !service.isBusy }
    XCTAssertEqual(events, ["prepare", "prepare", "enable", "prepare"])

    // Same for the screen saver, and for the quick off-on that cancels the withdrawal's update.
    service.setScreenSaverEnabled(true)
    await waitFor("screen saver failure") { !service.isBusy }
    service.setEnabled(false)
    service.setScreenSaverEnabled(false)
    service.setScreenSaverEnabled(true)
    await waitFor("screen saver switched on again") { !service.isBusy }
    XCTAssertEqual(events.filter { $0 == "enable" }.count, 1)
    try await service.shutdown()
  }

  @MainActor
  func testSwitchingOneModeOffNeverRepairsTheElectionTheOtherModeShows() async throws {
    var record = scene()
    record.displayId = 1
    var events: [String] = []
    let service = electionService(prepare: {
      events.append("prepare")
      throw self.switchedOff()
    }, enable: { events.append("enable") }, scenes: { [record] })
    service.setScreenSaverEnabled(true)
    service.setEnabled(true)
    await waitFor("both modes stopped") { !service.isBusy }
    XCTAssertEqual(service.screenSaverError, "the renderer is switched off")

    service.setEnabled(false)
    await waitFor("lock screen switched off") { !service.isBusy }
    XCTAssertFalse(events.contains("enable"), "Only a Retry may change the election")
    XCTAssertEqual(service.screenSaverError, "the renderer is switched off")

    service.retry(lockScreen: false)
    await waitFor("screen-saver Retry") { !service.isBusy }
    XCTAssertEqual(events.filter { $0 == "enable" }.count, 1, "The offer survives for the row that still shows it")
    try await service.shutdown()
  }

  @MainActor
  func testAClickWithNothingToActivateDoesNotSaveTheRepairForTheMonitor() async throws {
    var record = scene()
    record.displayId = 1
    var records = [record]
    var events: [String] = []
    let service = electionService(prepare: {
      events.append("prepare")
      throw self.switchedOff()
    }, enable: { events.append("enable") }, scenes: { records })
    service.setEnabled(true)
    await waitFor("activation stopped") { !service.isBusy }
    XCTAssertEqual(events, ["prepare"])

    // Retry while no wallpaper is applied needs no renderer, so it repairs nothing.
    records = []
    service.retry(lockScreen: true)
    await waitFor("Retry without a wallpaper") { !service.isBusy }
    XCTAssertEqual(events, ["prepare"])
    XCTAssertNil(service.errorMessage)

    // The wallpaper applied later reaches the monitor, which only reports the failure again.
    records = [record]
    let monitor = try XCTUnwrap(timers.last)
    XCTAssertTrue(monitor.isValid)
    monitor.fire()
    await waitFor("monitor activation") { !service.isBusy }
    XCTAssertEqual(events, ["prepare", "prepare"], "The earlier click does not authorize this activation")
    XCTAssertEqual(service.errorMessage, "the renderer is switched off")
    try await service.shutdown()
  }

  @MainActor
  func testConfigurationFailureRestoresSelectionWithoutWaitingForFrameTimeout() async throws {
    let bundle = root.appendingPathComponent("extension.appex")
    var record = scene()
    record.displayId = 1
    var loadFailed = false
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {
      guard let configuration = try? self.publishedConfiguration(), !configuration.scenes.isEmpty else { return }
      do {
        let invalid = ["version": 2, "revision": configuration.revision, "scenes": false] as [String: Any]
        try JSONSerialization.data(withJSONObject: invalid).write(
          to: self.exchange.appendingPathComponent(LockScreenConfiguration.fileName), options: .atomic)
        _ = try LockScreenExtensionStatus.loadConfiguration(
          exchange: self.exchange, bundleURL: bundle, reportWriteFailure: { XCTFail("\($0)") })
      } catch { loadFailed = true }
    }, scenes: { [record] }, selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { _ in "one" }, expectedExtensionBundle: bundle,
    runningExtensionBundles: { XCTFail("Should fail before the timeout"); return [] })
    var handedBack = false
    service.afterDeactivation = { handedBack = true }
    try await service.start()
    service.setEnabled(true)
    await waitFor("configuration failure rollback", timeout: 3) { !service.isBusy }
    XCTAssertTrue(loadFailed)
    XCTAssertTrue(handedBack)
    XCTAssertFalse(service.isEnabled)
    XCTAssertFalse(service.ownsDesktopProvider)
    XCTAssertNotNil(service.errorMessage)
    XCTAssertFalse(defaults.bool(forKey: preference))
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    XCTAssertTrue(try publishedConfiguration().scenes.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    try await service.shutdown()
  }

  @MainActor
  func testHealthyDiagnosticStillWaitsForPixelsAndIgnoresStaleFailures() async throws {
    let bundle = root.appendingPathComponent("extension.appex")
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {
      _ = try? LockScreenExtensionStatus.loadConfiguration(
        exchange: self.exchange, bundleURL: bundle, reportWriteFailure: { XCTFail("\($0)") })
    }, scenes: { [record] }, selection: LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { _ in "one" }, expectedExtensionBundle: bundle)
    try await service.start()
    service.setEnabled(true)
    await waitFor("diagnostic") {
      FileManager.default.fileExists(atPath: self.exchange.appendingPathComponent(LockScreenExtensionStatus.fileName).path)
    }
    XCTAssertTrue(service.isBusy)
    XCTAssertFalse(service.isEnabled)
    let stale = LockScreenExtensionStatus(
      revision: "old", bundlePath: "/old.appex", supportedVersion: 1, error: "old failure")
    try JSONEncoder().encode(stale).write(
      to: exchange.appendingPathComponent(LockScreenExtensionStatus.fileName), options: .atomic)
    let responder = readinessResponder()
    defer { responder.cancel() }
    await waitFor("frame readiness") { !service.isBusy }
    XCTAssertTrue(service.isEnabled)
    XCTAssertNil(service.errorMessage)
    try await service.shutdown()
  }

  @MainActor
  func testLegacyExtensionTimeoutInspectsRunningCopyAndRestoresSelection() async throws {
    var record = scene()
    record.displayId = 1
    var inspected = false
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
    selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { _ in "one" }, expectedExtensionBundle: root.appendingPathComponent("intended.appex"),
    runningExtensionBundles: {
      inspected = true
      return [self.root.appendingPathComponent("old.appex")]
    }, readinessTimeout: 0)
    service.setEnabled(true)
    await waitFor("legacy timeout") { !service.isBusy }
    XCTAssertTrue(inspected)
    XCTAssertNotNil(service.errorMessage)
    XCTAssertFalse(service.isEnabled)
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    try await service.shutdown()
  }

  @MainActor
  func testConfigurationVersionFailureAfterSaverSelectionRestoresIdle() async throws {
    let bundle = root.appendingPathComponent("extension.appex")
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
    selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
    exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
    displayUUID: { _ in "one" }, expectedExtensionBundle: bundle)
    try await service.start()
    service.setScreenSaverEnabled(true)
    await waitFor("saver selection") { !service.isBusy }
    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertThrowsError(try LockScreenExtensionStatus.loadConfiguration(
      exchange: exchange, bundleURL: bundle, supportedVersion: 1,
      reportWriteFailure: { XCTFail("\($0)") }))
    try XCTUnwrap(timers.last).fire()
    await waitFor("configuration failure after selection") { !service.isBusy }
    XCTAssertFalse(service.screenSaverEnabled)
    XCTAssertNotNil(service.screenSaverError)
    XCTAssertEqual(try selectedProvider("Idle"), "display-one-idle")
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    try await service.shutdown()
  }

  private func selectedProvider(_ key: String) throws -> String? {
    let value = try XCTUnwrap(try PropertyListSerialization.propertyList(
      from: Data(contentsOf: store), format: nil) as? [String: Any])
    let displays = value["Displays"] as? [String: [String: Any]]
    let selected = displays?["one"]?[key] as? [String: Any]
    let content = selected?["Content"] as? [String: Any]
    return (content?["Choices"] as? [[String: Any]])?.first?["Provider"] as? String
  }

  /// The asset revision is the one holding a `cover` directory; the project payload
  /// revision holds `project.json`.
  private func publishedAssetRevision() throws -> URL? {
    let revisions = exchange.appendingPathComponent("revisions", isDirectory: true)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: revisions.path)) ?? []
    return names.map { revisions.appendingPathComponent($0, isDirectory: true) }
      .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("cover").path) }
  }

  private func answerPublishedReadiness() throws {
    let configuration = try JSONDecoder().decode(
      LockScreenConfiguration.self,
      from: Data(contentsOf: exchange.appendingPathComponent(LockScreenConfiguration.fileName)))
    for scene in configuration.scenes {
      let readiness = LockScreenReadiness(
        revision: configuration.revision, displayID: scene.displayID, error: nil)
      try JSONEncoder().encode(readiness).write(
        to: exchange.appendingPathComponent("ready-\(scene.displayID).json"), options: .atomic)
    }
  }

  private func failPublishedReadiness(_ message: String) throws {
    let configuration = try JSONDecoder().decode(
      LockScreenConfiguration.self,
      from: Data(contentsOf: exchange.appendingPathComponent(LockScreenConfiguration.fileName)))
    for scene in configuration.scenes {
      let readiness = LockScreenReadiness(
        revision: configuration.revision, displayID: scene.displayID, error: message)
      try JSONEncoder().encode(readiness).write(
        to: exchange.appendingPathComponent("ready-\(scene.displayID).json"), options: .atomic)
    }
  }

  private func setGlobalWallpaperLinked() throws {
    let data = try Data(contentsOf: store)
    var root = try XCTUnwrap(
      PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    var global = try XCTUnwrap(root["AllSpacesAndDisplays"] as? [String: Any])
    global["Type"] = "linked"
    root["AllSpacesAndDisplays"] = global
    try write(root)
  }

  /// A refresh that changes nothing publishes nothing, so the extension is not told to reload a
  /// configuration that is the same.
  @MainActor
  func testARefreshThatChangesNothingPublishesNothing() async throws {
    var record = scene()
    record.displayId = 1
    var publications = 0
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" },
      persistConfiguration: { url, bytes in
        try bytes.write(to: url, options: .atomic)
        publications += 1
      })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("first publication") { service.isEnabled && !service.isBusy }
    let first = try publishedConfiguration()
    let count = publications

    service.refresh()
    await waitFor("unchanged refresh") { !service.isBusy }
    XCTAssertEqual(publications, count, "the same inputs publish nothing")
    XCTAssertEqual(try publishedConfiguration().revision, first.revision)
    try await service.shutdown()
  }

  /// The scene the app publishes for a project of `type` with the Video backend `backend`.
  @MainActor
  private func publishedVideoScene(
    type: String, file: String = "clip.mp4", makeFile: Bool = true, contents: Data = Data("bytes".utf8)
  ) async throws -> LockScreenScene {
    try Data(#"{"type":"\#(type)","title":"t","file":"\#(file)"}"#.utf8).write(
      to: project.appendingPathComponent("project.json"))
    let media = project.appendingPathComponent(file)
    if makeFile { try contents.write(to: media) }
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("\(type) published") { service.isEnabled && !service.isBusy }
    let published = try XCTUnwrap(publishedConfiguration().scenes.first)
    try await service.shutdown()
    return published
  }

  /// A plain video project always says it is a video and carries its media file for the extension,
  /// which plays it itself. Scenes carry neither.
  @MainActor
  func testAVideoAlwaysCarriesItsMediaFile() async throws {
    let video = try await publishedVideoScene(type: "video")
    XCTAssertEqual(video.plainVideo, true)
    XCTAssertEqual(video.nativeVideoFile, "clip.mp4")
    let scene = try await publishedVideoScene(type: "scene")
    XCTAssertNil(scene.plainVideo, "a scene is not a plain video")
    XCTAssertNil(scene.nativeVideoFile, "a scene is not a plain video")
  }

  /// An HEVC clip tagged `hev1` that a retag makes playable reaches the extension retagged `hvc1`, as
  /// the desktop plays it, and the project's own file keeps its bytes.
  @MainActor
  func testAnHev1ClipIsStagedRetaggedAndTheProjectsFileIsUntouched() async throws {
    let original = try Data(contentsOf: try Hev1Fixture.write(name: "fixture", into: root))
    let video = try await publishedVideoScene(type: "video", contents: original)
    let file = try XCTUnwrap(video.nativeVideoFile)
    let staged = exchange.appendingPathComponent(video.projectPath).deletingLastPathComponent()
      .appendingPathComponent(file)
    XCTAssertEqual(try HevcSampleEntryRetag.inspect(url: staged), .none, "no hev1 entry is left")
    let playable = try await DerivedVideoCache.playsInAVFoundation(staged)
    XCTAssertTrue(playable, "the extension's player can take it")
    XCTAssertEqual(try Data(contentsOf: project.appendingPathComponent(file)), original)
    let other = try await publishedVideoScene(type: "video")
    let plain = exchange.appendingPathComponent(other.projectPath).deletingLastPathComponent()
      .appendingPathComponent(try XCTUnwrap(other.nativeVideoFile))
    XCTAssertEqual(try Data(contentsOf: plain), Data("bytes".utf8), "anything else is staged as it is")
  }

  /// A video whose file is not a regular file inside its project is still published as a video, with
  /// no file: the extension holds it and says the clip is missing, and no scene engine takes it over.
  @MainActor
  func testAMediaFileThatIsNotARegularFileInsideTheProjectIsPublishedAsAVideoWithNoFile() async throws {
    let missing = try await publishedVideoScene(type: "video", makeFile: false)
    XCTAssertEqual(missing.plainVideo, true)
    XCTAssertNil(missing.nativeVideoFile)
    let folder = project.appendingPathComponent("sub", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: folder.appendingPathComponent("a.txt"))
    let directory = try await publishedVideoScene(
      type: "video", file: "sub", makeFile: false)
    XCTAssertEqual(directory.plainVideo, true)
    XCTAssertNil(directory.nativeVideoFile, "a folder is not a clip")
    let outside = try await publishedVideoScene(
      type: "video", file: "../escape.mp4", makeFile: false)
    XCTAssertEqual(outside.plainVideo, true)
    XCTAssertNil(outside.nativeVideoFile)
  }

  /// Scenes and web pages publish the current effective render scale (carrying battery/Low Power/heat
  /// reductions) and web pages publish the resolved lowercase BCP-47 language; plain videos omit both.
  /// Changing effective render scale or language republishes a new configuration revision.
  @MainActor
  func testPublishedScenesCarryEffectiveRenderScaleAndWebLanguageAndRepublishOnChange() async throws {
    try Data(#"{"type":"scene","title":"t","file":"scene.pkg"}"#.utf8).write(
      to: project.appendingPathComponent("project.json"))
    var record = scene()
    record.displayId = 1
    var currentScale = 0.75
    var currentLanguage = "zh-Hans"
    var contentRev: UInt64 = 0
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" },
      contentRevision: { contentRev },
      renderScale: { currentScale },
      language: { currentLanguage })
    let responder = readinessResponder()
    defer { responder.cancel() }
    try await service.start()
    service.setEnabled(true)
    await waitFor("scene with render scale published") { service.isEnabled && !service.isBusy }
    let firstConfig = try publishedConfiguration()
    let firstScene = try XCTUnwrap(firstConfig.scenes.first)
    XCTAssertEqual(firstScene.renderScale, 0.75)
    XCTAssertEqual(firstScene.effectiveRenderScale, 0.75)
    XCTAssertNil(firstScene.language, "scenes carry no web language key")

    // Effective render scale drops under thermal/battery reduction (clamped to 0.25...1.0).
    currentScale = 0.1
    service.refresh()
    await waitFor("updated render scale published") {
      !service.isBusy && (try? self.publishedConfiguration().revision) != firstConfig.revision
    }
    let loweredScene = try XCTUnwrap(try publishedConfiguration().scenes.first)
    XCTAssertEqual(loweredScene.renderScale, 0.25)
    XCTAssertEqual(loweredScene.effectiveRenderScale, 0.25)

    // Web wallpaper carries both effective render scale and normalized app language.
    try Data(#"{"type":"web","title":"t","file":"index.html"}"#.utf8).write(
      to: project.appendingPathComponent("project.json"))
    try Data("<html></html>".utf8).write(to: project.appendingPathComponent("index.html"))
    contentRev += 1
    currentScale = 0.5
    service.refresh()
    await waitFor("web scene published") {
      !service.isBusy && (try? self.publishedConfiguration().scenes.first?.webEntryFile) == "index.html"
    }
    let webConfig = try publishedConfiguration()
    let webScene = try XCTUnwrap(webConfig.scenes.first)
    XCTAssertEqual(webScene.renderScale, 0.5)
    XCTAssertEqual(webScene.language, "zh-cn")

    // Changing app language republishes web configuration with the new normalized tag.
    currentLanguage = "ja"
    service.refresh()
    await waitFor("updated web language published") {
      !service.isBusy && (try? self.publishedConfiguration().revision) != webConfig.revision
    }
    XCTAssertEqual(try publishedConfiguration().scenes.first?.language, "ja-jp")

    // Plain video omits renderScale and language.
    try Data(#"{"type":"video","title":"t","file":"a.mp4"}"#.utf8).write(
      to: project.appendingPathComponent("project.json"))
    contentRev += 1
    service.refresh()
    await waitFor("video scene published") {
      !service.isBusy && (try? self.publishedConfiguration().scenes.first?.plainVideo) == true
    }
    let videoScene = try XCTUnwrap(try publishedConfiguration().scenes.first)
    XCTAssertNil(videoScene.renderScale)
    XCTAssertNil(videoScene.language)
    try await service.shutdown()
  }

  /// Reproduces #343 Part A: a transient placeholder display that vanished can leave revisioned
  /// extension entries across multiple Spaces in `Index.plist` with no entry in the live journal.
  /// Shutdown must recover those orphans so desktop poster restoration succeeds instead of failing
  /// with `.nativeProviderPending`.
  @MainActor
  func testShutdownRecoversOrphanedVanishedDisplaySpaceEntriesBeforeDesktopRestoration() async throws {
    let posters = root.appendingPathComponent("Posters", isDirectory: true)
    let originalPicture = root.appendingPathComponent("user-wallpaper.png")
    try Data("original".utf8).write(to: originalPicture)

    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" })
    let responder = readinessResponder()
    defer { responder.cancel() }

    try await service.start()

    // Install a desktop poster before lock-screen activation, matching a real session.
    let target = DesktopPictureTarget(display: "1", space: "space-a")
    let workspace = StoreBackedDesktopWorkspace(
      storeURL: store,
      pictures: [target: DesktopPicture(url: originalPicture, scaling: 0, allowClipping: false, fill: [0, 0, 0, 1])])
    let ledger = try DesktopWallpaperLedger(folder: posters, workspace: workspace)
    try await ledger.apply(image: Data("poster-frame".utf8), target: target)
    let sync = try DesktopWallpaperSync(
      folder: posters, workspace: workspace, surfaces: { [] }, frameCenter: NotificationCenter(),
      settleDelays: [])
    XCTAssertTrue(DesktopWallpaperLedger.needsRecovery(in: posters))

    service.setEnabled(true)
    await waitFor("lock screen active on external display") { service.isEnabled && !service.isBusy }

    // Inject orphaned revisioned Desktop entries for a vanished placeholder display across 8 Spaces
    // that is absent from both the live journal and archive.
    var mutated = try XCTUnwrap(
      PropertyListSerialization.propertyList(from: Data(contentsOf: store), format: nil) as? [String: Any])
    var spaces = try XCTUnwrap(mutated["Spaces"] as? [String: Any])
    let orphan: [String: Any] = [
      "Content": [
        "Choices": [[
          "Provider": LockScreenConfiguration.extensionIdentifier,
          "Configuration": Data("current:vanished-placeholder-rev".utf8),
          "Files": [String](),
        ]],
        "Shuffle": "$null",
      ],
      "LastSet": Date(timeIntervalSince1970: 2),
    ]
    for index in 1...8 {
      let spaceID = "space-\(index)"
      var space = (spaces[spaceID] as? [String: Any]) ?? [
        "Default": node("aerial-\(index)"),
        "Displays": [String: Any](),
      ]
      var spaceDisplays = (space["Displays"] as? [String: Any]) ?? [:]
      spaceDisplays["vanished-placeholder-4"] = [
        "Type": "individual",
        "Desktop": orphan,
        "Idle": choice("aerial-idle-\(index)"),
      ]
      space["Displays"] = spaceDisplays
      spaces[spaceID] = space
    }
    mutated["Spaces"] = spaces
    try write(mutated)

    // Quit must clean up the vanished display's orphaned entries so desktop restoration succeeds.
    try await service.shutdown {
      try await sync.restoreForTermination(wait: {})
    }

    let restoredBytes = try Data(contentsOf: store)
    XCTAssertFalse(try DesktopWallpaperStoreRestoration.containsNativeDesktop(in: restoredBytes))
    let restoredRoot = try XCTUnwrap(
      PropertyListSerialization.propertyList(from: restoredBytes, format: nil) as? [String: Any])
    let restoredSpaces = try XCTUnwrap(restoredRoot["Spaces"] as? [String: [String: Any]])
    for index in 1...8 {
      let displays = try XCTUnwrap(restoredSpaces["space-\(index)"]?["Displays"] as? [String: [String: Any]])
      let vanished = try XCTUnwrap(displays["vanished-placeholder-4"])
      let desktopChoices = ((vanished["Desktop"] as? [String: Any])?["Content"] as? [String: Any])?["Choices"]
        as? [[String: Any]]
      XCTAssertEqual(desktopChoices?.first?["Provider"] as? String, "aerial-\(index)-desktop")
    }
    XCTAssertEqual(workspace.pictures[target]?.url, originalPicture)
    XCTAssertFalse(DesktopWallpaperLedger.needsRecovery(in: posters))
  }

  /// Disabling Animate lock screen while keeping the screen saver on hands the desktop back to
  /// poster sync; any orphaned revisioned Desktop selections from a vanished display must be
  /// recovered so poster sync does not keep failing with `.nativeProviderPending`.
  @MainActor
  func testDisablingLockScreenWhileScreenSaverStaysOnRecoversOrphanedDesktopEntries() async throws {
    var record = scene()
    record.displayId = 1
    let service = LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { [record] },
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" })
    let responder = readinessResponder()
    defer { responder.cancel() }

    try await service.start()
    service.setEnabled(true)
    service.setScreenSaverEnabled(true)
    await waitFor("both native modes active") { service.isEnabled && service.screenSaverEnabled && !service.isBusy }

    var mutated = try XCTUnwrap(
      PropertyListSerialization.propertyList(from: Data(contentsOf: store), format: nil) as? [String: Any])
    var spaces = try XCTUnwrap(mutated["Spaces"] as? [String: Any])
    let orphan: [String: Any] = [
      "Content": [
        "Choices": [[
          "Provider": LockScreenConfiguration.extensionIdentifier,
          "Configuration": Data("current:vanished-placeholder-rev".utf8),
          "Files": [String](),
        ]],
        "Shuffle": "$null",
      ],
      "LastSet": Date(timeIntervalSince1970: 2),
    ]
    var space = try XCTUnwrap(spaces["space-a"] as? [String: Any])
    var spaceDisplays = try XCTUnwrap(space["Displays"] as? [String: Any])
    spaceDisplays["vanished-placeholder-4"] = [
      "Type": "individual",
      "Desktop": orphan,
      "Idle": choice("vanished-idle"),
    ]
    space["Displays"] = spaceDisplays
    spaces["space-a"] = space
    mutated["Spaces"] = spaces
    try write(mutated)

    service.setEnabled(false)
    await waitFor("lock screen disabled with screen saver retained") { !service.isBusy && !service.isEnabled }

    XCTAssertTrue(service.screenSaverEnabled)
    XCTAssertEqual(try selectedProvider("Idle"), LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(try selectedProvider("Desktop"), "display-one-desktop")
    XCTAssertFalse(
      try DesktopWallpaperStoreRestoration.containsNativeDesktop(in: Data(contentsOf: store)),
      "Handing the desktop back must leave no orphaned revisioned Desktop entry behind")
    try await service.shutdown()
  }
}

@MainActor
private final class StoreBackedDesktopWorkspace: DesktopPictureWorkspace {
  let storeURL: URL
  var pictures: [DesktopPictureTarget: DesktopPicture]

  init(storeURL: URL, pictures: [DesktopPictureTarget: DesktopPicture]) {
    self.storeURL = storeURL
    self.pictures = pictures
  }

  func targets() -> [DesktopPictureTarget] {
    pictures.keys.sorted { ($0.display + ($0.space ?? "")) < ($1.display + ($1.space ?? "")) }
  }

  func currentPicture(target: DesktopPictureTarget) -> DesktopPicture? { pictures[target] }

  func setPicture(_ picture: DesktopPicture, target: DesktopPictureTarget) async throws {
    pictures[target] = picture
  }

  func referencedPictureURLs(targets: [DesktopPictureTarget]) -> Set<URL> {
    Set(pictures.values.map(\.url))
  }

  func storeContents() throws -> Data? {
    guard FileManager.default.fileExists(atPath: storeURL.path) else { return nil }
    return try Data(contentsOf: storeURL)
  }

  func replaceStore(_ data: Data, expected: Data) throws {
    try data.write(to: storeURL, options: .atomic)
  }
}
