import Foundation

/// What the user's defaults keep of one mode of `LockScreenWallpaperService`: whether the mode is
/// on, and its sources, as JSON and, for the wallpaper they show on all displays, under the key
/// that kept them before they were JSON. The two sources keys are written together and removed
/// together. The switch is written off at once and on only once the mode showed what it was asked
/// for, so a mode that never showed does not come back on at the next launch.
struct LockScreenModePreferences {
  /// The defaults keys of one mode.
  struct Keys {
    /// Whether the mode is on.
    let requested: String
    /// The mode's sources, as JSON.
    let sources: String
    /// The wallpaper the mode shows on all displays.
    let wallpaperID: String
  }

  let defaults: UserDefaults
  let keys: Keys

  /// Whether the switch was kept on.
  var isKeptOn: Bool { defaults.bool(forKey: keys.requested) }

  /// The mode's sources: the JSON when it decodes, else the older key's wallpaper on all displays,
  /// else none. Reading them writes nothing back.
  var sources: LockScreenModeSources {
    if let data = defaults.data(forKey: keys.sources), let decoded = try? LockScreenModeSources.decode(data) {
      return decoded
    }
    if let legacy = defaults.string(forKey: keys.wallpaperID), !legacy.isEmpty {
      return LockScreenModeSources(allDisplays: .wallpaper(legacy))
    }
    return LockScreenModeSources()
  }

  /// Keeps `sources`: the wallpaper they show on all displays under the older key, which goes when
  /// there is none, then the JSON.
  func store(_ sources: LockScreenModeSources) {
    defaults.set(sources.allDisplays.wallpaperID, forKey: keys.wallpaperID)
    if let data = try? JSONEncoder().encode(sources) {
      defaults.set(data, forKey: keys.sources)
    }
  }

  /// Removes both sources keys, the JSON first.
  func removeSources() {
    defaults.removeObject(forKey: keys.sources)
    defaults.removeObject(forKey: keys.wallpaperID)
  }

  /// Writes the switch off, at once.
  func switchOff() {
    defaults.set(false, forKey: keys.requested)
  }

  /// Keeps the switch on once the mode showed what it was asked for. Writes only when it is not on
  /// yet, so an update that finds the mode showing again writes nothing.
  func keepOn() {
    guard !isKeptOn else { return }
    defaults.set(true, forKey: keys.requested)
  }
}
