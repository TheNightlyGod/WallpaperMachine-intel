import Foundation
import XCTest

@testable import WallpaperMachine

/// Which slots of a mode's bound playlists a rotation advances, and when it runs.
final class LockScreenPlaylistRotationTests: XCTestCase {
  private typealias Rotation = LockScreenPlaylistRotation
  private typealias Scope = Rotation.Scope

  /// The rotations that ran, by name, with the priority each ran at.
  private final class Rotations: @unchecked Sendable {
    private let lock = NSLock()
    private var ran: [(name: String, priority: TaskPriority)] = []
    var names: [String] { lock.withLock { ran.map(\.name) } }
    var priorities: [TaskPriority] { lock.withLock { ran.map(\.priority) } }

    func note(_ name: String) {
      let priority = Task.currentPriority
      lock.withLock { ran.append((name, priority)) }
    }
  }

  private static let unlocked = Notification.Name("LockScreenPlaylistRotationTests.unlocked")
  private static let stopped = Notification.Name("LockScreenPlaylistRotationTests.stopped")

  /// Sources for all displays advance the slot they share when they are a playlist. Sources per
  /// display advance each display the mode or the desktop was last published on or that is
  /// online, else each display with a source of its own: in sorted order, once whatever the case
  /// of its UUID, when its choice is a playlist. Only sources per display ask which are online.
  @MainActor
  func testARotationAdvancesTheSlotsOfItsModesPlaylists() {
    let perDisplay = LockScreenModeSources(
      usesPerDisplay: true, perDisplay: ["one": .playlist("P"), "two": .playlist("Q"), "three": .wallpaper("w")])
    let both = [Scope(display: "one", planID: "P"), Scope(display: "two", planID: "Q")]
    let rows: [(name: String, sources: LockScreenModeSources, content: LockScreenContent,
      published: [LockScreenPublishInput], online: [String], scopes: [Scope])] = [
      ("a playlist for all displays", LockScreenModeSources(allDisplays: .playlist("P")), .lockScreen,
        [input("one", .lockScreen)], ["two"], [Scope(display: nil, planID: "P")]),
      ("a wallpaper for all displays", LockScreenModeSources(allDisplays: .wallpaper("w")), .lockScreen, [], [], []),
      ("the displays the lock screen and the desktop were published on", perDisplay, .lockScreen,
        [input("one", .lockScreen), input("two", .desktop), input("three", .screenSaver)], [], both),
      ("the displays the screen saver was published on", perDisplay, .screenSaver,
        [input("one", .lockScreen), input("two", .screenSaver)], [], [Scope(display: "two", planID: "Q")]),
      ("an online display beside a published one", perDisplay, .lockScreen, [input("one", .lockScreen)], ["two"], both),
      ("each display with a source of its own, when none is published or online", perDisplay, .lockScreen,
        [input("two", .screenSaver)], [], both),
      ("a display without a source of its own, under the playlist for all displays",
        LockScreenModeSources(allDisplays: .playlist("A"), usesPerDisplay: true, perDisplay: ["one": .wallpaper("w")]),
        .lockScreen, [], ["one", "four"], [Scope(display: "four", planID: "A")]),
      ("one display under two cases",
        LockScreenModeSources(usesPerDisplay: true, perDisplay: ["abc": .playlist("P"), "ABC": .playlist("P")]),
        .lockScreen, [], [], [Scope(display: "ABC", planID: "P")]),
    ]
    for row in rows {
      var asked = 0
      let facts = Rotation.Facts(sources: row.sources, content: row.content, published: row.published) {
        asked += 1
        return row.online
      }
      XCTAssertEqual(Rotation.scopes(facts), row.scopes, row.name)
      XCTAssertEqual(asked, row.sources.usesPerDisplay ? 1 : 0, row.name)
    }
  }

