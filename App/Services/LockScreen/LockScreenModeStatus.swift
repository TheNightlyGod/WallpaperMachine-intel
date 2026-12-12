/// Which status line a mode's row in the panel shows once an update is done, and whether the
/// mode is on. The service words each case when it shows it, with the strings the panel has always
/// shown.
enum LockScreenModeStatus: Equatable {
  case off
  /// The mode failed, and its row shows why.
  case actionRequired
  /// The lock screen shows on this many displays.
  case enabled(displays: Int)
  /// The lock screen waits for the renderer's first frame.
  case waitingForRenderer
  /// No connected display has a wallpaper for the mode to show.
  case waitingForWallpaper
  /// The screen saver is selected for this many displays and starts when macOS is idle.
  case selected(displays: Int)
  /// The screen saver's own wallpaper has a scene for no connected display.
  case noCompatibleDisplay

  /// What the lock screen's row is decided from once an update is done.
  struct LockScreenFacts: Equatable {
    var requested: Bool
    /// The configuration the update ended with has the lock screen on.
    var published: Bool
    /// The displays the configuration's lock-screen scenes are on.
    var displays: Int
    /// The configuration still waits for the renderer's first frame.
    var awaitingFirstFrame: Bool
    var failed: Bool

    /// Whether the lock screen shows: asked for, published on a display, and past its first frame.
    var enabled: Bool { requested && published && displays > 0 && !awaitingFirstFrame }
  }

  /// What the screen saver's row is decided from once an update is done.
  struct ScreenSaverFacts: Equatable {
    var requested: Bool
    /// The configuration the update ended with has the screen saver on.
    var published: Bool
    /// The displays the configuration's screen-saver scenes are on.
    var displays: Int
    var failed: Bool

    /// Whether the screen saver is selected: asked for and published on a display.
    var enabled: Bool { requested && published && displays > 0 }
  }

  static func lockScreen(_ facts: LockScreenFacts) -> LockScreenModeStatus {
    guard facts.requested else { return .off }
    if facts.failed { return .actionRequired }
    if facts.enabled { return .enabled(displays: facts.displays) }
    return facts.awaitingFirstFrame ? .waitingForRenderer : .waitingForWallpaper
  }

  /// The screen saver's row. `followsDesktop` answers whether every display of the screen saver follows
  /// the desktop. It is asked only when the answer decides the row: the screen saver is asked for,
  /// has not failed and is selected for no display.
  static func screenSaver(_ facts: ScreenSaverFacts, followsDesktop: () -> Bool) -> LockScreenModeStatus {
    guard facts.requested else { return .off }
    if facts.failed { return .actionRequired }
    if facts.enabled { return .selected(displays: facts.displays) }
    return followsDesktop() ? .waitingForWallpaper : .noCompatibleDisplay
  }
}
