import Foundation

/// A saved playlist in the list of them, with how many displays currently run a copy of it.
struct PlaylistPlanRow: Identifiable, Equatable, Sendable {
  let id: String
  let name: String
  let playlist: DisplayPlaylist
  /// The displays whose playlist is a copy of this plan that has not been edited since.
  let displayCount: Int
}

/// What adding wallpapers to a display's list did.
struct PlaylistAddition: Equatable, Sendable {
  /// How many of them were not on the list before.
  var added: Int
  /// Whether the display's playlist rotates through its list now, so what was added will be shown.
  /// A playlist that is off, follows day and night, or plays the library, the favorites or a
  /// collection keeps the list without playing it.
  var isPlayed: Bool
}

extension PanelController {
  // MARK: Derived state

  /// `display`'s playlist and the scheduler's state beside it. A display nobody configured reads as
  /// the playlist every display starts with, which is off.
  func playlistState(for display: String) -> PlaylistState {
    _ = revisions.playlists
    _ = revisions.collections
    let playlist = playlists.playlist(for: display)
    // The list's own ids are few; the library's are not, so the library is walked once and only
    // when there is a list to count.
    let listed = Set(playlist.wallpaperIDs)
    let listedCount =
      listed.isEmpty
      ? 0 : store.librarySnapshot.wallpapers.reduce(0) { listed.contains($1.id) ? $0 + 1 : $0 }
    let smartCount = playlist.source == .smart ? smartCandidateCount(for: playlist) : 0
    return PlaylistState(
      display: display, playlist: playlist, nextChange: playlists.nextChange[display],
      clipWaitLimit: playlists.clipWaits[display], hold: playlists.holds[display],
      skipped: (playlists.skipped[display] ?? [:]).sorted { $0.key < $1.key }.map {
        PlaylistState.SkippedWallpaper(id: $0.key, message: $0.value.message, retryAfter: $0.value.retryAfter)
      },
      listedCount: listedCount,
      source: .current(for: playlist) { collections.collection(id: $0) != nil },
      smartCandidateCount: smartCount)
  }

  /// When the active one-shot sleep timer will pause playback, or nil when off.
  var sleepTimerEnd: Date? {
    _ = revisions.playlists
    return playlists.sleepTimerEnd
  }

  /// `sleepTimer`: arms a one-shot sleep timer for `minutes` (one of `PlaylistStore.sleepTimerPresets`),
  /// or cancels it when `minutes` is nil.
  func setSleepTimer(minutes: Int?) async throws {
    if let minutes, !PlaylistStore.sleepTimerPresets.contains(minutes) {
      throw InvalidControlValue()
    }
    try await run(.immediate) {
      playlists.setSleepTimer(minutes: minutes)
    }
  }

  /// Evaluates how many installed playable wallpapers currently match `playlist`'s Smart Query,
  /// strictly in memory (zero synchronous disk scans in views).
  func smartCandidateCount(for playlist: DisplayPlaylist) -> Int {
    _ = revisions.metadata
    _ = energyRatingsRevision
    let query = playlist.effectiveSmartQuery
    let playable = store.librarySnapshot.wallpapers.filter(\.supported)
    let facts = inMemorySmartFacts(for: playable, query: query)
    var smartOnly = playlist
    smartOnly.source = .smart
    // Candidate preview reflects what matches the query (without excluding recently-used items
    // that fall back anyway).
    smartOnly.skipRecentDays = 0
    return PlaylistPlanner.candidates(
      for: smartOnly,
      library: playable.map(\.id),
      favorites: favoriteIDs,
      collectionIDs: [],
      metadata: metadata.entries,
      facts: facts
    ).count
  }

  /// The saved playlists, in the order they were saved.
  var playlistPlanRows: [PlaylistPlanRow] {
    _ = revisions.playlists
    let inUse = Dictionary(grouping: playlists.playlists.values.compactMap(\.planID), by: { $0 })
    return playlists.plans.map {
      PlaylistPlanRow(id: $0.id, name: $0.name, playlist: $0.playlist, displayCount: inUse[$0.id]?.count ?? 0)
    }
  }

  // MARK: Editing a playlist

  /// `playlistSetting`: one change to `display`'s playlist (the target display when none is named).
  ///
  /// Waits its turn in the command queue, with no slot: automatic wallpaper choices can change
  /// playlists too, and an edit made while one is in flight must not be overwritten by it, nor may
  /// two edits made in a row coalesce. Counts as a manual choice for the automatic selection.
  func editPlaylist(_ edit: PlaylistEdit, display: String? = nil) async throws {
    if case .mode(.off) = edit {
      try await controlPlaylist(.stop, display: display)
      return
    }
    try validate(edit)
    try await changePlaylist(display) { display in try apply(edit, to: display) }
  }

