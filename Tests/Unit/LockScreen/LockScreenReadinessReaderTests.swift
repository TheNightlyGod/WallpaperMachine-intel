import XCTest

@testable import WallpaperMachine

/// What the reader takes from the exchange: a display's acknowledgement of a revision, the
/// failures reported, and an activation's first frames.
final class LockScreenReadinessReaderTests: XCTestCase {
  private let expected = URL(
    fileURLWithPath: "/Applications/WallpaperMachine.app/Contents/Extensions/WallpaperMachineExtension.appex")
  private var exchange: URL!

  override func setUpWithError() throws {
    exchange = FileManager.default.temporaryDirectory.appendingPathComponent(
      "lock-screen-readiness-reader-tests-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: exchange, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: exchange)
  }

  /// An acknowledgement counts for the revision, display and content it names, read from the
  /// content's own file, else from the older file, which counts for any content it does not name
  /// otherwise.
  @MainActor
  func testAnAcknowledgementCountsOnlyForTheRevisionDisplayAndContentItNames() throws {
    let rows: [(name: String, file: LockScreenContent, written: LockScreenReadiness, counts: Bool)] = [
      ("the lock screen's own file", .lockScreen,
        LockScreenReadiness(revision: "r", displayID: 1, error: nil, content: .lockScreen), true),
      ("the older file, naming no content", .desktop, LockScreenReadiness(revision: "r", displayID: 1, error: nil), true),
      ("the older file, naming the desktop", .desktop,
        LockScreenReadiness(revision: "r", displayID: 1, error: nil, content: .desktop), false),
      ("the screen saver's file", .screenSaver,
        LockScreenReadiness(revision: "r", displayID: 1, error: nil, content: .screenSaver), false),
      ("another revision", .lockScreen,
        LockScreenReadiness(revision: "old", displayID: 1, error: nil, content: .lockScreen), false),
      ("another display", .lockScreen,
        LockScreenReadiness(revision: "r", displayID: 2, error: nil, content: .lockScreen), false),
    ]
    for (index, row) in rows.enumerated() {
      let folder = exchange.appendingPathComponent("\(index)", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try write(row.written, as: row.file, display: 1, in: folder)
      let reader = LockScreenReadinessReader(
        exchange: folder, expectedExtensionBundle: expected, runningExtensionBundles: { [] }, readinessTimeout: 1)
      XCTAssertEqual(reader.readiness(displayID: 1, revision: "r", content: .lockScreen) != nil, row.counts, row.name)
    }
  }

  /// The extension's own failure comes first, then the first error a display reported for any of
  /// its contents, unless a retiring process reported it.
  @MainActor
  func testAFailureIsTheExtensionsOwnOrADisplaysUnlessARetiringProcessReportedIt() throws {
    let configuration = LockScreenConfiguration(revision: "r", scenes: [scene(1)], screenSaverEnabled: true)
    let reader = reader()
    XCTAssertNil(message { try reader.checkFailures(configuration, retiring: []) })
    try write(
      LockScreenReadiness(revision: "r", displayID: 1, error: "saver failed", processID: 7, content: .screenSaver),
      as: .screenSaver, display: 1)
    XCTAssertEqual(message { try reader.checkFailures(configuration, retiring: []) }, "saver failed")
    XCTAssertNil(message { try reader.checkFailures(configuration, retiring: [7]) })
    let status = LockScreenExtensionStatus(
      revision: "r", bundlePath: expected.path, supportedVersion: LockScreenConfiguration.supportedVersion,
      error: "unreadable")
    try JSONEncoder().encode(status).write(to: exchange.appendingPathComponent(LockScreenExtensionStatus.fileName))
    let extensionFailure = try XCTUnwrap(
      LockScreenExtensionDiagnostics.failure(status: status, revision: "r", expectedBundle: expected))
    XCTAssertEqual(message { try reader.checkFailures(configuration, retiring: []) }, extensionFailure.message)
  }

  /// One look counts the first frames once every lock-screen display has acknowledged, from a
  /// process that is not retiring, and returns the notes they are held with; a display's error
  /// throws at once.
  @MainActor
  func testFirstFramesCountOnceEveryDisplayHasAcknowledged() throws {
    let configuration = LockScreenConfiguration(revision: "r", scenes: [scene(1), scene(2)])
    let reader = reader()
    try write(LockScreenReadiness(revision: "r", displayID: 1, error: nil, processID: 5), as: .desktop, display: 1)
    XCTAssertNil(try reader.frames(of: configuration, retiring: []))
    try write(
      LockScreenReadiness(revision: "r", displayID: 2, error: nil, held: "held", processID: 6, content: .lockScreen),
      as: .lockScreen, display: 2)
    XCTAssertEqual(try reader.frames(of: configuration, retiring: []), [2: "held"])
    XCTAssertNil(try reader.frames(of: configuration, retiring: [6]))
    XCTAssertNil(try reader.frames(of: configuration, retiring: [5]))
    try write(
      LockScreenReadiness(revision: "r", displayID: 1, error: "no surface", processID: 5, content: .lockScreen),
      as: .lockScreen, display: 1)
    XCTAssertEqual(message { _ = try reader.frames(of: configuration, retiring: []) }, "no surface")
  }

  /// A wait whose frames are in returns their notes at once. One past its end says why no frame
  /// came: another copy of the extension still running, else the renderer not loading.
  @MainActor
  func testAWaitPastItsEndSaysWhyNoFrameCame() async throws {
    let configuration = LockScreenConfiguration(revision: "r", scenes: [scene(1)])
    let past = Date(timeIntervalSinceNow: -1)
    let other = URL(fileURLWithPath: "/Volumes/Other/WallpaperMachine.app/Contents/Extensions/WallpaperMachineExtension.appex")
    do {
      _ = try await reader().awaitFrames(configuration, until: past, retiring: [])
      XCTFail("a wait past its end returned")
    } catch {
      XCTAssertTrue(error is LockScreenReadinessReader.RendererUnavailable, "\(error)")
    }
    do {
      _ = try await reader(running: [expected, other]).awaitFrames(configuration, until: past, retiring: [])
      XCTFail("a wait past its end returned")
    } catch {
      XCTAssertEqual((error as? LockScreenWallpaperFailure)?.reason, .differentExtensionCopy, "\(error)")
    }
    try write(LockScreenReadiness(revision: "r", displayID: 1, error: nil, held: "held", processID: 5), as: .desktop, display: 1)
    let noted = try await reader().awaitFrames(configuration, until: Date(timeIntervalSinceNow: 30), retiring: [])
    XCTAssertEqual(noted, [1: "held"])
  }

  @MainActor
  private func reader(running: [URL] = []) -> LockScreenReadinessReader {
    LockScreenReadinessReader(
      exchange: exchange, expectedExtensionBundle: expected, runningExtensionBundles: { running }, readinessTimeout: 1)
  }

  private func scene(_ display: UInt32) -> LockScreenScene {
    LockScreenScene(
      displayID: display, title: "Scene", projectPath: "project.json", assetsPath: "assets",
      fps: 30, scalingMode: 3, scalingFactor: 1, paused: false)
  }

  private func write(
    _ readiness: LockScreenReadiness, as content: LockScreenContent, display: UInt32, in folder: URL? = nil
  ) throws {
    try JSONEncoder().encode(readiness).write(
      to: (folder ?? exchange).appendingPathComponent(LockScreenReadiness.fileName(displayID: display, content: content)))
  }

  private func message(of body: () throws -> Void) -> String? {
    do {
      try body()
      return nil
    } catch {
      return error.localizedDescription
    }
  }
}
