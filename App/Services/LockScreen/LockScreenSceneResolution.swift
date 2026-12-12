import Foundation

/// The scenes each native mode shows, as the resolver found them before any file is staged.
struct LockScreenSceneResolution {
  /// Each scene with what shows it: the desktop's first, then the lock screen's own, then the
  /// screen saver's.
  var scenes: [(content: LockScreenContent, record: BridgeLockScreenScene)] = []
  /// Why a mode failed this time; the other mode goes on without it. The scenes it found before the
  /// failure stay in `scenes`, but the service publishes that mode switched off.
  var lockScreenError: String?
  var screenSaverError: String?
  /// Whether a mode's plan shows a choice of its own on some display, whether or not a scene was
  /// found there. The service uses it to keep that mode's list of scenes explicit in the manifest
  /// even when it is empty.
  var lockScreenIsIndependent = false
  var screenSaverIsIndependent = false
}
