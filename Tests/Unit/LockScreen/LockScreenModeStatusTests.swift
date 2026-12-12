import XCTest

@testable import WallpaperMachine

/// Whether each mode is on once an update is done, and which status line its row shows.
final class LockScreenModeStatusTests: XCTestCase {
  private typealias Status = LockScreenModeStatus

  /// The lock screen shows when it is asked for, published on a display and past its first frame.
  /// Its row says so with the number of displays, unless it failed; otherwise it waits for the
  /// renderer while the first frame is due, or for a wallpaper on a connected display.
  func testTheLockScreensRowFollowsItsFacts() {
    let shown = Status.LockScreenFacts(
      requested: true, published: true, displays: 2, awaitingFirstFrame: false, failed: false)
    let rows: [(name: String, facts: Status.LockScreenFacts, enabled: Bool, status: Status)] = [
      ("shown on two displays", shown, true, .enabled(displays: 2)),
      ("not asked for", changed(shown) { $0.requested = false }, false, .off),
      ("not asked for, after a failure", changed(shown) {
        $0.requested = false
        $0.failed = true
      }, false, .off),
      ("failed while it shows", changed(shown) { $0.failed = true }, true, .actionRequired),
      ("waiting for its first frame", changed(shown) { $0.awaitingFirstFrame = true }, false, .waitingForRenderer),
      ("failed while it waits", changed(shown) {
        $0.awaitingFirstFrame = true
        $0.failed = true
      }, false, .actionRequired),
      ("published on no display", changed(shown) { $0.displays = 0 }, false, .waitingForWallpaper),
      ("not published", changed(shown) { $0.published = false }, false, .waitingForWallpaper),
    ]
    for row in rows {
      XCTAssertEqual(row.facts.enabled, row.enabled, row.name)
      XCTAssertEqual(Status.lockScreen(row.facts), row.status, row.name)
    }
  }

  /// The screen saver is selected when it is asked for and published on a display. Its row says so
  /// with the number of displays, unless it failed; otherwise it waits for a wallpaper on a
  /// connected display when every display follows the desktop, and finds no compatible display
  /// when one has a wallpaper of its own. Whether every display follows the desktop is asked only
  /// of a screen saver that is asked for, has not failed and is selected for no display, once.
  func testTheScreenSaversRowFollowsItsFacts() {
    let selected = Status.ScreenSaverFacts(requested: true, published: true, displays: 1, failed: false)
    let rows: [(name: String, facts: Status.ScreenSaverFacts, followsDesktop: Bool, enabled: Bool, status: Status,
      asks: Bool)] = [
      ("selected for a display", selected, false, true, .selected(displays: 1), false),
      ("not asked for", changed(selected) { $0.requested = false }, true, false, .off, false),
      ("not asked for, after a failure", changed(selected) {
        $0.requested = false
        $0.failed = true
      }, true, false, .off, false),
      ("failed while it is selected", changed(selected) { $0.failed = true }, true, true, .actionRequired, false),
      ("following the desktop on no display", changed(selected) { $0.displays = 0 }, true, false,
        .waitingForWallpaper, true),
      ("not published, following the desktop", changed(selected) { $0.published = false }, true, false,
        .waitingForWallpaper, true),
      ("a wallpaper of its own on no display", changed(selected) { $0.displays = 0 }, false, false,
        .noCompatibleDisplay, true),
      ("not published, with a wallpaper of its own", changed(selected) { $0.published = false }, false, false,
        .noCompatibleDisplay, true),
      ("a wallpaper of its own, failed", changed(selected) {
        $0.displays = 0
        $0.failed = true
      }, false, false, .actionRequired, false),
    ]
    for row in rows {
      var asked = 0
      let status = Status.screenSaver(row.facts) {
        asked += 1
        return row.followsDesktop
      }
      XCTAssertEqual(row.facts.enabled, row.enabled, row.name)
      XCTAssertEqual(status, row.status, row.name)
      XCTAssertEqual(asked, row.asks ? 1 : 0, row.name + ": whether it asked if every display follows the desktop")
    }
  }

  private func changed<Facts>(_ facts: Facts, _ change: (inout Facts) -> Void) -> Facts {
    var facts = facts
    change(&facts)
    return facts
  }
}
