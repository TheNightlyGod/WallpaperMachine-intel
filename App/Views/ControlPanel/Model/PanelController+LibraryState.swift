import Foundation

/// What the library, the tabs and the banners read: the Installed rows, selection and apply
/// state, history, host states, held wallpapers and the import. Each getter reads the counter of
/// every store SwiftUI cannot observe before the store itself (`PanelStoreRevisions`), so a view
/// that calls it is told when the answer changes.
extension PanelController {
  // MARK: Installed rows

  /// Every installed wallpaper, in the renderer's library order. Rebuilt only when an input of the
  /// rows moved (see `LibraryRowsCache`), so a selection, a playback change or a download tick
  /// costs nothing, whatever the library's size. Sorting, filtering and searching are the library
  /// browser's, over this array.
  ///
  /// The first read after the library changed also asks the background services for the sizes,
  /// tags and cover stamps of wallpapers they have not measured: the rows are rebuilt once those
  /// land.
  var libraryRows: [LibraryRow] {
    libraryRowsCache.rows(for: libraryRowsKey) { buildLibraryRows() }
  }

  /// The row of one installed wallpaper, nil when it is not in the library.
  func libraryRow(id: String) -> LibraryRow? {
    _ = libraryRows
    return libraryRowsCache.row(id: id)
  }

  /// Library's update popover lists the installed copies, independent of the grid's filters.
  /// Only the visible row asks for its own download progress.
  var workshopUpdateRows: [LibraryRow] {
    let updates = installedWorkshopUpdates
    guard !updates.isEmpty else { return [] }
    _ = libraryRows
    let locale = PanelLocale.shared.locale
    return updates.compactMap { libraryRowsCache.row(id: $0.id) }.sorted {
      let order = LibrarySort.compareTitles($0.title, $1.title, locale: locale)
      return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
    }
  }

  /// Checks whether background energy ratings moved while the window was away, and tells SwiftUI
  /// to read `libraryRows` again only when they did. It compares with the revision it last
  /// announced, not with the one the rows were built for: anything that asks for a row in between
  /// (the live preview, the recents) rebuilds the cache without telling a view, and the views that
  /// drew the older rows would never hear of the change.
  func refreshEnergyRatings() {
    let current = store.wallpaperEnergyRatings?.revision ?? 0
    if energyRatingsRevision != current { energyRatingsRevision = current }
  }

  private var libraryRowsKey: LibraryRowsCache.Key {
    // The services report through closures, so their counters are read first for observation.
    _ = revisions.libraryMetrics
    _ = revisions.libraryCovers
    _ = revisions.navigation
    _ = revisions.language
    _ = energyRatingsRevision
    return LibraryRowsCache.Key(
      content: store.libraryPresentationRevision, refresh: store.libraryRefreshRevision,
      metrics: libraryMetrics.contentRevision, covers: libraryCovers.contentRevision,
      updates: workshop.updates.availableRevision,
      details: workshop.updates.detailsRevision,
      // Background ratings are recorded only while the window is away; returning to it calls
      // `refreshEnergyRatings()`, so Installed (including Energy use sort) and the inspector update.
      energy: store.wallpaperEnergyRatings?.revision ?? 0,
      target: navigation.targetDisplayID, language: appLanguage.effective.tag)
  }

  private func buildLibraryRows() -> [LibraryRow] {
    let entries = store.librarySnapshot.wallpapers
    let refresh = store.libraryRefreshRevision
    let previews = Dictionary(
      entries.compactMap { entry in entry.previewPath.map { (entry.id, URL(fileURLWithPath: $0)) } },
      uniquingKeysWith: { first, _ in first })
    // Both are read in the background and only asked here: this call is what queues a new or
    // changed wallpaper for measurement.
    let covers = libraryCovers.stamps(for: previews, revision: refresh)
    let metrics = libraryMetrics.metrics(for: entries.map(\.id), revision: refresh)
    let updates = workshop.updates.available
    let target = navigation.targetDisplayID
    let ratings = store.wallpaperEnergyRatings
    return entries.map { entry in
      LibraryRow.make(
        entry, isActive: store.isWallpaperActive(id: entry.id, displayId: target), covers: covers,
        metrics: metrics[entry.id], update: updates[entry.id],
        details: workshop.updates.details[entry.id],
        energy: ratings?.snapshot(for: entry.id, kind: entry.kind))
    }
  }

  // MARK: Selection and apply state

  /// The wallpaper the inspector shows.
  var selectedWallpaperID: String? { store.appSnapshot.selectedWallpaperId }

  var isPlaybackPaused: Bool { store.appSnapshot.playbackState == .paused }

