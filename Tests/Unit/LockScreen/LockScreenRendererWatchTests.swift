import XCTest

@testable import WallpaperMachine

/// What the exit of a watched renderer process is, counted against the limits within a window, and
/// which processes the watch follows and retires.
final class LockScreenRendererWatchTests: XCTestCase {
  private typealias Watch = LockScreenRendererWatch
  private let limits = Watch.Limits(losses: 3, releases: 10, window: .seconds(600))
  private let dead: Int32 = 999_901
  private var exchange: URL!

  override func setUpWithError() throws {
    exchange = FileManager.default.temporaryDirectory.appendingPathComponent(
      "lock-screen-renderer-watch-tests-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: exchange, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: exchange)
  }

  /// An exit is a replacement when another live process acknowledged every lock-screen display, and
  /// the exited process's release marker is then left alone. Otherwise the marker makes it a
  /// release while fewer than ten came within the window, and any other exit is a loss: the fourth
  /// within the window is a failure, after which none counts. An exit a window old counts no more.
  func testAnExitIsJudgedByItsSuccessorsItsMarkerAndTheExitsWithinTheWindow() {
    let base = ContinuousClock.now
    let soon = base + .seconds(1)
    let late = base + .seconds(600)
    let tenReleases = Array(repeating: base, count: 10)
    let threeLosses = Array(repeating: base, count: 3)
    let rows: [(name: String, facts: Watch.Facts, alive: Set<Int32>, marker: Bool, verdict: Watch.Verdict)] = [
      ("a live successor on every display", facts([[1, 2], [3]], now: soon), [2, 3], true, verdict(.replaced)),
      ("a display whose other process is gone", facts([[1, 2], [3]], now: soon), [2], false, verdict(.lost, losses: [soon])),
      ("a display no other process acknowledged", facts([[1, 2], [1]], now: soon), [1, 2], false, verdict(.lost, losses: [soon])),
      ("a release", facts([[1]], now: soon), [], true, verdict(.released, releases: [soon])),
      ("the tenth release in the window", facts([[1]], now: soon, releases: Array(tenReleases.dropLast())), [], true,
        verdict(.released, releases: Array(tenReleases.dropLast()) + [soon])),
      ("a release past the limit", facts([[1]], now: soon, releases: tenReleases), [], true,
        verdict(.lost, releases: tenReleases, losses: [soon])),
      ("a release once the others are a window old", facts([[1]], now: late, releases: tenReleases), [], true,
        verdict(.released, releases: [late])),
      ("a loss", facts([[1]], now: soon), [], false, verdict(.lost, losses: [soon])),
      ("the third loss in the window", facts([[1]], now: soon, losses: Array(threeLosses.dropLast())), [], false,
        verdict(.lost, losses: Array(threeLosses.dropLast()) + [soon])),
      ("the fourth loss in the window", facts([[1]], now: soon, losses: threeLosses), [], false, verdict(.failed)),
      ("a loss once the others are a window old", facts([[1]], now: late, releases: [base], losses: threeLosses), [], false,
        verdict(.lost, losses: [late])),
    ]
    for row in rows {
      var asked = false
      let verdict = Watch.verdict(row.facts, limits: limits, isAlive: { row.alive.contains($0) }) {
        asked = true
        return row.marker
      }
      XCTAssertEqual(verdict, row.verdict, row.name)
      XCTAssertEqual(asked, row.verdict.outcome != .replaced, row.name)
    }
  }

  /// The watch follows each process that acknowledged the committed lock screen. One that exits is
  /// reported once and followed no more, and arming the next revision drops those that do not
  /// acknowledge it.
  @MainActor
  func testTheWatchFollowsTheProcessesThatAcknowledged() throws {
    var callbacks: [Int32: @MainActor () -> Void] = [:]
    var active: Set<Int32> = []
    var exits: [Int32] = []
    let watch = makeWatch(watching: { pid, exited in
      callbacks[pid] = exited
      active.insert(pid)
      return { active.remove(pid) }
    })
    watch.onExit = { exits.append($0) }
    try acknowledge(revision: "one", display: 1, process: dead)
    try acknowledge(revision: "one", display: 2, process: dead + 1, content: .lockScreen)
    try acknowledge(revision: "one", display: 3, process: 0)
    watch.arm(configuration("one", displays: [1, 2, 3]))
    XCTAssertEqual(active, [dead, dead + 1])
    callbacks[dead]?()
    callbacks[dead]?()
    XCTAssertEqual(exits, [dead])
    XCTAssertEqual(active, [dead + 1])
    try acknowledge(revision: "two", display: 1, process: dead + 2)
    watch.arm(configuration("two", displays: [1, 2]))
    XCTAssertEqual(active, [dead + 2])
  }

  /// An exit whose display another live process already serves is a replacement: the watch follows
  /// that process instead, takes no release marker and counts nothing. Other exits count until a
  /// switch forgets them, the fourth within the window being a failure.
  @MainActor
  func testAReplacedExitCountsNothingAndOtherExitsCountUntilForgotten() throws {
    var active: Set<Int32> = []
    var markers: [Int32] = []
    let live = getpid()
    let watch = makeWatch(
      watching: { pid, _ in
        active.insert(pid)
        return { active.remove(pid) }
      },
      takeHostRelease: {
        markers.append($0)
        return false
      })
    try acknowledge(revision: "one", display: 1, process: dead)
    try acknowledge(revision: "one", display: 1, process: live, content: .lockScreen)
    let committed = configuration("one", displays: [1])
    watch.arm(committed)
    XCTAssertEqual(watch.outcome(ofExit: dead, committed: committed), .replaced)
    XCTAssertEqual(active, [live])
    XCTAssertEqual(markers, [])
    XCTAssertEqual((0..<2).map { _ in watch.outcome(ofExit: live, committed: committed) }, [.lost, .lost])
    watch.forgetExits()
    XCTAssertEqual(
      (0..<4).map { _ in watch.outcome(ofExit: live, committed: committed) }, [.lost, .lost, .lost, .failed])
    XCTAssertEqual(markers, Array(repeating: live, count: 6))
  }

  /// Before a new publication the watch retires the processes it follows and those that
  /// acknowledged the published revision, and follows none.
  @MainActor
  func testANewPublicationRetiresTheWatchedAndTheAcknowledgingProcesses() throws {
    var active: Set<Int32> = []
    let watch = makeWatch(watching: { pid, _ in
      active.insert(pid)
      return { active.remove(pid) }
    })
    try acknowledge(revision: "one", display: 1, process: dead)
    watch.arm(configuration("one", displays: [1]))
    try acknowledge(revision: "two", display: 2, process: dead + 1, content: .lockScreen)
    try acknowledge(revision: "two", display: 3, process: 0)
    watch.retire(configuration("two", displays: [2, 3]))
    XCTAssertEqual(watch.retiring, [dead, dead + 1])
    XCTAssertEqual(active, [])
    watch.forgetRetiring()
    XCTAssertEqual(watch.retiring, [])
  }

  private func facts(
    _ acknowledgers: [[Int32]], now: ContinuousClock.Instant,
    releases: [ContinuousClock.Instant] = [], losses: [ContinuousClock.Instant] = []
  ) -> Watch.Facts {
    Watch.Facts(process: 1, acknowledgers: acknowledgers, now: now, budget: Watch.Budget(releases: releases, losses: losses))
  }

  private func verdict(
    _ outcome: Watch.Outcome, releases: [ContinuousClock.Instant] = [], losses: [ContinuousClock.Instant] = []
  ) -> Watch.Verdict {
    Watch.Verdict(outcome: outcome, budget: Watch.Budget(releases: releases, losses: losses))
  }

  @MainActor
  private func makeWatch(
    watching: @escaping (Int32, @escaping @MainActor () -> Void) -> () -> Void,
    takeHostRelease: @escaping (Int32) -> Bool = { _ in false }
  ) -> Watch {
    let reader = LockScreenReadinessReader(
      exchange: exchange, expectedExtensionBundle: URL(fileURLWithPath: "/expected.appex"),
      runningExtensionBundles: { [] }, readinessTimeout: 1)
    return Watch(reader: reader, limits: limits, watchProcessExit: watching, takeHostRelease: takeHostRelease)
  }

  private func configuration(_ revision: String, displays: [UInt32]) -> LockScreenConfiguration {
    LockScreenConfiguration(revision: revision, scenes: displays.map { display in
      LockScreenScene(
        displayID: display, title: "Scene", projectPath: "project.json", assetsPath: "assets",
        fps: 30, scalingMode: 3, scalingFactor: 1, paused: false)
    })
  }

  private func acknowledge(
    revision: String, display: UInt32, process: Int32, content: LockScreenContent = .desktop
  ) throws {
    let readiness = LockScreenReadiness(
      revision: revision, displayID: display, error: nil, processID: process, content: content)
    try JSONEncoder().encode(readiness).write(
      to: exchange.appendingPathComponent(LockScreenReadiness.fileName(displayID: display, content: content)))
  }
}
