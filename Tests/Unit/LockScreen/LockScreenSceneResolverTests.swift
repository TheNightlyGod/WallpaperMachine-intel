import Foundation
import XCTest

@testable import WallpaperMachine

/// The resolver's rules for where each mode shows scenes of its own and which choice is in force
/// there, and whole resolutions through fakes of the bridge and the displays: what a resolution
/// asks for, each wallpaper once unless a fetch of it fails; what a mode keeps when a fetch fails;
/// and that the requests are read again after the desktop's scenes load and once the screen saver
/// has found its displays, so a lock screen switched off or a display switched to the desktop
/// meanwhile counts at once.
final class LockScreenSceneResolverTests: XCTestCase {
  /// A resolution's requests, the desktop and wallpapers its fakes answer with, and what it found.
  private struct Row {
    let name: String
    var requests: LockScreenSceneResolver.Requests
    /// The displays the desktop has a scene on; nil when its scenes fail to load.
    var desktop: [UInt32]? = [1]
    /// The displays each wallpaper has a scene on; a wallpaper missing here fails to load.
    var wallpapers: [String: [UInt32]] = ["w1": [1, 2]]
    /// The displays the fakes list as online; nil when there is no list.
    var online: [UInt32]?
    /// Changes the requests while the resolver waits for the desktop or for a wallpaper.
    var meanwhile: ((inout LockScreenSceneResolver.Requests, String) -> Void)?
    /// The fetch that throws a cancellation, `desktop` or a wallpaper; nil when none does.
    var cancelled: String?
    /// Each scene found, as `content:wallpaper@display`.
    let scenes: [String]
    /// The lock screen's error, then the screen saver's.
    var errors: [String?] = [nil, nil]
    /// Whether the lock screen, then the screen saver, shows something other than the desktop.
    var independent: [Bool] = [false, false]
    /// What the resolution asked for, in order: `desktop`, `online` or a wallpaper.
    let asked: [String]
  }

  /// The bridge, the displays and the requests of one row, and what a resolution asks of them.
  @MainActor
  private final class Fakes {
    var row: Row
    var requests: LockScreenSceneResolver.Requests
    private(set) var asked: [String] = []

    init(_ row: Row) {
      self.row = row
      requests = row.requests
    }

    var resolver: LockScreenSceneResolver {
      LockScreenSceneResolver(
        desktopScenes: { try self.desktop() }, wallpaperScenes: { try self.scenes(of: $0) }, playlists: nil,
        displayUUID: { [1: "one", 2: "two", 3: "three"][$0] },
        onlineDisplayIDs: row.online.map { online in { self.asked.append("online"); return online } })
    }

    private func desktop() throws -> [BridgeLockScreenScene] {
      asked.append("desktop")
      row.meanwhile?(&requests, "desktop")
      if row.cancelled == "desktop" { throw CancellationError() }
      guard let displays = row.desktop else { throw CocoaError(.fileReadNoSuchFile) }
      return displays.map { LockScreenSceneResolverTests.scene("d", on: $0) }
    }

    private func scenes(of wallpaper: String) throws -> [BridgeLockScreenScene] {
      asked.append(wallpaper)
      row.meanwhile?(&requests, wallpaper)
      if row.cancelled == wallpaper { throw CancellationError() }
      guard let displays = row.wallpapers[wallpaper] else { throw CocoaError(.fileReadCorruptFile) }
      return displays.map { LockScreenSceneResolverTests.scene(wallpaper, on: $0) }
    }
  }

