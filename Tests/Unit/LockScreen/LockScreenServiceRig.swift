import Foundation
import XCTest

@testable import WallpaperMachine

/// A `LockScreenWallpaperService` on display 1 of a `LockScreenServiceFixture`, with the closures
/// and hooks it is given answered by the rig: the renderer acknowledges each publication while
/// `answering`, the selection's reload throws `nextFailure` once and `failure` while it is set,
/// a scene read or reload can be held up for most of the wait for a first frame (`stalling`),
/// a test can step in before each read, registration, reload and hand-off (`before`), and every
/// durable step the service takes is written to `log` in the order it takes it.
@MainActor
final class LockScreenServiceRig {
  enum Mode { case lockScreen, screenSaver }

  let fixture: LockScreenServiceFixture
  let readinessTimeout: TimeInterval
  var record: BridgeLockScreenScene
  /// Thrown by every reload of the selection while it is set.
  var failure: Error?
  /// Thrown by the next reload of the selection only.
  var nextFailure: Error?
  var answering = true
  /// Writes the renderer's answer to a publication in place of `acknowledge(_:)`.
  var answer: ((LockScreenConfiguration) throws -> Void)?
  /// The renderer answers each publication as a process of its own, numbered from this one.
  var rendererProcess: Int32?
  /// Publications the renderer leaves unanswered before it answers again.
  var unanswered = 0
  /// The extension bundles the system reports running when a first frame never comes.
  var runningBundles: [URL] = []
  /// Holds the next scene read or selection reload up for three quarters of the wait for a first
  /// frame, then acknowledges what is published at that moment.
  var stalling = false
  /// Runs, with the step's name, before each read of the desktop's scenes (`scenes`), preparation
  /// of the extension (`prepare`), repair of its election (`enable`), reload of the selection
  /// (`reload`) and hand-off of the desktop (`beforeActivation`): a test can note the step there,
  /// hold it up or make it fail.
  var before: ((String) async throws -> Void)?
  private(set) var log: [String] = []
  private(set) var publications = 0
  private(set) var acknowledgedProcess: Int32?
  private(set) var watches: [Int32: @MainActor () -> Void] = [:]
  private(set) var service: LockScreenWallpaperService!

  init(_ fixture: LockScreenServiceFixture, readinessTimeout: TimeInterval = 1) {
    self.fixture = fixture
    self.readinessTimeout = readinessTimeout
    record = fixture.scene()
    record.displayId = 1
    service = LockScreenWallpaperService(
      prepareExtension: { [weak self] in try await self?.before?("prepare") },
      enableExtension: { [weak self] in try await self?.before?("enable") },
      notifyConfigurationChanged: { [weak self] in self?.notified() },
      scenes: { [weak self] in try await self?.readScenes() ?? [] },
      selection: LockScreenWallpaperSelection(
        storeURL: fixture.store, journalURL: fixture.journal,
        reload: { [weak self] in try await self?.reloaded() }),
      exchange: fixture.exchange, defaults: fixture.defaults, scheduleMonitor: fixture.scheduleMonitor,
      displayUUID: { [1: "one"][$0] },
      persistConfiguration: { [weak self] url, data in try self?.persisted(data, to: url) },
      runningExtensionBundles: { [weak self] in self?.runningBundles ?? [] }, readinessTimeout: readinessTimeout,
      watchProcessExit: { [weak self] pid, exited in
        self?.watches[pid] = exited
        return {}
      })
    service.beforeActivation = { [weak self] in
      self?.note("beforeActivation")
      try await self?.before?("beforeActivation")
    }
    service.afterDeactivation = { [weak self] in self?.note("afterDeactivation") }
  }

  /// Starts the service and switches `modes` on, then waits until both modes settle where asked.
  func start(_ modes: [Mode]) async throws {
    try await service.start()
    switchOn(modes)
    let lockScreen = modes.contains(.lockScreen)
    let screenSaver = modes.contains(.screenSaver)
    await fixture.waitFor("the committed modes") {
      !self.service.isBusy && self.service.isEnabled == lockScreen
        && self.service.screenSaverEnabled == screenSaver
    }
  }

  func switchOn(_ modes: [Mode]) {
    if modes.contains(.lockScreen) { service.setEnabled(true) }
    if modes.contains(.screenSaver) { service.setScreenSaverEnabled(true) }
  }

