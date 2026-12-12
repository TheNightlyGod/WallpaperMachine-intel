import Foundation
import XCTest

@testable import WallpaperMachine

/// What an update of the service does at the phases it reaches, through whole updates on a
/// `LockScreenServiceRig`: an update a newer request overtakes while it waits on a read of the
/// desktop's scenes, a preparation of the extension or a hand-off of the desktop takes no step of
/// its own after that wait, a successful update starts over what the failures before it left, a
/// failure is reported on the rows of the modes its update began with, a repair of another copy of
/// the extension ends with the update it repairs, a newer request that undoes an update it overtakes
/// while that update's publication reloads the selection publishes again, and, as the service
/// behaves today, a repair of the extension's election that a failure offered outlives a
/// screen-saver publication overtaken while its selection reloads when the next update finds it
/// already shown.
final class LockScreenUpdatePhasesTests: XCTestCase {
  private typealias Mode = LockScreenServiceRig.Mode
  private typealias Action = @MainActor (LockScreenServiceRig, Steps) async throws -> Void

  private struct Row {
    let name: String
    let committed: [Mode]
    let action: Action
    let log: [String]
    /// Whether the lock screen is enabled once the action is done, and the error its row shows.
    let enabled: Bool
    var error: String? = nil
  }

  private struct ReportRow {
    let name: String
    let setUp: @MainActor (LockScreenServiceRig) async throws -> Void
    let trigger: @MainActor (LockScreenWallpaperService) -> Void
    /// Whether the lock screen's row, then the screen saver's, reports the failure.
    let reported: [Bool]
  }

  /// Notes in a rig's log the steps it leaves out (each read of the desktop's scenes, preparation
  /// of the extension and repair of its election), and holds up a step `overtake` names until the
  /// update waiting on it is overtaken, whatever that update then does.
  @MainActor
  private final class Steps {
    private let rig: LockScreenServiceRig
    private var held: String?
    private var waiting: CheckedContinuation<Void, Error>?

    init(_ rig: LockScreenServiceRig) {
      self.rig = rig
      rig.before = { [weak self] step in try await self?.take(step) }
    }

    /// Holds up the next `step` the rig takes once `start` has run, overtakes the update waiting on
    /// it with a refresh, and lets the step end, failing with `error` when given. A step that never
    /// comes fails the wait and is held no longer, so the refresh's update cannot hang on it.
    func overtake(_ step: String, throwing error: Error?, start: () -> Void = {}) async {
      await overtake(step, throwing: error, start: start, by: { rig.service.refresh() })
    }

    /// Holds up the next `step` as `overtake(_:throwing:start:)` does, and overtakes the update
    /// waiting on it with `newer` in place of a refresh.
    func overtake(_ step: String, throwing error: Error?, start: () -> Void, by newer: () -> Void) async {
      held = step
      start()
      await rig.fixture.waitFor("the held \(step)") { self.waiting != nil }
      held = nil
      newer()
      let waiting = waiting
      self.waiting = nil
      if let error { waiting?.resume(throwing: error) } else { waiting?.resume() }
    }

    private func take(_ step: String) async throws {
      if ["scenes", "prepare", "enable"].contains(step) { rig.note(step) }
      guard step == held else { return }
      held = nil
      try await withCheckedThrowingContinuation { waiting = $0 }
    }
  }

  private static let broken = LockScreenWallpaperFailure(message: "broken")

  /// An update a newer request overtakes while it waits on a read of the desktop's scenes, a
  /// preparation of the extension or a hand-off of the desktop takes no step of its own once that
  /// wait ends, however the step ends; the newer update takes every step it needs. A read of the
  /// desktop's scenes that then fails gives no mode back, a preparation of the extension that then
  /// fails is the newer update's failure without another preparation, and a desktop handed off is
  /// handed off again by the newer update.
  @MainActor
  func testAnUpdateANewerRequestOvertakesTakesNoStepAfterItsWait() async throws {
    try await check([
      Row(name: "a read of the desktop's scenes that fails", committed: [.lockScreen], action: { rig, steps in
        await steps.overtake("scenes", throwing: Self.broken) { rig.service.refresh() }
        await rig.settle("the newer update")
      }, log: ["scenes", "scenes"], enabled: true),
      Row(name: "a preparation of the extension that fails", committed: [], action: { rig, steps in
        await steps.overtake("prepare", throwing: Self.broken) { rig.service.setEnabled(true) }
        await rig.settle("the newer update")
      }, log: ["scenes", "prepare", "scenes"], enabled: false, error: Self.broken.localizedDescription),
      Row(name: "a hand-off of the desktop", committed: [], action: { rig, steps in
        await steps.overtake("beforeActivation", throwing: nil) { rig.service.setEnabled(true) }
        await rig.settle("the newer update")
      }, log: [
        "scenes", "prepare", "beforeActivation", "scenes", "beforeActivation", "persist lock", "notify", "reload",
      ], enabled: true),
    ])
  }