  /// What the lock screen shows of its own on its slots, one per scene of the desktop.
  @MainActor
  func testTheLockScreenShowsItsOwnChoiceOnlyOnTheDesktopsDisplays() {
    let w1 = LockScreenSourceChoice.wallpaper("w1")
    let perDisplay = LockScreenModeSources(usesPerDisplay: true)
    let rows: [(name: String, slots: [LockScreenSceneResolver.Slot], sources: LockScreenModeSources,
      plan: LockScreenSceneResolver.Plan)] = [
      ("every desktop display follows the desktop", Self.slots([1: .sameAsDesktop, 2: .sameAsDesktop]),
        LockScreenModeSources(), .followsDesktop),
      ("no desktop display, whatever the choice", [], LockScreenModeSources(allDisplays: w1), .followsDesktop),
      ("one choice for every display, on the desktop's displays only", Self.slots([1: w1, 2: w1]),
        LockScreenModeSources(allDisplays: w1), .allDisplays(w1, on: [1, 2])),
      ("a choice per display", Self.slots([1: w1, 2: .sameAsDesktop]), perDisplay,
        .perDisplay(Self.slots([1: w1, 2: .sameAsDesktop]))),
      ("a choice per display, each following the desktop", Self.slots([1: .sameAsDesktop]), perDisplay,
        .followsDesktop),
    ]
    for row in rows {
      XCTAssertEqual(LockScreenSceneResolver.lockScreenPlan(row.slots, sources: row.sources), row.plan, row.name)
    }
  }

  /// What the screen saver shows of its own, and whether it asked for its slots.
  @MainActor
  func testTheScreenSaverShowsItsOwnChoiceWhereverItHasAScene() async {
    let w1 = LockScreenSourceChoice.wallpaper("w1")
    let perDisplay = LockScreenModeSources(usesPerDisplay: true)
    let rows: [(name: String, sources: LockScreenModeSources, slots: [LockScreenSceneResolver.Slot],
      plan: LockScreenSceneResolver.Plan, asked: Bool)] = [
      ("following the desktop on every display", LockScreenModeSources(), [], .followsDesktop, false),
      ("one choice for every display, wherever it has a scene", LockScreenModeSources(allDisplays: w1), [],
        .allDisplays(w1, on: nil), false),
      ("a choice per display", perDisplay, Self.slots([1: w1, 2: .sameAsDesktop]),
        .perDisplay(Self.slots([1: w1, 2: .sameAsDesktop])), true),
      ("a choice per display, each following the desktop", perDisplay, Self.slots([1: .sameAsDesktop]),
        .followsDesktop, true),
    ]
    for row in rows {
      var asked = false
      let plan = await LockScreenSceneResolver.screenSaverPlan(row.sources) {
        asked = true
        return row.slots
      }
      XCTAssertEqual(plan, row.plan, row.name)
      XCTAssertEqual(asked, row.asked, row.name)
    }
  }

  /// The displays a screen saver with a choice per display may show on, and whether it probed its
  /// own wallpapers for them.
  @MainActor
  func testTheScreenSaverFindsItsDisplays() async {
    let rows: [(name: String, desktop: [UInt32], online: [UInt32]?, probed: [UInt32], displays: [UInt32],
      asked: Bool)] = [
      ("the desktop's, then each online display, once", [1], [2, 1, 3], [], [1, 2, 3], false),
      ("an empty list of online displays", [], [], [4], [], false),
      ("no list of online displays: the desktop's", [2, 1, 2], nil, [4], [2, 1], false),
      ("no list and no desktop display: those its wallpapers name", [], nil, [3, 1, 3], [3, 1], true),
    ]
    for row in rows {
      var asked = false
      let displays = await LockScreenSceneResolver.screenSaverDisplays(desktop: row.desktop, online: row.online) {
        asked = true
        return row.probed
      }
      XCTAssertEqual(displays, row.displays, row.name)
      XCTAssertEqual(asked, row.asked, row.name)
    }
  }

  /// A slot takes the choice in force on its display's UUID, the choice for every display when the
  /// display has none of its own or no UUID, and keeps the desktop's scene it was given.
  @MainActor
  func testASlotTakesTheChoiceInForceOnItsDisplay() {
    let sources = LockScreenModeSources(
      allDisplays: .wallpaper("w0"), usesPerDisplay: true, perDisplay: ["ONE": .wallpaper("w1")])
    let desktop = Self.scene("d", on: 2)
    let slots = Fakes(Row(name: "", requests: .init(), scenes: [], asked: [])).resolver
      .slots([(1, nil), (2, desktop), (4, nil)], sources: sources)
    XCTAssertEqual(slots, [
      LockScreenSceneResolver.Slot(displayID: 1, displayUUID: "one", choice: .wallpaper("w1")),
      LockScreenSceneResolver.Slot(displayID: 2, displayUUID: "two", choice: .wallpaper("w0"), desktop: desktop),
      LockScreenSceneResolver.Slot(displayID: 4, displayUUID: nil, choice: .wallpaper("w0")),
    ])
  }

