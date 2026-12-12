import Foundation

/// Steam Workshop (Discover): browsing, sources, paging, selection, the Steam Community sign-in
/// that subscriptions need, update checks and reinstalling.
///
/// Browsing is never queued behind a renderer command and leaves an older banner showing (the
/// catalog's `E`), so Discover stays usable while a wallpaper applies. Requests that change the
/// library's content (updates, reinstalling) wait their turn with the other commands.
extension PanelController {
  /// The most characters a text the panel sends may have, as the web panel refused longer ones.
  private static var maxTextLength: Int { 65_536 }

  // MARK: State

  /// The page's list-level state: tiles, source, paging, the last load's outcome.
  var workshopBrowse: WorkshopBrowseState {
    WorkshopBrowseState(workshop, isTranslatingSearch: searchTranslation.isTranslating)
  }

  /// Everything one Discover tile wears. A tile calls this itself, so a progress tick re-renders
  /// only the tile whose job moved.
  func workshopTile(for item: WorkshopItem) -> WorkshopTile {
    WorkshopTile(
      item: item, isInstalled: mediaLibraryContains(item.id),
      isFavorite: favoriteIDs.contains(item.id),
      isSubscribed: workshop.subscribedIDs.contains(item.id),
      download: item.isCollection
        ? nil
        : TileDownloadState.workshop(
          title: item.title, request: downloadRequestRow(for: item.id),
          job: steamDownloadRow(for: item.id), setupIsReady: steamDownloadsReady))
  }

  /// What the Discover inspector offers for the item's download, and what it says about it.
  func workshopItemDownload(for item: WorkshopItem) -> WorkshopItemDownload {
    let target = mediaApplyTarget
    return WorkshopItemDownload.make(
      item: item, request: downloadRequestRow(for: item.id), job: steamDownloadRow(for: item.id),
      isInstalled: mediaLibraryContains(item.id), canApplyToTarget: target.canShowWallpaper,
      applyNote: workshopApplyNote(for: item.id))
  }

  /// The Workshop's newer version of an installed wallpaper, when its author changed it since it
  /// was installed. This is what marks the wallpaper in Installed and the All wallpapers chip.
  func workshopUpdate(for id: String) -> WorkshopItem? { workshop.updates.available[id] }

  /// What the inspector says about an installed wallpaper's update, or nil when it has none and
  /// none is downloading.
  func workshopUpdateNotice(for id: String) -> WorkshopUpdateNotice? {
    WorkshopUpdateNotice.make(
      update: workshopUpdate(for: id), request: downloadRequestRow(for: id),
      job: steamDownloadRow(for: id), id: id, effectiveUpdatedAt: workshop.updates.remoteUpdatedDate(for: id))
  }

  /// Why a wallpaper that arrived through **Download and apply** was left alone ("you chose another
  /// wallpaper", "the download took more than an hour"), for the inspector of the installed
  /// wallpaper too; nil when there is none or the target display shows it by now.
  func workshopApplyNote(for id: String) -> String? {
    guard mediaApplyTarget.wallpaperID != id, let note = workshop.applyNotes[id], !note.isEmpty
    else { return nil }
    return note
  }

  /// What double-clicking a Discover tile does: open a collection; apply a wallpaper that is in the
  /// library and that the target display can show (else select it); select one that is downloading;
  /// reopen the dialog of one waiting for a prerequisite; otherwise download it.
  ///
  /// Every tile asks it for VoiceOver's name of the action, so the library is looked through only
  /// for an item the kept index (`mediaLibraryContains`) says is in it.
  func workshopDoubleClick(for item: WorkshopItem) -> WorkshopTileDoubleClick {
    if item.isCollection { return .openCollection }
    if mediaLibraryContains(item.id),
      let installed = store.librarySnapshot.wallpapers.first(where: { $0.id == item.id })
    {
      return installed.kind != .unknown && mediaApplyTarget.canShowWallpaper ? .apply : .select
    }
    if steamDownloadRow(for: item.id)?.isPending == true { return .select }
    return downloadRequestRow(for: item.id).map { $0.isQueued ? .select : .continueSetup } ?? .requestDownload
  }

