import Foundation
import XCTest

@testable import WallpaperMachine

/// Which scenes each mode shows, and on which displays, through whole updates of the unchanged
/// service: the lock screen shows a wallpaper of its own only on displays the desktop has a scene
/// on, while the screen saver shows one wherever that wallpaper has a scene and, with sources per
/// display, finds its displays among the desktop's and the online ones or, with no list of online
/// displays and no desktop scene, among those its own wallpapers name; a desktop that fails to load
/// is the lock screen's failure, and the screen saver's only where it follows the desktop on every
/// display; a screen saver showing wallpapers of its own alone stages nothing of the desktop; and an
/// update fetches each wallpaper once unless a fetch of it fails, however many displays and modes
/// choose it.
final class LockScreenModeScenesTests: XCTestCase {
  /// The desktop, the online displays, the modes switched on and the wallpapers they choose, and
  /// what the update that switches those modes on publishes.
  private struct Row {
    let name: String
    /// The displays the desktop shows its wallpaper, `d`, on; nil when it fails to load.
    var desktop: [UInt32]? = [1]
    /// The displays the service can list as online; nil when it has no list.
    var online: [UInt32]?
    /// The sources of each mode switched on; nil leaves a mode off.
    var lockScreen: LockScreenModeSources?
    var screenSaver: LockScreenModeSources?
    /// The displays each wallpaper a mode can choose has a scene on.
    var wallpapers: [String: [UInt32]] = ["w1": [1, 2]]
    /// What the first publication shows; nil when nothing is published.
    let shown: Shown?
    /// Each mode's error once the update is done: the lock screen's, then the screen saver's.
    var errors: [String?] = [nil, nil]
  }

  /// The scenes of a publication, each as `wallpaper@display`: the desktop's, and each mode's own.
  private struct Shown: Equatable {
    var desktop: [String]
    var lockScreen: [String]?
    var screenSaver: [String]?
  }

  /// What one update asks of the desktop and the wallpapers, once a row's activation is done.
  private struct AskRow {
    let row: Row
    let desktopAsked: Int
    let fetched: [String]
  }

  /// The desktop and the wallpapers of a row, what the service asks of them and what it publishes.
  /// The desktop's scenes come from a project of their own, the wallpapers' from the fixture's.
  @MainActor
  private final class World {
    static let desktopProject = Data(#"{"type":"video","title":"desktop","file":"a.mp4"}"#.utf8)
    let fixture: LockScreenServiceFixture
    let row: Row
    private(set) var desktopAsked = 0
    private(set) var fetched: [String] = []
    private(set) var publications: [LockScreenConfiguration] = []
    private var desktopFolder: URL { fixture.root.appendingPathComponent("Desktop", isDirectory: true) }

    init(_ fixture: LockScreenServiceFixture, _ row: Row) throws {
      self.fixture = fixture
      self.row = row
      try FileManager.default.createDirectory(at: desktopFolder, withIntermediateDirectories: true)
      try Self.desktopProject.write(to: desktopFolder.appendingPathComponent("project.json"))
      try Data([0x01]).write(to: desktopFolder.appendingPathComponent("a.mp4"))
    }

    func desktop() throws -> [BridgeLockScreenScene] {
      desktopAsked += 1
      guard let displays = row.desktop else { throw CocoaError(.fileReadNoSuchFile) }
      return displays.map { scene("d", on: $0) }
    }

    func scenes(of wallpaper: String) -> [BridgeLockScreenScene] {
      fetched.append(wallpaper)
      return (row.wallpapers[wallpaper] ?? []).map { scene(wallpaper, on: $0) }
    }

    func persist(_ data: Data, to url: URL) throws {
      try data.write(to: url, options: .atomic)
      publications.append(try JSONDecoder().decode(LockScreenConfiguration.self, from: data))
    }

    func forgetAsks() {
      desktopAsked = 0
      fetched.removeAll()
    }

    /// Whether the exchange holds a revision of the desktop's project.
    func stagedDesktop() throws -> Bool {
      let revisions = fixture.exchange.appendingPathComponent("revisions", isDirectory: true)
      return try FileManager.default.contentsOfDirectory(at: revisions, includingPropertiesForKeys: nil).contains {
        (try? Data(contentsOf: $0.appendingPathComponent("project.json"))) == Self.desktopProject
      }
    }

    private func scene(_ wallpaper: String, on display: UInt32) -> BridgeLockScreenScene {
      var scene = fixture.scene()
      scene.displayId = display
      scene.wallpaperId = wallpaper
      scene.title = wallpaper
      if wallpaper == "d" {
        scene.projectPath = desktopFolder.appendingPathComponent("project.json").path
        scene.assetsPath = desktopFolder.path
      }
      return scene
    }
  }

