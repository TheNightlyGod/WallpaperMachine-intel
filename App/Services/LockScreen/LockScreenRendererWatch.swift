import Darwin
import Foundation

/// Exit watches on the extension processes that acknowledged the committed lock screen. macOS
/// keeps a renderer whose process died as its wallpaper and shows nothing, never reloading it, so
/// an exit is answered by publishing again, up to limits within a window. A new publication
/// retires the processes that served the one before: they may acknowledge it before
/// WallpaperAgent's reload ends them, and only their replacements can confirm it.
@MainActor
final class LockScreenRendererWatch {
  /// How many exits within `window` are recovered from before the next one is a failure.
  struct Limits {
    /// Exits that are not releases.
    var losses: Int
    /// Exits after macOS closed every connection, recovered from before the next one counts like
    /// any other exit. The marker shows the disconnection, not why the process then ended, so a
    /// renderer that keeps dying in that state still reaches the limit.
    var releases: Int
    var window: Duration
  }

  /// The instants of the exits recovered from within the window.
  struct Budget: Equatable {
    var releases: [ContinuousClock.Instant] = []
    var losses: [ContinuousClock.Instant] = []
  }

  /// What the exit of a watched process knows.
  struct Facts {
    /// The process that exited.
    var process: Int32
    /// For each lock-screen display of the committed revision, the processes its
    /// acknowledgements name: the desktop's, then the lock screen's.
    var acknowledgers: [[Int32]]
    var now: ContinuousClock.Instant
    var budget: Budget
  }

  enum Outcome: Equatable {
    /// Another live process had already drawn the committed revision on every display.
    case replaced
    /// macOS closed the process's connections before it ended, which it does while the Mac is
    /// unlocked: not the renderer failing.
    case released
    /// The process ended; publishing again lets macOS reload it.
    case lost
    /// One exit more than the limit within the window.
    case failed
  }

  struct Verdict: Equatable {
    var outcome: Outcome
    /// The exits counted from now on.
    var budget: Budget
  }

  /// Called with each watched process that exits.
  var onExit: (@MainActor (Int32) -> Void)?
  /// Processes whose acknowledgements cannot confirm the next publication.
  private(set) var retiring: Set<Int32> = []
  private let reader: LockScreenReadinessReader
  private let limits: Limits
  private let watchProcessExit: (Int32, @escaping @MainActor () -> Void) -> () -> Void
  private let takeHostRelease: (Int32) -> Bool
  private var watches: [Int32: () -> Void] = [:]
  private var handled: (revision: String, processes: Set<Int32>) = ("", [])
  private var budget = Budget()

  init(
    reader: LockScreenReadinessReader, limits: Limits,
    watchProcessExit: @escaping (Int32, @escaping @MainActor () -> Void) -> () -> Void,
    takeHostRelease: @escaping (Int32) -> Bool
  ) {
    self.reader = reader
    self.limits = limits
    self.watchProcessExit = watchProcessExit
    self.takeHostRelease = takeHostRelease
  }

  /// What the exit in `facts` is, and the exits counted after it. `isAlive` is asked about the
  /// processes that acknowledged; `takeHostRelease`, which removes the exited process's release
  /// marker, only once none of them has replaced it.
  nonisolated static func verdict(
    _ facts: Facts, limits: Limits, isAlive: (Int32) -> Bool, takeHostRelease: () -> Bool
  ) -> Verdict {
    let serving = facts.acknowledgers.compactMap { processes in
      processes.first { $0 != facts.process && isAlive($0) }
    }
    if serving.count == facts.acknowledgers.count, !serving.contains(facts.process), serving.allSatisfy(isAlive) {
      return Verdict(outcome: .replaced, budget: facts.budget)
    }
    let now = facts.now
    let releases = facts.budget.releases.filter { now - $0 < limits.window }
    if takeHostRelease(), releases.count < limits.releases {
      return Verdict(outcome: .released, budget: Budget(releases: releases + [now], losses: facts.budget.losses))
    }
    let losses = facts.budget.losses.filter { now - $0 < limits.window } + [now]
    guard losses.count > limits.losses else {
      return Verdict(outcome: .lost, budget: Budget(releases: releases, losses: losses))
    }
    return Verdict(outcome: .failed, budget: Budget(releases: releases, losses: []))
  }

  /// Whether `pid` names a running process, one this app may not signal included.
  nonisolated static func isAlive(_ pid: Int32) -> Bool {
    kill(pid, 0) == 0 || errno == EPERM
  }

  /// Watches the processes that acknowledged `configuration`'s lock-screen scenes, and only
  /// those. An extension copy that does not report its process is not watched.
  func arm(_ configuration: LockScreenConfiguration) {
    if handled.revision != configuration.revision {
      handled = (configuration.revision, [])
    }
    let processes = Set(acknowledgingProcesses(configuration).filter { !handled.processes.contains($0) })
    for pid in watches.keys where !processes.contains(pid) {
      watches.removeValue(forKey: pid)?()
    }
    for pid in processes where watches[pid] == nil {
      watches[pid] = watchProcessExit(pid) { [weak self] in self?.exited(pid) }
    }
  }

  /// Retires, before a new publication, the processes watched and those that acknowledged
  /// `published`, and stops watching.
  func retire(_ published: LockScreenConfiguration?) {
    retiring.formUnion(watches.keys)
    if let published {
      retiring.formUnion(acknowledgingProcesses(published))
    }
    cancel()
  }

  func cancel() {
    watches.values.forEach { $0() }
    watches.removeAll()
  }

  func forgetRetiring() {
    retiring.removeAll()
  }

  /// A switch or a Retry click: no exit so far counts towards the limits.
  func forgetExits() {
    budget = Budget()
  }

  /// What the exit of `pid`, a watched process that acknowledged `committed`, is. The exits it
  /// leaves counted are kept, and a replaced process's successors are watched in its place.
  func outcome(ofExit pid: Int32, committed: LockScreenConfiguration) -> Outcome {
    if handled.revision != committed.revision { handled = (committed.revision, []) }
    handled.processes.insert(pid)
    let facts = Facts(
      process: pid,
      acknowledgers: committed.scenes(for: .lockScreen).map { scene in
        reader.acknowledgements(displayID: scene.displayID, revision: committed.revision).compactMap(\.processID)
      },
      now: ContinuousClock.now, budget: budget)
    let verdict = Self.verdict(facts, limits: limits, isAlive: Self.isAlive) { takeHostRelease(pid) }
    budget = verdict.budget
    if verdict.outcome == .replaced { arm(committed) }
    return verdict.outcome
  }

  private func exited(_ pid: Int32) {
    guard let cancel = watches.removeValue(forKey: pid) else { return }
    cancel()
    onExit?(pid)
  }

  /// The processes that acknowledged `configuration`'s desktop and lock-screen scenes.
  private func acknowledgingProcesses(_ configuration: LockScreenConfiguration) -> [Int32] {
    [LockScreenContent.desktop, .lockScreen].flatMap { content in
      configuration.scenes(for: content).compactMap {
        reader.readiness(displayID: $0.displayID, revision: configuration.revision, content: content)?.processID
      }
    }.filter { $0 > 0 }
  }
}