  /// `playlistAdd`: the installed wallpapers of `ids`, each once, appended to the display's list.
  /// Answers what that did, for the notice that follows: the list is only one of the things a
  /// playlist can play, and a display's playlist is off until it is turned on.
  @discardableResult
  func addToPlaylist(_ ids: [String], display: String? = nil) async throws -> PlaylistAddition {
    var addition = PlaylistAddition(added: 0, isPlayed: false)
    try await changePlaylist(display) { display in
      let ids = try installedWallpaperIDs(ids)
      let listed = Set(playlists.playlist(for: display).wallpaperIDs)
      playlists.add(ids, to: display)
      let playlist = playlists.playlist(for: display)
      addition = PlaylistAddition(
        added: ids.filter { !listed.contains($0) }.count,
        isPlayed: playlist.mode == .rotate && playlist.source == .list)
    }
    return addition
  }

  /// `playlistRemove`: the wallpaper leaves the display's list. It need not be installed.
  func removeFromPlaylist(_ id: String, display: String? = nil) async throws {
    try await changePlaylist(display) { display in playlists.remove(id, from: display) }
  }

  /// `playlistReorder`: puts the display's list in the order of `ids`. `expected` is the order the
  /// view started from, and the store refuses the change unless that is still the stored order and
  /// `ids` holds exactly the same wallpapers, so a list that changed while the user dragged is never
  /// overwritten. Wallpapers that left the library stay in both arrays.
  func reorderPlaylist(_ ids: [String], expected: [String], display: String? = nil) async throws {
    guard ids.count <= 10_000, expected.count <= 10_000 else { throw InvalidControlValue() }
    try await changePlaylist(display) { display in
      try playlists.reorder(ids, on: display, expected: expected)
    }
  }

  /// `playlistClearFailures`: wallpapers a rotation skipped for failing are tried again.
  func clearPlaylistFailures(display: String? = nil) async throws {
    try await run(.immediate) { playlists.clearFailures(on: try standaloneDisplayID(display)) }
  }

  /// `playlistSkip` (Change now): the display's rotation moves on to its next wallpaper with a fresh
  /// interval. Refused, with the reason, when the scheduler has nothing to move.
  func skipPlaylist(display: String? = nil) async throws {
    try await run(.immediate) {
      let display = try standaloneDisplayID(display)
      guard playlists.skipHandler?(display) == true else {
        throw WallpaperActionError(
          message: playlists.playlist(for: display).mode == .rotate
            ? L("This display’s playlist has no other wallpaper to change to.")
            : L("This display has no rotating playlist to move along."))
      }
    }
  }

  /// `playlistResume`: a playlist that waits because its display was emptied fills the display.
  func resumePlaylist(display: String? = nil) async throws {
    try await controlPlaylist(.resume, display: display)
  }

  /// `playlistPlay`: Installed's Play button and a collection's Play and Shuffle. The display
  /// rotates through `source` (`order`, or the order it already had), changes to its first
  /// wallpaper at once, and keeps its interval or unlock trigger. A display the user emptied is
  /// filled again. Refused, and nothing changes, when `source` holds no wallpaper that can play.
  /// Counts as a manual choice for the automatic selection.
  func playPlaylist(_ source: PlaylistSourceChoice, order: PlaylistOrder? = nil, display: String? = nil)
    async throws
  {
    try await changePlaylist(display) { display in
      var playlist = try rotation(through: source, from: playlists.playlist(for: display))
      if let order { playlist.order = order }
      guard hasPlayableWallpaper(playlist) else {
        throw WallpaperActionError(message: L("None of these wallpapers can play on this Mac."))
      }
      playlists.update(display) { $0 = playlist }
      // Already showing the only wallpaper it has is not a failure: the rotation is set either way.
      _ = playlists.skipHandler?(display)
      playlists.setHold(nil, on: display)
    }
  }

  /// Whether Installed's `source` (All wallpapers, Favorites or a collection; a display's own list
  /// is not one) holds a wallpaper that can play: what Play and Shuffle are enabled on, by the same
  /// rule `playPlaylist` refuses with, so a source of removed or unsupported wallpapers only offers
  /// disabled buttons.
  func canPlay(_ source: PlaylistSourceChoice) -> Bool {
    _ = revisions.collections
    _ = revisions.metadata
    let base = playlists.playlist(for: targetDisplayID)
    guard let playlist = try? rotation(through: source, from: base) else { return false }
    return hasPlayableWallpaper(playlist)
  }