  /// A newer request that undoes an update it overtakes while that update's publication reloads the
  /// selection publishes again, although it goes back to what the last completed update was for:
  /// the lock screen switched back on while it is given back, and the desktop changed back while
  /// the screen saver shows the change, which the screen saver then shows as it was.
  @MainActor
  func testANewerRequestThatUndoesAnOvertakenPublicationPublishesAgain() async throws {
    try await check([
      Row(name: "the lock screen switched back on while it is given back", committed: [.lockScreen, .screenSaver],
        action: { rig, steps in
          await steps.overtake(
            "reload", throwing: nil, start: { rig.service.setEnabled(false) }, by: { rig.service.setEnabled(true) })
          await rig.settle("the lock screen switched back on")
        }, log: ["persist saver", "notify", "reload", "scenes", "prepare", "persist lock+saver", "notify", "reload"],
        enabled: true),
      Row(name: "the desktop changed back while the screen saver shows the change", committed: [.screenSaver],
        action: { rig, steps in
          let original = rig.record
          await steps.overtake(
            "reload", throwing: nil, start: { rig.changeWallpaper() },
            by: {
              rig.record = original
              rig.service.refresh()
            })
          await rig.settle("the desktop changed back")
          let shown = try rig.fixture.publishedConfiguration().scenes.map(\.propertiesJSON)
          XCTAssertEqual(shown, [original.propertiesJson], "the desktop changed back")
        }, log: ["scenes", "persist saver", "notify", "reload", "scenes", "persist saver", "notify", "reload"],
        enabled: false),
    ])
  }

  /// A successful update starts over what the failures before it left: another copy of the
  /// extension found again is repaired again, a Retry click no longer repairs the extension's
  /// election, and the renderer that acknowledged the publications before the retry without the
  /// desktop may acknowledge the lock screen a Retry click publishes.
  @MainActor
  func testASuccessfulUpdateStartsOverWhatTheFailuresBeforeItLeft() async throws {
    let turnedOff = LockScreenWallpaperFailure(message: "turned off", reason: .extensionTurnedOff)
    let noOriginal = LockScreenWallpaperFailure(message: "no original", reason: .desktopOriginalUnavailable)
    let retried = ["scenes", "prepare", "beforeActivation", "persist lock+saver", "notify", "reload"]
    try await check([
      Row(name: "another copy of the extension, found again", committed: [], action: { rig, _ in
        await Self.repairCopy(rig) {}
        rig.clearLog()
        rig.unanswered = 1
        rig.changeWallpaper()
        await rig.settle("the second repair")
      }, log: [
        "scenes", "persist lock", "notify", "reload", "persist lock without scenes", "notify", "reload",
        "afterDeactivation", "scenes", "prepare", "beforeActivation", "persist lock", "notify", "reload",
      ], enabled: true),
      Row(name: "the extension's election, found off before", committed: [], action: { rig, _ in
        rig.nextFailure = turnedOff
        rig.switchOn([.lockScreen])
        await rig.settle("the activation that finds the extension turned off")
        rig.answering = false
        rig.service.setScreenSaverEnabled(true)
        await rig.settle("the lock screen demoted to the screen saver")
        rig.answering = true
        await Self.retryLockScreen(rig)
      }, log: retried, enabled: true),
      Row(name: "the renderer, retiring before the retry without the desktop", committed: [], action: { rig, _ in
        rig.answer = { [unowned rig] in try rig.acknowledge($0, as: 999_970) }
        rig.switchOn([.lockScreen, .screenSaver])
        await rig.settle("both modes on")
        rig.nextFailure = noOriginal
        rig.changeWallpaper()
        await rig.settle("the retry without the desktop")
        await Self.retryLockScreen(rig)
      }, log: retried, enabled: true),
    ])
  }

  /// A failure is reported on the row of each mode its update found asked for, holding the desktop
  /// or enabled as it began, the mode that update switches off included, and on the lock screen's
  /// row when it found none of them.
  @MainActor
  func testAFailureIsReportedOnTheRowsOfTheModesItsUpdateBeganWith() async throws {
    let bothOn: @MainActor (LockScreenServiceRig) async throws -> Void = { rig in
      try await rig.start([.lockScreen, .screenSaver])
      rig.nextFailure = Self.broken
    }
    let rows = [
      ReportRow(name: "the screen saver switched off", setUp: bothOn, trigger: { $0.setScreenSaverEnabled(false) },
        reported: [true, true]),
      ReportRow(name: "the lock screen switched off", setUp: bothOn, trigger: { $0.setEnabled(false) },
        reported: [true, true]),
      ReportRow(name: "nothing on, after a recovery that failed", setUp: { rig in
        try Data("broken".utf8).write(to: rig.fixture.journal)
        _ = try? await rig.service.start()
      }, trigger: { $0.refresh() }, reported: [true, false]),
    ]
    let failed = String(localized: "Not enabled — action required")
    for row in rows {
      try await withRig { rig in
        try await row.setUp(rig)
        row.trigger(rig.service)
        await rig.settle("the failed update")
        let service = try XCTUnwrap(rig.service)
        XCTAssertEqual([service.errorMessage != nil, service.screenSaverError != nil], row.reported, row.name)
        XCTAssertEqual([service.status == failed, service.screenSaverStatus == failed], row.reported, row.name)
      }
    }
  }

