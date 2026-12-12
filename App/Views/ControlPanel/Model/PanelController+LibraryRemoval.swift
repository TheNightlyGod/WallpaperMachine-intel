import Foundation

/// Moving wallpapers to the Trash and forgetting everything the app kept about them.
extension PanelController {
  func trashLibraryWallpaper(at folder: URL) throws {
    try recycleWallpaperFolder(folder)
    workshop.removeDownloadRequest(id: folder.lastPathComponent)
  }

  /// `delete`: asks first, trashes the managed copy and replaces it on affected displays,
  /// then forgets its metadata. A panel with no window cannot ask, so it deletes nothing.
  ///
  /// The confirmation is asked before queueing, so an open sheet holds up nothing else.
  func delete(_ id: String) async throws {
    try await run(.direct) {
      let id = try installedWallpaperID(id)
      let title = store.librarySnapshot.wallpapers.first { $0.id == id }?.title ?? id
      guard
        await dialogs.confirm(
          L("Move \(title) to Trash?"),
          detail: L(
            "Affected displays switch to another available wallpaper when possible. The original files you imported are not affected."
          ),
          button: L("Move to Trash"))
      else { return }
      try await store.commands.run(choosing: deletionDisplaySlots) {
        let report = try await store.deleteWallpapersAsync(ids: [id], recycle: trashLibraryWallpaper(at:))
        try await forgetLibraryMetadata(report.deleted)
        if let failure = report.failures.first {
          throw deletionError(failure.error, playback: report.playbackError)
        }
        if let error = report.playbackError { throw error }
      }
    }
  }

  /// `deleteMany`: the same for a selection. Wallpapers that could not be moved are reported after
  /// the ones that could have been cleaned up.
  func deleteMany(_ ids: [String]) async throws {
    try await run(.direct) {
      let ids = try installedWallpaperIDs(ids)
      let name = store.librarySnapshot.wallpapers.first { $0.id == ids[0] }?.title ?? ids[0]
      let title = ids.count == 1 ? L("Move \(name) to Trash?") : L("Move \(ids.count) wallpapers to Trash?")
      guard
        await dialogs.confirm(
          title,
          detail: L(
            "Affected displays switch to another available wallpaper when possible. The original files you imported are not affected."
          ),
          button: L("Move to Trash"))
      else { return }
      try await store.commands.run(choosing: deletionDisplaySlots) {
        let report = try await store.deleteWallpapersAsync(ids: ids, recycle: trashLibraryWallpaper(at:))
        try await forgetLibraryMetadata(report.deleted)
        if !report.failures.isEmpty {
          let titles = Dictionary(
            store.librarySnapshot.wallpapers.map { ($0.id, $0.title) },
            uniquingKeysWith: { first, _ in first })
          let details = report.failures.map {
            "\(titles[$0.id] ?? $0.id): \($0.error.localizedDescription)"
          }
          throw deletionError(WallpaperActionError(
            message: L(
              "Moved \(report.deleted.count) of \(ids.count) wallpapers to Trash. Couldn’t move \(details.joined(separator: "; "))"
            )), playback: report.playbackError)
        }
        if let error = report.playbackError { throw error }
      }
    }
  }

  /// The same removal as `deleteMany`, without asking, for wallpapers whose files left a linked
  /// folder with Mirror deletions on (`LinkedFolderCoordinator`); a large share was already
  /// confirmed in Settings. `stillDue` is asked in the command queue's turn, just before
  /// anything moves, and only ids it still names are removed. Ids no longer installed count as
  /// removed. Answers the removed ids; one that could not be moved stays due.
  func removeLinkedFolderWallpapers(
    _ ids: [String], removal: LinkedFolderRemoval,
    stillDue: @escaping @MainActor () -> Set<String>
  ) async -> LinkedFolderRemovalResult {
    var result = LinkedFolderRemovalResult()
    await store.commands.run(choosing: deletionDisplaySlots) {
      let current = stillDue()
      let installed = Set(store.librarySnapshot.wallpapers.map(\.id))
      let wanted = ids.filter(current.contains)
      let library = ClientPaths.libraryURL
      let checked = await LinkedFolderRemovalPreflight().check(
        Array(wanted.lazy.filter(installed.contains).prefix(Self.batchLimit)), removal: removal, library: library)
      let authorized = stillDue()
      result.retired = (wanted.filter { !installed.contains($0) } + checked.retired).filter(authorized.contains)
      let due = checked.due.filter(authorized.contains)
      guard !due.isEmpty else { return }
      var moved: [String] = []
      var sceneStorage: [String]
      do {
        let report = try await store.deleteWallpapersAsync(ids: due) { url in
          let id = url.lastPathComponent
          guard stillDue().contains(id), let expected = removal.destinations[id],
                LinkedFolderDestinationIdentity.read(url) == expected,
                removal.sourceStillAllowsTrash(id) else { throw CancellationError() }
          try trashLibraryWallpaper(at: url)
          moved.append(id)
        }
        let deleted = Set(report.deleted)
        sceneStorage = moved.filter { !deleted.contains($0) }
        result.failure = report.playbackError?.localizedDescription
        for failure in report.failures where !(failure.error is CancellationError) {
          result.failure = result.failure ?? failure.error.localizedDescription
          AppLog.warn("linked folders: could not finish removing \(failure.id): \(failure.error.localizedDescription)")
        }
      } catch {
        sceneStorage = moved
        result.failure = error.localizedDescription
      }
      result.retired += moved
      guard !moved.isEmpty else { return }
      let cleanupFailure = await finishLinkedCleanup(moved, sceneStorage: sceneStorage)
      result.failure = result.failure ?? cleanupFailure?.localizedDescription
    }
    return result
  }