  /// What each mode shows of the desktop's scenes and of the wallpapers its sources choose, and on
  /// which displays, in the first publication of the update that switches the modes on, and each
  /// mode's error once that update is done.
  @MainActor
  func testEachModeShowsTheScenesItsSourcesChoose() async throws {
    let failure = CocoaError(.fileReadNoSuchFile).localizedDescription
    let followsDesktop = LockScreenModeSources()
    let ownWallpaper = LockScreenModeSources(allDisplays: .wallpaper("w1"))
    let rows = [
      Row(name: "the lock screen following the desktop", lockScreen: followsDesktop,
        shown: Shown(desktop: ["d@1"])),
      Row(name: "the lock screen's own wallpaper, only on the desktop's displays", lockScreen: ownWallpaper,
        shown: Shown(desktop: ["d@1"], lockScreen: ["w1@1"])),
      Row(name: "the lock screen's own wallpaper, with no desktop scene to show it on", desktop: [],
        lockScreen: ownWallpaper, shown: nil),
      Row(name: "the lock screen per display, the desktop's scene where it follows the desktop", desktop: [1, 2],
        lockScreen: Self.perDisplay(["one": .wallpaper("w1")]),
        shown: Shown(desktop: ["d@1", "d@2"], lockScreen: ["w1@1", "d@2"])),
      Row(name: "the lock screen per display, nothing where its wallpaper has no scene", desktop: [1, 2],
        lockScreen: Self.perDisplay(["two": .wallpaper("w2")]), wallpapers: ["w2": [1]],
        shown: Shown(desktop: ["d@1", "d@2"], lockScreen: ["d@1"])),
      Row(name: "the screen saver's own wallpaper, wherever it has a scene and without the desktop's",
        screenSaver: ownWallpaper, shown: Shown(desktop: [], screenSaver: ["w1@1", "w1@2"])),
      Row(name: "the screen saver's own wallpaper beside the lock screen, which keeps the desktop's",
        lockScreen: followsDesktop, screenSaver: ownWallpaper,
        shown: Shown(desktop: ["d@1"], screenSaver: ["w1@1", "w1@2"])),
      Row(name: "the screen saver following the desktop", screenSaver: followsDesktop, shown: Shown(desktop: ["d@1"])),
      Row(name: "the screen saver per display, on the desktop's and the online displays", online: [1, 2, 3],
        screenSaver: Self.perDisplay(["two": .wallpaper("w1")]), wallpapers: ["w1": [1, 2, 3]],
        shown: Shown(desktop: [], screenSaver: ["d@1", "w1@2"])),
      Row(name: "the screen saver per display, on the displays its wallpapers name", desktop: [],
        screenSaver: Self.perDisplay(["one": .wallpaper("w1"), "two": .wallpaper("w2")]),
        wallpapers: ["w1": [1], "w2": [2, 3]], shown: Shown(desktop: [], screenSaver: ["w1@1", "w2@2"])),
      Row(name: "the screen saver per display, on no display with an empty online list", desktop: [], online: [],
        screenSaver: Self.perDisplay(["one": .wallpaper("w1")]), shown: nil),
      Row(name: "the screen saver per display, following the desktop on every display", online: [1, 2],
        screenSaver: Self.perDisplay(["one": .sameAsDesktop]), shown: Shown(desktop: ["d@1"])),
      Row(name: "a desktop that fails to load, the lock screen's failure", desktop: nil, lockScreen: followsDesktop,
        shown: nil, errors: [failure, nil]),
      Row(name: "a desktop that fails to load, the screen saver's where it follows the desktop", desktop: nil,
        screenSaver: followsDesktop, shown: nil, errors: [nil, failure]),
      Row(name: "a desktop that fails to load, the screen saver's where it follows it on every display",
        desktop: nil, online: [1], screenSaver: Self.perDisplay(["one": .sameAsDesktop]), shown: nil,
        errors: [nil, failure]),
      Row(name: "a desktop that fails to load, not the screen saver's where a display has its own wallpaper",
        desktop: nil, online: [1], lockScreen: followsDesktop, screenSaver: Self.perDisplay(["one": .wallpaper("w1")]),
        shown: Shown(desktop: [], screenSaver: ["w1@1"]), errors: [failure, nil]),
    ]
    for row in rows {
      try await withWorld(row) { world, service in
        XCTAssertEqual(world.publications.first.map(Self.shown), row.shown, row.name)
        XCTAssertEqual([service.errorMessage, service.screenSaverError], row.errors, row.name)
      }
    }
  }

