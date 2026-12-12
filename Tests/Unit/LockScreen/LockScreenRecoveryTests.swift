import Darwin
import Foundation
import XCTest

@testable import WallpaperMachine

/// How the service carries a committed lock screen through failures, through whole updates on a
/// `LockScreenServiceRig`: which failures keep the committed selection for a later attempt, what
/// starts the back-off between attempts over, which acknowledgement confirms a first frame and how
/// long the wait for one lasts when something interrupts it, and which release markers an ended
/// renderer process leaves in the exchange.
final class LockScreenRecoveryTests: XCTestCase {
  private typealias Mode = LockScreenServiceRig.Mode
  private typealias Step = @MainActor (LockScreenServiceRig) async throws -> Void

  private struct FailureRow {
    let name: String
    let committed: [Mode]
    let failure: Error?
    let answering: Bool
    let trigger: @MainActor (LockScreenServiceRig) -> Void
    let keeps: Bool
  }

  private struct AcknowledgementRow {
    let name: String
    let file: LockScreenContent
    let content: LockScreenContent?
    var revision: String? = nil
    var displayID: UInt32 = 1
    let confirms: Bool
  }

  private struct RecorderRow {
    let name: String
    let committed: [Mode]
    let action: Step
    let log: [String]
  }

  private static let storeRace = LockScreenWallpaperFailure(message: "agent relaunching", reason: .transient)
  private var fixture: LockScreenServiceFixture!

  override func setUpWithError() throws {
    fixture = try LockScreenServiceFixture(for: self)
  }

  override func tearDownWithError() throws {
    try fixture?.tearDown()
  }

  /// The durable steps each kind of update takes, in order: the desktop taken over or handed back,
  /// each configuration persisted (with the modes it selects) and announced once the activation
  /// request beside it names the same revision, and each reload of the selection. The two failures
  /// an update retries at once, a desktop without an original and another copy of the extension,
  /// take every step of the attempt they end and of the one they start.
  @MainActor
  func testEachKindOfUpdateTakesItsDurableStepsInOrder() async throws {
    let noOriginal = LockScreenWallpaperFailure(message: "no original", reason: .desktopOriginalUnavailable)
    let rows = [
      RecorderRow(name: "an activation", committed: [], action: { rig in
        rig.switchOn([.lockScreen])
        await rig.settle("the activation")
      }, log: ["beforeActivation", "persist lock", "notify", "reload"]),
      RecorderRow(name: "a steady monitor tick", committed: [.lockScreen], action: { rig in
        _ = try await rig.tick()
      }, log: []),
      RecorderRow(name: "the lock screen switched off beside the screen saver", committed: [.lockScreen, .screenSaver],
        action: { rig in
          rig.service.setEnabled(false)
          await rig.settle("the relinquish")
        }, log: ["persist saver", "notify", "reload", "afterDeactivation"]),
      RecorderRow(name: "a lock screen without a first frame, demoted to the screen saver", committed: [], action: { rig in
        rig.answering = false
        rig.switchOn([.lockScreen, .screenSaver])
        await rig.settle("the demotion")
      }, log: [
        "beforeActivation", "persist lock+saver", "notify", "reload",
        "persist saver", "notify", "reload", "afterDeactivation",
      ]),
      RecorderRow(name: "the lock screen switched off", committed: [.lockScreen], action: { rig in
        rig.service.setEnabled(false)
        await rig.settle("the deactivation")
      }, log: [
        "persist none without scenes", "notify", "reload", "afterDeactivation",
        "persist lock without scenes", "notify",
      ]),
      RecorderRow(name: "a shutdown", committed: [.lockScreen], action: { rig in
        try await rig.service.shutdown()
      }, log: ["persist lock without scenes", "notify", "reload"]),
      RecorderRow(name: "a desktop without an original, retried without it", committed: [.lockScreen, .screenSaver],
        action: { rig in
          rig.nextFailure = noOriginal
          rig.changeWallpaper()
          await rig.settle("the retry without the desktop")
        }, log: [
          "persist lock+saver", "notify", "reload",
          "persist saver", "notify", "reload", "afterDeactivation",
        ]),
      RecorderRow(name: "another copy of the extension, repaired and retried", committed: [], action: { rig in
        rig.unanswered = 1
        rig.runningBundles = [rig.fixture.root.appendingPathComponent("other.appex")]
        rig.switchOn([.lockScreen])
        await rig.settle("the retry with the repaired copy")
      }, log: [
        "beforeActivation", "persist lock", "notify", "reload",
        "persist lock without scenes", "notify", "reload", "afterDeactivation",
        "beforeActivation", "persist lock", "notify", "reload",
      ]),
    ]
    for row in rows {
      try await withRig { rig in
        try await rig.start(row.committed)
        rig.clearLog()
        try await row.action(rig)
        XCTAssertEqual(rig.log, row.log, row.name)
      }
    }
  }

