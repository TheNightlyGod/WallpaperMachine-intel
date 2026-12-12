import Foundation
import XCTest

@testable import WallpaperMachine

/// The publication ledger's decisions as tables: which published mode a request turns off, when an
/// update for a target has nothing new to publish, when a staged configuration is the published one
/// again, when publishing turns on a mode the extension does not show yet, which displays the
/// published configuration shows a scene on, which departed displays keep the committed scenes, and
/// which modes a staged configuration publishes.
final class LockScreenPublicationLedgerTests: XCTestCase {
  /// A request turns a mode off only when the published configuration has that mode on.
  func testARequestTurnsOffOnlyAPublishedMode() {
    let rows: [(name: String, published: LockScreenConfiguration?, lockScreen: Bool, screenSaver: Bool, off: Bool)] = [
      ("nothing published", nil, false, false, false),
      ("the lock screen published and asked for", Self.configuration(lockScreen: true), true, false, false),
      ("the lock screen published and no longer asked for", Self.configuration(lockScreen: true), false, true, true),
      ("the screen saver published and no longer asked for", Self.configuration(screenSaver: true), true, false, true),
      ("both published and asked for", Self.configuration(lockScreen: true, screenSaver: true), true, true, false),
      ("neither published nor asked for", Self.configuration(), false, false, false),
    ]
    for row in rows {
      var ledger = LockScreenPublicationLedger()
      ledger.published = row.published
      XCTAssertEqual(ledger.disables(lockScreen: row.lockScreen, screenSaver: row.screenSaver), row.off, row.name)
    }
  }

  /// An update for the target the last completed update remembered finds the published configuration
  /// when no new revision is owed and its first frame has arrived; any other inputs, content or
  /// modes, a forgotten request, a configuration published since or nothing completed finds none.
  func testOnlyTheRememberedTargetFindsTheSteadyPublication() {
    typealias Change = (inout LockScreenPublicationLedger, inout LockScreenPublishTarget) -> Void
    let rows: [(name: String, change: Change, steady: Bool)] = [
      ("the remembered target", { _, _ in }, true),
      ("other inputs", { _, target in target.inputs = [Self.input(2)] }, false),
      ("a new revision owed", { ledger, _ in ledger.forceRepublish = true }, false),
      ("nothing published", { ledger, _ in ledger.published = nil }, false),
      ("the published first frame owed", { ledger, _ in ledger.unconfirmed = ("p", nil) }, false),
      ("another revision's first frame owed", { ledger, _ in ledger.unconfirmed = ("q", nil) }, true),
      ("another content revision", { _, target in target.contentRevision = 2 }, false),
      ("the lock screen no longer asked for", { _, target in target.lockScreenRequested = false }, false),
      ("the lock-screen request forgotten", { ledger, _ in ledger.lastLockScreenRequested = nil }, false),
      ("the screen saver asked for", { _, target in target.screenSaverRequested = true }, false),
      ("the inputs forgotten", { ledger, _ in ledger.lastInputs = nil }, false),
      ("a configuration published since", { ledger, _ in ledger.published?.revision = "q" }, false),
    ]
    for row in rows {
      var ledger = LockScreenPublicationLedger()
      ledger.published = Self.configuration(lockScreen: true)
      var target = LockScreenPublishTarget(
        inputs: [Self.input(1)], contentRevision: 1, lockScreenRequested: true, screenSaverRequested: false)
      ledger.remember(target)
      row.change(&ledger, &target)
      XCTAssertEqual(ledger.steadyPublication(for: target)?.revision, row.steady ? "p" : nil, row.name)
    }
  }

  /// A staged configuration is the published one again when it shows the same scenes in the same
  /// modes, whatever its revision and version, unless a new revision is owed.
  func testOnlyTheSameScenesInTheSameModesAreTheSamePublication() {
    typealias Change = (inout LockScreenPublicationLedger, inout LockScreenConfiguration) -> Void
    let rows: [(name: String, change: Change, same: Bool)] = [
      ("another revision", { _, staged in staged.revision = "q" }, true),
      ("another version", { _, staged in staged.version = 2 }, true),
      ("a new revision owed", { ledger, _ in ledger.forceRepublish = true }, false),
      ("nothing published", { ledger, _ in ledger.published = nil }, false),
      ("other desktop scenes", { _, staged in staged.scenes = [Self.scene(2)] }, false),
      ("no lock-screen scenes of its own", { _, staged in staged.lockScreenScenes = nil }, false),
      ("other screen-saver scenes", { _, staged in staged.screenSaverScenes = [Self.scene(3, "s")] }, false),
      ("the lock screen off", { _, staged in staged.lockScreenEnabled = false }, false),
      ("the screen saver off", { _, staged in staged.screenSaverEnabled = false }, false),
    ]
    for row in rows {
      let published = Self.configuration(lockScreen: true, screenSaver: true, ownLockScreen: [1], ownScreenSaver: [2])
      var ledger = LockScreenPublicationLedger()
      ledger.published = published
      var staged = published
      row.change(&ledger, &staged)
      XCTAssertEqual(ledger.samePublication(as: staged)?.revision, row.same ? "p" : nil, row.name)
    }
  }

