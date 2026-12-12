import Foundation
import Observation
import XCTest

@testable import WallpaperMachine

/// The coordinator over fake folders, imports and removals: two looks before an import, removals
/// waiting for an open panel, a folder that cannot be read, and unlinking. Nothing here watches a
/// real folder or touches the library; the links are saved in a temporary file.
@MainActor
final class LinkedFolderCoordinatorTests: XCTestCase {
  private final class FakeScanner: LinkedFolderScanning, @unchecked Sendable {
    private let lock = NSLock()
    private var result: LinkedFolderScan = .unavailable
    private var hook: (@MainActor () -> Void)?
    var next: LinkedFolderScan {
      get { lock.withLock { result } }
      set { lock.withLock { result = newValue } }
    }
    /// Runs while the scan is under way, before it answers.
    var whileScanning: (@MainActor () -> Void)? {
      get { lock.withLock { hook } }
      set { lock.withLock { hook = newValue } }
    }
    func scan(_ folder: LinkedFolder) async -> LinkedFolderScan {
      if let whileScanning { await whileScanning() }
      return next
    }
  }

  private final class FakeWatcher: DirectoryWatching {
    let stopped: AsyncGate?
    init(stopped: AsyncGate? = nil) { self.stopped = stopped }
    func stop() { stopped?.open() }
  }

  private struct ListingScanner: LinkedFolderScanning {
    let listNames: @Sendable (String) throws -> [String]

    func scan(_ folder: LinkedFolder) async -> LinkedFolderScan {
      LinkedFolderScanner.scanNow(at: folder.url, expecting: folder.sourceRoot, listNames: listNames)
    }
  }

  private struct GatedStore: LinkedFolderStoring {
    let backing: LinkedFolderStore
    let gate: AsyncGate
    let block: @Sendable ([LinkedFolder]) -> Bool
    var file: URL { backing.file }
    func load() throws -> [LinkedFolder] { try backing.load() }
    func save(_ folders: [LinkedFolder]) async throws {
      if block(folders) { await gate.wait() }
      try backing.save(folders)
    }
  }

  /// A remover that removes whatever is still due when its turn comes, as the panel's does.
  private func remover(_ log: @escaping @MainActor ([String]) -> Void) -> LinkedFolderCoordinator.Remover {
    { [unowned self] ids, _, stillDue in
      let due = ids.filter(stillDue().contains)
      log(due)
      installed.subtract(due)
      return .init(retired: due)
    }
  }

  private var root: URL!
  private var scanner: FakeScanner!
  private var imported: [[String]] = []
  private var watched: [String] = []
  /// What each watched folder's watcher calls when the folder changes.
  private var changeHandlers: [String: @MainActor () -> Void] = [:]
  private var duringImport: (@MainActor () async throws -> Void)?
  private var installed: Set<String> = []
  private var coordinator: LinkedFolderCoordinator!
  private let watcherStopped = AsyncGate()