  /// A failure keeps the committed selection, for the monitor to try again, only when a later
  /// attempt can get past it and the update turns no committed mode off: a store race of any
  /// update that published, or a renderer that never answers an update that changed nothing but
  /// the wallpaper. Anything else is reported at once and hands the lock screen back to macOS.
  @MainActor
  func testAFailureKeepsTheCommittedSelectionOnlyWhenALaterAttemptCanGetPastIt() async throws {
    let other = LockScreenWallpaperFailure(message: "broken")
    let change: @MainActor (LockScreenServiceRig) -> Void = { $0.changeWallpaper() }
    let saverOff: @MainActor (LockScreenServiceRig) -> Void = { $0.service.setScreenSaverEnabled(false) }
    let activate: @MainActor (LockScreenServiceRig) -> Void = { $0.service.setEnabled(true) }
    let rows = [
      FailureRow(name: "a store race in a steady update", committed: [.lockScreen],
        failure: Self.storeRace, answering: true, trigger: change, keeps: true),
      FailureRow(name: "a renderer that never answers a steady update", committed: [.lockScreen],
        failure: nil, answering: false, trigger: change, keeps: true),
      FailureRow(name: "any other failure of a steady update", committed: [.lockScreen],
        failure: other, answering: true, trigger: change, keeps: false),
      FailureRow(name: "a store race while the screen saver is switched off",
        committed: [.lockScreen, .screenSaver], failure: Self.storeRace, answering: true, trigger: saverOff,
        keeps: false),
      FailureRow(name: "a store race in a first activation", committed: [],
        failure: Self.storeRace, answering: true, trigger: activate, keeps: true),
      FailureRow(name: "a renderer that never answers a first activation", committed: [],
        failure: nil, answering: false, trigger: activate, keeps: false),
    ]
    for row in rows {
      try await withRig { rig in
        try await rig.start(row.committed)
        rig.nextFailure = row.failure
        rig.answering = row.answering
        row.trigger(rig)
        await rig.settle("the failed update")
        XCTAssertEqual(
          [rig.service.errorMessage == nil, try rig.ownsDisplayOne()], [row.keeps, row.keeps], row.name)
      }
    }
  }

  /// After three failed attempts the next one waits three monitor ticks. A Retry click, or an
  /// attempt that succeeds, starts that count over: an attempt that fails after it is tried again
  /// at the very next tick.
  @MainActor
  func testARetryClickOrASuccessfulAttemptStartsTheBackOffOver() async throws {
    let rows: [(name: String, reset: Step)] = [
      ("a Retry click", { rig in
        rig.service.retry(lockScreen: true)
        await rig.settle("the attempt the click starts")
      }),
      ("a successful attempt", { rig in
        rig.failure = nil
        for _ in 0..<4 { _ = try await rig.tick() }
        rig.failure = Self.storeRace
        try XCTUnwrap(rig.watches[XCTUnwrap(rig.acknowledgedProcess)])()
        await rig.settle("the attempt the ended renderer starts")
      }),
    ]
    for row in rows {
      try await withRig { rig in
        rig.rendererProcess = 999_960
        try await rig.start([.lockScreen])
        rig.failure = Self.storeRace
        rig.changeWallpaper()
        await rig.settle("the first failed attempt")
        for _ in 0..<3 { _ = try await rig.tick() }
        try await row.reset(rig)
        let retried = try await rig.tick()
        XCTAssertTrue(retried, row.name)
      }
    }
  }

