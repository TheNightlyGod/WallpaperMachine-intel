import Foundation

/// What the app last published for the extension, how far the extension has confirmed it, and what
/// the last completed update was for: the facts that decide whether an update publishes, keeps the
/// committed displays, waits on for a first frame or gives a mode back. It holds them and decides
/// over them; the service writes every file.
struct LockScreenPublicationLedger {
  /// What decides whether an update keeps the committed displays: the displays the published
  /// configuration shows a scene on, the inputs it was published for, the scenes this update
  /// resolved, and whether the displays are away, which is asked only when a display that showed a
  /// scene is no longer named.
  struct TopologyFacts {
    var shown: Set<UInt32>
    var publishedInputs: [LockScreenPublishInput]?
    var resolution: LockScreenSceneResolution
    var displaysAreAway: () -> Bool
  }

  /// What decides which modes a staged configuration publishes: the configuration as staged, whether
  /// the lock screen is asked for and has not failed to activate, whether the screen saver is asked
  /// for, and what the resolution found for each mode.
  struct ModeFacts {
    var staged: LockScreenConfiguration
    var lockScreen: Bool
    var screenSaver: Bool
    var resolution: LockScreenSceneResolution
  }

  /// The configuration the extension reads now.
  var published: LockScreenConfiguration?
  /// The inputs of the selection applied with `published`.
  var publishedInputs: [LockScreenPublishInput]?
  /// The published activation whose first frame has not arrived, and when the wait for it gives
  /// up. A refresh that interrupts the wait waits on for the same revision until that deadline.
  var unconfirmed: (revision: String, deadline: Date?)?
  /// The next update publishes a new revision even with unchanged scenes: the renderer that drew
  /// the committed one is gone, or that publication failed part way.
  var forceRepublish = false
  /// What the last completed update was for.
  var lastInputs: [LockScreenPublishInput]?
  var lastContentRevision: UInt64?
  var lastLockScreenRequested: Bool?
  var lastScreenSaverRequested = false
  /// The revision the last completed update left published. A mode given back since, by an update
  /// that stopped before it completed, is published under another revision.
  var lastPublishedRevision: String?

  /// The displays the published configuration shows a scene on, in either mode.
  var shownDisplays: Set<UInt32> {
    guard let published else { return [] }
    return Set((published.scenes(for: .lockScreen) + published.scenes(for: .screenSaver)).map(\.displayID))
  }

  /// Whether the published configuration has a mode on that `lockScreen` or `screenSaver` no longer
  /// lets it show.
  func disables(lockScreen: Bool, screenSaver: Bool) -> Bool {
    (published?.lockScreenEnabled == true && !lockScreen) || (published?.screenSaverEnabled == true && !screenSaver)
  }

  /// Whether the first frame of `configuration` is still owed.
  func isAwaitingFirstFrame(of configuration: LockScreenConfiguration) -> Bool {
    unconfirmed?.revision == configuration.revision
  }

  /// The published configuration when an update for `target` has nothing new to do: the last
  /// completed update was for the same inputs, content and modes and left this configuration
  /// published, no new revision is owed and the published first frame has arrived.
  func steadyPublication(for target: LockScreenPublishTarget) -> LockScreenConfiguration? {
    guard target.inputs == lastInputs, !forceRepublish, let published, published.revision == lastPublishedRevision,
      !isAwaitingFirstFrame(of: published),
      lastContentRevision == target.contentRevision, lastLockScreenRequested == target.lockScreenRequested,
      lastScreenSaverRequested == target.screenSaverRequested
    else { return nil }
    return published
  }

  /// The published configuration when `configuration` shows the same scenes in the same modes and
  /// no new revision is owed, whatever its revision.
  func samePublication(as configuration: LockScreenConfiguration) -> LockScreenConfiguration? {
    guard !forceRepublish, let published, published.scenes == configuration.scenes,
      published.lockScreenScenes == configuration.lockScreenScenes,
      published.screenSaverScenes == configuration.screenSaverScenes,
      published.lockScreenEnabled == configuration.lockScreenEnabled,
      published.screenSaverEnabled == configuration.screenSaverEnabled
    else { return nil }
    return published
  }

  /// Whether publishing `configuration` turns on a mode the extension does not show yet, which
  /// needs the extension registered first: any mode while nothing is shown, else a mode now off.
  func activatesMode(_ configuration: LockScreenConfiguration) -> Bool {
    (configuration.lockScreenEnabled || configuration.screenSaverEnabled)
      && (shownDisplays.isEmpty
        || (configuration.lockScreenEnabled && published?.lockScreenEnabled != true)
        || (configuration.screenSaverEnabled && published?.screenSaverEnabled != true))
  }

  /// Records `target` as what the last completed update was for, and the configuration published
  /// now as what it left published.
  mutating func remember(_ target: LockScreenPublishTarget) {
    lastInputs = target.inputs
    lastContentRevision = target.contentRevision
    lastLockScreenRequested = target.lockScreenRequested
    lastScreenSaverRequested = target.screenSaverRequested
    lastPublishedRevision = published?.revision
  }

  /// The displays an update keeps the committed scenes for: those the published configuration shows
  /// a scene on that this update's scenes no longer name, while the displays are away. Empty when
  /// the update goes on.
  static func heldDisplays(_ facts: TopologyFacts) -> [UInt32] {
    guard let inputs = facts.publishedInputs else { return [] }
    let named = Set(facts.resolution.scenes.map { $0.record.displayId })
    let departed = inputs.map(\.displayID).filter { facts.shown.contains($0) && !named.contains($0) }
    return !departed.isEmpty && facts.displaysAreAway() ? departed : []
  }

  /// `facts.staged` with each mode on that is asked for, found no error and shows a scene; an
  /// independent mode's list made explicit even when empty, so that it shows nothing rather than the
  /// desktop; and the scenes of a mode it has off removed.
  static func configuration(_ facts: ModeFacts) -> LockScreenConfiguration {
    var configuration = facts.staged
    let resolution = facts.resolution
    if facts.lockScreen, resolution.lockScreenIsIndependent, configuration.lockScreenScenes == nil {
      configuration.lockScreenScenes = []
    }
    if facts.screenSaver, resolution.screenSaverIsIndependent, configuration.screenSaverScenes == nil {
      configuration.screenSaverScenes = []
    }
    configuration.lockScreenEnabled = facts.lockScreen && resolution.lockScreenError == nil
      && !configuration.scenes.isEmpty
      && !(configuration.lockScreenScenes ?? configuration.scenes).isEmpty
    configuration.screenSaverEnabled = facts.screenSaver && resolution.screenSaverError == nil
      && !(configuration.screenSaverScenes ?? configuration.scenes).isEmpty
    configuration.removeDisabledSources()
    return configuration
  }
}
