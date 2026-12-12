import Foundation

/// The back-off of transient failures that kept a committed selection: how many came in a row,
/// the monitor ticks to let pass before the next attempt, and the target they failed for.
struct LockScreenTransientRetry {
  /// What a failed update knows when it asks whether to keep the committed selection.
  struct Facts {
    var failure: Failure
    /// The update switches off a mode the published configuration has on.
    var disablingPublishedMode: Bool
    /// The back-off has made every attempt it allows.
    var exhausted: Bool
    /// The selection recovered when the service started.
    var recovered: Bool
    /// The published configuration has a mode on.
    var publishesAMode: Bool
    /// An update committed a selection that is still in place.
    var committed: Bool
    var lockScreen: Request
    var screenSaver: Request
  }

  enum Failure: Equatable {
    /// One a later attempt can get past on its own (`LockScreenWallpaperFailure.Reason.transient`).
    case transient
    /// No first frame came before the wait for it ended.
    case rendererUnavailable
    case other

    init(_ error: Error) {
      if (error as? LockScreenWallpaperFailure)?.reason == .transient {
        self = .transient
      } else if error is LockScreenReadinessReader.RendererUnavailable {
        self = .rendererUnavailable
      } else {
        self = .other
      }
    }
  }

  /// A mode's request in the failed update, beside the one the last committed update made.
  struct Request {
    var now: Bool
    /// Nil when no committed request is remembered for the mode.
    var last: Bool?

    /// The update asks for the mode as the committed one did.
    var repeated: Bool { now == last }
    /// The update keeps the mode on if the committed one had it on.
    var kept: Bool { now || last != true }
  }

  /// Monitor ticks skipped before each attempt, the first attempt's first.
  private let skips: [Int]
  /// Transient failures in a row that kept the committed selection.
  private(set) var failures = 0
  private var skipsRemaining = 0
  private var target: LockScreenPublishTarget?
  /// A failure waits for the monitor's back-off, so that refreshes for the same target, a
  /// snapshot's say, cannot spend attempts ahead of schedule.
  private var awaitingMonitor = false

  init(skips: [Int]) {
    self.skips = skips
  }

  var exhausted: Bool { failures >= skips.count }

  /// Whether a failure may keep the committed selection and be tried again: one a later attempt
  /// can get past, of an update that keeps modes already committed as they are. A transient
  /// failure leaves the journal able to restore everything, so an activation that turns no
  /// committed mode off (a launch, a switch, Retry) tries it again too: WallpaperAgent rewrites
  /// its store in bursts. A restore clears the manifest first, so it still reports at once.
  static func mayRetry(_ facts: Facts) -> Bool {
    guard !facts.disablingPublishedMode, !facts.exhausted, facts.failure != .other else { return false }
    if facts.committed, facts.lockScreen.repeated, facts.screenSaver.repeated { return true }
    return facts.failure == .transient && facts.recovered && facts.publishesAMode
      && (!facts.committed || (facts.lockScreen.kept && facts.screenSaver.kept))
  }

  /// Whether an update for `target` leaves the attempt to the monitor: it does while a failure of
  /// the same target waits for it. Another target supersedes the failure and starts over.
  mutating func defers(_ target: LockScreenPublishTarget) -> Bool {
    guard let failed = self.target else { return false }
    guard target == failed else {
      reset()
      return false
    }
    return awaitingMonitor
  }

  /// A monitor tick: whether it may try again. A tick the back-off skips may not; one it lets
  /// through ends the wait for the monitor.
  mutating func tick() -> Bool {
    if skipsRemaining > 0 {
      skipsRemaining -= 1
      return false
    }
    awaitingMonitor = false
    return true
  }

  /// A click's update runs at once; the failures so far, and the ticks still to skip, remain.
  mutating func runNow() {
    awaitingMonitor = false
  }

  /// A transient failure of `target` kept the committed selection: the next attempt waits for the
  /// monitor, after the ticks the back-off skips before it.
  mutating func fail(_ target: LockScreenPublishTarget?) {
    failures += 1
    skipsRemaining = skips[failures - 1]
    self.target = target
    awaitingMonitor = true
  }

  mutating func reset() {
    self = Self(skips: skips)
  }
}
