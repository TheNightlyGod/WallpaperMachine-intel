import AppKit

/// Background rendering of wallpaper stills over the app's stores (`WallpaperStillBaker`): which
/// wallpapers there are, what holds the rendering and how one wallpaper of each kind is drawn.
/// The wallpaper carousel asks whether to render at all (`AppDelegate+Carousel`), and Settings ›
/// Library & Steam holds the switch.
extension AppDelegate {
    func makeWallpaperStillBaker() -> WallpaperStillBaker {
        let baker = WallpaperStillBaker(stills: wallpaperStills)
        baker.candidates = { [weak self] in
            // A library whose drive is away lists wallpapers whose files cannot be read: trying
            // them now would count every one as tried.
            guard let self, let store = self.store, !self.shutdownInProgress, !self.shutdownComplete,
                  store.libraryLoadState == .loaded, LibraryDriveStatus.shared.disconnectedRoot == nil
            else { return [] }
            let held = Set(store.heldWallpaperIDs)
            return store.librarySnapshot.wallpapers
                .filter { $0.kind != .unknown && $0.supported && !held.contains($0.id) }
                .map(\.id)
        }
        baker.hold = { [weak self] in
            guard let self, self.store != nil, !self.shutdownInProgress, !self.shutdownComplete,
                  self.presentationPolicy?.isUnattended != true else { return .unattended }
            return WallpaperStillBaker.Hold.system(
                onBattery: (self.powerSourceMonitor?.source ?? PowerSourceMonitor.systemSource()) == .battery,
                lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                thermalState: ProcessInfo.processInfo.thermalState,
                wallpapersPaused: self.store?.appSnapshot.playbackState == .paused)
        }
        baker.render = { [weak self] wallpaperID in
            guard let self else { throw CancellationError() }
            return try await self.renderWallpaperStill(of: wallpaperID)
        }
        // The baker lives as long as the app, and so do these.
        for name in [
            PowerSourceMonitor.didChangeNotification, .NSProcessInfoPowerStateDidChange,
            ProcessInfo.thermalStateDidChangeNotification,
        ] {
            _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak baker] _ in
                MainActor.assumeIsolated { baker?.evaluate() }
            }
        }
        return baker
    }

    /// A picture of `wallpaperID`, made the way its kind allows. A video and a still image give
    /// one from their own files; a scene and a web page are drawn out of sight, with the
    /// wallpaper's saved properties, as the target display would draw them.
    private func renderWallpaperStill(of wallpaperID: String) async throws -> Data {
        guard let store, let entry = store.librarySnapshot.wallpapers.first(where: { $0.id == wallpaperID })
        else { throw WallpaperStillBaker.NotNow(reason: "the wallpaper is not in the library") }
        switch entry.kind {
        case .video:
            return try await WallpaperStillStore.videoFrame(
                ofWallpaperIn: ClientPaths.libraryURL.appendingPathComponent(wallpaperID, isDirectory: true))
        case .webpage:
            return try await renderWebStill(of: wallpaperID, store: store)
        case .projectScene:
            return try await SceneStillRenderer.jpeg(of: try await wallpaperStillRequest(for: wallpaperID, store: store))
        case .unknown:
            throw WallpaperPreviewFailure(message: "a wallpaper of no known kind")
        }
    }

    /// A picture of a web wallpaper. A still image is packaged as a page around its picture and
    /// gives that picture, with no page loaded; any other page is drawn.
    private func renderWebStill(of wallpaperID: String, store: BridgeStore) async throws -> Data {
        let library = ClientPaths.libraryURL
        let picture = await Task.detached(priority: .utility) {
            try? WallpaperStillStore.picture(ofWallpaper: wallpaperID, in: library)
        }.value
        try Task.checkCancellation()
        if let picture { return picture }
        let request = try await wallpaperStillRequest(for: wallpaperID, store: store)
        do {
            return try await WebStillRenderer.jpeg(of: request)
        } catch let unavailable as WebStillRenderer.Unavailable {
            throw WallpaperStillBaker.NotNow(reason: unavailable.reason)
        }
    }

    /// What the Preview window would be asked to show of `wallpaperID`, checked the same way. A
    /// library that cannot describe the wallpaper now (no shared scene resources yet, files
    /// that changed under it) says nothing about the wallpaper, so it is left for later instead
    /// of counted as tried.
    private func wallpaperStillRequest(for wallpaperID: String, store: BridgeStore) async throws -> WallpaperPreviewRequest {
        do {
            let request = try await store.wallpaperPreviewRequestAsync(
                id: wallpaperID, displayID: controlPanelNavigation.targetDisplayID)
            let checked = try await WallpaperPreviewLoader().validate(request)
            try Task.checkCancellation()
            return checked
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WallpaperStillBaker.NotNow(reason: error.localizedDescription)
        }
    }
}