  /// A repair of another copy of the extension ends with the update it repairs. A refresh while it
  /// hands the desktop back ends it there once the hand-back is done: nothing is reported and the
  /// attempt the repair would have started is not, while the newer update activates the lock screen
  /// again. A hand-back that fails is the failure the lock screen's row reports, not the other copy.
  @MainActor
  func testACopyRepairEndsWithTheUpdateItRepairs() async throws {
    let handingBack = [
      "scenes", "prepare", "beforeActivation", "persist lock", "notify", "reload", "persist lock without scenes",
      "notify", "reload",
    ]
    try await check([
      Row(name: "a refresh while the repair hands the desktop back", committed: [], action: { rig, steps in
        await Self.repairCopy(rig) { await steps.overtake("reload", throwing: nil) }
      }, log: handingBack + [
        "afterDeactivation", "scenes", "prepare", "beforeActivation", "persist lock", "notify", "reload",
      ], enabled: true),
      Row(name: "a hand-back that fails", committed: [], action: { rig, _ in
        await Self.repairCopy(rig) { rig.nextFailure = Self.broken }
      }, log: handingBack + ["persist lock without scenes", "notify", "reload", "afterDeactivation"], enabled: false,
        error: Self.broken.localizedDescription),
    ])
  }

  /// Pins today's behaviour, not a design: a repair of the extension's election that a failure
  /// offered outlives a screen-saver publication a newer request overtakes while its selection
  /// reloads, when the newer update finds that publication already shown. The overtaken update
  /// stops before it settles and the newer one publishes nothing, so neither starts over what the
  /// failure left, and a Retry clicked as the lock screen is switched back on still repairs the
  /// election.
  @MainActor
  func testTheRepairOfferOutlivesASupersededScreenSaverPublicationFollowedByTheSamePublication() async throws {
    let turnedOff = LockScreenWallpaperFailure(message: "turned off", reason: .extensionTurnedOff)
    try await check([
      Row(name: "a repair offered before an overtaken screen-saver publication", committed: [], action: { rig, steps in
        await steps.overtake("prepare", throwing: turnedOff) { rig.service.setEnabled(true) }
        await rig.settle("the activation that finds the extension turned off")
        rig.clearLog()
        await steps.overtake("reload", throwing: nil) {
          rig.service.setScreenSaverEnabled(true)
          rig.service.setEnabled(false)
        }
        await rig.settle("the update that finds the screen saver already shown")
        XCTAssertEqual(rig.log, ["scenes", "prepare", "persist saver", "notify", "reload", "scenes"])
        rig.clearLog()
        rig.service.setEnabled(true)
        rig.service.retry(lockScreen: true)
        await rig.settle("the lock screen switched back on and retried")
      }, log: ["scenes", "enable", "prepare", "beforeActivation", "persist lock+saver", "notify", "reload"],
        enabled: true),
    ])
  }

  /// Switches the lock screen on while another copy of the extension runs and leaves its first
  /// publication unanswered, runs `meanwhile` once that publication's selection is reloaded, while
  /// the update waits for a first frame, and waits for the repair and whatever follows it.
  @MainActor
  private static func repairCopy(_ rig: LockScreenServiceRig, meanwhile: @MainActor () async -> Void) async {
    rig.runningBundles = [rig.fixture.root.appendingPathComponent("other.appex")]
    rig.unanswered = 1
    rig.switchOn([.lockScreen])
    await rig.fixture.waitFor("the first publication's reload") { rig.log.contains("reload") }
    await meanwhile()
    await rig.settle("the repair")
  }

  /// Clicks the lock screen's Retry button and waits for the attempt it starts, logging only that.
  @MainActor
  private static func retryLockScreen(_ rig: LockScreenServiceRig) async {
    rig.clearLog()
    rig.service.retry(lockScreen: true)
    await rig.settle("the lock screen the click retries")
  }

  /// Runs each row on a rig of its own, from the modes it has committed, and compares the steps its
  /// action takes and the lock screen it leaves with the row's.
  @MainActor
  private func check(_ rows: [Row]) async throws {
    for row in rows {
      try await withRig { rig in
        let steps = Steps(rig)
        try await rig.start(row.committed)
        rig.clearLog()
        try await row.action(rig, steps)
        XCTAssertEqual(rig.log, row.log, row.name)
        XCTAssertEqual(rig.service.isEnabled, row.enabled, row.name)
        XCTAssertEqual(rig.service.errorMessage, row.error, row.name)
      }
    }
  }

  /// Runs a row on a rig over a fixture of its own, and removes that fixture before the next row
  /// starts, whether the row passes or throws: each row starts from nothing.
  @MainActor
  private func withRig(_ row: @MainActor (LockScreenServiceRig) async throws -> Void) async throws {
    let fixture = try LockScreenServiceFixture(for: self)
    var running = true
    defer { if running { try? fixture.tearDown() } }
    try await row(LockScreenServiceRig(fixture))
    running = false
    try fixture.tearDown()
  }
}
