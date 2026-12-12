import CoreGraphics
import Darwin
import Foundation
import XCTest

@testable import WallpaperMachine

/// The world a `LockScreenWallpaperService` test publishes into: a temporary root holding the
/// WallpaperAgent store, the selection journal, the exchange and a video project; temporary
/// defaults; a throwaway `WALLPAPER_MACHINE_HOME`; monitor timers the test fires by hand; and a
/// stand-in that answers the extension's readiness files. Each suite owns one, made in its
/// `setUpWithError()` and torn down in its `tearDownWithError()`.
///
/// A copy of the setup `LockScreenWallpaperServiceTests` declares for itself, which moves onto this
/// fixture when that suite is split by area. A suite owns the fixture rather than inheriting it
/// because CodeScene's cohesion measure links tests only through members declared in their own file.
final class LockScreenServiceFixture {
  let root: URL
  let defaults: UserDefaults
  let defaultsSuite: String
  private(set) var timers: [Timer] = []
  var store: URL { root.appendingPathComponent("Index.plist") }
  var journal: URL { root.appendingPathComponent("journal.plist") }
  var exchange: URL { root.appendingPathComponent("Exchange") }
  var project: URL { root.appendingPathComponent("Project") }
  var home: URL { root.appendingPathComponent("Home") }
  private var previousHome: String?

  /// Sets the fixture up for `test`, in the order the service suite's own setup runs. A setup that
  /// throws undoes the steps it took: the suite never holds that fixture, so nothing tears it down.
  init(for test: XCTestCase) throws {
    (defaults, defaultsSuite) = try TemporaryDefaults.make(for: test)
    // Keep the system-temp alias in play so asset publication cannot regress
    // to subtracting differently resolved absolute path spellings.
    root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "lock-screen-service-tests-" + UUID().uuidString, isDirectory: true)
    var settingUp = true
    defer { if settingUp { try? FileManager.default.removeItem(at: root) } }
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: exchange, withIntermediateDirectories: true)
    // The managed user-asset store lives under the support root; every test that
    // publishes one has to land in a throwaway home, not the user's own.
    previousHome = ProcessInfo.processInfo.environment["WALLPAPER_MACHINE_HOME"]
    setenv("WALLPAPER_MACHINE_HOME", home.path, 1)
    defer { if settingUp { restoreHome() } }
    try Data(#"{"type":"video","title":"t","file":"a.mp4"}"#.utf8).write(
      to: project.appendingPathComponent("project.json"))
    try Data([0x00]).write(to: project.appendingPathComponent("a.mp4"))
    try write(fixture())
    settingUp = false
  }

  /// Undoes `init(for:)`, in the order the service suite's own teardown runs. Call it from the
  /// suite's `tearDownWithError()`: the temporary defaults go first, as a teardown block.
  func tearDown() throws {
    defer { restoreHome() }
    timers.forEach { $0.invalidate() }
    timers.removeAll()
    try FileManager.default.removeItem(at: root)
  }

  private func restoreHome() {
    if let previousHome {
      setenv("WALLPAPER_MACHINE_HOME", previousHome, 1)
    } else {
      unsetenv("WALLPAPER_MACHINE_HOME")
    }
  }

  @MainActor
  func scheduleMonitor(_ callback: @escaping @MainActor () -> Void) -> Timer {
    // A real Timer, deliberately never registered with a run loop.
    let timer = Timer(timeInterval: 2, repeats: true) { _ in
      MainActor.assumeIsolated { callback() }
    }
    timers.append(timer)
    return timer
  }

  func choice(_ name: String) -> [String: Any] {
    [
      "Content": [
        "Choices": [["Provider": name, "Configuration": Data(name.utf8), "Files": [String]()]],
        "Shuffle": "$null",
      ], "LastSet": Date(timeIntervalSince1970: 1),
    ]
  }
  func node(_ name: String) -> [String: Any] {
    [
      "Desktop": choice(name + "-desktop"), "Idle": choice(name + "-idle"), "Type": "individual",
      "Unrelated": name,
    ]
  }
  func fixture() -> [String: Any] {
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
  func write(_ value: [String: Any]) throws {
    try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0).write(
      to: store, options: .atomic)
  }

  func scene(propertiesJSON: String? = nil) -> BridgeLockScreenScene {
    BridgeLockScreenScene(
      displayId: CGMainDisplayID(), wallpaperId: "2001", title: "t",
      projectPath: project.appendingPathComponent("project.json").path,
      assetsPath: project.path, fps: 30, scalingMode: .fill, scalingFactor: 1,
      framing: .centered, propertiesJson: propertiesJSON, paused: false,
      engineOptions: nil, sceneQuality: nil, borderColor: nil)
  }

  /// The service most tests build: it publishes `scenes` on display "one" through this fixture's
  /// store, journal, exchange, defaults and hand-fired monitor, with an extension that needs no
  /// preparation and a notification that goes nowhere.
  @MainActor
  func makeService(
    scenes: @escaping () async throws -> [BridgeLockScreenScene],
    renderScale: @escaping @MainActor () -> Double = { 1.0 }, language: (@MainActor () -> String)? = nil
  ) -> LockScreenWallpaperService {
    LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: scenes,
      selection: LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {}),
      exchange: exchange, defaults: defaults, scheduleMonitor: scheduleMonitor,
      displayUUID: { _ in "one" }, renderScale: renderScale, language: language)
  }

  /// The managed store as the app writes it, isolated per test through
  /// `WALLPAPER_MACHINE_HOME`.
  @discardableResult
  func writeManagedAsset(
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
  func waitFor(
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
  func readinessResponder(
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

  func publishedConfiguration() throws -> LockScreenConfiguration {
    try JSONDecoder().decode(LockScreenConfiguration.self,
      from: Data(contentsOf: exchange.appendingPathComponent(LockScreenConfiguration.fileName)))
  }
}