  /// The check for updates of installed Workshop wallpapers.
  var workshopUpdates: WorkshopUpdatesState {
    WorkshopUpdatesState(workshop.updates, count: installedWorkshopUpdates.count)
  }

  /// A saved update can outlive a wallpaper removed outside the app. Intersect the two lists
  /// only when either changes; toolbar reads and download progress never walk the library.
  var installedWorkshopUpdates: [WorkshopItem] {
    let library = store.libraryPresentationRevision
    let updates = workshop.updates.availableRevision
    if let cache = installedUpdatesCache, cache.library == library, cache.updates == updates {
      return cache.items
    }
    let items = workshop.updates.available.values.filter { mediaLibraryContains($0.id) }
    installedUpdatesCache = (library, updates, items)
    return items
  }

  var workshopUpdatesToRequest: [WorkshopItem] {
    let requested = Set(workshop.downloadRequests.lazy.filter { !$0.isPaused }.map(\.id))
      .union(workshop.downloader.downloads.lazy.filter(\.isPending).map(\.id))
    return installedWorkshopUpdates.filter { !requested.contains($0.id) }
  }

  // MARK: Browsing

  /// Searches Steam: stores the query and starts it afresh from the first page. A repeat while a
  /// search is pending should use `.latestWins`, so the newest search is the one on show.
  ///
  /// Text typed in another of the app's languages is searched in English when it can be
  /// translated on this Mac (`WorkshopSearchTranslator`); the field keeps what was typed, and a
  /// text the person chose to search as typed stays so until another text is searched.
  ///
  /// `kind` is every type unless a caller narrows it; the panel narrows by tags alone. The limits
  /// are those the controls keep: 32 required and 64 excluded tags of at most 128 characters.
  /// A search whose typing pause or translation ends after the window closed is dropped, so
  /// nothing reads Steam again for a closed panel.
  func searchWorkshop(
    text: String, sort: WorkshopSort, tags: [String], excludedTags: [String],
    kind: WorkshopKind = .all
  ) async throws {
    guard text.count <= Self.maxTextLength, tags.count <= 32, tags.allSatisfy({ $0.count <= 128 }),
      excludedTags.count <= 64, excludedTags.allSatisfy({ $0.count <= 128 })
    else { throw InvalidControlValue() }
    let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let translation: WorkshopSearchTranslation? =
      if typed == workshop.declinedTranslationText { nil } else {
        await searchTranslation.translation(for: text)
      }
    guard !isStopped else { return }
    try await run(.immediate) {
      workshop.searchText = text
      workshop.searchTranslation = translation
      if workshop.declinedTranslationText != typed { workshop.declinedTranslationText = nil }
      workshop.kind = kind
      workshop.sort = sort
      workshop.tags = tags
      workshop.excludedTags = excludedTags
      workshop.search()
    }
  }

  /// Shows one of the three lists from its first page, and forgets where Back would have gone.
  /// Choosing the list already on show searches it again.
  func openWorkshop(_ list: WorkshopList) async throws {
    try await run(.immediate) { workshop.open(list.source) }
  }

  /// Lists Your favorites in another of Steam's orders, from the first page.
  func sortWorkshopFavorites(_ order: WorkshopFavoritesOrder) async throws {
    try await run(.immediate) {
      workshop.favoritesOrder = order
      if workshop.source == .favorites { workshop.search() }
    }
  }

  /// Opens an author's wallpapers from a tile, so Back returns to the list it was opened from as
  /// it was left, its grid at `scrollOffset`. `id` is the author's SteamID64.
  func openWorkshopAuthor(id: String, name: String, leavingAt scrollOffset: Double = 0) async throws {
    guard SteamWebSession.isSteamID(id), name.count <= 256, scrollOffset.isFinite, scrollOffset >= 0 else {
      throw InvalidControlValue()
    }
    try await run(.immediate) { workshop.open(.creator(id: id, name: name), leavingAt: scrollOffset) }
  }