  /// A notification hands its mode over while the rotation observes: from its start, once
  /// however often it starts, until it stops.
  @MainActor
  func testANotificationHandsItsModeOverWhileObserved() async {
    let center = NotificationCenter()
    let rotation = Rotation(center: center, unlocked: Self.unlocked, screenSaverStopped: Self.stopped, settle: {})
    var modes: [Bool] = []
    rotation.onNotification = { modes.append($0) }
    center.post(name: Self.unlocked, object: nil)
    rotation.start()
    rotation.start()
    center.post(name: Self.unlocked, object: nil)
    center.post(name: Self.stopped, object: nil)
    await delivered(on: center)
    rotation.stop()
    center.post(name: Self.stopped, object: nil)
    rotation.start()
    center.post(name: Self.stopped, object: nil)
    await delivered(on: center)
    XCTAssertEqual(modes, [true, false, false])
  }

  /// A rotation runs once its settle delay has passed, at utility priority, in a wait of its mode's
  /// own: a newer wait of the same mode replaces it, and a switch-off cancels only its mode's.
  @MainActor
  func testAWaitRunsItsRotationOnceTheSettleDelayPasses() async {
    let sleeper = ManualSleeper()
    let rotations = Rotations()
    let rotation = Rotation(
      center: nil, unlocked: Self.unlocked, screenSaverStopped: Self.stopped,
      settle: { try await sleeper.sleep(.seconds(3)) })
    rotation.schedule(lockScreen: true) { rotations.note("replaced") }
    rotation.schedule(lockScreen: true) { rotations.note("lock screen") }
    rotation.schedule(lockScreen: false) { rotations.note("screen saver") }
    await waitUntil("both waits") { sleeper.pendingCount == 2 }
    rotation.cancel(lockScreen: false)
    sleeper.fireAll()
    await waitUntil("the lock screen's rotation") { rotations.names == ["lock screen"] && sleeper.cancelledCount == 2 }
    XCTAssertEqual(rotations.priorities, [.utility])
  }

  /// A stop cancels both modes' waits, and so does the end of the rotation that holds them.
  @MainActor
  func testAStopOrTheRotationsEndCancelsItsWaits() async {
    let sleeper = ManualSleeper()
    let rotations = Rotations()
    let settle: @Sendable () async throws -> Void = { try await sleeper.sleep(.seconds(3)) }
    let stopped = Rotation(center: nil, unlocked: Self.unlocked, screenSaverStopped: Self.stopped, settle: settle)
    stopped.schedule(lockScreen: true) { rotations.note("stopped lock screen") }
    stopped.schedule(lockScreen: false) { rotations.note("stopped screen saver") }
    await waitUntil("both waits") { sleeper.pendingCount == 2 }
    stopped.stop()
    XCTAssertEqual(sleeper.cancelledCount, 2)
    var released: Rotation? = Rotation(
      center: nil, unlocked: Self.unlocked, screenSaverStopped: Self.stopped, settle: settle)
    released?.schedule(lockScreen: false) { rotations.note("released screen saver") }
    await waitUntil("its wait") { sleeper.pendingCount == 1 }
    released = nil
    XCTAssertEqual(sleeper.cancelledCount, 3)
    sleeper.fireAll()
    XCTAssertEqual(rotations.names, [])
  }

  /// What a mode's service published on display `uuid` for `content`.
  private func input(_ uuid: String, _ content: LockScreenContent) -> LockScreenPublishInput {
    LockScreenPublishInput(
      content: content, followsDesktop: true, displayID: 1, displayUUID: uuid, wallpaperID: "w", title: "W",
      projectPath: "/w", assetsPath: "/assets", fps: 30, scalingMode: 0, scalingFactor: 1, framing: .centered,
      paused: false)
  }

  /// Returns once the observers of `center` took every notification posted so far, whether a post
  /// ran them at once or queued them on the main queue: a later post reaches its own observer there
  /// only after them.
  @MainActor
  private func delivered(on center: NotificationCenter) async {
    let name = Notification.Name("LockScreenPlaylistRotationTests.delivered")
    let reached = expectation(description: "the notifications posted so far")
    let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in reached.fulfill() }
    center.post(name: name, object: nil)
    await fulfillment(of: [reached], timeout: 5)
    center.removeObserver(token)
  }

  @MainActor
  private func waitUntil(_ what: String, _ condition: () -> Bool) async {
    for _ in 0..<500 where !condition() {
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(condition(), "timed out waiting for " + what)
  }
}