  /// What one resolution finds and asks for: each wallpaper once unless a fetch of it fails, the
  /// desktop only when a mode may follow it, a failure as the failing mode's error beside what it
  /// found before, and the desktop's own scenes only beside a lock screen when the screen saver
  /// shows scenes of its own.
  @MainActor
  func testAResolutionFindsEachModesScenes() async throws {
    let failure = CocoaError(.fileReadNoSuchFile).localizedDescription
    let follows = LockScreenModeSources()
    let w1 = LockScreenModeSources(allDisplays: .wallpaper("w1"))
    let rows = [
      Row(name: "the lock screen following the desktop", requests: .init(lockScreen: true),
        scenes: ["desktop:d@1"], asked: ["desktop"]),
      Row(name: "a screen saver of its own alone, without the desktop", requests: .init(screenSaver: true,
        screenSaverSources: w1), scenes: ["screenSaver:w1@1", "screenSaver:w1@2"], independent: [false, true],
        asked: ["w1"]),
      Row(name: "each wallpaper fetched once", requests: .init(lockScreen: true, screenSaver: true,
        lockScreenSources: Self.perDisplay(["one": "w1", "two": "w1"]), screenSaverSources: w1), desktop: [1, 2],
        scenes: ["desktop:d@1", "desktop:d@2", "lockScreen:w1@1", "lockScreen:w1@2", "screenSaver:w1@1",
          "screenSaver:w1@2"], independent: [true, true], asked: ["desktop", "w1"]),
      Row(name: "a desktop that fails, both modes' failure where they follow it", requests: .init(
        lockScreen: true, screenSaver: true, screenSaverSources: follows), desktop: nil, scenes: [],
        errors: [failure, failure], asked: ["desktop"]),
      Row(name: "a desktop that fails, not the screen saver's with a display of its own", requests: .init(
        screenSaver: true, screenSaverSources: Self.perDisplay(["one": "w1"])), desktop: nil, online: [1],
        scenes: ["screenSaver:w1@1"], independent: [false, true], asked: ["desktop", "online", "w1"]),
      Row(name: "a wallpaper that fails after another, the lock screen keeping the first", requests: .init(
        lockScreen: true, lockScreenSources: Self.perDisplay(["one": "w1", "two": "w2"])), desktop: [1, 2],
        scenes: ["desktop:d@1", "desktop:d@2", "lockScreen:w1@1"],
        errors: [CocoaError(.fileReadCorruptFile).localizedDescription, nil], independent: [true, false],
        asked: ["desktop", "w1", "w2"]),
      Row(name: "a screen saver of its own beside the lock screen, with the desktop", requests: .init(
        lockScreen: true, screenSaver: true, screenSaverSources: Self.perDisplay(["one": "w1"])), online: [1, 2],
        scenes: ["desktop:d@1", "screenSaver:w1@1"], independent: [false, true],
        asked: ["desktop", "online", "w1"]),
      Row(name: "a playlist with no playlists to ask, the lock screen's failure", requests: .init(
        lockScreen: true, lockScreenSources: LockScreenModeSources(allDisplays: .playlist("p"))),
        scenes: ["desktop:d@1"],
        errors: [String(localized: "Saved playlist selection is unavailable."), nil], independent: [true, false],
        asked: ["desktop"]),
    ]
    for row in rows { try await assertResolution(row) }
  }