  /// Opens a collection's wallpapers. A collection is a list, never a download. Back returns to the
  /// list it was opened from as it was left, its grid at `scrollOffset`.
  func openWorkshopCollection(id: String, title: String, leavingAt scrollOffset: Double = 0) async throws {
    guard !id.isEmpty, id.count <= 20, UInt64(id) != nil, title.count <= 512, scrollOffset.isFinite,
      scrollOffset >= 0
    else { throw InvalidControlValue() }
    try await run(.immediate) { workshop.open(.collection(id: id, title: title), leavingAt: scrollOffset) }
  }

  /// Installed's **Show in Steam Workshop**, for a Workshop link or id that is not installed:
  /// Discover with the wallpapers list showing that one item, as pasting its link into the search
  /// field does. The sort and the filters stay as they were; an item asked for by name ignores
  /// them. `id` is a Workshop id that names its item alone (`WorkshopLink.isBareItemID(_:)`),
  /// since the search field it is put in looks up nothing shorter; Installed offers no other.
  func lookUpWorkshopItem(id: String) async throws {
    guard WorkshopLink.isBareItemID(id) else { throw InvalidControlValue() }
    try await run(.immediate) {
      workshop.searchText = id
      workshop.searchTranslation = nil
      workshop.kind = .all
      workshop.open(.browse)
    }
    // Opened after the search has started, so a first visit does not load the browse list too.
    try await navigate(.workshop)
  }

  /// Returns to the list the shown one was opened from, as it was left (`WorkshopStore.back`), and
  /// answers where its grid was; nil when the list is read again from its first page, or when the
  /// shown one was not opened from another.
  @discardableResult
  func workshopGoBack() async throws -> Double? {
    var offset: Double?
    try await run(.immediate) { offset = workshop.back() }
    return offset
  }

  /// Loads a page of the list on show. A number outside Steam's 1,000 pages is clamped into them,
  /// as the page jump always did, and one past the last page of this list is ignored.
  func showWorkshopPage(_ page: Int) async throws {
    try await run(.immediate) {
      workshop.loadPage(min(max(page, 1), WorkshopStore.maxPages))
    }
  }

  /// Asks again for the request that failed.
  func retryWorkshopSearch() async throws {
    try await run(.immediate) { workshop.retrySearch() }
  }

  /// Selects a tile. The id must be one the store knows: on the page, selected, or the item of a
  /// retained request, a running job or an update. Anything else is a stale control.
  func selectWorkshopItem(id: String) async throws {
    try await run(.immediate) {
      guard let item = workshop.workshopItem(id: id) else { throw InvalidControlValue() }
      workshop.selectedItem = item
    }
  }

  // MARK: Steam Community

  /// Signs in to Steam on its own page, in a window of its own, so Your subscriptions can be read.
  /// The app never sees the password and keeps only the session cookies, in the keychain. The action
  /// returns at once: a second call while the window is open brings it forward, and the sign-in's
  /// outcome (or its failure, which reaches the banner) arrives later. `signInToSteamWeb` is the
  /// seam tests answer instead of the window; `steamWebSignInTask` is what they await.
  func steamWebSignIn() async throws {
    try await run(.immediate) {
      if workshop.isSigningInToSteamWeb {
        WebSignInWindowController.bringToFront(.steam)
      } else if workshop.steamWebSession == nil {
        let obtain = signInToSteamWeb ?? { await WebSignInWindowController.obtainCookies(for: .steam) }
        steamWebSignInTask = Task { @MainActor [weak self] in
          guard let self else { return }
          do {
            try await self.signInToSteamCommunity(obtain)
          } catch {
            self.errors.report(error)
          }
        }
      }
    }
  }

