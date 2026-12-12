import Foundation

/// Rotates the Saved Playlists bound to the lock screen after an unlock, and to the screen saver once
/// it stops. It observes both notifications and, for each mode, waits a settle delay in a detached
/// task at utility priority before it runs the mode's rotation, so an unlock never waits on a
/// publication. A newer notification of the same mode, the mode's switch-off and `stop()` cancel
/// the wait.
@MainActor
final class LockScreenPlaylistRotation {
  /// One slot of a bound playlist that a rotation advances.
  struct Scope: Equatable {
    /// The display's UUID, or nil for the slot all displays share.
    var display: String?
    var planID: String
  }

  /// What a rotation of one mode decides its slots from.
  struct Facts {
    var sources: LockScreenModeSources
    /// The mode rotated: the inputs last published for it, or for the desktop, name its displays.
    var content: LockScreenContent
    var published: [LockScreenPublishInput]
    /// The online displays, by UUID; asked only of sources per display.
    var online: () -> [String]
  }

  /// Called with the mode a notification is for: true after an unlock, false once the screen saver
  /// stopped.
  var onNotification: (@MainActor (_ lockScreen: Bool) -> Void)?
  private let center: NotificationCenter?
  private let unlocked: Notification.Name
  private let screenSaverStopped: Notification.Name
  private let settle: @Sendable () async throws -> Void
  nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
  nonisolated(unsafe) private var lockScreenTask: Task<Void, Never>?
  nonisolated(unsafe) private var screenSaverTask: Task<Void, Never>?

  /// Observes `unlocked` and `screenSaverStopped` on `center`, when there is one, and waits for
  /// `settle` before each rotation.
  init(
    center: NotificationCenter?, unlocked: Notification.Name, screenSaverStopped: Notification.Name,
    settle: @escaping @Sendable () async throws -> Void
  ) {
    self.center = center
    self.unlocked = unlocked
    self.screenSaverStopped = screenSaverStopped
    self.settle = settle
  }

  deinit {
    if let center {
      for token in observers { center.removeObserver(token) }
    }
    lockScreenTask?.cancel()
    screenSaverTask?.cancel()
  }

  /// Observes both notifications until `stop()`; a start while observing adds nothing.
  func start() {
    guard let center, observers.isEmpty else { return }
    observers.append(
      center.addObserver(forName: unlocked, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.onNotification?(true) }
      })
    observers.append(
      center.addObserver(forName: screenSaverStopped, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.onNotification?(false) }
      })
  }

  /// Stops observing and cancels both modes' waits.
  func stop() {
    if let center {
      for token in observers { center.removeObserver(token) }
    }
    observers.removeAll()
    cancel(lockScreen: true)
    cancel(lockScreen: false)
  }

  /// Runs `rotate` once the settle delay has passed, unless the wait is cancelled first; the wait
  /// replaces the mode's pending one.
  func schedule(lockScreen: Bool, _ rotate: @escaping @Sendable () async -> Void) {
    cancel(lockScreen: lockScreen)
    let settle = settle
    let task = Task.detached(priority: .utility) {
      do { try await settle() } catch { return }
      guard !Task.isCancelled else { return }
      await rotate()
    }
    if lockScreen {
      lockScreenTask = task
    } else {
      screenSaverTask = task
    }
  }

  /// Cancels the mode's pending wait.
  func cancel(lockScreen: Bool) {
    if lockScreen {
      lockScreenTask?.cancel()
      lockScreenTask = nil
    } else {
      screenSaverTask?.cancel()
      screenSaverTask = nil
    }
  }

  /// The slots a rotation advances, in order. Sources for all displays advance the slot they share.
  /// Sources per display advance the slot of each display the mode or the desktop was last
  /// published on or that is online, else of each display with a source of its own: in sorted order,
  /// once whatever the case of its UUID, when its choice is a playlist.
  static func scopes(_ facts: Facts) -> [Scope] {
    let sources = facts.sources
    guard sources.usesPerDisplay else {
      return sources.allDisplays.playlistID.map { [Scope(display: nil, planID: $0)] } ?? []
    }
    var displays = Set(
      facts.published.lazy.filter { $0.content == facts.content || $0.content == .desktop }.map(\.displayUUID))
    displays.formUnion(facts.online())
    if displays.isEmpty { displays = Set(sources.perDisplay.keys) }
    var seen = Set<String>()
    var scopes: [Scope] = []
    for display in displays.sorted() where seen.insert(display.lowercased()).inserted {
      if let planID = sources.effectiveChoice(for: display).playlistID {
        scopes.append(Scope(display: display, planID: planID))
      }
    }
    return scopes
  }
}
