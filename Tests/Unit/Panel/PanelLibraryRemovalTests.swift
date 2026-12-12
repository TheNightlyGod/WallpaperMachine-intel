import XCTest

@testable import WallpaperMachine

/// Moving wallpapers to the Trash: the question first, the queue after it, and everything the app
/// kept about a wallpaper forgotten afterwards.
@MainActor
final class PanelLibraryRemovalTests: PanelTestCase {
  @MainActor private final class Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
      guard !isOpen else { return }
      await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
      isOpen = true
      let waiting = waiters
      waiters = []
      for waiter in waiting { waiter.resume() }
    }
  }

  private struct Refused: LocalizedError {
    var errorDescription: String? { "Refused" }
  }

  /// What the app keeps about wallpapers `a` and `b`: favorites, a collection, a playlist and history.
  private func rememberWallpapers(_ panel: PanelFixture) throws {
    panel.controller.favoriteIDs = ["a", "b"]
    try PanelPreferences.saveFavorites(["a", "b"], in: panel.defaults)
    try panel.collections.create(name: "Mine", wallpaperIDs: ["a", "b"])
    panel.playlists.update("primary") {
      $0.source = .list
      $0.wallpaperIDs = ["a", "b"]
    }
    panel.store.history.recordSwitch(from: nil, to: "a", on: "primary")
    panel.store.history.recordSwitch(from: "a", to: "b", on: "primary")
    panel.store.usage.recordActivations(["a", "b"])
  }

  func testDeleteAsksFirstAndAPanelWithNoWindowDeletesNothing() async throws {
    try await withApplyingPanel { panel, bridge, _ in
      let controller = panel.controller
      var recycled: [URL] = []
      controller.recycleWallpaperFolder = { recycled.append($0) }
      try rememberWallpapers(panel)

      try await controller.delete("a")
      XCTAssertEqual(panel.dialogs.confirmations.count, 1)
      let asked = try XCTUnwrap(panel.dialogs.confirmations.first)
      XCTAssertEqual(asked.title, L("Move \("Ocean <img src=x>") to Trash?"), "the wallpaper is named as text")
      XCTAssertEqual(asked.button, L("Move to Trash"))
      XCTAssertTrue(recycled.isEmpty && bridge.ejections.isEmpty, "a refused question deletes nothing")
      XCTAssertEqual(controller.favoriteIDs, ["a", "b"])
    }
  }

  func testDeleteEjectsTrashesForgetsEverythingAndRescansOnce() async throws {
    try await withApplyingPanel { panel, bridge, _ in
      let controller = panel.controller
      var recycled: [URL] = []
      controller.recycleWallpaperFolder = { recycled.append($0) }
      panel.dialogs.confirmAnswer = true
      try rememberWallpapers(panel)
      let rescans = panel.store.libraryRefreshRevision

      try await controller.delete("a")
      XCTAssertEqual(bridge.ejections.map { "\($0.0)/\($0.1)" }, ["primary/a"], "it stops playing first")
      XCTAssertEqual(recycled, [panel.library.appendingPathComponent("a")])
      XCTAssertEqual(panel.store.libraryRefreshRevision, rescans + 1, "one rescan for the deletion")
      XCTAssertEqual(controller.favoriteIDs, ["b"])
      XCTAssertEqual(PanelPreferences.favorites(in: panel.defaults), ["b"])
      XCTAssertEqual(panel.collections.collections.first?.wallpaperIDs, ["b"])
      XCTAssertEqual(panel.playlists.playlist(for: "primary").wallpaperIDs, ["b"])
      XCTAssertNil(panel.store.history.entries["primary"]?.recent.first { $0 == "a" })
      XCTAssertFalse(panel.store.usage.stats(for: "a").hasUsage)
      XCTAssertTrue(panel.store.usage.stats(for: "b").hasUsage)
      XCTAssertNil(controller.errors.message)
    }
  }

  func testMirrorDeletionPreservesAReinstalledWallpaperAndItsMetadata() async throws {
    try await withApplyingPanel { panel, bridge, _ in
      let folder = panel.library.appendingPathComponent("a")
      let removal = try linkedRemoval(in: panel)
      try FileManager.default.moveItem(at: folder, to: panel.library.appendingPathComponent("previous-a"))
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      try rememberWallpapers(panel)
      panel.controller.recycleWallpaperFolder = { _ in XCTFail("The reinstall must not be trashed") }

      let result = await panel.controller.removeLinkedFolderWallpapers(["a"], removal: removal) { ["a"] }
      XCTAssertEqual(result.retired, ["a"])
      XCTAssertEqual(panel.controller.favoriteIDs, ["a", "b"])
      XCTAssertEqual(panel.playlists.playlist(for: "primary").wallpaperIDs, ["a", "b"])
      XCTAssertTrue(bridge.ejections.isEmpty)
      XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
    }
  }

  private func linkedRemoval(in panel: PanelFixture, replacements: Bool = false) throws -> LinkedFolderRemoval {
    let source = panel.root.appendingPathComponent("linked", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    var link = LinkedFolder(path: source.path, sourceRoot: try XCTUnwrap(LinkedFolderSourceIdentity.read(source)), mirrorsDeletions: true)
    if replacements {
      try Data().write(to: source.appendingPathComponent("renamed.mp4"))
      link.record.entries = [.init(path: "renamed.mp4", libraryID: "local-renamed.mp4", stamp: .init(size: 0, modified: 0),
                                   owned: true)]
      link.record.pendingRemovals = ["a", "b"]
    } else {
      link.record.entries = ["a", "b"].map {
        .init(path: "\($0).mp4", libraryID: $0, stamp: .init(size: 0, modified: 0),
              owned: true, state: .leaving)
      }
    }
    link.destinations = try Dictionary(uniqueKeysWithValues: ["a", "b"].map {
      ($0, try XCTUnwrap(LinkedFolderDestinationIdentity.read(panel.library.appendingPathComponent($0))))
    })
    guard case .contents(let scan) = LinkedFolderScanner.scanNow(at: source) else { throw Refused() }
    return LinkedFolderRemoval(link: link, scan: scan)
  }

  func testAnUnreportedSourceReturnDuringEjectionPreventsTrashAndCleanup() async throws {
    try await withApplyingPanel { panel, bridge, _ in
      try rememberWallpapers(panel)
      let removal = try linkedRemoval(in: panel)
      var restored = false
      panel.controller.recycleWallpaperFolder = { _ in XCTFail("Restored source was trashed") }
      let result = await panel.controller.removeLinkedFolderWallpapers(["a"], removal: removal) {
        if !restored, !bridge.ejections.isEmpty {
          restored = FileManager.default.createFile(atPath: removal.folder.appendingPathComponent("a.mp4").path,
                                                    contents: Data())
        }
        return ["a"]
      }
      XCTAssertTrue(restored, "the source returned after preflight, before the actual move")
      XCTAssertEqual(result.retired, [])
      XCTAssertEqual(bridge.assignments["primary"], "a")
      XCTAssertEqual(panel.controller.favoriteIDs, ["a", "b"])
      XCTAssertEqual(panel.playlists.playlist(for: "primary").wallpaperIDs, ["a", "b"])
    }
  }

  func testUnavailableFolderAndEvictedSourceNeverAuthorizeTrash() async throws {
    try await withApplyingPanel { panel, bridge, _ in
      let removal = try linkedRemoval(in: panel)
      let files = FileManager.default
      let placeholder = removal.folder.appendingPathComponent(".a.mp4.icloud")
      try Data().write(to: placeholder)
      let evicted = try linkedRemoval(in: panel)
      panel.controller.recycleWallpaperFolder = { _ in XCTFail("Unavailable source was taken for deleted") }
      let kept = await panel.controller.removeLinkedFolderWallpapers(["a"], removal: evicted) { ["a"] }
      XCTAssertEqual(kept.retired, [])
      try files.removeItem(at: removal.folder)
      let offline = await panel.controller.removeLinkedFolderWallpapers(["a"], removal: removal) { ["a"] }
      XCTAssertEqual(offline.retired, [])
      XCTAssertTrue(bridge.ejections.isEmpty)
    }
  }

  func testCaseRenamedProjectAllowsTrashOnlyWhenItsNewWorkshopIDIsReadable() async throws {
    try await withApplyingPanel { panel, _, _ in
      let files = FileManager.default
      let source = panel.root.appendingPathComponent("linked", isDirectory: true)
      let original = source.appendingPathComponent("a", isDirectory: true)
      let renamed = source.appendingPathComponent("A", isDirectory: true)
      try files.createDirectory(at: original, withIntermediateDirectories: true)
      try Data("{}".utf8).write(to: original.appendingPathComponent("project.json"))
      func contents(_ record: LinkedFolderRecord = .init()) throws -> LinkedFolderScan.Contents {
        guard case .contents(let scan) = LinkedFolderScanner.scanNow(at: source, importedNames: record.importedNames) else { throw Refused() }
        return scan
      }
      let first = try contents()
      let old = try XCTUnwrap(first.items.first)
      XCTAssertEqual(old.libraryID, "a")
      var link = LinkedFolder(path: source.path, sourceRoot: first.sourceRoot, mirrorsDeletions: true)
      LinkedFolderPlanner.recordImport(old, importedID: old.libraryID, owned: true, mirrorsDeletions: true, in: &link.record)
      let staging = source.appendingPathComponent("intermediate")
      try files.moveItem(at: original, to: staging)
      try files.moveItem(at: staging, to: renamed)
      let manifest = renamed.appendingPathComponent("project.json")
      let newManifest = Data(#"{"workshopid":"920"}"#.utf8)
      try newManifest.write(to: manifest)
      let scan = try contents()
      let replacement = try XCTUnwrap(scan.items.first)
      XCTAssertEqual(replacement.path, "A")
      XCTAssertEqual(replacement.libraryID, "920")
      link.record = LinkedFolderPlanner.plan(record: link.record, scan: .contents(scan), mirrorsDeletions: true, installed: ["a"]).record
      LinkedFolderPlanner.recordImport(replacement, importedID: replacement.libraryID, owned: true, mirrorsDeletions: true,
                                       in: &link.record)
      XCTAssertEqual(link.record.pendingRemovals, ["a"])
      link.destinations = ["a": try XCTUnwrap(LinkedFolderDestinationIdentity.read(panel.library.appendingPathComponent("a")))]
      if files.fileExists(atPath: original.path) {
        try Data("{".utf8).write(to: manifest)
        let incomplete = try contents(link.record)
        XCTAssertFalse(incomplete.eligibleReplacements(in: link.record).contains("a"))
        XCTAssertFalse(LinkedFolderRemoval(link: link, scan: incomplete).sourceStillAllowsTrash("a"))
        try newManifest.write(to: manifest)
      }
      var moved: [String] = []
      panel.controller.recycleWallpaperFolder = { url in
        try files.moveItem(at: url, to: panel.root.appendingPathComponent("retired-a"))
        moved.append(url.lastPathComponent)
      }
      let removal = LinkedFolderRemoval(link: link, scan: try contents(link.record))
      let result = await panel.controller.removeLinkedFolderWallpapers(["a"], removal: removal) { ["a"] }
      XCTAssertEqual(moved, ["a"])
      XCTAssertEqual(result.retired, ["a"])
      XCTAssertTrue(files.fileExists(atPath: manifest.path))
    }
  }

  func testCleanupRetriesOnlyFailedStoresAndLeavesAReinstallationAlone() async throws {
    try await withApplyingPanel { panel, _, _ in
      let files = FileManager.default
      let removal = try linkedRemoval(in: panel, replacements: true)
      try rememberWallpapers(panel)
      let retained = panel.root.appendingPathComponent("UserAssets")
        .appendingPathComponent(WallpaperPresetStore.retainedDirectoryName)
      try files.createDirectory(at: retained, withIntermediateDirectories: true)
      let malformed = retained.appendingPathComponent(UUID().uuidString)
      try Data().write(to: malformed)
      var moves: [String] = []
      panel.controller.recycleWallpaperFolder = { url in
        try files.moveItem(at: url, to: panel.root.appendingPathComponent("removed-\(url.lastPathComponent)"))
        moves.append(url.lastPathComponent)
      }
      let result = await panel.controller.removeLinkedFolderWallpapers(["a", "b"], removal: removal) { ["a", "b"] }
      XCTAssertEqual(result.retired, ["a", "b"], "the renamed source isn't a returned departure")
      XCTAssertNotNil(result.failure, "preset cleanup failed after both moves")
      XCTAssertEqual(panel.controller.favoriteIDs, [])
      try files.removeItem(at: malformed)
      func orphan(_ id: String) throws -> URL {
        let folder = retained.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(id.utf8).write(to: folder.appendingPathComponent(".wallpaper-id"))
        return folder
      }
      let old = try orphan("a"), new = try orphan("b")
      try files.createDirectory(at: panel.library.appendingPathComponent("b"), withIntermediateDirectories: false)
      try PanelPreferences.saveFavorites(["a", "b"], in: panel.defaults)
      await panel.controller.retryLinkedFolderCleanup()
      XCTAssertFalse(files.fileExists(atPath: old.path), "failed presets cleanup was retried")
      XCTAssertTrue(files.fileExists(atPath: new.path), "the new install owns its presets")
      XCTAssertEqual(panel.controller.favoriteIDs, ["a", "b"], "successful stores were not retried")
      try files.removeItem(at: panel.library.appendingPathComponent("b"))
      await panel.controller.retryLinkedFolderCleanup()
      XCTAssertTrue(files.fileExists(atPath: new.path), "seeing the reinstall retired the old receipt")
      XCTAssertEqual(moves, ["a", "b"])
    }
  }

  func testSceneStorageRetriesOnlyTheIDThatFailed() async throws {
    try await withApplyingPanel { panel, _, _ in
      let files = FileManager.default
      let a = ClientPaths.sceneStorageURL.appendingPathComponent("a")
      let b = ClientPaths.sceneStorageURL.appendingPathComponent("b")
      for storage in [a, b] {
        try files.removeItem(at: panel.library.appendingPathComponent(storage.lastPathComponent))
        try files.createDirectory(at: storage, withIntermediateDirectories: true)
      }
      panel.defaults.set(["sceneStorage": ["a", "b"]], forKey: "WallpaperMachine.linkedFolderRemovalCleanup")

      await panel.controller.retryLinkedFolderCleanup(using: LinkedFolderRemovalPreflight { id in
        if id == "a" { throw CocoaError(.fileWriteNoPermission) }
        try WallpaperDeletionService.forgetSceneStorage(id: id)
      })
      XCTAssertTrue(files.fileExists(atPath: a.path))
      XCTAssertFalse(files.fileExists(atPath: b.path))
      try files.createDirectory(at: b, withIntermediateDirectories: false)
      await panel.controller.retryLinkedFolderCleanup()
      XCTAssertFalse(files.fileExists(atPath: a.path))
      XCTAssertTrue(files.fileExists(atPath: b.path), "successful scene cleanup was not replayed")
    }
  }

  func testReinstallDuringSceneStorageCleanupKeepsItsMetadataAndPresets() async throws {
    try await withApplyingPanel { panel, _, _ in
      let files = FileManager.default
      let installed = panel.library.appendingPathComponent("a")
      let storage = ClientPaths.sceneStorageURL.appendingPathComponent("a")
      let preset = panel.root.appendingPathComponent("UserAssets")
        .appendingPathComponent(WallpaperPresetStore.retainedDirectoryName).appendingPathComponent(UUID().uuidString)
      try files.removeItem(at: installed)
      try files.createDirectory(at: storage, withIntermediateDirectories: true)
      try rememberWallpapers(panel)
      panel.defaults.set(["sceneStorage": ["a"], "favorites": ["a"], "presets": ["a"]],
                         forKey: "WallpaperMachine.linkedFolderRemovalCleanup")

      await panel.controller.retryLinkedFolderCleanup(using: LinkedFolderRemovalPreflight { id in
        try WallpaperDeletionService.forgetSceneStorage(id: id)
        try files.createDirectory(at: installed, withIntermediateDirectories: false)
        try files.createDirectory(at: storage, withIntermediateDirectories: false)
        try files.createDirectory(at: preset, withIntermediateDirectories: true)
        try Data(id.utf8).write(to: preset.appendingPathComponent(".wallpaper-id"))
      })
      XCTAssertTrue(files.fileExists(atPath: installed.path))
      XCTAssertEqual(panel.controller.favoriteIDs, ["a", "b"])
      XCTAssertTrue(files.fileExists(atPath: preset.path))

      await panel.controller.retryLinkedFolderCleanup()
      try files.removeItem(at: installed)
      await panel.controller.retryLinkedFolderCleanup()
      XCTAssertEqual(panel.controller.favoriteIDs, ["a", "b"])
      XCTAssertTrue(files.fileExists(atPath: preset.path))
      XCTAssertTrue(files.fileExists(atPath: storage.path))
    }
  }

  func testTheQuestionIsAskedAtOnceWhileACommandRunsAndOnlyTheDeletionWaitsForTheQueue() async throws {
    try await withApplyingPanel { panel, bridge, _ in
      let controller = panel.controller
      controller.recycleWallpaperFolder = { _ in }
      panel.dialogs.confirmAnswer = true
      let gate = Gate()
      let running = Task { @MainActor in await panel.store.commands.run { await gate.wait() } }
      try await panel.waitUntil { panel.store.commands.isBusy }

      let task = controller.launch("delete:a") { try await controller.delete("a") }
      try await panel.waitUntil { panel.dialogs.confirmations.count == 1 }
      try await panel.waitUntil { panel.store.commands.waiting.count == 1 }
      XCTAssertTrue(bridge.ejections.isEmpty, "the deletion waits behind the running command")

      gate.open()
      _ = await running.value
      await task.value
      XCTAssertEqual(bridge.ejections.map { "\($0.0)/\($0.1)" }, ["primary/a"])
    }
  }

  func testAStaleWallpaperIsRefusedBeforeAnythingIsAsked() async throws {
    try await withApplyingPanel { panel, _, _ in
      let controller = panel.controller
      panel.dialogs.confirmAnswer = true
      await controller.launch { try await controller.delete("gone") }.value
      XCTAssertEqual(controller.errors.message, L("This wallpaper is no longer installed. Refresh your library."))
      await controller.launch { try await controller.deleteMany(["a", "gone"]) }.value
      XCTAssertEqual(
        controller.errors.message, L("Some selected wallpapers are no longer installed. Refresh your library."),
        "one stale id refuses the whole batch")
      XCTAssertTrue(panel.dialogs.confirmations.isEmpty)
      do {
        try await controller.deleteMany([])
        XCTFail("an empty selection is not a request")
      } catch {
        XCTAssertTrue(error is InvalidControlValue)
      }
    }
  }

  func testABatchIsOneQuestionOverDistinctWallpapersNamedByCountOrByTitle() async throws {
    try await withApplyingPanel { panel, bridge, _ in
      let controller = panel.controller
      var recycled: [String] = []
      controller.recycleWallpaperFolder = { recycled.append($0.lastPathComponent) }

      try await controller.deleteMany(["a", "c", "a"])
      XCTAssertEqual(
        panel.dialogs.confirmations.map(\.title), [L("Move \(2) wallpapers to Trash?")],
        "the repeat counts once")
      try await controller.deleteMany(["c"])
      XCTAssertEqual(panel.dialogs.confirmations.last?.title, L("Move \("c") to Trash?"))
      XCTAssertTrue(recycled.isEmpty)

      panel.dialogs.confirmAnswer = true
      try await controller.deleteMany(["a", "c"])
      XCTAssertEqual(recycled, ["a", "c"])
      XCTAssertEqual(bridge.ejections.map { "\($0.0)/\($0.1)" }, ["primary/a"])
    }
  }

  func testABatchThatPartlyFailsCleansUpWhatWasDeletedAndNamesWhatWasNot() async throws {
    try await withApplyingPanel { panel, _, _ in
      let controller = panel.controller
      panel.dialogs.confirmAnswer = true
      controller.recycleWallpaperFolder = { url in
        if url.lastPathComponent == "b" { throw Refused() }
      }
      try rememberWallpapers(panel)

      await controller.launch { try await controller.deleteMany(["a", "b"]) }.value
      XCTAssertEqual(
        controller.errors.message, L("Moved \(1) of \(2) wallpapers to Trash. Couldn’t move \("b: Refused")"))
      XCTAssertEqual(controller.favoriteIDs, ["b"], "what was deleted is forgotten even though a later one failed")
      XCTAssertEqual(panel.collections.collections.first?.wallpaperIDs, ["b"])
    }
  }

  func testASingleDeletionThatFailsReportsTheFailureAndForgetsNothing() async throws {
    try await withApplyingPanel { panel, _, _ in
      let controller = panel.controller
      panel.dialogs.confirmAnswer = true
      controller.recycleWallpaperFolder = { _ in throw Refused() }
      try rememberWallpapers(panel)
      await controller.launch { try await controller.delete("a") }.value
      XCTAssertEqual(controller.errors.message, "Refused")
      XCTAssertEqual(controller.favoriteIDs, ["a", "b"])
    }
  }
}