  /// The wallpaper being switched to, which its tile marks with the Applying ring.
  var applyingWallpaperID: String? { store.activatingWallpaperID ?? store.applyingWallpaperID }

  /// The wallpapers whose switch waits behind the running command, oldest first. Waiting is shown
  /// as progress, never as an error.
  var queuedApplyIDs: [String] { store.waitingActivationIDs }

  /// The library is being read for the first time or rescanned.
  var isLibraryLoading: Bool { store.libraryLoadState == .loading }

  /// Why the last read of the library failed; nil while it is being read or was read.
  var libraryLoadFailure: String? {
    if case .failed(let message) = store.libraryLoadState { return message }
    return nil
  }

  /// Whether the preview window exists to open (it does not in a headless run).
  var previewAvailable: Bool { store.openPreview != nil }

  /// What the target display showed before.
  var libraryHistory: LibraryHistory {
    let target = targetDisplayID
    return LibraryHistory(
      recentIDs: store.history.recent(on: target, available: supportedWallpaperIDs),
      previousID: store.previousWallpaperID(displayId: target))
  }

  /// When each wallpaper was last put on a display, the newest use across displays, for
  /// Installed's Last used sort.
  var lastUsedDates: [String: Date] { store.history.lastUsedDates() }

  /// Moves whenever the history does, so a list sorted by last use knows to sort again.
  var historyRevision: UInt64 { store.history.revision }

  /// Recorded activation counts and live active durations per wallpaper, for Installed's Most used sort.
  var usageStats: [String: WallpaperUsageStats] { store.usage.allStats() }

  /// Moves whenever recorded usage or active tracking changes, so a list sorted by Most used sorts again.
  var usageRevision: UInt64 { store.usage.revision }

  /// Usage stats for one wallpaper, including any active session currently running.
  func wallpaperUsage(for id: String) -> WallpaperUsageStats {
    _ = store.usage.revision
    return store.usage.stats(for: id)
  }

  /// Whether `id` is currently accumulating active usage time.
  func isWallpaperTrackingUsage(_ id: String) -> Bool {
    _ = store.usage.revision
    return store.usage.isTracking(id)
  }

  /// Commits elapsed active usage time so Installed's Most used sort and the inspector reflect
  /// time spent while the panel was away, persisting when the save interval is due.
  func refreshUsage() {
    store.usage.commitElapsed(flushIfDue: true)
  }

  private var supportedWallpaperIDs: Set<String> {
    Set(store.librarySnapshot.wallpapers.lazy.filter(\.supported).map(\.id))
  }

  /// The problem report of an installed wallpaper: GitHub's bug report form with the app version,
  /// the backend drawing it, whether playback is paused, the properties changed from their defaults and the Wallpaper Engine
  /// options in effect when its options are the ones loaded, the files a scene lacks when its compatibility check found any, and `failure`
  /// when applying it just failed. Nil for a wallpaper that is not installed or when the repository
  /// address cannot carry the draft.
  func issueReportURL(for id: String, failure: String? = nil) -> URL? {
    guard let row = libraryRow(id: id) else { return nil }
    let options = store.wallpaperOptionsSnapshot.flatMap { $0.wallpaperId == id ? $0 : nil }
    let checked = compatibility.context?.wallpaperID == id ? compatibility.checks : []
    return LibraryIssueReport.url(
      for: row, failure: failure,
      renderers: LibraryIssueReport.renderers(for: id, in: store.settingsSnapshot),
      paused: isPlaybackPaused,
      properties: options?.properties ?? [],
      engineOptions: options?.engineOptions?.rows ?? [],
      missingFiles: checked.first { $0.id == "missingFiles" }?.missingFiles ?? [])
  }

  // MARK: Host states and held wallpapers

  /// Every web page and native video the host reports on, ordered by their key.
  var hostStates: [HostStateRow] {
    let titles = displayTitles.resolved()
    let monitors = store.monitorInformationSnapshot.rows
    let canRetry = store.retryHostWallpaper != nil
    return store.hostWallpaperStates.values.sorted { $0.key < $1.key }.map { state in
      let monitor = monitors.first {
        ResolvedDisplayTitles.liveDisplayID($0.displayId, title: $0.title) == state.displayID
      }
      return HostStateRow(
        id: state.key, wallpaperID: state.wallpaperID, displayID: state.displayID,
        displayTitle: monitor.map { titles.title($0.title, displayId: $0.displayId) }
          ?? String(state.displayID),
        kind: state.kind, phase: state.phase, message: state.message,
        canRetry: state.kind == .web && state.phase == .failed && state.canRetry && canRetry)
    }
  }