  override func setUp() async throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "linked-folder-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    scanner = FakeScanner()
    imported = []
    installed = []
    watched = []
    changeHandlers = [:]
    duringImport = nil
    configureCoordinator(store: LinkedFolderStore(file: root.appendingPathComponent("LinkedFolders.json")))
  }

  private func configureCoordinator(
    store: LinkedFolderStore, scanner: (any LinkedFolderScanning)? = nil,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(3600)) }
  ) {
    coordinator = LinkedFolderCoordinator(
      store: store,
      scanner: scanner ?? self.scanner, watch: { [unowned self] url, onChange in
        watched.append(url.lastPathComponent)
        changeHandlers[url.lastPathComponent] = onChange
        return FakeWatcher(stopped: watcherStopped)
      },
      sleep: sleep,
      notifications: NotificationCenter())
    coordinator.installedIDs = { [unowned self] in installed }
    coordinator.importer = { [unowned self] urls, _ in
      imported.append(urls.map(\.lastPathComponent))
      try await duringImport?()
      var report = WallpaperImportService.Report()
      for url in urls {
        let id = WallpaperImportService.libraryID(forSourceNamed: url.lastPathComponent, isDirectory: false)!
        report.importedIDs.append(id)
        report.linkedDestinations[id] = try XCTUnwrap(LinkedFolderDestinationIdentity.read(root))
        installed.insert(id)
      }
      return report
    }
  }

  override func tearDown() async throws {
    coordinator.stop()
    try? FileManager.default.removeItem(at: root)
  }

  private func contents(_ names: [String], size: Int64 = 10, fileIDs: [String: UInt64] = [:], alsoPresent: Set<String> = []) -> LinkedFolderScan {
    .contents(.init(folder: root.appendingPathComponent("Folder"), items: names.map {
      var stamp = LinkedFolderStamp(size: size, modified: 1)
      stamp.source = .init(volume: "test", linkID: fileIDs[$0] ?? UInt64(truncatingIfNeeded: $0.hashValue), birthSeconds: 1, birthNanoseconds: 0)
      return LinkedFolderScan.Item(
        path: $0, libraryID: WallpaperImportService.libraryID(forSourceNamed: $0, isDirectory: false)!,
        stamp: stamp)
    }, alsoPresent: alsoPresent))
  }

  private func link(mirror: Bool = false) async throws -> UUID {
    let folder = root.appendingPathComponent("Folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    coordinator.start()
    let id = try await coordinator.add(folder, library: root.appendingPathComponent("Library"),
                                       support: root.appendingPathComponent("Support")).id
    await coordinator.waitForIdle()
    if mirror { try await coordinator.setMirrorsDeletions(true, for: id) }
    await coordinator.waitForIdle()
    return id
  }

  private func look() async {
    coordinator.reconcileAll()
    await coordinator.waitForIdle()
  }

  private func importWithUnwritableRecord() async throws -> (UUID, LinkedFolderStore, () throws -> Void) {
    let directory = root.appendingPathComponent("Records")
    let aside = root.appendingPathComponent("SavedRecords")
    let store = LinkedFolderStore(file: directory.appendingPathComponent("LinkedFolders.json"))
    configureCoordinator(store: store)
    scanner.next = contents(["rain.mp4"])
    let id = try await link()
    let files = FileManager.default
    try files.moveItem(at: directory, to: aside)
    try Data().write(to: directory)
    await look()
    XCTAssertEqual(coordinator.folders.first?.record.entries.first?.owned, true)
    XCTAssertNotNil(coordinator.status(of: id).failure)
    return (id, store, {
      try files.removeItem(at: directory)
      try files.moveItem(at: aside, to: directory)
    })
  }

  func testUnchangedScanRetriesTheFailedRecordSaveWithoutReimporting() async throws {
    let (id, store, repair) = try await importWithUnwritableRecord()
    try repair()
    await look()
    XCTAssertEqual(try store.load().first?.record.entries.first?.owned, true)
    XCTAssertNil(coordinator.status(of: id).failure)
    XCTAssertEqual(imported, [["rain.mp4"]])
  }

  func testShutdownRetriesUnsavedRecordAndReportsPersistentFailure() async throws {
    let (id, store, repair) = try await importWithUnwritableRecord()
    do {
      try await coordinator.shutdown()
      XCTFail("shutdown reported success while the ownership record was still unwritable")
    } catch {
      XCTAssertNotNil(coordinator.status(of: id).failure)
    }
    try repair()
    try await coordinator.shutdown()
    XCTAssertEqual(try store.load().first?.record.entries.first?.owned, true)
    XCTAssertEqual(imported, [["rain.mp4"]])
  }

  func testUnlinkSurvivesAReconcileThatCommitsDuringTheSave() async throws {
    let gate = AsyncGate()
    let backing = LinkedFolderStore(file: root.appendingPathComponent("LinkedFolders.json"))
    coordinator = LinkedFolderCoordinator(
      store: GatedStore(backing: backing, gate: gate, block: { $0.isEmpty }),
      scanner: scanner, watch: { _, _ in FakeWatcher() },
      sleep: { _ in try await Task.sleep(for: .seconds(3600)) }, notifications: NotificationCenter())
    coordinator.installedIDs = { [] }
    scanner.next = contents([])
    let id = try await link()
    let unlink = Task { try await coordinator.unlink(id) }
    await gate.waitUntilWaiting()

    let recorded = expectation(description: "scan records the newly arrived file")
    withObservationTracking { _ = coordinator.folders } onChange: { recorded.fulfill() }
    scanner.next = contents(["rain.mp4"])
    coordinator.reconcileAll()
    await fulfillment(of: [recorded], timeout: 3)
    XCTAssertNotNil(coordinator.folders.first?.record.pending["rain.mp4"])
    gate.open()
    try await unlink.value
    await coordinator.waitForIdle()
    XCTAssertTrue(try backing.load().isEmpty)
  }

  func testConcurrentAddsLeaveOnlyOneLink() async throws {
    let gate = AsyncGate()
    let backing = LinkedFolderStore(file: root.appendingPathComponent("LinkedFolders.json"))
    let links = LinkedFolderCoordinator(
      store: GatedStore(backing: backing, gate: gate, block: { !$0.isEmpty }),
      scanner: scanner, watch: { _, _ in FakeWatcher() }, notifications: NotificationCenter())
    let source = root.appendingPathComponent("Folder")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let library = root.appendingPathComponent("Library")
    let support = root.appendingPathComponent("Support")
    let first = Task { try await links.add(source, library: library, support: support) }
    await gate.waitUntilWaiting()
    let second = Task { try await links.add(source, library: library, support: support) }
    gate.open()
    let link = try await first.value
    do {
      _ = try await second.value
      XCTFail("the same folder was linked twice")
    } catch is WallpaperActionError {}
    XCTAssertEqual(try backing.load().map(\.id), [link.id])
  }

  func testShutdownReturnsWithTheInFlightImportsOwnershipOnDisk() async throws {
    scanner.next = contents(["rain.mp4"])
    _ = try await link()
    let settling = AsyncGate()
    duringImport = { await settling.wait() }
    coordinator.reconcileAll()
    await settling.waitUntilWaiting()

    let store = LinkedFolderStore(file: root.appendingPathComponent("LinkedFolders.json"))
    let shutdown = Task {
      try await coordinator.shutdown()
      return try store.load().first?.record.entries.first
    }
    await watcherStopped.wait()
    settling.open()
    let entry = try await shutdown.value
    XCTAssertEqual(entry?.libraryID, "local-rain.mp4")
    XCTAssertEqual(entry?.owned, true)
  }

  func testFileIsImportedAtTheSecondLookAndRemembered() async throws {
    scanner.next = contents(["rain.mp4"])
    _ = try await link()
    XCTAssertEqual(imported, [], "the first look only notes the file's size")

    await look()
    XCTAssertEqual(imported, [["rain.mp4"]])
    await look()
    XCTAssertEqual(imported, [["rain.mp4"]])

    let reloaded = try LinkedFolderStore(file: root.appendingPathComponent("LinkedFolders.json")).load()
    XCTAssertEqual(reloaded.first?.record.entries.map(\.libraryID), ["local-rain.mp4"])
  }

  func testEditingSourceAfterLibraryCopyIsDeletedImportsItAgain() async throws {
    let name = "rain.html"
    let id = "local-" + name
    let library = root.appendingPathComponent("Library")
    let folder = root.appendingPathComponent("Folder")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let source = folder.appendingPathComponent(name)
    let destination = library.appendingPathComponent(id)
    try Data("first".utf8).write(to: source)
    let store = LibraryImportStore(library: library)
    coordinator.importer = { [unowned self] urls, linked in
      let report = try await store.importAndWait(urls, linked: linked)
      installed.formUnion(report.importedIDs)
      return report
    }
    scanner.next = LinkedFolderScanner.scanNow(at: folder)
    _ = try await link()
    await look()
    XCTAssertEqual(installed, [id])
    try FileManager.default.removeItem(at: destination)
    await look()
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path),
                   "Manual deletion alone must not recreate the wallpaper, even with a stale library scan")

    try Data("second".utf8).write(to: source)
    scanner.next = LinkedFolderScanner.scanNow(at: folder)
    await look()
    await look()
    XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(name)), Data("second".utf8))
    XCTAssertEqual(try XCTUnwrap(coordinator.folders.first?.destinations?[id]),
                   LinkedFolderDestinationIdentity.read(destination))
  }

  func testCaseOnlyRenamePublishesAndTracksTheSameExactLibraryDirectory() async throws {
    let library = root.appendingPathComponent("Library")
    let folder = root.appendingPathComponent("Folder")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let source = folder.appendingPathComponent("rain.html"), renamed = folder.appendingPathComponent("Rain.html")
    let id = "local-rain.html"
    try Data("first".utf8).write(to: source)
    let store = LibraryImportStore(library: library)
    var published: [String] = []
    coordinator.importer = { [unowned self] urls, linked in
      let report = try await store.importAndWait(urls, linked: linked)
      published += report.importedIDs
      installed = Set(try FileManager.default.contentsOfDirectory(atPath: library.path))
      return report
    }
    scanner.next = LinkedFolderScanner.scanNow(at: folder)
    _ = try await link(mirror: true)
    await look()
    let intermediate = folder.appendingPathComponent("renaming")
    try FileManager.default.moveItem(at: source, to: intermediate)
    try FileManager.default.moveItem(at: intermediate, to: renamed)
    for text in ["renamed and changed", "edited again"] {
      try Data(text.utf8).write(to: renamed)
      scanner.next = LinkedFolderScanner.scanNow(at: folder)
      await look()
      await look()
      XCTAssertEqual(published.last, id)
      XCTAssertEqual(installed, [id])
      XCTAssertEqual(coordinator.folders.first?.record.entries.map(\.libraryID), [id])
      XCTAssertEqual(coordinator.folders.first?.record.pendingRemovals, [])
      XCTAssertEqual(try XCTUnwrap(coordinator.folders.first?.destinations?[id]),
                     LinkedFolderDestinationIdentity.read(library.appendingPathComponent(id)))
      XCTAssertEqual(try Data(contentsOf: library.appendingPathComponent(id).appendingPathComponent("Rain.html")), Data(text.utf8))
    }
    XCTAssertEqual(published, [id, id, id])
  }

  func testImportSetupFailureIsReportedInsteadOfTreatedAsBusy() async throws {
    scanner.next = contents(["rain.mp4"])
    let id = try await link()
    duringImport = { throw CocoaError(.fileWriteNoPermission) }
    await look()
    XCTAssertNotNil(coordinator.status(of: id).failure)
    XCTAssertTrue(installed.isEmpty)
    duringImport = nil
    await look()
    XCTAssertEqual(imported, [["rain.mp4"]], "An ordinary scan must not retry a batch setup error")
    coordinator.reconcileAll(retryingFailedImports: true)
    await coordinator.waitForIdle()
    XCTAssertTrue(installed.contains("local-rain.mp4"))
    XCTAssertNil(coordinator.status(of: id).failure)
  }

  func testUnchangedFailedFileRetriesOncePerLibraryRecoveryOrRelaunch() async throws {
    scanner.next = contents(["rain.mp4"])
    _ = try await link()
    var attempts = 0
    coordinator.importer = { urls, _ in
      attempts += 1
      var report = WallpaperImportService.Report()
      for url in urls { report.recordFailure(CocoaError(.fileReadCorruptFile), source: url.lastPathComponent) }
      return report
    }
    await look()
    await look()
    XCTAssertEqual(attempts, 1)
    coordinator.reconcileAll(retryingFailedImports: true)
    await coordinator.waitForIdle()
    await look()
    XCTAssertEqual(attempts, 2)

    try await coordinator.shutdown()
    configureCoordinator(store: LinkedFolderStore(file: root.appendingPathComponent("LinkedFolders.json")))
    coordinator.start()
    await coordinator.waitForIdle()
    await look()
    XCTAssertEqual(imported, [["rain.mp4"]])
  }

  func testRemovalWaitsForThePanelThenRuns() async throws {
    scanner.next = contents(["a.mp4", "b.mp4", "c.mp4", "d.mp4", "e.mp4"])
    let id = try await link(mirror: true)
    await look()
    XCTAssertEqual(installed.count, 5)

    scanner.next = contents(["b.mp4", "c.mp4", "d.mp4", "e.mp4"])
    await look()
    XCTAssertEqual(coordinator.folders.first?.record.entries.first { $0.path == "a.mp4" }?.state, .leaving)

    var removed: [[String]] = []
    coordinator.remover = remover { removed.append($0) }
    await coordinator.waitForIdle()
    XCTAssertEqual(removed, [["local-a.mp4"]])
    XCTAssertFalse(coordinator.folders.first { $0.id == id }?.record.entries.contains { $0.path == "a.mp4" } ?? true)
  }

  func testUnreadableFolderRemovesNothing() async throws {
    scanner.next = contents(["a.mp4", "b.mp4"])
    let id = try await link(mirror: true)
    await look()
    var removed: [String] = []
    coordinator.remover = remover { removed += $0 }

    scanner.next = .unavailable
    await look()
    XCTAssertTrue(coordinator.status(of: id).isUnavailable)
    XCTAssertEqual(removed, [])
    XCTAssertEqual(coordinator.folders.first?.record.entries.count, 2)
  }

  func testUnlinkingKeepsTheWallpapers() async throws {
    scanner.next = contents(["a.mp4"])
    let id = try await link(mirror: true)
    await look()
    var removed: [String] = []
    coordinator.remover = remover { removed += $0 }

    try await coordinator.unlink(id)
    scanner.next = contents([])
    await look()
    XCTAssertEqual(coordinator.folders, [])
    XCTAssertEqual(removed, [])
    XCTAssertEqual(installed, ["local-a.mp4"])
  }

  // Review of #276.

  func testUnlinkingDuringAnImportCallsOffItsRemovals() async throws {
    scanner.next = contents(["a.mp4", "b.mp4", "c.mp4", "d.mp4", "e.mp4"])
    let id = try await link(mirror: true)
    var removed: [String] = []
    coordinator.remover = remover { removed += $0 }

    scanner.next = contents(["a.mp4", "b.mp4", "c.mp4", "d.mp4", "e.mp4", "new.mp4"])
    await look()
    // a.mp4 leaves in the look that imports new.mp4; the user unlinks while it imports.
    scanner.next = contents(["b.mp4", "c.mp4", "d.mp4", "e.mp4", "new.mp4"])
    duringImport = { [unowned self] in try await coordinator.unlink(id) }
    await look()
    XCTAssertEqual(imported.last, ["new.mp4"])
    XCTAssertEqual(removed, [])
    XCTAssertTrue(installed.contains("local-a.mp4"))
  }

  func testMirrorDeletionsTurnedOffDuringAnImportCallsOffItsRemovals() async throws {
    scanner.next = contents(["a.mp4", "b.mp4", "c.mp4", "d.mp4", "e.mp4"])
    let id = try await link(mirror: true)
    var removed: [String] = []
    coordinator.remover = remover { removed += $0 }

    scanner.next = contents(["a.mp4", "b.mp4", "c.mp4", "d.mp4", "e.mp4", "new.mp4"])
    await look()
    scanner.next = contents(["b.mp4", "c.mp4", "d.mp4", "e.mp4", "new.mp4"])
    duringImport = { [unowned self] in try await coordinator.setMirrorsDeletions(false, for: id) }
    await look()
    XCTAssertEqual(imported.last, ["new.mp4"])
    XCTAssertEqual(removed, [])
    XCTAssertEqual(coordinator.folders.first?.record.entries.first { $0.path == "a.mp4" }?.state, .missing)
  }

  func testRenamedAndChangedFileReplacesItsOldWallpaperInOneLook() async throws {
    scanner.next = contents(["rain.mp4"], fileIDs: ["rain.mp4": 7])
    _ = try await link(mirror: true)
    var removed: [String] = []
    coordinator.remover = remover { removed += $0 }

    scanner.next = contents(["storm.mp4"], size: 99, fileIDs: ["storm.mp4": 7])
    await look()  // notes the new size
    await look()  // imports storm.mp4, then removes the item rain.mp4 became
    XCTAssertEqual(imported.last, ["storm.mp4"])
    XCTAssertEqual(removed, ["local-rain.mp4"])
  }

  func testPostImportConfirmationExcludesReplacementsBlockedByTheirOriginalNames() async throws {
    scanner.next = contents(["a.mp4", "b.mp4", "c.mp4"], fileIDs: ["a.mp4": 1, "b.mp4": 2, "c.mp4": 3])
    let id = try await link(mirror: true)
    var removed: [String] = []
    coordinator.remover = remover { removed += $0 }
    let renamed = ["x.mp4", "y.mp4", "z.mp4"]
    let fileIDs: [String: UInt64] = ["x.mp4": 1, "y.mp4": 2, "z.mp4": 3]

    scanner.next = contents(renamed, size: 99, fileIDs: fileIDs, alsoPresent: ["a.mp4", "b.mp4"])
    await look()
    await look()
    XCTAssertEqual(removed, ["local-c.mp4"])
    XCTAssertEqual(coordinator.status(of: id).held, [])
    XCTAssertEqual(Set(try XCTUnwrap(coordinator.folders.first).record.pendingRemovals), ["local-a.mp4", "local-b.mp4"])

    scanner.next = contents(renamed, size: 99, fileIDs: fileIDs)
    await look()
    let shown = coordinator.status(of: id).held
    XCTAssertEqual(Set(shown), ["local-a.mp4", "local-b.mp4"])
    XCTAssertEqual(removed, ["local-c.mp4"])

    scanner.next = contents(renamed, size: 99, fileIDs: fileIDs, alsoPresent: ["a.mp4"])
    await look()
    XCTAssertEqual(coordinator.status(of: id).held, ["local-b.mp4"])
    try await coordinator.removeHeld(shown, for: id)
    await coordinator.waitForIdle()
    XCTAssertEqual(removed, ["local-c.mp4", "local-b.mp4"])

    scanner.next = contents(renamed, size: 99, fileIDs: fileIDs)
    await look()
    XCTAssertEqual(coordinator.status(of: id).held, ["local-a.mp4"])
    XCTAssertTrue(installed.contains("local-a.mp4"))
  }

  func testConfirmationRemovesOnlyWhatItCounted() async throws {
    let names = ["a.mp4", "b.mp4", "c.mp4", "d.mp4", "e.mp4", "f.mp4"]
    scanner.next = contents(names)
    let id = try await link(mirror: true)
    var removed: [String] = []
    coordinator.remover = remover { removed += $0 }

    scanner.next = contents(Array(names.dropFirst(2)))
    await look()
    let shown = coordinator.status(of: id).held
    XCTAssertEqual(Set(shown), ["local-a.mp4", "local-b.mp4"])

    // Two more leave while the sheet is open.
    scanner.next = contents(Array(names.dropFirst(4)))
    await look()
    XCTAssertEqual(coordinator.status(of: id).held.count, 4)

    try await coordinator.removeHeld(shown, for: id)
    await coordinator.waitForIdle()
    XCTAssertEqual(Set(removed), ["local-a.mp4", "local-b.mp4"])
    XCTAssertTrue(installed.isSuperset(of: ["local-c.mp4", "local-d.mp4"]))
  }

  /// A file that comes back while its removal waits for the panel's turn keeps its wallpaper:
  /// the folder changed, so nothing goes and the look that change scheduled decides again.
  func testFolderChangeWhileARemovalWaitsCallsItOff() async throws {
    scanner.next = contents(["a.mp4", "b.mp4", "c.mp4", "d.mp4", "e.mp4"])
    let id = try await link(mirror: true)
    await look()
    scanner.next = contents(["b.mp4", "c.mp4", "d.mp4", "e.mp4"])
    await look()

    var removed: [[String]] = []
    coordinator.remover = { [unowned self] ids, _, stillDue in
      scanner.next = contents(["a.mp4", "b.mp4", "c.mp4", "d.mp4", "e.mp4"])
      changeHandlers["Folder"]?()
      let due = ids.filter(stillDue().contains)
      removed.append(due)
      installed.subtract(due)
      return .init(retired: due)
    }
    await coordinator.waitForIdle()
    XCTAssertEqual(removed, [[]])
    XCTAssertTrue(installed.contains("local-a.mp4"))
    XCTAssertEqual(coordinator.folders.first { $0.id == id }?.record.entries.first { $0.path == "a.mp4" }?.state, .present)
  }

  /// The folder is watched before its first scan, so a file that arrives while the scan runs is
  /// still reported.
  func testFolderIsWatchedBeforeItsFirstScan() async throws {
    var watchedDuringScan: [String] = []
    scanner.whileScanning = { [unowned self] in watchedDuringScan = watched }
    scanner.next = contents([])
    _ = try await link()
    XCTAssertEqual(watchedDuringScan, ["Folder"])
  }

  func testFileAddedDuringScanIsImportedWithoutAnotherEvent() async throws {
    let scanner = ListingScanner { path in
      let names = try FileManager.default.contentsOfDirectory(atPath: path)
      if !names.contains("rain.mp4") {
        try Data([1]).write(to: URL(fileURLWithPath: path).appendingPathComponent("rain.mp4"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: path)
      }
      return names
    }
    configureCoordinator(store: LinkedFolderStore(file: root.appendingPathComponent("LinkedFolders.json")),
                         scanner: scanner, sleep: { _ in })
    let recovered = expectation(description: "the file added after enumeration was imported")
    duringImport = { recovered.fulfill() }
    _ = try await link()
    await fulfillment(of: [recovered], timeout: 3)
    await coordinator.waitForIdle()
    XCTAssertEqual(imported, [["rain.mp4"]])
  }

  /// While the library is away nothing is looked at again on a timer: its drive's return looks
  /// at every folder anyway.
  func testNothingIsRecheckedWhileTheLibraryIsAway() async throws {
    final class Count: @unchecked Sendable {
      private let lock = NSLock()
      private var count = 0
      func add() { lock.withLock { count += 1 } }
      var value: Int { lock.withLock { count } }
    }
    let sleeps = Count()
    coordinator.stop()
    coordinator = LinkedFolderCoordinator(
      store: LinkedFolderStore(file: root.appendingPathComponent("Away.json")),
      scanner: scanner, watch: { _, _ in FakeWatcher() },
      sleep: { _ in
        sleeps.add()
        try await Task.sleep(for: .seconds(3600))
      },
      notifications: NotificationCenter())
    coordinator.installedIDs = { nil }
    scanner.next = contents(["a.mp4"])
    _ = try await link()
    await look()
    for _ in 0..<20 { await Task.yield() }
    XCTAssertEqual(sleeps.value, 0)
  }

  func testMissingFolderIsWatchedThroughItsParentUntilItIsBack() async throws {
    scanner.next = .unavailable
    _ = try await link()
    XCTAssertEqual(watched.last, root.lastPathComponent, "the folder's parent is watched while it is missing")

    scanner.next = contents([])
    await look()
    XCTAssertEqual(watched.last, "Folder")
  }

  func testRootLostDuringScanWaitsForAnEventInsteadOfPolling() async throws {
    let parked = root.appendingPathComponent("Offline")
    let scanner = ListingScanner { path in
      let names = try FileManager.default.contentsOfDirectory(atPath: path)
      if names.isEmpty { try FileManager.default.moveItem(atPath: path, toPath: parked.path) }
      return names
    }
    configureCoordinator(store: LinkedFolderStore(file: root.appendingPathComponent("LinkedFolders.json")),
                         scanner: scanner) { _ in
      XCTFail("An unavailable source should wait for an event instead of polling")
      try await Task.sleep(for: .seconds(3600))
    }
    let id = try await link()
    XCTAssertTrue(coordinator.status(of: id).isUnavailable)
    XCTAssertEqual(watched.last, root.lastPathComponent, "the folder's parent is watched while it is missing")

    try Data().write(to: parked.appendingPathComponent("returned.txt"))
    try FileManager.default.moveItem(at: parked, to: root.appendingPathComponent("Folder"))
    changeHandlers[root.lastPathComponent]?()
    await coordinator.waitForIdle()
    XCTAssertFalse(coordinator.status(of: id).isUnavailable)
    XCTAssertEqual(watched.last, "Folder")
  }

  func testRefusesTheLibraryAndAFolderLinkedTwice() async throws {
    let library = root.appendingPathComponent("Library", isDirectory: true)
    try FileManager.default.createDirectory(at: library.appendingPathComponent("Inside"), withIntermediateDirectories: true)
    do {
      _ = try await coordinator.add(library.appendingPathComponent("Inside"), library: library, support: root.appendingPathComponent("Support"))
      XCTFail("a folder inside the library was linked")
    } catch {}

    _ = try await link()
    do {
      _ = try await coordinator.add(root.appendingPathComponent("Folder"), library: library, support: root.appendingPathComponent("Support"))
      XCTFail("a folder was linked twice")
    } catch {}
    XCTAssertEqual(coordinator.folders.count, 1)
  }

  func testFileAnotherImportAddsDuringTheScanIsNotClaimed() async throws {
    scanner.next = contents(["rain.mp4"])
    _ = try await link()  // the first look only notes rain.mp4
    XCTAssertEqual(imported, [])
    scanner.whileScanning = { [unowned self] in installed.insert("local-rain.mp4") }  // a drop on the Dock icon
    await look()
    scanner.whileScanning = nil
    XCTAssertEqual(imported, [])
    XCTAssertEqual(coordinator.folders.first?.record.entries.map(\.owned), [false])
  }

  func testLinkThatCouldNotBeSavedIsNotKept() async throws {
    let blocker = root.appendingPathComponent("blocker")
    try Data().write(to: blocker)
    let unsaveable = LinkedFolderCoordinator(
      store: LinkedFolderStore(file: blocker.appendingPathComponent("LinkedFolders.json")), scanner: scanner,
      watch: { _, _ in FakeWatcher() }, notifications: NotificationCenter())
    let folder = root.appendingPathComponent("Folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    do {
      _ = try await unsaveable.add(folder, library: root.appendingPathComponent("Library"), support: root.appendingPathComponent("Support"))
      XCTFail("a link that could not be saved was added")
    } catch {}
    XCTAssertEqual(unsaveable.folders, [])
  }

  func testUnreadableLinksAreNotSavedOver() async throws {
    let file = root.appendingPathComponent("Unreadable.json", isDirectory: true)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)  // a folder: no read
    let blocked = LinkedFolderCoordinator(
      store: LinkedFolderStore(file: file), scanner: scanner, watch: { _, _ in FakeWatcher() },
      notifications: NotificationCenter())
    let folder = root.appendingPathComponent("Folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    do {
      _ = try await blocked.add(folder, library: root.appendingPathComponent("Library"), support: root.appendingPathComponent("Support"))
      XCTFail("links were saved over a record that could not be read")
    } catch {}
    var isDirectory: ObjCBool = false
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory) && isDirectory.boolValue)

    // Once the record can be read again, the next edit reads it and goes through.
    try FileManager.default.removeItem(at: file)
    _ = try await blocked.add(folder, library: root.appendingPathComponent("Library"), support: root.appendingPathComponent("Support"))
    XCTAssertEqual(try LinkedFolderStore(file: file).load().count, 1)
    blocked.stop()
  }
}