  /// Signs in through `obtain` and, once a session is held, spends the one-time offer to import
  /// the subscriptions: whoever signed in has found the feature.
  private func signInToSteamCommunity(_ obtain: @MainActor () async -> WebSignInCookies?) async throws {
    try await workshop.signInToSteamWeb(obtainCookies: obtain)
    if workshop.steamWebSession != nil {
      store.supportPrompt?.recordSubscriptionsOffered()
      try? await workshop.refreshSubscribedIDs()
      if workshop.steamWebSession?.personaName == nil {
        await workshop.refreshSteamWebPersonaName()
      }
    }
  }

  /// Fetches the signed-in Steam Community browsing account's persona name when not yet cached.
  func refreshSteamWebPersonaName() async throws {
    try await run(.direct) {
      await workshop.refreshSteamWebPersonaName()
    }
  }

  /// Reads what the signed-in account subscribes to, so the Workshop tiles mark it, and answers
  /// the sign-in they were read with (nil signed out). A read that fails leaves the marks as they
  /// were and throws, so the banner says what could not be read and why; an ended session is
  /// forgotten as anywhere, and its own message already says to sign in again.
  @discardableResult
  func refreshWorkshopSubscriptions() async throws -> SteamWebSession? {
    var read: SteamWebSession?
    try await run(.direct) {
      do {
        read = try await workshop.refreshSubscribedIDs()
      } catch let error where !(error is CancellationError) && !(error is SteamSignInRequired) {
        let reason = error.localizedDescription
        throw WorkshopFailure(message: L("Your Steam subscriptions could not be read, so the tiles do not mark them yet: \(reason)"))
      }
    }
    return read
  }

  /// **Subscribe** and **Unsubscribe** in the Workshop inspector: changes the signed-in account's
  /// subscriptions on Steam itself. A failure, or Steam ending the session, reaches the banner.
  func setWorkshopSubscribed(_ subscribed: Bool, item: WorkshopItem) async throws {
    try await run(.direct) { try await workshop.setSubscribed(subscribed, itemID: item.id) }
  }

  /// **Subscribe on Steam** and **Unsubscribe on Steam** in the Installed inspector's menu: the
  /// same change for an installed Workshop wallpaper, named by its library id.
  func setInstalledWorkshopSubscribed(_ subscribed: Bool, id: String) async throws {
    guard let itemID = TelemetryWallpaper.workshopID(id) else { throw InvalidControlValue() }
    try await run(.direct) { try await workshop.setSubscribed(subscribed, itemID: itemID) }
  }

  /// **More by this author** in the Installed inspector's menu: Discover with the author's
  /// wallpapers, Back returning to the list it showed as it was left, its grid where it was. The
  /// library keeps no author, so a wallpaper Discover has not shown is looked up on Steam first.
  func openInstalledWorkshopAuthor(id: String) async throws {
    guard let itemID = TelemetryWallpaper.workshopID(id) else { throw InvalidControlValue() }
    var item = workshop.workshopItem(id: itemID)
    if item?.authorProfileID == nil {
      // Asked outside the navigation key, so no other page waits for Steam; a page or wallpaper
      // chosen while it answered wins, and the answer, or the failure, is dropped.
      let page = navigation.selection
      let wallpaper = selectedWallpaperID
      let isCurrent = { self.navigation.selection == page && self.selectedWallpaperID == wallpaper }
      do {
        item = try await workshop.lookUpItem(id: itemID)
      } catch {
        guard isCurrent() else { return }
        throw error
      }
      guard isCurrent() else { return }
    }
    guard let item, let author = item.authorProfileID else {
      throw WorkshopFailure(
        message: L("Steam did not say who made this wallpaper, so their other wallpapers can’t be shown."))
    }
    // Opened before the page is shown, so a first visit loads the author and not the browse list.
    try await openWorkshopAuthor(id: author, name: item.creator, leavingAt: workshopBrowser.scrollOffset)
    try await navigate(.workshop)
  }

