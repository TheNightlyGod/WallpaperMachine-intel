import XCTest

@testable import WallpaperMachine

/// When a failed update keeps the committed selection, and the back-off before each attempt that
/// follows.
final class LockScreenTransientRetryTests: XCTestCase {
  private typealias Retry = LockScreenTransientRetry

  /// A steady update retries a failure a later attempt can get past and a renderer that never
  /// answered; an activation (a launch, a switch, a Retry) only a transient failure, once the
  /// selection recovered, with a mode published and no committed mode switched off. No update
  /// retries once the back-off is spent or when it switches a published mode off.
  func testAFailureIsTriedAgainOnlyWhenALaterAttemptCanGetPastIt() {
    let steady = Retry.Facts(
      failure: .transient, disablingPublishedMode: false, exhausted: false, recovered: true,
      publishesAMode: true, committed: true,
      lockScreen: Retry.Request(now: true, last: true), screenSaver: Retry.Request(now: false, last: false))
    let launch = changed(steady) {
      $0.committed = false
      $0.lockScreen.last = nil
    }
    let rows: [(name: String, facts: Retry.Facts, retries: Bool)] = [
      ("a transient failure of a steady update", steady, true),
      ("a renderer that never answered a steady update", changed(steady) { $0.failure = .rendererUnavailable }, true),
      ("any other failure of a steady update", changed(steady) { $0.failure = .other }, false),
      ("a steady update before the selection recovered", changed(steady) { $0.recovered = false }, true),
      ("a steady update with nothing published", changed(steady) { $0.publishesAMode = false }, true),
      ("a steady update that switches a published mode off", changed(steady) { $0.disablingPublishedMode = true }, false),
      ("a steady update after the last attempt", changed(steady) { $0.exhausted = true }, false),
      ("a transient failure of a launch", launch, true),
      ("a renderer that never answered a launch", changed(launch) { $0.failure = .rendererUnavailable }, false),
      ("a launch before the selection recovered", changed(launch) { $0.recovered = false }, false),
      ("a launch with nothing published", changed(launch) { $0.publishesAMode = false }, false),
      ("a launch after the last attempt", changed(launch) { $0.exhausted = true }, false),
      ("the screen saver switched on beside the lock screen", changed(steady) { $0.screenSaver.now = true }, true),
      ("a renderer that never answered that switch", changed(steady) {
        $0.screenSaver.now = true
        $0.failure = .rendererUnavailable
      }, false),
      ("the committed lock screen switched off", changed(steady) {
        $0.lockScreen.now = false
        $0.screenSaver.now = true
      }, false),
      ("the committed screen saver switched off", changed(steady) { $0.screenSaver = Retry.Request(now: false, last: true) }, false),
      ("a Retry after the lock screen's request was forgotten", changed(steady) { $0.lockScreen.last = nil }, true),
    ]
    for row in rows {
      XCTAssertEqual(Retry.mayRetry(row.facts), row.retries, row.name)
    }
  }

  /// Only a failure that says it is transient is one; a renderer that never answered is a kind of
  /// its own, and anything else is neither.
  func testAFailureIsKnownByWhatItSays() {
    let rows: [(name: String, error: Error, failure: Retry.Failure)] = [
      ("a transient failure", LockScreenWallpaperFailure(message: "race", reason: .transient), .transient),
      ("a renderer that never answered", LockScreenReadinessReader.RendererUnavailable(), .rendererUnavailable),
      ("another failure of the selection", LockScreenWallpaperFailure(message: "copy", reason: .differentExtensionCopy), .other),
      ("any other error", CocoaError(.fileWriteUnknown), .other),
    ]
    for row in rows {
      XCTAssertEqual(Retry.Failure(row.error), row.failure, row.name)
    }
  }

  /// Each failure leaves the next attempt to the monitor, which first lets the ticks the back-off
  /// gives that attempt pass; the tick it lets through ends the wait. After the last attempt the
  /// back-off is spent.
  @MainActor
  func testEachFailureLetsTheBackOffsTicksPassBeforeTheMonitorTriesAgain() {
    let skips = LockScreenWallpaperService.transientRetrySkips
    var retry = Retry(skips: skips)
    let failed = target()
    for (attempt, skip) in skips.enumerated() {
      let name = "attempt \(attempt + 1)"
      XCTAssertFalse(retry.exhausted, name)
      retry.fail(failed)
      XCTAssertEqual(retry.failures, attempt + 1, name)
      for _ in 0..<skip {
        XCTAssertFalse(retry.tick(), name)
        XCTAssertTrue(retry.defers(failed), name)
      }
      XCTAssertTrue(retry.tick(), name)
      XCTAssertFalse(retry.defers(failed), name)
    }
    XCTAssertTrue(retry.exhausted)
  }

  /// An update for another target supersedes a failure that waits for the monitor, and the
  /// back-off starts over: other inputs, another content revision, or another request for either
  /// mode.
  @MainActor
  func testAnotherTargetSupersedesAFailureThatWaitsForTheMonitor() {
    let failed = target()
    let rows: [(name: String, change: (inout LockScreenPublishTarget) -> Void)] = [
      ("other inputs", { $0.inputs.removeAll() }),
      ("another content revision", { $0.contentRevision += 1 }),
      ("another lock-screen request", { $0.lockScreenRequested.toggle() }),
      ("another screen-saver request", { $0.screenSaverRequested.toggle() }),
    ]
    for row in rows {
      var retry = Retry(skips: LockScreenWallpaperService.transientRetrySkips)
      retry.fail(failed)
      retry.fail(failed)
      XCTAssertTrue(retry.defers(failed), row.name)
      var other = failed
      row.change(&other)
      XCTAssertFalse(retry.defers(other), row.name)
      XCTAssertEqual(retry.failures, 0, row.name)
      XCTAssertFalse(retry.defers(failed), row.name)
    }
  }

  /// A click's update runs at once, while the failures so far still count and the monitor still
  /// lets its ticks pass first. A reset forgets the failures, the ticks and the target.
  func testAClickRunsAtOnceAndAResetStartsOver() {
    var retry = Retry(skips: [0, 2, 4])
    let failed = target()
    retry.fail(failed)
    retry.fail(failed)
    retry.runNow()
    XCTAssertFalse(retry.defers(failed))
    XCTAssertEqual(retry.failures, 2)
    XCTAssertEqual([retry.tick(), retry.tick(), retry.tick()], [false, false, true])
    retry.fail(failed)
    XCTAssertTrue(retry.defers(failed))
    retry.reset()
    XCTAssertEqual(retry.failures, 0)
    XCTAssertFalse(retry.defers(failed))
    XCTAssertTrue(retry.tick())
  }

  private func changed(_ facts: Retry.Facts, _ change: (inout Retry.Facts) -> Void) -> Retry.Facts {
    var facts = facts
    change(&facts)
    return facts
  }

  private func target() -> LockScreenPublishTarget {
    LockScreenPublishTarget(
      inputs: [LockScreenPublishInput(
        followsDesktop: true, displayID: 1, displayUUID: "one", wallpaperID: "w", title: "W",
        projectPath: "/w", assetsPath: "/assets", fps: 30, scalingMode: 0, scalingFactor: 1,
        framing: .centered, paused: false)],
      contentRevision: 1, lockScreenRequested: true, screenSaverRequested: false)
  }
}