  /// The inspector lists the states of the wallpaper it shows only.
  func hostStates(for wallpaperID: String) -> [HostStateRow] {
    hostStates.filter { $0.wallpaperID == wallpaperID }
  }

  /// The wallpapers the load journal held back, each with the sentence its banner row shows.
  var heldWallpapers: [HeldWallpaperRow] {
    store.heldWallpaperIDs.map { id in
      let title = store.librarySnapshot.wallpapers.first { $0.id == id }?.title ?? id
      return HeldWallpaperRow(id: id, title: title, message: HeldWallpaperRow.message(title: title))
    }
  }

  // MARK: Import

  /// The app's import, as the pill and the popover show it.
  var importState: LibraryImportState {
    LibraryImportState(
      isBusy: imports.isBusy, status: imports.status,
      report: imports.report.map {
        LibraryImportState.Report(
          imported: $0.importedIDs.count, skipped: $0.skipped.count, failures: $0.failures,
          cancelled: $0.cancelled)
      })
  }

  // MARK: Target display and Now Playing

  /// Every display, for the target picker: all are listed, only an enabled one that shows its own
  /// wallpaper can be chosen.
  var targetDisplays: [TargetDisplayOption] {
    let titles = displayTitles.resolved()
    let monitors = store.monitorInformationSnapshot.rows
    let wallpapers = store.librarySnapshot.wallpapers
    return store.settingsSnapshot.displays.map { display in
      let rawID = monitors.first { $0.displayId == display.displayId }?.wallpaperId
      let wallpaperID = rawID.flatMap { $0.isEmpty ? nil : $0 }
      let wallpaperTitle = wallpaperID.flatMap { id in
        wallpapers.first { $0.id == id }?.title
      }
      return TargetDisplayOption(
        id: display.displayId, title: titles.title(display.title, displayId: display.displayId),
        isEnabled: display.enabled, isMirror: display.mode == .mirror,
        wallpaperID: wallpaperID, wallpaperTitle: wallpaperTitle)
    }
  }

  /// The target display; nil if it disappeared from the list.
  var targetDisplay: TargetDisplayOption? {
    let id = targetDisplayID
    return targetDisplays.first { $0.id == id }
  }

  /// The target display's name as the Apply and Reapply buttons' help says it
  /// (`ApplyOffer.targetName`), or nil when there is nothing to tell apart: fewer than two displays
  /// can show a wallpaper of their own, or the target cannot. It is the name the toolbar's button
  /// shows, without the renderer's `(id - Role)` group, and the rule Quick Settings' Wallpaper per
  /// Desktop tile follows. Read once per inspector, never per tile.
  var applyTargetName: String? {
    let displays = targetDisplays
    let id = targetDisplayID
    guard displays.filter(\.isSelectable).count > 1,
      let target = displays.first(where: { $0.id == id }), target.isSelectable
    else { return nil }
    return target.shortLabel(among: displays)
  }

  /// The Now Playing card. The bar reads it on every redraw, so what Next and Random could pick is
  /// asked with `contains`, never by listing the candidates.
  var nowPlaying: NowPlayingState {
    _ = revisions.metadata
    let displays = targetDisplays
    let id = targetDisplayID
    let target = displays.first { $0.id == id }
    let wallpapers = store.librarySnapshot.wallpapers
    let held = store.heldWallpaperIDs
    return NowPlayingState.make(
      target: target, item: target?.wallpaperID.flatMap(libraryRow(id:)),
      hasWallpaper: displays.contains { $0.wallpaperID != nil },
      hasOtherWallpaper: wallpapers.contains { $0.supported && $0.id != target?.wallpaperID },
      // `AutomationCommand.RandomPool.all.candidates` less the one on show: a pick never reopens a
      // wallpaper held back after a crash or excluded from rotation.
      hasRandomCandidate: wallpapers.contains {
        $0.supported && $0.id != target?.wallpaperID && !held.contains($0.id)
          && !metadata.isExcluded($0.id)
      },
      previousID: store.previousWallpaperID(displayId: id), isPaused: isPlaybackPaused,
      isBusy: isStoreBusy)
  }

  // MARK: Sidebar

  /// The counts of the Library and Collections items.
  var sidebarCounts: SidebarCounts {
    _ = revisions.collections
    let wallpapers = store.librarySnapshot.wallpapers
    let installed = favoriteIDs.isEmpty ? [] : Set(wallpapers.lazy.map(\.id))
    return SidebarCounts(
      all: wallpapers.count, favorites: favoriteIDs.intersection(installed).count,
      updates: installedWorkshopUpdates.count,
      collections: collections.collections.map {
        .init(id: $0.id, name: $0.name, count: $0.wallpaperIDs.count)
      })
  }
}