  /// A lock screen's first frame is taken only from an acknowledgement of the revision just
  /// published and of the display, written under the display's file or the lock screen's own,
  /// that names the desktop, the lock screen or no content.
  @MainActor
  func testAFirstFrameIsTakenOnlyFromAnAcknowledgementOfThisRevisionDisplayAndContent() async throws {
    let rows = [
      AcknowledgementRow(name: "the display's file, naming no content", file: .desktop, content: nil, confirms: true),
      AcknowledgementRow(name: "the display's file, naming the desktop", file: .desktop, content: .desktop,
        confirms: true),
      AcknowledgementRow(name: "the display's file, naming the lock screen", file: .desktop, content: .lockScreen,
        confirms: true),
      AcknowledgementRow(name: "the lock screen's own file", file: .lockScreen, content: .lockScreen, confirms: true),
      AcknowledgementRow(name: "the display's file, naming the screen saver", file: .desktop, content: .screenSaver,
        confirms: false),
      AcknowledgementRow(name: "the screen saver's own file", file: .screenSaver, content: .screenSaver,
        confirms: false),
      AcknowledgementRow(name: "another revision", file: .desktop, content: nil, revision: "another", confirms: false),
      AcknowledgementRow(name: "another display", file: .desktop, content: nil, displayID: 2, confirms: false),
    ]
    for row in rows {
      try await withRig(readinessTimeout: 0.5) { rig in
        let file = rig.fixture.exchange.appendingPathComponent(
          LockScreenReadiness.fileName(displayID: 1, content: row.file))
        rig.answer = { configuration in
          let readiness = LockScreenReadiness(
            revision: row.revision ?? configuration.revision, displayID: row.displayID, content: row.content)
          try JSONEncoder().encode(readiness).write(to: file)
        }
        try await rig.service.start()
        rig.switchOn([.lockScreen])
        await rig.settle("the first frame or the end of the wait for it")
        XCTAssertEqual(rig.service.isEnabled, row.confirms, row.name)
      }
    }
  }

  /// The wait for a lock screen's first frame ends when it would have without the interruption: a
  /// refresh halfway through resumes it, and switching the screen saver off renames the activation
  /// it waits for, but neither starts the wait again. Held up for three quarters of a wait, the
  /// update resumes it past that end, where even an acknowledgement already in place is too late,
  /// the renamed activation's included, though a wait started at the interruption would still run.
  /// The wait lasts four seconds, so a busy machine has two to deliver the interruption before its end.
  @MainActor
  func testTheWaitForAFirstFrameKeepsItsEndThroughARefreshAndARelinquish() async throws {
    let waiting = String(localized: "Waiting for the system wallpaper renderer…")
    let rows: [(name: String, modes: [Mode], interrupt: @MainActor (LockScreenWallpaperService) -> Void)] = [
      ("a refresh", [.lockScreen], { $0.refresh() }),
      ("switching the screen saver off", [.lockScreen, .screenSaver], { $0.setScreenSaverEnabled(false) }),
    ]
    for row in rows {
      try await withRig(readinessTimeout: 4) { rig in
        rig.answering = false
        try await rig.service.start()
        rig.switchOn(row.modes)
        await rig.fixture.waitFor("the wait for a first frame") { rig.service.status == waiting }
        try await Task.sleep(for: .seconds(rig.readinessTimeout / 2))
        rig.stalling = true
        rig.answering = true
        row.interrupt(rig.service)
        await rig.settle("the end of the wait")
        XCTAssertEqual([rig.service.isEnabled, rig.service.errorMessage == nil], [false, false], row.name)
      }
    }
  }

