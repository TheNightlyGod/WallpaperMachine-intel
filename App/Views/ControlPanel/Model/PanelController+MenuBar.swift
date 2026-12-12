import Foundation

/// Settings › General menu bar preferences: whether the menu bar icon is shown
/// (`MenuBarIconVisibility.didChangeNotification`), whether a click opens the panel or the menu
/// (`StatusItemClick.didChangeNotification`), and whether it shows energy use
/// (`MenuBarEnergyPreference.didChangeNotification`).
extension PanelController {
  /// `showMenuBarIcon`: whether WallpaperMachine keeps an icon in the menu bar. A preference of
  /// the app's own, so it never waits behind a renderer command.
  func setShowsMenuBarIcon(_ shows: Bool) async throws {
    try await run(.immediate) {
      MenuBarIconVisibility.save(shows, in: defaults)
      refreshSystemReadings()
    }
  }

  /// What a click on the menu bar icon opens, as saved.
  var statusItemClick: StatusItemClick {
    _ = systemReadingsRevision
    return StatusItemClick.current(in: defaults)
  }

  /// `statusItemClick`. A preference of the app's own, so it never waits behind a renderer command.
  func setStatusItemClick(_ click: StatusItemClick) async throws {
    try await run(.immediate) {
      StatusItemClick.save(click, in: defaults)
      refreshSystemReadings()
    }
  }

  /// `menuBarEnergy`: whether the menu bar icon carries what the app draws now. A preference of the
  /// app's own, so it never waits behind a renderer command.
  func setShowsEnergyInMenuBar(_ shows: Bool) async throws {
    try await run(.immediate) {
      MenuBarEnergyPreference.save(shows, in: defaults)
      refreshSystemReadings()
    }
  }
}
