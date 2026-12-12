import Foundation

/// Settings › General › Show menu bar icon: whether WallpaperMachine keeps an icon in the menu bar.
/// Shown until turned off; when hidden, the app stays running in the background and reopening it
/// from Applications, Finder or Spotlight opens the Control Panel. `didChangeNotification` tells
/// the app delegate to add or remove the status item at once.
enum MenuBarIconVisibility {
    static let defaultsKey = "WallpaperMachine.showMenuBarIcon"
    static let didChangeNotification = Notification.Name("WallpaperMachine.showMenuBarIconDidChange")

    /// Whether the menu bar icon is shown; `true` when no choice was saved.
    static func isShown(in defaults: UserDefaults = ClientPreferences.defaults) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }

    /// Saves the choice, the default (`true`) as no value at all, and tells the app delegate.
    static func save(_ shown: Bool, in defaults: UserDefaults, center: NotificationCenter = .default) {
        if shown {
            defaults.removeObject(forKey: defaultsKey)
        } else {
            defaults.set(false, forKey: defaultsKey)
        }
        center.post(name: didChangeNotification, object: nil)
    }
}