  /// Publishing turns on a mode the extension does not show yet when it has any mode on while nothing
  /// is shown, or a mode on that the published configuration has off.
  func testPublishingActivatesAModeTheExtensionDoesNotShowYet() {
    let lockScreen = Self.configuration(lockScreen: true)
    let screenSaver = Self.configuration(screenSaver: true)
    let both = Self.configuration(lockScreen: true, screenSaver: true)
    typealias Row = (
      name: String, published: LockScreenConfiguration?, staged: LockScreenConfiguration, activates: Bool
    )
    let rows: [Row] = [
      ("no mode on, nothing published", nil, Self.configuration(), false),
      ("the lock screen on, nothing published", nil, lockScreen, true),
      ("the lock screen on, the published scenes cleared", LockScreenConfiguration(scenes: []), lockScreen, true),
      ("the lock screen on as published", lockScreen, lockScreen, false),
      ("the screen saver on beside the published lock screen", lockScreen, both, true),
      ("the lock screen on beside the published screen saver", screenSaver, both, true),
      ("the screen saver alone after the lock screen", lockScreen, screenSaver, true),
      ("both on as published", both, both, false),
      ("the lock screen alone after both", both, lockScreen, false),
      ("no mode on after the lock screen", lockScreen, Self.configuration(), false),
    ]
    for row in rows {
      var ledger = LockScreenPublicationLedger()
      ledger.published = row.published
      XCTAssertEqual(ledger.activatesMode(row.staged), row.activates, row.name)
    }
  }

  /// The displays shown are those the published configuration's modes show a scene on.
  func testTheShownDisplaysAreThoseAPublishedModeShowsASceneOn() {
    let rows: [(name: String, published: LockScreenConfiguration?, shown: Set<UInt32>)] = [
      ("nothing published", nil, []),
      ("the lock screen on the desktop's displays", Self.configuration(lockScreen: true, desktop: [1, 2]), [1, 2]),
      ("the lock screen's own scenes", Self.configuration(lockScreen: true, desktop: [1, 2], ownLockScreen: [1]), [1]),
      ("the screen saver's own scenes beside the lock screen",
       Self.configuration(lockScreen: true, screenSaver: true, ownScreenSaver: [3]), [1, 3]),
      ("both modes off", Self.configuration(desktop: [1, 2]), []),
    ]
    for row in rows {
      var ledger = LockScreenPublicationLedger()
      ledger.published = row.published
      XCTAssertEqual(ledger.shownDisplays, row.shown, row.name)
    }
  }

  /// A display that showed a scene and that the update no longer names keeps the committed scenes
  /// while the displays are away; whether they are is asked only for such a display.
  func testADepartedDisplayIsHeldOnlyWhileTheDisplaysAreAway() {
    let rows: [(name: String, published: [UInt32]?, named: [UInt32], away: Bool, held: [UInt32], asked: Int)] = [
      ("nothing published", nil, [1], true, [], 0),
      ("every display still named", [1, 2], [1, 2], true, [], 0),
      ("a display left while away", [1, 2], [1], true, [2], 1),
      ("a display left while awake", [1, 2], [1], false, [], 1),
      ("a display that showed nothing left", [1, 3], [1], true, [], 0),
      ("a display with two inputs left while away", [1, 2, 2], [1], true, [2, 2], 1),
    ]
    for row in rows {
      var asked = 0
      let facts = LockScreenPublicationLedger.TopologyFacts(
        shown: [1, 2], publishedInputs: row.published?.map(Self.input),
        resolution: LockScreenSceneResolution(scenes: row.named.map { (.desktop, Self.record($0)) }),
        displaysAreAway: {
          asked += 1
          return row.away
        })
      XCTAssertEqual(LockScreenPublicationLedger.heldDisplays(facts), row.held, row.name)
      XCTAssertEqual(asked, row.asked, row.name)
    }
  }