  func settle(_ what: String) async {
    await fixture.waitFor(what) { !self.service.isBusy }
  }

  /// Fires the monitor once and waits for what it started; true when that published anything.
  func tick() async throws -> Bool {
    let before = publications
    try XCTUnwrap(fixture.timers.last).fire()
    await settle("a monitor tick")
    return publications > before
  }

  /// Publishes another revision of the same wallpaper, as a change to its properties does.
  func changeWallpaper() {
    record.propertiesJson = #"{"speed":\#(publications)}"#
    service.refresh()
  }

  func note(_ step: String) {
    log.append(step)
  }

  func clearLog() {
    log.removeAll()
  }

  /// Writes the renderer's acknowledgement of `configuration` for each of its displays.
  func acknowledge(_ configuration: LockScreenConfiguration, as process: Int32? = nil) throws {
    acknowledgedProcess = process ?? rendererProcess.map { $0 + Int32(publications) }
    for scene in configuration.scenes {
      let readiness = LockScreenReadiness(
        revision: configuration.revision, displayID: scene.displayID, processID: acknowledgedProcess)
      try JSONEncoder().encode(readiness).write(
        to: fixture.exchange.appendingPathComponent(LockScreenReadiness.fileName(displayID: scene.displayID)),
        options: .atomic)
    }
  }

  /// Whether WallpaperAgent's store has the app's extension as display one's desktop choice.
  func ownsDisplayOne() throws -> Bool {
    let root = try XCTUnwrap(
      PropertyListSerialization.propertyList(from: Data(contentsOf: fixture.store), format: nil)
        as? [String: Any])
    let node = (root["Displays"] as? [String: Any])?["one"] as? [String: Any]
    let choices = ((node?["Desktop"] as? [String: Any])?["Content"] as? [String: Any])?["Choices"]
      as? [[String: Any]]
    return choices?.first?["Provider"] as? String == LockScreenConfiguration.extensionIdentifier
  }

  private func readScenes() async throws -> [BridgeLockScreenScene] {
    try await before?("scenes")
    try await stallIfAsked()
    return [record]
  }

  private func reloaded() async throws {
    note("reload")
    try await before?("reload")
    try await stallIfAsked()
    if let failure = nextFailure ?? failure {
      nextFailure = nil
      throw failure
    }
  }

  /// Notes a configuration as it is persisted, and whether its activation request came first.
  private func persisted(_ data: Data, to url: URL) throws {
    try data.write(to: url, options: .atomic)
    publications += 1
    let configuration = try JSONDecoder().decode(LockScreenConfiguration.self, from: data)
    let late = requestedRevision() == configuration.revision ? " after its request" : ""
    note("persist " + Self.describe(configuration) + late)
  }

  /// Checks that the activation request beside the configuration names its revision, and answers.
  private func notified() {
    do {
      let configuration = try fixture.publishedConfiguration()
      note(requestedRevision() == configuration.revision ? "notify" : "notify before the request")
      guard answering else { return }
      guard unanswered == 0 else {
        unanswered -= 1
        return
      }
      try (answer ?? { try self.acknowledge($0) })(configuration)
    } catch {
      XCTFail("notified without a readable configuration: \(error)")
    }
  }

  /// The revision the activation request in the exchange names, if there is one to read.
  private func requestedRevision() -> String? {
    let file = fixture.exchange.appendingPathComponent(LockScreenExtensionRequest.fileName)
    return (try? JSONDecoder().decode(LockScreenExtensionRequest.self, from: Data(contentsOf: file)))?.revision
  }

  private func stallIfAsked() async throws {
    guard stalling else { return }
    stalling = false
    try await Task.sleep(for: .seconds(readinessTimeout * 0.75))
    try acknowledge(fixture.publishedConfiguration())
  }

  private static func describe(_ configuration: LockScreenConfiguration) -> String {
    let modes = [configuration.lockScreenEnabled ? "lock" : nil, configuration.screenSaverEnabled ? "saver" : nil]
      .compactMap { $0 }.joined(separator: "+")
    return (modes.isEmpty ? "none" : modes) + (configuration.scenes.isEmpty ? " without scenes" : "")
  }
}