  /// `historyClear`: forgets what the display showed recently, so Previous has nothing to go back to.
  /// Other displays and the wallpaper files are not touched.
  func clearHistory(display: String? = nil) async throws {
    try await run(.immediate) { store.history.clear(on: try standaloneDisplayID(display)) }
  }

  // MARK: Saved playlists

  /// `playlistPlanSave`: a named copy of `display`'s playlist. Names follow the collections' rule.
  @discardableResult
  func savePlaylistPlan(name: String, display: String? = nil) async throws -> PlaylistPlan {
    var saved: PlaylistPlan?
    try await run(.immediate) {
      saved = try playlists.savePlan(from: try standaloneDisplayID(display), name: name)
    }
    guard let saved else { throw CancellationError() }
    return saved
  }

  /// `playlistPlanRename`.
  func renamePlaylistPlan(_ id: String, to name: String) async throws {
    try await run(.immediate) { try playlists.renamePlan(id, name: name) }
  }

  /// `playlistPlanDelete`. Displays that run a copy keep their playlist; only the link is gone. An
  /// automatic rule that targeted the plan stays and reads as unavailable.
  func deletePlaylistPlan(_ id: String) async throws {
    try await run(.immediate) {
      try playlists.deletePlan(id)
      try automations.forgetPlan(id)
    }
  }

  /// `playlistPlanApply`: the display takes a copy of the plan and the scheduler runs it, waiting
  /// for the display to present again. Takes the display's turn in the activation queue, like a
  /// wallpaper switch, and counts as a manual choice for the automatic selection.
  func applyPlaylistPlan(_ id: String, display: String? = nil) async throws {
    try await controlPlaylist(.apply(plan: id), display: display)
  }

  private func controlPlaylist(_ action: PlaylistPlaybackAction, display: String?) async throws {
    try await action.perform(on: display ?? navigation.targetDisplayID, bridge: store, playlists: playlists,
                             collections: collections, automations: automations)
  }

  // MARK: Helpers

  /// Resolves the display once, then edits its playlist in a queue turn of its own. The display is
  /// checked again when the turn comes: an edit queued behind a switch must not reach a display that
  /// has stopped being independent meanwhile.
  private func changePlaylist(
    _ display: String?, _ change: @MainActor (String) throws -> Void
  ) async throws {
    let display = try standaloneDisplayID(display)
    try await run(.immediateQueued) {
      _ = try standaloneDisplayID(display)
      try change(display)
      automations.manualChoice?(display)
    }
  }

  /// The refusals that depend on the edit alone: a value no control offers, before it waits for the
  /// queue.
  private func validate(_ edit: PlaylistEdit) throws {
    switch edit {
    case .interval(let choice) where !choice.isOffered:
      throw InvalidControlValue()
    case .skipRecentDays(let days) where !DisplayPlaylist.skipRecentDayChoices.contains(days):
      throw InvalidControlValue()
    case .smartQuery(let query):
      if let min = query.minimumRating, !WallpaperMetadata.ratingRange.contains(min) {
        throw InvalidControlValue()
      }
      if query.requiredTags.count > SmartPlaylistQuery.maximumTags
        || query.excludedTags.count > SmartPlaylistQuery.maximumTags
      {
        throw InvalidControlValue()
      }
    default:
      break
    }
  }