  /// A screen saver that shows wallpapers of its own while the lock screen is off stages nothing of
  /// the desktop, as it publishes nothing of it; beside the lock screen the desktop's scenes are
  /// staged and published with the screen saver's.
  @MainActor
  func testAScreenSaverShowingAloneStagesNothingOfTheDesktop() async throws {
    let screenSaver = Self.perDisplay(["one": .wallpaper("w1"), "two": .wallpaper("w1")])
    let rows = [
      Row(name: "the screen saver alone", online: [1, 2], screenSaver: screenSaver,
        shown: Shown(desktop: [], screenSaver: ["w1@1", "w1@2"])),
      Row(name: "the screen saver beside the lock screen", online: [1, 2], lockScreen: LockScreenModeSources(),
        screenSaver: screenSaver, shown: Shown(desktop: ["d@1"], screenSaver: ["w1@1", "w1@2"])),
    ]
    for row in rows {
      try await withWorld(row) { world, _ in
        XCTAssertEqual(world.publications.first.map(Self.shown), row.shown, row.name)
        XCTAssertEqual(try world.stagedDesktop(), row.lockScreen != nil, row.name)
      }
    }
  }

  /// An update fetches the scenes of each wallpaper once unless a fetch of them fails, whichever
  /// displays and modes choose it and when the screen saver also looks in it for its displays, and
  /// asks for the desktop's scenes only when a mode can follow the desktop: counted over one
  /// monitor tick once the activation is done.
  @MainActor
  func testAnUpdateFetchesEachWallpaperOnce() async throws {
    let rows = [
      AskRow(
        row: Row(name: "both modes on two displays, with one wallpaper", desktop: [1, 2],
          lockScreen: Self.perDisplay(["one": .wallpaper("w1"), "two": .wallpaper("w1")]),
          screenSaver: LockScreenModeSources(allDisplays: .wallpaper("w1")), shown: nil),
        desktopAsked: 1, fetched: ["w1"]),
      AskRow(
        row: Row(name: "the screen saver per display, on the displays its wallpaper names", desktop: [],
          screenSaver: Self.perDisplay(["one": .wallpaper("w1")]), shown: nil),
        desktopAsked: 1, fetched: ["w1"]),
      AskRow(
        row: Row(name: "the screen saver's own wallpaper on all displays",
          screenSaver: LockScreenModeSources(allDisplays: .wallpaper("w1")), shown: nil),
        desktopAsked: 0, fetched: ["w1"]),
    ]
    for ask in rows {
      try await withWorld(ask.row) { world, service in
        world.forgetAsks()
        try XCTUnwrap(world.fixture.timers.last).fire()
        await world.fixture.waitFor("a monitor tick") { !service.isBusy }
        guard !service.isBusy else { return }
        XCTAssertEqual(world.desktopAsked, ask.desktopAsked, ask.row.name)
        XCTAssertEqual(world.fetched, ask.fetched, ask.row.name)
      }
    }
  }

