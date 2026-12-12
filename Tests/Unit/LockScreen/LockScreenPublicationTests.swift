import Foundation
import XCTest

@testable import WallpaperMachine

/// Which updates publish, keep or give a mode back, through whole updates of the unchanged service.
/// Once the modes are on, a monitor tick that finds nothing new asks for the desktop's scenes once,
/// publishes nothing and never asks whether the displays are away. A change of the scenes, of a
/// staged file with the content revision, or of the modes asked for publishes again; a change that
/// stages the same files does not, nor does a file that changes after it while the content
/// revision stays; a choice that changes no scene publishes once more; and the extension is
/// prepared again only for a mode not yet shown. An update that finds everything as the lock
/// screen was last shown with still waits for a first frame the lock screen is owed. A display that
/// leaves is kept while the displays are away and dropped while they are awake; switching a mode
/// off, or its own wallpaper failing to load, gives back that mode alone before any display needs
/// its UUID, and a store race while a failed wallpaper's mode is given back is not retried; and a
/// mode with nothing of its own to show is published off.
final class LockScreenPublicationTests: XCTestCase {
  /// A change made once the modes are on, followed by the update it starts or by a monitor tick.
  private typealias Step = @MainActor (World, LockScreenWallpaperService) throws -> Void

  /// The modes switched on and what they show, the changes made once they are on, and what the
  /// updates after those changes publish and ask.
  private struct Row {
    let name: String
    /// The displays the desktop shows its wallpaper, `d`, on.
    var desktop: [UInt32] = [1]
    /// The sources of each mode switched on; nil leaves a mode off.
    var lockScreen: LockScreenModeSources? = LockScreenModeSources()
    var screenSaver: LockScreenModeSources?
    /// The displays each wallpaper has a scene on; one missing here fails to load.
    var wallpapers: [String: [UInt32]] = ["w1": [1, 2]]
    var steps: [Step] = []
    /// Each publication of the updates after the steps.
    let published: [Shown]
    /// How often those updates ask for the desktop's scenes, ask whether the displays are away,
    /// prepare the extension and hand the desktop back.
    var desktopAsked = 1
    var awayAsked = 0
    var prepared = 0
    var handedBack = 0
  }

  /// What a publication shows in each mode, each scene as `wallpaper@display`; nil for a mode it
  /// has off.
  private struct Shown: Equatable {
    var lockScreen: [String]?
    var screenSaver: [String]?
  }

  /// The desktop, the wallpapers and the displays of a row, which its steps change, what the service
  /// asks of them and publishes, and the renderer and the system store the service answers to. The
  /// desktop's scenes come from a project of their own, the wallpapers' from the fixture's.
  @MainActor
  private final class World {
    let fixture: LockScreenServiceFixture
    var desktop: [UInt32]
    var wallpapers: [String: [UInt32]]
    var uuids: [UInt32: String] = [1: "one", 2: "two"]
    var away = false
    var renderScale = 1.0
    var contentRevision: UInt64 = 0
    /// Whether the renderer answers each publication with a first frame on every display it shows.
    var answering = true
    /// Reloads of the selection still to fail, as one does while WallpaperAgent rewrites its store.
    var storeRaces = 0
    private(set) var desktopAsked = 0
    private(set) var awayAsked = 0
    private(set) var prepared = 0
    private(set) var handedBack = 0
    private(set) var publications: [LockScreenConfiguration] = []
    private var desktopFolder: URL { fixture.root.appendingPathComponent("Desktop", isDirectory: true) }

    init(_ fixture: LockScreenServiceFixture, _ row: Row) throws {
      self.fixture = fixture
      desktop = row.desktop
      wallpapers = row.wallpapers
      try FileManager.default.createDirectory(at: desktopFolder, withIntermediateDirectories: true)
      try Data(#"{"type":"video","title":"desktop","file":"a.mp4"}"#.utf8).write(
        to: desktopFolder.appendingPathComponent("project.json"))
      try Data([0x01]).write(to: desktopFolder.appendingPathComponent("a.mp4"))
    }

    func desktopScenes() -> [BridgeLockScreenScene] {
      desktopAsked += 1
      return desktop.map { scene("d", on: $0) }
    }

    func scenes(of wallpaper: String) throws -> [BridgeLockScreenScene] {
      guard let displays = wallpapers[wallpaper] else { throw CocoaError(.fileReadNoSuchFile) }
      return displays.map { scene(wallpaper, on: $0) }
    }

    func displaysAreAway() -> Bool {
      awayAsked += 1
      return away
    }

    func prepare() { prepared += 1 }