  /// **Import my subscriptions**, in the one-time offer: signs in to Steam
  /// Community first when no session is held, waiting for that window, then downloads every
  /// subscribed wallpaper the library lacks, as `downloadSubscribedWorkshopItems` does. Answers how
  /// many were queued, 0 when the library already has them all, or nil when no session came of
  /// the window (it was closed, or another sign-in already has it open). Failures throw, so the
  /// caller shows them where the person is looking.
  func importSteamSubscriptions() async throws -> Int? {
    if workshop.steamWebSession == nil {
      guard !workshop.isSigningInToSteamWeb else {
        WebSignInWindowController.bringToFront(.steam)
        return nil
      }
      try await signInToSteamCommunity(
        signInToSteamWeb ?? { await WebSignInWindowController.obtainCookies(for: .steam) })
      guard workshop.steamWebSession != nil else { return nil }
    }
    var queued = 0
    try await run(.direct) { queued = try await queueMissingSubscriptions() }
    return queued
  }

  /// Forgets the Steam Community session, also on this Mac; Your subscriptions empties if it was on
  /// show.
  func steamWebSignOut() async throws {
    try await run(.immediate) {
      do {
        try workshop.signOutOfSteamWeb()
      } catch {
        // Still signed in, as the panel keeps showing: the keychain kept the session.
        throw WallpaperActionError(message: L("Could not log out of Steam: \(error.localizedDescription)"))
      }
    }
  }

  /// Downloads every wallpaper the signed-in account subscribes to that the library lacks.
  ///
  /// Steam is read outside the command queue (that read can take a while and nothing waits for it);
  /// only the requests, which queue like single downloads, wait in it. Applications and
  /// collections are skipped, and so is any item already downloading. Nothing is subscribed or
  /// unsubscribed, and every item still needs the SteamCMD sign-in.
  func downloadSubscribedWorkshopItems() async throws {
    try await run(.direct) {
      guard try await queueMissingSubscriptions() > 0 else {
        throw WallpaperActionError(
          message: L("Every wallpaper you subscribe to is already in your library."))
      }
    }
  }

  /// Downloads every favorite wallpaper of the signed-in account that the library lacks, reusing
  /// Subscriptions' Application-exclusion, already-installed skip and queue rate-limit handling.
  func downloadFavoriteWorkshopItems() async throws {
    try await run(.direct) {
      let installed = Set(store.librarySnapshot.wallpapers.map(\.id))
      let missing = try await workshop.missingFavorites(installed: installed)
      guard try await queueMissingWorkshopItems(missing) > 0 else {
        throw WallpaperActionError(
          message: L("Every favorite wallpaper is already in your library."))
      }
    }
  }

  /// Downloads every wallpaper in collection `id` that the library lacks, reusing Subscriptions'
  /// Application-exclusion, already-installed skip and queue rate-limit handling.
  func downloadCollectionWorkshopItems(id: String) async throws {
    guard !id.isEmpty, id.count <= 20, UInt64(id) != nil else { throw InvalidControlValue() }
    try await run(.direct) {
      let installed = Set(store.librarySnapshot.wallpapers.map(\.id))
      let missing = try await workshop.missingCollectionItems(id: id, installed: installed)
      guard try await queueMissingWorkshopItems(missing) > 0 else {
        throw WallpaperActionError(
          message: L("Every wallpaper in this collection is already in your library."))
      }
    }
  }

  /// Queues the subscribed wallpapers the library lacks and answers how many there were.
  private func queueMissingSubscriptions() async throws -> Int {
    let installed = Set(store.librarySnapshot.wallpapers.map(\.id))
    let missing = try await workshop.missingSubscriptions(installed: installed)
    return try await queueMissingWorkshopItems(missing)
  }