  /// A staged configuration publishes a mode that is asked for, found no error and shows a scene,
  /// makes an independent mode's empty list explicit, and drops the scenes of each mode it has off.
  func testAModeIsPublishedWhenAskedForWithoutErrorAndShowingAScene() {
    let lockScreenOnly = LockScreenSceneResolution(lockScreenIsIndependent: true)
    let screenSaverOnly = LockScreenSceneResolution(screenSaverIsIndependent: true)
    typealias Row = (
      name: String, staged: LockScreenConfiguration, asked: (lockScreen: Bool, screenSaver: Bool),
      resolution: LockScreenSceneResolution, published: LockScreenConfiguration
    )
    let rows: [Row] = [
      ("the lock screen asked for", Self.configuration(), (true, false), LockScreenSceneResolution(),
       Self.configuration(lockScreen: true)),
      ("nothing asked for", Self.configuration(), (false, false), LockScreenSceneResolution(),
       Self.configuration(desktop: [])),
      ("the lock screen's source failed", Self.configuration(), (true, false),
       LockScreenSceneResolution(lockScreenError: "e"), Self.configuration(desktop: [])),
      ("the lock screen's own wallpaper with no scene", Self.configuration(), (true, false), lockScreenOnly,
       Self.configuration(desktop: [])),
      ("the lock screen's own wallpaper", Self.configuration(ownLockScreen: [1]), (true, false), lockScreenOnly,
       Self.configuration(lockScreen: true, ownLockScreen: [1])),
      ("the lock screen's own wallpaper with no desktop scene", Self.configuration(desktop: [], ownLockScreen: [1]),
       (true, false), lockScreenOnly, Self.configuration(desktop: [])),
      ("the screen saver following the desktop", Self.configuration(), (false, true), LockScreenSceneResolution(),
       Self.configuration(screenSaver: true)),
      ("the screen saver's source failed beside the lock screen", Self.configuration(ownScreenSaver: [2]),
       (true, true), LockScreenSceneResolution(screenSaverError: "e", screenSaverIsIndependent: true),
       Self.configuration(lockScreen: true)),
      ("the screen saver's own wallpaper with no scene beside the lock screen", Self.configuration(), (true, true),
       screenSaverOnly, Self.configuration(lockScreen: true)),
      ("the screen saver's own wallpaper alone", Self.configuration(desktop: [], ownScreenSaver: [2]), (false, true),
       screenSaverOnly, Self.configuration(screenSaver: true, desktop: [], ownScreenSaver: [2])),
    ]
    for row in rows {
      let facts = LockScreenPublicationLedger.ModeFacts(
        staged: row.staged, lockScreen: row.asked.lockScreen, screenSaver: row.asked.screenSaver,
        resolution: row.resolution)
      XCTAssertEqual(LockScreenPublicationLedger.configuration(facts), row.published, row.name)
    }
  }

  /// A configuration of revision `p` with the modes on, the desktop's scenes on `desktop`, and each
  /// mode's own scenes on the displays given, or none.
  private static func configuration(
    lockScreen: Bool = false, screenSaver: Bool = false, desktop: [UInt32] = [1], ownLockScreen: [UInt32]? = nil,
    ownScreenSaver: [UInt32]? = nil
  ) -> LockScreenConfiguration {
    LockScreenConfiguration(
      revision: "p", scenes: desktop.map { scene($0) }, lockScreenEnabled: lockScreen, screenSaverEnabled: screenSaver,
      lockScreenScenes: ownLockScreen.map { $0.map { scene($0, "l") } },
      screenSaverScenes: ownScreenSaver.map { $0.map { scene($0, "s") } })
  }

  private static func scene(_ display: UInt32, _ title: String = "d") -> LockScreenScene {
    LockScreenScene(
      displayID: display, title: title, projectPath: "project.json", assetsPath: "assets", fps: 30, scalingMode: 3,
      scalingFactor: 1, paused: false)
  }

  private static func input(_ display: UInt32) -> LockScreenPublishInput {
    LockScreenPublishInput(
      followsDesktop: true, displayID: display, displayUUID: "display-\(display)", wallpaperID: "w", title: "W",
      projectPath: "/w", assetsPath: "/assets", fps: 30, scalingMode: 0, scalingFactor: 1, framing: .centered,
      paused: false)
  }

  private static func record(_ display: UInt32) -> BridgeLockScreenScene {
    BridgeLockScreenScene(
      displayId: display, wallpaperId: "w", title: "W", projectPath: "/w/project.json", assetsPath: "/w", fps: 30,
      scalingMode: .fill, scalingFactor: 1, framing: .centered, propertiesJson: nil, paused: false,
      engineOptions: nil, sceneQuality: nil, borderColor: nil)
  }
}