  /// Runs `row` on a fixture of its own, with a stand-in answering the extension's readiness files:
  /// starts the row's service, switches its modes on, waits for the update that does so and, only
  /// if that update finished, hands the row's world and the service to `body`. Whether the row
  /// passes or throws, the service is then shut down while the stand-in still answers, the
  /// stand-in stops, and the fixture is removed before the next row starts; the first failure is
  /// thrown.
  @MainActor
  private func withWorld(
    _ row: Row, _ body: @MainActor (World, LockScreenWallpaperService) async throws -> Void
  ) async throws {
    let fixture = try LockScreenServiceFixture(for: self)
    let responder = fixture.readinessResponder()
    var service: LockScreenWallpaperService?
    var failure: (any Error)?
    do {
      let world = try World(fixture, row)
      let rowService = try makeService(world)
      service = rowService
      try await start(rowService, switchingOn: row)
      await fixture.waitFor("the update") { !rowService.isBusy }
      if !rowService.isBusy { try await body(world, rowService) }
    } catch {
      failure = error
    }
    do { try await service?.shutdown() } catch { failure = failure ?? error }
    responder.cancel()
    _ = await responder.value
    if let failure {
      try? fixture.tearDown()
      throw failure
    }
    try fixture.tearDown()
  }

  /// Keeps the sources of `world`'s modes in the defaults and makes a service that shows its desktop
  /// and wallpapers on displays 1, 2 and 3, named `one`, `two` and `three`, publishing through it.
  @MainActor
  private func makeService(_ world: World) throws -> LockScreenWallpaperService {
    let fixture = world.fixture
    let encoder = JSONEncoder()
    if let sources = world.row.lockScreen {
      fixture.defaults.set(try encoder.encode(sources), forKey: LockScreenWallpaperService.lockScreenSourcesPreference)
    }
    if let sources = world.row.screenSaver {
      fixture.defaults.set(try encoder.encode(sources), forKey: LockScreenWallpaperService.screenSaverSourcesPreference)
    }
    return LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { try world.desktop() },
      wallpaperScenes: { world.scenes(of: $0) },
      selection: LockScreenWallpaperSelection(storeURL: fixture.store, journalURL: fixture.journal, reload: {}),
      exchange: fixture.exchange, defaults: fixture.defaults, scheduleMonitor: fixture.scheduleMonitor,
      displayUUID: { [1: "one", 2: "two", 3: "three"][$0] },
      onlineDisplayIDs: world.row.online.map { online in { online } },
      persistConfiguration: { try world.persist($1, to: $0) }, runningExtensionBundles: { [] },
      readinessTimeout: 0.5)
  }

  /// Starts `service` and switches on each mode `row` has sources for.
  @MainActor
  private func start(_ service: LockScreenWallpaperService, switchingOn row: Row) async throws {
    try await service.start()
    if row.lockScreen != nil { service.setEnabled(true) }
    if row.screenSaver != nil { service.setScreenSaverEnabled(true) }
  }

  private static func perDisplay(_ choices: [String: LockScreenSourceChoice]) -> LockScreenModeSources {
    LockScreenModeSources(usesPerDisplay: true, perDisplay: choices)
  }

  private static func shown(_ configuration: LockScreenConfiguration) -> Shown {
    let names = { (scenes: [LockScreenScene]) in scenes.map { "\($0.title)@\($0.displayID)" } }
    return Shown(
      desktop: names(configuration.scenes), lockScreen: configuration.lockScreenScenes.map(names),
      screenSaver: configuration.screenSaverScenes.map(names))
  }
}