    func handBack() { handedBack += 1 }

    func persist(_ data: Data, to url: URL) throws {
      try data.write(to: url, options: .atomic)
      publications.append(try JSONDecoder().decode(LockScreenConfiguration.self, from: data))
    }

    /// Answers the publication just made as the lock-screen renderer does, while `answering`.
    func answer() {
      guard answering, let configuration = publications.last else { return }
      for scene in configuration.scenes {
        let readiness = LockScreenReadiness(revision: configuration.revision, displayID: scene.displayID)
        XCTAssertNoThrow(try JSONEncoder().encode(readiness).write(
          to: fixture.exchange.appendingPathComponent(LockScreenReadiness.fileName(displayID: scene.displayID)),
          options: .atomic))
      }
    }

    func reload() throws {
      guard storeRaces > 0 else { return }
      storeRaces -= 1
      throw LockScreenWallpaperFailure(message: "agent relaunching", reason: .transient)
    }

    /// Gives the desktop's video other contents, as an edit of the wallpaper on disk does.
    func changeDesktopVideo() throws {
      try Data([0x01, 0x02]).write(to: desktopFolder.appendingPathComponent("a.mp4"))
    }

    /// Forgets what switching the modes on asked and published, so that only the steps count.
    func forget() {
      desktopAsked = 0
      awayAsked = 0
      prepared = 0
      handedBack = 0
      publications.removeAll()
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

  /// With the lock screen showing the desktop, a tick that finds nothing new asks for the desktop's
  /// scenes once, publishes nothing and asks nothing else; a desktop on another display, a staged
  /// file that changed with the content revision, a mode switched on or a mode's own wallpaper on
  /// another display publishes again; a moved content revision or a render scale that the desktop's
  /// video does not use stages the same files and publishes nothing, and the ticks after it stage
  /// nothing, so a file that then changes without the content revision moving is not published;
  /// and a choice that changes no scene publishes once. The extension is prepared again only for a
  /// mode not yet shown.
  @MainActor
  func testAnUpdateAfterTheActivationPublishesOnlyWhatChanged() async throws {
    let unchanged: Step = { _, _ in }
    let lockScreen = Shown(lockScreen: ["d@1"])
    let both = Shown(lockScreen: ["d@1"], screenSaver: ["d@1"])
    let rows = [
      Row(name: "nothing changed", steps: [unchanged], published: []),
      Row(name: "the render scale changed, which a video does not use",
        steps: [{ world, _ in world.renderScale = 0.5 }], published: []),
      Row(name: "the content revision moved, the files did not", steps: [{ world, _ in world.contentRevision = 1 }],
        published: []),
      Row(
        name: "the content revision moved with the desktop's video",
        steps: [{ world, _ in
          try world.changeDesktopVideo()
          world.contentRevision = 1
        }], published: [lockScreen]),
      Row(
        name: "the content revision moved, then the desktop's video changed without it",
        steps: [{ world, _ in world.contentRevision = 1 }, { world, _ in try world.changeDesktopVideo() }],
        published: [], desktopAsked: 2),
      Row(name: "the desktop reached a second display", steps: [{ world, _ in world.desktop = [1, 2] }],
        published: [Shown(lockScreen: ["d@1", "d@2"])]),
      Row(
        name: "a choice per display that changes no scene, then nothing",
        steps: [{ _, service in service.setUsesPerDisplay(true, lockScreen: true) }, unchanged],
        published: [lockScreen], desktopAsked: 2),
      Row(name: "the screen saver switched on, following the desktop",
        steps: [{ _, service in service.setScreenSaverEnabled(true) }], published: [both], prepared: 1),
      Row(name: "the lock screen switched on beside the screen saver", lockScreen: nil,
        screenSaver: LockScreenModeSources(), steps: [{ _, service in service.setEnabled(true) }], published: [both],
        prepared: 1),
      Row(
        name: "the lock screen switched off and on again",
        steps: [{ _, service in service.setEnabled(false) }, { _, service in service.setEnabled(true) }],
        published: [Shown(), Shown(lockScreen: []), lockScreen], prepared: 1, handedBack: 1),
      Row(name: "the lock screen's own wallpaper reached a second display", desktop: [1, 2],
        lockScreen: Self.own("w1"), wallpapers: ["w1": [1]], steps: [{ world, _ in world.wallpapers["w1"] = [1, 2] }],
        published: [Shown(lockScreen: ["w1@1", "w1@2"])]),
      Row(name: "the screen saver's own wallpaper reached a second display", screenSaver: Self.own("w1"),
        wallpapers: ["w1": [1]], steps: [{ world, _ in world.wallpapers["w1"] = [1, 2] }],
        published: [Shown(lockScreen: ["d@1"], screenSaver: ["w1@1", "w1@2"])]),
    ]
    for row in rows { try await check(row) }
  }

  /// An update that finds everything as the lock screen was last shown with still waits for a first
  /// frame the lock screen is owed: the screen saver switched on and off again before the first
  /// frame of the publication that switched it on publishes the lock screen's scenes alone, and the
  /// lock screen shows once their first frame came.
  @MainActor
  func testAnUpdateThatFindsNothingNewWaitsForAFirstFrameStillOwed() async throws {
    let row = Row(
      name: "the screen saver switched on and off again before the next first frame",
      published: [Shown(lockScreen: ["d@1"], screenSaver: ["d@1"]), Shown(lockScreen: ["d@1"])],
      desktopAsked: 2, prepared: 1)
    try await withService(row) { world, service in
      world.answering = false
      service.setScreenSaverEnabled(true)
      await world.fixture.waitFor("the screen saver's publication") { !world.publications.isEmpty }
      world.answering = true
      service.setScreenSaverEnabled(false)
      await world.fixture.waitFor("the update") { !service.isBusy }
      Self.compare(world, row)
      XCTAssertTrue(service.isEnabled, row.name)
    }
  }

  /// A display a mode showed on that leaves is kept while the displays are away and dropped while
  /// they are awake, and only such a display has the service ask; one that showed nothing leaves
  /// without asking, and one still named that has no UUID yet publishes nothing.
  @MainActor
  func testADisplayThatLeftIsKeptOnlyWhileTheDisplaysAreAway() async throws {
    let leavesWhileAway: Step = { world, _ in
      world.desktop = [1]
      world.away = true
    }
    let rows = [
      Row(name: "a display left while the displays are away", desktop: [1, 2], steps: [leavesWhileAway],
        published: [], awayAsked: 1),
      Row(name: "a display left while the displays are awake", desktop: [1, 2],
        steps: [{ world, _ in world.desktop = [1] }], published: [Shown(lockScreen: ["d@1"])], awayAsked: 1),
      Row(name: "a display that showed nothing left while the displays are away", desktop: [1, 2],
        lockScreen: LockScreenModeSources(usesPerDisplay: true, perDisplay: ["two": .wallpaper("w2")]),
        wallpapers: ["w2": [1]], steps: [leavesWhileAway], published: [Shown(lockScreen: ["d@1"])]),
      Row(
        name: "a display left the screen saver while the displays are away", lockScreen: nil,
        screenSaver: Self.own("w1"),
        steps: [{ world, _ in
          world.wallpapers["w1"] = [1]
          world.away = true
        }], published: [], desktopAsked: 0, awayAsked: 1),
      Row(name: "a display still named has no UUID yet", desktop: [1, 2], steps: [{ world, _ in world.uuids[2] = nil }],
        published: []),
    ]
    for row in rows { try await check(row) }
  }

  /// Switching a mode off, or its own wallpaper failing to load, publishes the committed scenes with
  /// that mode alone off, even while a display has no UUID, and hands the desktop back only for the
  /// lock screen; a wallpaper that fails on one display takes its whole mode off, scenes it found on
  /// the others included; with no mode left on, the published scenes are then cleared; and a store
  /// race while a failed wallpaper's mode is given back is not left for a later attempt: the
  /// published scenes are cleared and the desktop handed back.
  @MainActor
  func testAModeSwitchedOffIsGivenBackAlone() async throws {
    let saver = Self.own("w1")
    let lockScreen = Shown(lockScreen: ["d@1", "d@2"])
    let screenSaver = Shown(screenSaver: ["w1@1", "w1@2"])
    let rows = [
      Row(name: "the screen saver switched off", desktop: [1, 2], screenSaver: saver,
        steps: [{ _, service in service.setScreenSaverEnabled(false) }], published: [lockScreen]),
      Row(name: "the lock screen switched off", desktop: [1, 2], screenSaver: saver,
        steps: [{ _, service in service.setEnabled(false) }], published: [screenSaver], desktopAsked: 0, handedBack: 1),
      Row(name: "the screen saver's wallpaper failed to load", desktop: [1, 2], screenSaver: saver,
        steps: [{ world, _ in world.wallpapers["w1"] = nil }], published: [lockScreen]),
      Row(
        name: "a store race while the screen saver's failed wallpaper is given back", desktop: [1, 2],
        screenSaver: saver,
        steps: [{ world, _ in
          world.wallpapers["w1"] = nil
          world.storeRaces = 1
        }], published: [lockScreen, Shown(lockScreen: [])], handedBack: 1),
      Row(name: "the screen saver's wallpaper on one display failed to load", desktop: [1, 2],
        screenSaver: LockScreenModeSources(usesPerDisplay: true, perDisplay: ["two": .wallpaper("w1")]),
        steps: [{ world, _ in world.wallpapers["w1"] = nil }], published: [lockScreen]),
      Row(name: "the lock screen's wallpaper on one display failed to load, with no other mode on", desktop: [1, 2],
        lockScreen: LockScreenModeSources(usesPerDisplay: true, perDisplay: ["two": .wallpaper("w1")]),
        steps: [{ world, _ in world.wallpapers["w1"] = nil }], published: [Shown()], handedBack: 1),
      Row(
        name: "the screen saver switched off while a display has no UUID", desktop: [1, 2], screenSaver: saver,
        steps: [{ world, service in
          world.uuids[2] = nil
          service.setScreenSaverEnabled(false)
        }], published: [lockScreen]),
      Row(
        name: "the lock screen switched off while a display has no UUID", desktop: [1, 2], screenSaver: saver,
        steps: [{ world, service in
          world.uuids[2] = nil
          service.setEnabled(false)
        }], published: [screenSaver], desktopAsked: 0, handedBack: 1),
      Row(name: "the lock screen switched off with no other mode on",
        steps: [{ _, service in service.setEnabled(false) }], published: [Shown(), Shown(lockScreen: [])],
        desktopAsked: 0, handedBack: 1),
    ]
    for row in rows { try await check(row) }
  }

  /// A mode given back by an update that then waits for a display's UUID is published again once
  /// its cause is gone and the display has its UUID, although the scenes are then those the last
  /// completed update showed: the lock screen's or the screen saver's own wallpaper that failed to
  /// load and loads again, and the lock screen switched off and on again. The extension is
  /// prepared again for the mode shown again.
  @MainActor
  func testAModeGivenBackComesBackOnceItsCauseIsGone() async throws {
    let failsWhileTwoHasNoUUID: Step = { world, _ in
      world.wallpapers["w1"] = nil
      world.uuids[2] = nil
    }
    let loadsOnceTwoHasItsUUID: Step = { world, _ in
      world.wallpapers["w1"] = [1, 2]
      world.uuids[2] = "two"
    }
    let rows = [
      Row(
        name: "the lock screen's wallpaper failed to load while a display had no UUID, then both came back",
        desktop: [1, 2], lockScreen: Self.own("w1"), screenSaver: LockScreenModeSources(),
        steps: [failsWhileTwoHasNoUUID, loadsOnceTwoHasItsUUID],
        published: [
          Shown(screenSaver: ["d@1", "d@2"]), Shown(lockScreen: ["w1@1", "w1@2"], screenSaver: ["d@1", "d@2"]),
        ], desktopAsked: 2, prepared: 1, handedBack: 1),
      Row(
        name: "the screen saver's wallpaper failed to load while a display had no UUID, then both came back",
        desktop: [1, 2], screenSaver: Self.own("w1"), steps: [failsWhileTwoHasNoUUID, loadsOnceTwoHasItsUUID],
        published: [
          Shown(lockScreen: ["d@1", "d@2"]), Shown(lockScreen: ["d@1", "d@2"], screenSaver: ["w1@1", "w1@2"]),
        ], desktopAsked: 2, prepared: 1),
      Row(
        name: "the lock screen switched off and on again while a display had no UUID, which it then got",
        desktop: [1, 2], screenSaver: Self.own("w1"),
        steps: [
          { world, service in
            world.uuids[2] = nil
            service.setEnabled(false)
          },
          { _, service in service.setEnabled(true) },
          { world, _ in world.uuids[2] = "two" },
        ],
        published: [
          Shown(screenSaver: ["w1@1", "w1@2"]), Shown(lockScreen: ["d@1", "d@2"], screenSaver: ["w1@1", "w1@2"]),
        ], desktopAsked: 2, prepared: 1, handedBack: 1),
    ]
    for row in rows { try await check(row) }
  }

  /// A mode whose own wallpaper has no scene where that mode may show is published off: the lock
  /// screen beside a screen saver switched on, which alone has the extension prepared, and a screen
  /// saver switched on beside the lock screen, which publishes nothing new.
  @MainActor
  func testAModeWithNothingOfItsOwnToShowIsPublishedOff() async throws {
    let rows = [
      Row(name: "the lock screen's own wallpaper, with no scene on the desktop's display", lockScreen: Self.own("w2"),
        wallpapers: ["w2": [2]], steps: [{ _, service in service.setScreenSaverEnabled(true) }],
        published: [Shown(screenSaver: ["d@1"])], prepared: 1),
      Row(
        name: "the screen saver's own wallpaper, with no scene", wallpapers: ["w1": []],
        steps: [{ _, service in
          service.setSource(.wallpaper("w1"), lockScreen: false)
          service.setScreenSaverEnabled(true)
        }], published: []),
    ]
    for row in rows { try await check(row) }
  }

  /// Makes each change of `row`'s steps once its modes are on and waits for the update it starts,
  /// or fires the monitor for one, and compares what those updates published and asked.
  @MainActor
  private func check(_ row: Row) async throws {
    try await withService(row) { world, service in
      for step in row.steps {
        try step(world, service)
        if let monitor = world.fixture.timers.last, monitor.isValid { monitor.fire() }
        await world.fixture.waitFor("the update") { !service.isBusy }
      }
      Self.compare(world, row)
    }
  }

  /// Runs `body` on a fixture of its own, once `row`'s modes are switched on and that update is
  /// done, with what it asked and published forgotten. The fixture is removed before the next row
  /// starts, whether the row passes or throws.
  @MainActor
  private func withService(
    _ row: Row, _ body: @MainActor (World, LockScreenWallpaperService) async throws -> Void
  ) async throws {
    let fixture = try LockScreenServiceFixture(for: self)
    do {
      let world = try World(fixture, row)
      let service = try await startService(world, row)
      await fixture.waitFor("the activation") { !service.isBusy }
      world.forget()
      try await body(world, service)
    } catch {
      try? fixture.tearDown()
      throw error
    }
    try fixture.tearDown()
  }

  /// Compares what the updates after the activation published and asked with what `row` expects.
  @MainActor
  private static func compare(_ world: World, _ row: Row) {
    XCTAssertEqual(world.publications.map(shown), row.published, row.name)
    XCTAssertEqual(
      [world.desktopAsked, world.awayAsked, world.prepared, world.handedBack],
      [row.desktopAsked, row.awayAsked, row.prepared, row.handedBack], row.name)
  }

  /// Keeps the sources of `row`'s modes in the defaults, starts a service that shows `world`'s
  /// desktop and wallpapers on the displays it names, asks it whether the displays are away,
  /// publishes and reloads the selection through it and has it answer each publication, then
  /// switches those modes on.
  @MainActor
  private func startService(_ world: World, _ row: Row) async throws -> LockScreenWallpaperService {
    let fixture = world.fixture
    let encoder = JSONEncoder()
    if let sources = row.lockScreen {
      fixture.defaults.set(try encoder.encode(sources), forKey: LockScreenWallpaperService.lockScreenSourcesPreference)
    }
    if let sources = row.screenSaver {
      fixture.defaults.set(try encoder.encode(sources), forKey: LockScreenWallpaperService.screenSaverSourcesPreference)
    }
    let service = LockScreenWallpaperService(
      prepareExtension: { world.prepare() }, notifyConfigurationChanged: { world.answer() },
      scenes: { world.desktopScenes() }, wallpaperScenes: { try world.scenes(of: $0) },
      selection: LockScreenWallpaperSelection(
        storeURL: fixture.store, journalURL: fixture.journal, reload: { try world.reload() }),
      exchange: fixture.exchange, defaults: fixture.defaults, scheduleMonitor: fixture.scheduleMonitor,
      displayUUID: { world.uuids[$0] }, persistConfiguration: { try world.persist($1, to: $0) },
      runningExtensionBundles: { [] }, readinessTimeout: 5, displaysAreAway: { world.displaysAreAway() },
      contentRevision: { world.contentRevision }, renderScale: { world.renderScale })
    service.afterDeactivation = { world.handBack() }
    try await service.start()
    if row.lockScreen != nil { service.setEnabled(true) }
    if row.screenSaver != nil { service.setScreenSaverEnabled(true) }
    return service
  }

  private static func own(_ wallpaper: String) -> LockScreenModeSources {
    LockScreenModeSources(allDisplays: .wallpaper(wallpaper))
  }

  private static func shown(_ configuration: LockScreenConfiguration) -> Shown {
    let names = { (content: LockScreenContent) in
      configuration.scenes(for: content).map { "\($0.title)@\($0.displayID)" }
    }
    return Shown(
      lockScreen: configuration.lockScreenEnabled ? names(.lockScreen) : nil,
      screenSaver: configuration.screenSaverEnabled ? names(.screenSaver) : nil)
  }
}