  /// Deletion can affect every independent display. Automatic choices give way while its
  /// ejections and replacements run; a later user choice still runs after the deletion.
  private var deletionDisplaySlots: [String] {
    store.settingsSnapshot.displays.filter(\.isIndependent).map {
      BridgeStore.activationSlot(displayId: $0.displayId)
    }
  }

  private func deletionError(_ deletion: Error, playback: Error?) -> Error {
    guard let playback else { return deletion }
    return WallpaperActionError(message: "\(deletion.localizedDescription)\n\n\(playback.localizedDescription)")
  }

  private enum Cleanup: String, CaseIterable {
    case favorites, playlistsAndHistory, automations, collections, placements, trim, presets
  }

  func forgetLibraryMetadata(_ ids: [String]) async throws {
    let (_, firstError) = await clean(Dictionary(uniqueKeysWithValues: Cleanup.allCases.map { ($0, ids) }))
    if let firstError { throw firstError }
  }

  private func clean(_ work: [Cleanup: [String]]) async -> (failed: [Cleanup: [String]], firstError: Error?) {
    var failed: [Cleanup: [String]] = [:]
    var firstError: Error?
    for step in Cleanup.allCases {
      guard let ids = work[step], !ids.isEmpty else { continue }
      do {
        switch step {
        case .favorites: try forgetFavorites(ids)
        case .playlistsAndHistory:
          playlists.forget(ids)
          store.history.forget(Set(ids))
          store.usage.forget(Set(ids))
          workshop.updates.forget(ids)
          metadata.forget(ids)
          userShortcuts.removeAll(for: Set(ids))
        case .automations: try automations.forgetWallpapers(Set(ids))
        case .collections: try collections.forget(ids)
        case .placements: try imagePlacement.forget(Set(ids))
        case .trim: try videoTrim.forget(Set(ids))
        case .presets: try await presets.forget(wallpaperIDs: ids)
        }
      } catch {
        failed[step] = ids
        firstError = firstError ?? error
      }
    }
    return (failed, firstError)
  }

  private static let pendingCleanupKey = "WallpaperMachine.linkedFolderRemovalCleanup"
  private static let sceneStorageStep = "sceneStorage"

  func retryLinkedFolderCleanup(using preflight: LinkedFolderRemovalPreflight = LinkedFolderRemovalPreflight()) async {
    guard defaults.object(forKey: Self.pendingCleanupKey) != nil else { return }
    await store.commands.run {
      if let error = await finishLinkedCleanup(using: preflight) {
        AppLog.warn("linked folders: could not finish metadata cleanup: \(error.localizedDescription)")
      }
    }
  }

  private func finishLinkedCleanup(
    _ moved: [String] = [], sceneStorage: [String] = [],
    using preflight: LinkedFolderRemovalPreflight = LinkedFolderRemovalPreflight()
  ) async -> Error? {
    var pending = defaults.dictionary(forKey: Self.pendingCleanupKey) as? [String: [String]] ?? [:]
    let newIDs = Set(moved)
    if !moved.isEmpty {
      for key in Cleanup.allCases.map(\.rawValue) + [Self.sceneStorageStep] {
        let previous = (pending[key] ?? []).filter { !newIDs.contains($0) }
        let combined = previous + (key == Self.sceneStorageStep ? sceneStorage : moved)
        pending[key] = combined.isEmpty ? nil : combined
      }
      defaults.set(pending, forKey: Self.pendingCleanupKey)
    }
    guard !pending.isEmpty else { return nil }
    let attempted = moved.isEmpty ? Set(pending.values.joined()) : newIDs
    let storageIDs = pending[Self.sceneStorageStep] ?? []
    let library = ClientPaths.libraryURL
    let candidates = await preflight.prepareCleanup(
      attempted, removingSceneStorage: Set(storageIDs), library: library)
    let settledStorage = candidates.removedSceneStorage.union(candidates.occupied)
    let remainingStorage = storageIDs.filter { !settledStorage.contains($0) }
    pending[Self.sceneStorageStep] = remainingStorage.isEmpty ? nil : remainingStorage
    let absent: Set<String>
    if let version = candidates.version, LinkedFolderDirectoryVersion.read(library) == version {
      absent = candidates.absent
    } else {
      absent = []
    }
    let work = Dictionary(uniqueKeysWithValues: Cleanup.allCases.map { step in
      (step, (pending[step.rawValue] ?? []).filter(absent.contains))
    })
    let (failed, firstError) = await clean(work)
    let settled = absent.union(candidates.occupied)
    for step in Cleanup.allCases {
      let remaining = (pending[step.rawValue] ?? []).filter { !settled.contains($0) } + (failed[step] ?? [])
      pending[step.rawValue] = remaining.isEmpty ? nil : remaining
    }
    if pending.isEmpty { defaults.removeObject(forKey: Self.pendingCleanupKey) }
    else { defaults.set(pending, forKey: Self.pendingCleanupKey) }
    return candidates.firstError ?? firstError
  }
}