  /// Queues `items` after dropping Applications, collections and already-pending downloads,
  /// answering how many eligible missing items there were.
  private func queueMissingWorkshopItems(_ items: [WorkshopItem]) async throws -> Int {
    let eligible = items.filter { $0.kind != .application && !$0.isCollection }
    guard !eligible.isEmpty else { return 0 }
    try await store.commands.run {
      for item in eligible where workshop.downloader.download(for: item.id)?.isPending != true {
        workshop.requestDownload(item: item, rememberSession: remembersSession, bridge: store)
        try checkDownloadError()
      }
    }
    return eligible.count
  }

  // MARK: Updates and reinstalling

  /// Checks the installed Workshop wallpapers against Steam, unless a check is running.
  func checkWorkshopUpdates() async throws {
    try await run(.immediate) {
      workshop.updates.check(
        installed: store.librarySnapshot.wallpapers.map(\.id), library: ClientPaths.libraryURL)
    }
  }

  /// Downloads the new version of an installed wallpaper whose author changed it. It goes through
  /// the same queue and prerequisites as any item and replaces the installed copy once it has
  /// arrived whole. A wallpaper without an update has nothing to download.
  func updateWorkshopItem(id: String) async throws {
    let id = try installedWallpaperID(id)
    try await run(.queued) {
      guard let item = workshop.updates.available[id] else { throw InvalidControlValue() }
      let resumingJob = workshop.downloader.download(for: id)?.isPaused == true
      try requestWorkshopUpdate(item)
      if resumingJob, let target = downloadDialogTarget(afterRequesting: id) {
        downloads.openDialog(for: target)
      }
    }
  }

  /// Skips the currently available update for `id` until the author publishes an even newer
  /// revision (`remoteUpdated > dismissedRemoteUpdated`).
  func dismissWorkshopUpdate(id: String) async throws {
    let id = try installedWallpaperID(id)
    try await run(.immediate) {
      guard let item = workshop.updates.available[id] else { throw InvalidControlValue() }
      let remoteUpdated = workshop.updates.remoteUpdatedDate(for: id) ?? item.timeUpdated
      workshop.updates.dismissUpdate(for: id, remoteUpdated: remoteUpdated)
    }
  }

  /// Updates every installed wallpaper that has an update, by title, leaving active requests and transfers alone.
  func updateAllWorkshopItems() async throws {
    try await run(.queued) {
      for item in workshopUpdatesToRequest.sorted(by: { ($0.title, $0.id) < ($1.title, $1.id) }) {
        try requestWorkshopUpdate(item)
      }
    }
  }

  private func requestWorkshopUpdate(_ item: WorkshopItem) throws {
    if workshop.downloadRequests.contains(where: { $0.id == item.id }) {
      workshop.resumeDownloadRequest(id: item.id, updatingWith: item, bridge: store)
    } else if let job = workshop.downloader.download(for: item.id), job.isPaused {
      workshop.resumeDownload(job, updatingWith: item, bridge: store)
    } else {
      let keepSession = remembersSession && (workshop.downloader.rememberSessionWhileRunning ?? true)
      workshop.requestDownload(item: item, rememberSession: keepSession, bridge: store)
    }
    try checkDownloadError()
  }

  /// Downloads an installed Workshop wallpaper again, to repair a damaged copy or take the
  /// Workshop's current one; the new files replace the installed ones only once they have arrived
  /// whole. It asks first. The question is inside the command, as it always was, so an open sheet
  /// holds the queue.
  func reinstallWorkshopItem(id: String) async throws {
    let id = try installedWallpaperID(id)
    try await run(.queued) {
      guard
        await dialogs.confirm(
          L("Reinstall this wallpaper?"),
          detail: L(
            "WallpaperMachine downloads it again from the Steam Workshop and swaps it in when the download is complete. Your settings for it are kept, and if the download fails the installed copy stays."
          ),
          button: L("Reinstall"))
      else { return }
      try await workshop.requestReinstall(id: id, rememberSession: remembersSession, bridge: store)
      try checkDownloadError()
    }
  }
}