  /// The edit itself, inside the queue turn: the refusals that depend on the library and on the
  /// collections as they are when the turn comes.
  private func apply(_ edit: PlaylistEdit, to display: String) throws {
    switch edit {
    case .mode(let mode):
      playlists.update(display) { $0.mode = mode }
    case .source(let source):
      if source == .collection {
        guard let id = playlists.playlist(for: display).collectionID, collections.collection(id: id) != nil else {
          throw LibraryOrganizationError.missingCollection
        }
      }
      playlists.update(display) { $0.source = source }
    case .collection(let id):
      guard collections.collection(id: id) != nil else { throw LibraryOrganizationError.missingCollection }
      playlists.update(display) {
        $0.collectionID = id
        $0.source = .collection
      }
    case .smartQuery(let query):
      let normalized = SmartPlaylistQuery(
        requiredTags: query.requiredTags,
        excludedTags: query.excludedTags,
        types: query.types,
        minimumRating: query.minimumRating,
        maximumEnergy: query.maximumEnergy,
        favoritesOnly: query.favoritesOnly,
        excludeMature: query.excludeMature)
      playlists.update(display) {
        $0.smartQuery = normalized
        $0.source = .smart
      }
    case .order(let order):
      playlists.update(display) { $0.order = order }
    case .interval(.unlock):
      playlists.update(display) { $0.trigger = .unlock }
    case .interval(.preset(let minutes)), .interval(.custom(let minutes)):
      // Choosing a time is choosing to change on a timer again.
      playlists.update(display) {
        $0.interval = minutes
        $0.trigger = .interval
      }
    case .waitsForClipEnd(let waits):
      playlists.update(display) { $0.waitsForClipEnd = waits }
    case .skipRecentDays(let days):
      playlists.update(display) { $0.skipRecentDays = days }
    case .preferHigherRated(let prefer):
      playlists.update(display) { $0.preferHigherRated = prefer }
    case .dayWallpaper(let id):
      let id = try playableWallpaperID(id)
      playlists.update(display) { $0.dayWallpaperID = id }
    case .nightWallpaper(let id):
      let id = try playableWallpaperID(id)
      playlists.update(display) { $0.nightWallpaperID = id }
    // A day that starts when the night does has no length: the planner would call every minute
    // night and put the night wallpaper back each day.
    case .dayStart(let start):
      guard start.minutes != playlists.playlist(for: display).nightStart else { throw Self.sameStartTimes() }
      playlists.update(display) { $0.dayStart = start.minutes }
    case .nightStart(let start):
      guard start.minutes != playlists.playlist(for: display).dayStart else { throw Self.sameStartTimes() }
      playlists.update(display) { $0.nightStart = start.minutes }
    }
  }

  private static func sameStartTimes() -> WallpaperActionError {
    WallpaperActionError(message: L("Day and night need different start times."))
  }

  /// `playlist` rotating through `source`. Throws when the source is a collection that is gone.
  private func rotation(through source: PlaylistSourceChoice, from playlist: DisplayPlaylist) throws
    -> DisplayPlaylist
  {
    var playlist = playlist
    playlist.mode = .rotate
    switch source {
    case .all: playlist.source = .all
    case .favorites: playlist.source = .favorites
    case .list: playlist.source = .list
    case .collection(let id):
      guard collections.collection(id: id) != nil else { throw LibraryOrganizationError.missingCollection }
      playlist.source = .collection
      playlist.collectionID = id
    case .smart: playlist.source = .smart
    case .missingCollection: throw LibraryOrganizationError.missingCollection
    }
    return playlist
  }

  /// Whether the rotation has a wallpaper to pick: installed, able to play, and in its source.
  private func hasPlayableWallpaper(_ playlist: DisplayPlaylist) -> Bool {
    let members = playlist.collectionID.flatMap { collections.collection(id: $0)?.wallpaperIDs } ?? []
    let playable = store.librarySnapshot.wallpapers.filter(\.supported)
    let facts = playlist.source == .smart
      ? inMemorySmartFacts(for: playable, query: playlist.effectiveSmartQuery)
      : [:]
    var check = playlist
    check.skipRecentDays = 0
    return !PlaylistPlanner.candidates(
      for: check,
      library: playable.map(\.id),
      favorites: favoriteIDs,
      collectionIDs: members,
      metadata: metadata.entries,
      facts: facts
    ).isEmpty
  }

  /// Builds `SmartWallpaperFacts` strictly in memory for UI candidate counts and `canPlay`.
  /// When `query.needsManifestMetadata`, reads `libraryRows` so `libraryMetrics` measures manifests
  /// asynchronously off the main thread and updates reactively when ready.
  private func inMemorySmartFacts(
    for entries: [BridgeWallpaperEntry], query: SmartPlaylistQuery
  ) -> [String: SmartWallpaperFacts] {
    let tagsByID: [String: [String]]
    if query.needsManifestMetadata {
      _ = revisions.libraryMetrics
      let rows = libraryRows
      tagsByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.tags) })
    } else {
      tagsByID = [:]
    }
    let ratings = store.wallpaperEnergyRatings
    var facts: [String: SmartWallpaperFacts] = [:]
    facts.reserveCapacity(entries.count)
    for entry in entries {
      let type = SmartWallpaperType.of(id: entry.id, kind: entry.kind)
      let energy = query.maximumEnergy != nil ? ratings?.level(for: entry.id, kind: entry.kind) : nil
      facts[entry.id] = SmartWallpaperFacts(
        type: type,
        manifestTags: tagsByID[entry.id] ?? [],
        energyLevel: energy)
    }
    return facts
  }

  /// nil, which clears the choice, or an installed wallpaper that can play.
  private func playableWallpaperID(_ id: String?) throws -> String? {
    guard let id else { return nil }
    guard store.librarySnapshot.wallpapers.contains(where: { $0.id == id && $0.supported }) else {
      throw InvalidControlValue()
    }
    return id
  }
}