  @MainActor
  func testAReleasedRendererRepublishesWithoutChangingTheCommittedSettingsReadings() async throws {
    let rig = LockScreenServiceRig(fixture, readinessTimeout: 5)
    rig.rendererProcess = 999_930
    try await rig.start([.lockScreen, .screenSaver])
    let readings = [rig.service.status, rig.service.screenSaverStatus]
    let ended = try XCTUnwrap(rig.acknowledgedProcess)
    try Data().write(to: fixture.exchange.appendingPathComponent(LockScreenHostRelease.fileName(processID: ended)))
    rig.clearLog()
    rig.answering = false
    try XCTUnwrap(rig.watches[ended])()
    await fixture.waitFor("the renderer's replacement selection to reload") { rig.log.contains("reload") }
    XCTAssertTrue(rig.service.isBusy, "The replacement has not drawn a frame yet")
    XCTAssertFalse(rig.service.isChangingSettings)
    XCTAssertEqual([rig.service.status, rig.service.screenSaverStatus], readings)

    try rig.acknowledge(fixture.publishedConfiguration())
    await rig.settle("the replacement's first frame")
    XCTAssertTrue(rig.service.isEnabled && rig.service.screenSaverEnabled)
    XCTAssertNil(rig.service.errorMessage)
  }

  /// A renderer process that ends while another live process already serves every display of the
  /// committed lock screen was replaced, not lost: nothing is published again, and no release
  /// marker is read or removed, its own or another ended process's.
  @MainActor
  func testARendererReplacedByALiveProcessLeavesEveryReleaseMarkerInPlace() async throws {
    let rig = LockScreenServiceRig(fixture)
    rig.rendererProcess = 999_940
    try await rig.start([.lockScreen])
    let ended = try XCTUnwrap(rig.acknowledgedProcess)
    let exited = try XCTUnwrap(rig.watches[ended])
    try rig.acknowledge(fixture.publishedConfiguration(), as: getpid())
    let markers = [ended, 999_939].map {
      fixture.exchange.appendingPathComponent(LockScreenHostRelease.fileName(processID: $0)).path
    }
    for marker in markers { XCTAssertTrue(FileManager.default.createFile(atPath: marker, contents: nil)) }
    let publications = rig.publications
    exited()
    XCTAssertFalse(rig.service.isBusy, "a replaced renderer starts no update")
    XCTAssertEqual(rig.publications, publications)
    XCTAssertEqual(markers.filter { FileManager.default.fileExists(atPath: $0) }, markers)
  }

  /// Taking the host release of an ended renderer reports whether it left a marker and removes
  /// that marker and the marker of every other process that no longer exists or has no number.
  /// The markers of processes that still exist, even ones the app may not signal, stay.
  @MainActor
  func testTakingAHostReleaseRemovesOnlyTheMarkersOfProcessesThatAreGone() throws {
    let ended: Int32 = 999_950
    let rows: [(name: String, kept: Bool)] = [
      (LockScreenHostRelease.fileName(processID: ended), false),
      (LockScreenHostRelease.fileName(processID: 999_951), false),
      (LockScreenHostRelease.prefix + "unnumbered", false),
      (LockScreenHostRelease.fileName(processID: getpid()), true),
      (LockScreenHostRelease.fileName(processID: 1), true),
      (LockScreenConfiguration.fileName, true),
    ]
    for row in rows {
      XCTAssertTrue(FileManager.default.createFile(
        atPath: fixture.exchange.appendingPathComponent(row.name).path, contents: nil))
    }
    XCTAssertTrue(LockScreenWallpaperService.takeHostRelease(exchange: fixture.exchange, processID: ended))
    let left = try FileManager.default.contentsOfDirectory(atPath: fixture.exchange.path)
    XCTAssertEqual(Set(left), Set(rows.filter(\.kept).map(\.name)))
    XCTAssertFalse(LockScreenWallpaperService.takeHostRelease(exchange: fixture.exchange, processID: ended))
  }

  /// Runs a row of a table on a rig over a fixture of its own, and removes that fixture before the
  /// next row starts, whether the row passes or throws: each row starts from nothing.
  @MainActor
  private func withRig(readinessTimeout: TimeInterval = 1, _ row: Step) async throws {
    let fixture = try LockScreenServiceFixture(for: self)
    var running = true
    defer { if running { try? fixture.tearDown() } }
    try await row(LockScreenServiceRig(fixture, readinessTimeout: readinessTimeout))
    running = false
    try fixture.tearDown()
  }
}
