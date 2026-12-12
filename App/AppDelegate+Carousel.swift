import AppKit

/// The wallpaper carousel over the app's stores: what its row shows and how a pick is applied.
/// `AutomationCommand.showCarousel` opens it, from a keyboard shortcut or the menu bar.
extension AppDelegate: WallpaperCarouselSource {
    /// Opens the carousel over `display`, an enabled display showing its own wallpaper. The menu
    /// bar panel closes first, as it does before anything else that opens a window.
    func showWallpaperCarousel(on display: String, store: BridgeStore) throws {
        let row = store.settingsSnapshot.displays.first { $0.displayId == display }
        guard let row, let physicalID = ResolvedDisplayTitles.liveDisplayID(row.displayId, title: row.title),
              let screen = SystemDisplays.screen(for: physicalID)
        else {
            throw AutomationError(message: String(localized: "No enabled display showing its own wallpaper has the id “\(display)”."))
        }
        statusPanel.close()
        // The count the carousel's question and progress show is of the library as it is now.
        wallpaperStillBaker.evaluate()
        wallpaperCarousel.show(display: display, on: screen)
    }

    // MARK: WallpaperCarouselSource

    func wallpaperCarouselInput(display: String) -> WallpaperCarouselModel.Input {
        guard let store, !shutdownInProgress, !shutdownComplete else {
            return WallpaperCarouselModel.Input(displayID: display, isAvailable: false, library: [])
        }
        let connected = Set(SystemDisplays.screens().map(\.id))
        let isAvailable = StatusMenuModel.eligibleDisplays(store.settingsSnapshot.displays, connected: connected)
            .contains { $0.displayId == display }
        let held = Set(store.heldWallpaperIDs)
        let favorites = PanelPreferences.favorites()
        let library = store.librarySnapshot.wallpapers.filter { $0.supported && !held.contains($0.id) }.map { entry in
            WallpaperCarouselModel.Wallpaper(
                id: entry.id, title: entry.title,
                previewFile: entry.previewPath.map { URL(fileURLWithPath: $0, isDirectory: false) },
                isFavorite: favorites.contains(entry.id),
                still: wallpaperStills.still(for: entry.id),
                mayHoldItsPicture: entry.kind == .video || entry.kind == .webpage)
        }
        let collections = WallpaperCollectionStore.shared.collections.map {
            WallpaperCarouselModel.Collection(id: $0.id, name: $0.name, wallpaperIDs: Set($0.wallpaperIDs))
        }
        let rendering = wallpaperStillBaker.status
        return WallpaperCarouselModel.Input(
            displayID: display, isAvailable: isAvailable, shownWallpaperID: store.shownWallpaperID(on: display),
            library: library, collections: collections, libraryRevision: store.libraryRefreshRevision,
            rendering: rendering.isUnfinished ? rendering : nil,
            // Asked in the carousel itself, where the small previews are in front of the user,
            // until it is answered there or in Settings.
            offer: rendering.consent == nil && rendering.remaining > 0
                ? .init(wallpapers: rendering.remaining,
                        minutes: WallpaperStillBaker.estimatedMinutes(wallpapers: rendering.remaining))
                : nil)
    }

    func wallpaperCarouselOrder(display: String, browsing: WallpaperCarouselModel.Browsing,
                                metrics: LibraryMetricsService?) -> [String] {
        guard let store else { return [] }
        let entries = store.librarySnapshot.wallpapers
        _ = metrics?.contentRevision
        let measurements = metrics?.metrics(for: entries.map(\.id), revision: store.libraryRefreshRevision) ?? [:]
        let updates = workshopStore.updates
        let held = Set(store.heldWallpaperIDs)
        let active = store.shownWallpaperID(on: display)
        let rows = entries.compactMap { entry -> LibraryRow? in
            guard entry.supported, !held.contains(entry.id) else { return nil }
            return LibraryRow.make(entry, isActive: entry.id == active, covers: [:],
                                   metrics: measurements[entry.id], update: updates.available[entry.id],
                                   details: updates.details[entry.id], energy: browsing.sort == .energy
                                       ? store.wallpaperEnergyRatings?.snapshot(for: entry.id, kind: entry.kind) : nil)
        }
        return browsing.orderedIDs(in: rows, favorites: PanelPreferences.favorites(),
                                   lastUsed: browsing.sort == .lastUsed ? store.history.lastUsedDates() : [:],
                                   usage: browsing.sort == .mostUsed ? store.usage.allStats() : [:],
                                   locale: PanelLocale.shared.locale)
    }

    func answerWallpaperCarouselRenderingOffer(_ allowed: Bool) {
        wallpaperStillBaker.setConsent(allowed ? .allowed : .declined)
        AppLog.info("wallpaper stills: the user \(allowed ? "allowed" : "declined") background rendering")
    }

    func setWallpaperCarouselRenderingPaused(_ paused: Bool) {
        wallpaperStillBaker.setPaused(paused)
    }

    func applyFromWallpaperCarousel(_ wallpaper: String, on display: String) {
        runAutomation(.apply(wallpaperID: wallpaper, display: display))
    }

    func requestWallpaperCarouselStill(for wallpaper: String) {
        guard let store, !shutdownInProgress, !shutdownComplete,
              let entry = store.librarySnapshot.wallpapers.first(where: { $0.id == wallpaper })
        else { return }
        let library = ClientPaths.libraryURL
        switch entry.kind {
        case .video:
            let folder = library.appendingPathComponent(wallpaper, isDirectory: true)
            wallpaperStills.keepFrame(of: wallpaper) {
                try await WallpaperStillStore.videoFrame(ofWallpaperIn: folder)
            }
        case .webpage:
            // A still image is packaged as a web page around its picture; any other page has
            // no picture in its files and keeps its preview.
            wallpaperStills.keepFrame(of: wallpaper) {
                try WallpaperStillStore.picture(ofWallpaper: wallpaper, in: library)
            }
        case .projectScene, .unknown:
            break
        }
    }
}