  /// The rows change the requests at two of the points where the resolver reads them again: a lock
  /// screen switched off while the desktop's scenes load neither fails nor keeps those scenes beside
  /// a screen saver of its own, and a display switched to the desktop while the screen saver looks
  /// for its displays follows the desktop, as the screen saver takes each display's choice once its
  /// displays are found.
  @MainActor
  func testTheRequestsAreReadAgainAfterTheDesktopLoadsAndOnceTheScreenSaverFindsItsDisplays() async throws {
    let failure = CocoaError(.fileReadNoSuchFile).localizedDescription
    let switchOff: (inout LockScreenSceneResolver.Requests, String) -> Void = { requests, asked in
      if asked == "desktop" { requests.lockScreen = false }
    }
    let rows = [
      Row(name: "the lock screen switched off while the desktop loads", requests: .init(
        lockScreen: true, screenSaver: true, screenSaverSources: LockScreenModeSources(allDisplays: .wallpaper("w1"))),
        meanwhile: switchOff, scenes: ["screenSaver:w1@1", "screenSaver:w1@2"], independent: [false, true],
        asked: ["desktop", "w1"]),
      Row(name: "the lock screen switched off while the desktop fails to load", requests: .init(
        lockScreen: true, screenSaver: true), desktop: nil, meanwhile: switchOff, scenes: [],
        errors: [nil, failure], asked: ["desktop"]),
      Row(name: "a display switched to the desktop while the screen saver looks for its displays",
        requests: .init(screenSaver: true, screenSaverSources: Self.perDisplay(["one": "w1", "two": "w2"])),
        desktop: [], wallpapers: ["w1": [1], "w2": [2]],
        meanwhile: { requests, asked in
          if asked == "w2" { requests.screenSaverSources.perDisplay["two"] = .sameAsDesktop }
        },
        scenes: ["screenSaver:w1@1"], independent: [false, true], asked: ["desktop", "w1", "w2"]),
    ]
    for row in rows { try await assertResolution(row) }
  }

  /// A cancellation, of the desktop's fetch or a wallpaper's, is thrown on rather than kept as an
  /// error. Only the fetch a row names throws one, the others answer, and the resolution asks for
  /// exactly the fetches the row lists.
  @MainActor
  func testACancellationIsThrownOn() async {
    let rows = [
      Row(name: "the desktop's fetch", requests: .init(lockScreen: true), cancelled: "desktop", scenes: [],
        asked: ["desktop"]),
      Row(name: "a wallpaper's fetch", requests: .init(screenSaver: true, screenSaverSources: .init(
        allDisplays: .wallpaper("w1"))), cancelled: "w1", scenes: [], asked: ["w1"]),
    ]
    for row in rows {
      let fakes = Fakes(row)
      do {
        _ = try await fakes.resolver.resolve { fakes.requests }
        XCTFail("no cancellation: \(row.name)")
      } catch {
        XCTAssertTrue(error is CancellationError, row.name)
      }
      XCTAssertEqual(fakes.asked, row.asked, row.name)
    }
  }

  @MainActor
  private func assertResolution(_ row: Row) async throws {
    let fakes = Fakes(row)
    let resolution = try await fakes.resolver.resolve { fakes.requests }
    let scenes = resolution.scenes.map { "\($0.content.rawValue):\($0.record.title)@\($0.record.displayId)" }
    XCTAssertEqual(scenes, row.scenes, row.name)
    XCTAssertEqual([resolution.lockScreenError, resolution.screenSaverError], row.errors, row.name)
    XCTAssertEqual(
      [resolution.lockScreenIsIndependent, resolution.screenSaverIsIndependent], row.independent, row.name)
    XCTAssertEqual(fakes.asked, row.asked, row.name)
  }

  private static func slots(_ choices: [UInt32: LockScreenSourceChoice]) -> [LockScreenSceneResolver.Slot] {
    choices.keys.sorted().map { LockScreenSceneResolver.Slot(displayID: $0, displayUUID: nil, choice: choices[$0]!) }
  }

  private static func perDisplay(_ wallpapers: [String: String]) -> LockScreenModeSources {
    LockScreenModeSources(usesPerDisplay: true, perDisplay: wallpapers.mapValues { .wallpaper($0) })
  }

  static func scene(_ wallpaper: String, on display: UInt32) -> BridgeLockScreenScene {
    BridgeLockScreenScene(
      displayId: display, wallpaperId: wallpaper, title: wallpaper, projectPath: "/\(wallpaper)/project.json",
      assetsPath: "/\(wallpaper)", fps: 30, scalingMode: .fill, scalingFactor: 1, framing: .centered,
      propertiesJson: nil, paused: false, engineOptions: nil, sceneQuality: nil, borderColor: nil)
  }
}
