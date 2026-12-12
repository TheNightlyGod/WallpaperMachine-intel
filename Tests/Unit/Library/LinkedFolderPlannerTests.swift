import Foundation
import XCTest

@testable import WallpaperMachine

/// The rules a linked folder follows (docs/features/linked-folders.md), on records and folder
/// contents built in memory: no disk, no library, no clock.
final class LinkedFolderPlannerTests: XCTestCase {
  private let folderURL = URL(fileURLWithPath: "/Linked", isDirectory: true)

  private func item(_ name: String, size: Int64 = 100, modified: Int64 = 1, fileID: UInt64? = nil)
    -> LinkedFolderScan.Item
  {
    var stamp = LinkedFolderStamp(size: size, modified: modified)
    stamp.source = .init(volume: "test", linkID: fileID ?? UInt64(truncatingIfNeeded: name.hashValue), birthSeconds: 1, birthNanoseconds: 0)
    return LinkedFolderScan.Item(
      path: name, libraryID: WallpaperImportService.libraryID(forSourceNamed: name, isDirectory: false)!,
      stamp: stamp)
  }

  private func entry(_ item: LinkedFolderScan.Item, owned: Bool = true) -> LinkedFolderRecord.Entry {
    LinkedFolderRecord.Entry(
      path: item.path, libraryID: item.libraryID, stamp: item.stamp, owned: owned)
  }

  private func scan(_ items: [LinkedFolderScan.Item], alsoPresent: Set<String> = []) -> LinkedFolderScan {
    .contents(.init(folder: folderURL, items: items, alsoPresent: alsoPresent))
  }

  private func plan(
    _ record: LinkedFolderRecord, _ scan: LinkedFolderScan, mirror: Bool = false, installed: Set<String> = []
  ) -> LinkedFolderPlanner.Plan {
    LinkedFolderPlanner.plan(record: record, scan: scan, mirrorsDeletions: mirror, installed: installed)
  }

  func testLibraryIDsFollowTheImport() {
    XCTAssertEqual(WallpaperImportService.libraryID(forSourceNamed: "Rain.MP4", isDirectory: false), "local-Rain.MP4")
    XCTAssertEqual(WallpaperImportService.libraryID(forSourceNamed: "a.png", isDirectory: false), "image-a.png")
    XCTAssertEqual(WallpaperImportService.libraryID(forSourceNamed: "page.html", isDirectory: false), "local-page.html")
    XCTAssertEqual(WallpaperImportService.libraryID(forSourceNamed: "Project", isDirectory: true), "Project")
    XCTAssertNil(WallpaperImportService.libraryID(forSourceNamed: "notes.txt", isDirectory: false))
  }

  func testNewFileIsImportedOnlyOnceItsSizeHoldsStill() {
    let copying = item("rain.mp4", size: 10)
    let first = plan(LinkedFolderRecord(), scan([copying]))
    XCTAssertEqual(first.imports, [])
    XCTAssertTrue(first.needsRecheck)

    let grown = item("rain.mp4", size: 20)
    let second = plan(first.record, scan([grown]))
    XCTAssertEqual(second.imports, [], "a file whose size changed between two looks is still being copied")
    XCTAssertTrue(second.needsRecheck)

    let third = plan(second.record, scan([grown]))
    XCTAssertEqual(third.imports, [grown])
    XCTAssertFalse(third.needsRecheck)
  }

  func testImportedFileIsRecordedAndNotImportedAgain() {
    let rain = item("rain.mp4")
    var record = LinkedFolderRecord()
    LinkedFolderPlanner.recordImport(rain, importedID: rain.libraryID, owned: true, mirrorsDeletions: false, in: &record)
    XCTAssertEqual(record.entries, [entry(rain)])
    XCTAssertEqual(record.pending, [:])

    let again = plan(record, scan([rain]), installed: [rain.libraryID])
    XCTAssertEqual(again.imports, [])
    XCTAssertEqual(again.removals, [])
    XCTAssertFalse(again.needsRecheck)
  }

  func testChangedFileIsImportedAgainOnceSettled() {
    let old = item("rain.mp4", size: 100)
    let record = LinkedFolderRecord(entries: [entry(old)])
    let changed = item("rain.mp4", size: 200, modified: 2)

    let first = plan(record, scan([changed]), installed: [old.libraryID])
    XCTAssertEqual(first.imports, [])
    XCTAssertTrue(first.needsRecheck)
    let second = plan(first.record, scan([changed]), installed: [old.libraryID])
    XCTAssertEqual(second.imports, [changed])
  }

  func testRenamedFileKeepsItsWallpaper() {
    let before = item("rain.mp4", fileID: 42)
    let record = LinkedFolderRecord(entries: [entry(before)])
    let after = item("Rain at night.mp4", fileID: 42)

    let result = plan(record, scan([after]), mirror: true, installed: [before.libraryID])
    XCTAssertEqual(result.imports, [])
    XCTAssertEqual(result.removals, [])
    XCTAssertEqual(result.record.entries.map(\.path), ["Rain at night.mp4"])
    XCTAssertEqual(result.record.entries.map(\.libraryID), [before.libraryID])
  }

  func testChangedBirthTimeUnderANewNameDoesNotProveTheOriginalWasDeleted() {
    let original = item("before.mp4", fileID: 42)
    var other = item("after.mp4", fileID: 42)
    other.stamp.source = .init(volume: "test", linkID: 42, birthSeconds: 2, birthNanoseconds: 0)
    var record = LinkedFolderRecord(entries: [entry(original)])
    for _ in 0..<2 {
      let result = plan(record, scan([other]), mirror: true, installed: [original.libraryID])
      XCTAssertEqual(result.removals, [])
      XCTAssertEqual(result.record.entries.first { $0.libraryID == original.libraryID }?.state, .missing)
      record = result.record
    }
  }

  func testRenamedAndChangedFileRetiresTheOldItemWhenMirroring() {
    let before = item("rain.mp4", fileID: 42)
    var record = LinkedFolderRecord(entries: [entry(before)])
    let after = item("storm.mp4", size: 300, modified: 5, fileID: 42)
    record = plan(record, scan([after]), mirror: true, installed: [before.libraryID]).record
    let settled = plan(record, scan([after]), mirror: true, installed: [before.libraryID])
    XCTAssertEqual(settled.imports, [after])

    var imported = settled.record
    LinkedFolderPlanner.recordImport(
      after, importedID: after.libraryID, owned: true, mirrorsDeletions: true, in: &imported)
    XCTAssertEqual(imported.entries.map(\.libraryID), [after.libraryID])
    XCTAssertEqual(imported.pendingRemovals, [before.libraryID])
    XCTAssertEqual(LinkedFolderPlanner.dueRemovals(imported, installed: [before.libraryID, after.libraryID]), [before.libraryID])
  }

  /// Old items that renamed and changed files replaced count toward the mass-removal guard like
  /// departed files' wallpapers: two of a link's three at once wait for the user's go-ahead.
  func testManyReplacedItemsAreHeldForConfirmation() {
    let names = ["a.mp4", "b.mp4", "c.mp4"]
    let items = names.map { item($0) }
    let contents = LinkedFolderScan.Contents(folder: folderURL, items: items)
    var record = LinkedFolderRecord(entries: items.map { entry($0) })
    record.pendingRemovals = ["local-old-a.mp4", "local-old-b.mp4"]
    XCTAssertEqual(LinkedFolderPlanner.holdMassRemovals(in: &record, scan: contents), ["local-old-a.mp4", "local-old-b.mp4"])
    XCTAssertEqual(record.pendingRemovals, [])
    XCTAssertEqual(record.heldRemovals, ["local-old-a.mp4", "local-old-b.mp4"])
    let installed: Set<String> = Set(names.map { "local-" + $0 } + ["local-old-a.mp4", "local-old-b.mp4"])
    XCTAssertEqual(LinkedFolderPlanner.dueRemovals(record, installed: installed), [])
    XCTAssertEqual(plan(record, .contents(contents), mirror: true, installed: installed).held,
                   ["local-old-a.mp4", "local-old-b.mp4"])

    LinkedFolderPlanner.confirmHeld(["local-old-a.mp4"], in: &record)
    XCTAssertEqual(LinkedFolderPlanner.dueRemovals(record, installed: installed), ["local-old-a.mp4"])
    LinkedFolderPlanner.keepHeld(["local-old-b.mp4"], in: &record)
    XCTAssertEqual(record.heldRemovals, [])

    let staying = LinkedFolderScan.Contents(folder: folderURL, items: [items[2]])
    let scanBeforeImport = plan(LinkedFolderRecord(entries: items.map { entry($0) }), .contents(staying),
                                mirror: true, installed: installed)
    var waiting = scanBeforeImport.record
    waiting.pendingRemovals = ["local-old-a.mp4"]
    XCTAssertEqual(Set(LinkedFolderPlanner.holdMassRemovals(in: &waiting, scan: staying)),
                   Set(scanBeforeImport.held + ["local-old-a.mp4"]))
    XCTAssertEqual(waiting.heldRemovals, ["local-old-a.mp4"], "while departures wait to be asked about, it waits too")

    var single = LinkedFolderRecord(entries: items.map { entry($0) })
    single.pendingRemovals = ["local-old-a.mp4"]
    XCTAssertEqual(LinkedFolderPlanner.holdMassRemovals(in: &single, scan: contents), [])
    XCTAssertEqual(single.pendingRemovals, ["local-old-a.mp4"], "a single replacement never waits")
  }

  /// Two new files of the same id in one look (names differing only in case, or two copies of
  /// one Workshop project) import only the first; the second is not imported over it.
  func testSecondNewFileOfTheSameIDIsNotImportedOverTheFirst() {
    let upper = item("Rain.mp4"), lower = item("rain.mp4")
    var record = LinkedFolderRecord()
    record = plan(record, scan([upper, lower]), mirror: false, installed: []).record
    let settled = plan(record, scan([upper, lower]), mirror: false, installed: [])
    XCTAssertEqual(settled.imports, [upper])
    XCTAssertTrue(settled.needsRecheck)
    XCTAssertFalse(settled.record.entries.contains { $0.path == "rain.mp4" }, "not given up on yet")

    // The first fails: the second is still imported.
    var failed = settled.record
    LinkedFolderPlanner.recordImport(upper, importedID: nil, owned: false, mirrorsDeletions: false, in: &failed)
    var next = plan(failed, scan([upper, lower]), mirror: false, installed: [])
    if next.imports.isEmpty { next = plan(next.record, scan([upper, lower]), mirror: false, installed: []) }
    XCTAssertEqual(next.imports, [lower])
  }

  func testNewCandidateGetsARetryWhenAChangedFileReservedItsTargetAndFailed() {
    let old = item("old.mp4", fileID: 7)
    let changed = item("Rain.mp4", size: 200, fileID: 7), new = item("rain.mp4", fileID: 8)
    let contents = scan([changed, new])
    let installed: Set<String> = [old.libraryID]
    let first = plan(LinkedFolderRecord(entries: [entry(old)]), contents, installed: installed)
    let settled = plan(first.record, contents, installed: installed)
    XCTAssertEqual(settled.imports, [changed])
    XCTAssertTrue(settled.needsRecheck)
    var failed = settled.record
    LinkedFolderPlanner.recordImport(changed, importedID: nil, owned: false, mirrorsDeletions: false,
                                     in: &failed)
    XCTAssertEqual(plan(failed, contents, installed: installed).imports, [new])

    var succeeded = settled.record
    LinkedFolderPlanner.recordImport(changed, importedID: changed.libraryID, owned: true, mirrorsDeletions: false,
                                     in: &succeeded)
    let after = plan(succeeded, contents, installed: installed.union([changed.libraryID]))
    XCTAssertEqual(after.imports, [])
    XCTAssertFalse(after.needsRecheck)
    XCTAssertEqual(after.record.entries.first { $0.path == new.path }?.owned, false)
  }

  func testTwoChangedFilesReserveTheirSharedTargetOneAtATime() {
    let a = item("a.mp4", fileID: 7), b = item("b.mp4", fileID: 8)
    let first = item("Rain.mp4", size: 200, fileID: 7), second = item("rain.mp4", size: 200, fileID: 8)
    let contents = scan([first, second])
    let installed: Set<String> = [a.libraryID, b.libraryID]
    let changing = plan(LinkedFolderRecord(entries: [entry(a), entry(b)]), contents, installed: installed)
    let settled = plan(changing.record, contents, installed: installed)
    XCTAssertEqual(settled.imports, [first])
    XCTAssertTrue(settled.needsRecheck)
    var failed = settled.record
    LinkedFolderPlanner.recordImport(first, importedID: nil, owned: false, mirrorsDeletions: false,
                                     in: &failed)
    XCTAssertEqual(plan(failed, contents, installed: installed).imports, [second])

    var succeeded = settled.record
    LinkedFolderPlanner.recordImport(first, importedID: first.libraryID, owned: true, mirrorsDeletions: false,
                                     in: &succeeded)
    let after = plan(succeeded, contents, installed: installed.union([first.libraryID]))
    XCTAssertEqual(after.imports, [])
    XCTAssertFalse(after.needsRecheck)
    XCTAssertEqual(after.record.entries.first { $0.path == second.path }?.libraryID, b.libraryID)
  }

  func testRenamesWithSharedFileIDsPreservePresentPathsAndMatchEachNewNameOnce() {
    let originals = ["a", "b", "c"].map { item($0 + ".mp4", fileID: 7) }
    let renamed = ["x", "y"].map { item($0 + ".mp4", fileID: 7) }
    let result = plan(LinkedFolderRecord(entries: originals.map { entry($0) }), scan([originals[1]] + renamed),
                      mirror: true, installed: Set(originals.map(\.libraryID)))
    XCTAssertEqual(result.imports, [])
    XCTAssertEqual(result.removals, [])
    XCTAssertEqual(result.record.entries.map(\.path), ["b.mp4", "x.mp4", "y.mp4"])
    XCTAssertEqual(result.record.entries.map(\.libraryID), [originals[1].libraryID, originals[0].libraryID, originals[2].libraryID])
  }

  /// Two files that swap names keep their own wallpapers: each is matched by its file id, not by
  /// the path, so neither is imported over the other's wallpaper.
  func testFilesThatSwappedNamesKeepTheirWallpapers() {
    let a = item("a.mp4", size: 100, fileID: 1), b = item("b.mp4", size: 200, fileID: 2)
    let record = LinkedFolderRecord(entries: [entry(a), entry(b)])
    let nowA = item("a.mp4", size: 200, fileID: 2), nowB = item("b.mp4", size: 100, fileID: 1)
    let result = plan(record, scan([nowA, nowB]), mirror: true, installed: [a.libraryID, b.libraryID])
    XCTAssertEqual(result.imports, [])
    XCTAssertEqual(result.removals, [])
    XCTAssertEqual(result.record.entries.first { $0.path == "a.mp4" }?.libraryID, b.libraryID)
    XCTAssertEqual(result.record.entries.first { $0.path == "b.mp4" }?.libraryID, a.libraryID)
  }

  /// A file back under the name its replaced wallpaper had keeps that wallpaper, and once settled
  /// is imported over it: its contents may not be what the library holds.
  func testFileBackChangedWhileItsReplacementRemovalWaitsIsImported() {
    let storm = item("storm.mp4")
    var record = LinkedFolderRecord(entries: [entry(storm)])
    record.pendingRemovals = ["local-rain.mp4"]
    let rain = item("rain.mp4", size: 999, modified: 9)
    let installed: Set<String> = [storm.libraryID, "local-rain.mp4"]
    let first = plan(record, scan([storm, rain]), mirror: true, installed: installed)
    XCTAssertEqual(first.removals, [])
    XCTAssertTrue(first.needsRecheck, "looked at again on its own, not only at the next folder event")
    XCTAssertEqual(first.record.pendingRemovals, [])
    let second = plan(first.record, scan([storm, rain]), mirror: true, installed: installed)
    XCTAssertEqual(second.imports, [], "it is settled first, as any changed file is")
    let third = plan(second.record, scan([storm, rain]), mirror: true, installed: installed)
    XCTAssertEqual(third.imports, [rain])
  }

  /// A file renamed only in case and imported again keeps the library's own spelling, so a later
  /// removal matches it exactly; a removal never stands in for a wallpaper that matches only by
  /// case, which on a case-sensitive volume is somebody else's.
  func testCaseOnlyReimportKeepsTheLibrarysSpelling() {
    let renamed = item("Rain.mp4", size: 300, modified: 5, fileID: 42)
    var record = LinkedFolderRecord(entries: [.init(path: "Rain.mp4", libraryID: "local-rain.mp4",
                                                    stamp: item("rain.mp4", fileID: 42).stamp, owned: true)])
    LinkedFolderPlanner.recordImport(renamed, importedID: "local-rain.mp4", owned: true, mirrorsDeletions: true,
                                     in: &record)
    XCTAssertEqual(record.entries.map(\.libraryID), ["local-rain.mp4"])
    XCTAssertEqual(record.pendingRemovals, [])
    record.entries[0].state = .leaving
    XCTAssertEqual(LinkedFolderPlanner.dueRemovals(record, installed: ["local-rain.mp4"]), ["local-rain.mp4"])

    var other = record
    other.entries[0].libraryID = "local-Rain.mp4"
    XCTAssertEqual(LinkedFolderPlanner.dueRemovals(other, installed: ["local-rain.mp4"]), [],
                   "never a wallpaper that matches only by case")
  }

  /// On a case-sensitive volume, a file back under a name that differs only in case from its
  /// replaced wallpaper, while a hand import of its exact id is installed, never reclaims or
  /// imports over that hand import.
  func testReturningFileNeverReclaimsThroughAnotherWallpaperOfTheSameIDInOtherCase() {
    let storm = item("storm.mp4")
    var record = LinkedFolderRecord(entries: [entry(storm)])
    record.pendingRemovals = ["local-rain.mp4"]
    let back = item("Rain.mp4", size: 999, modified: 9)
    let installed: Set<String> = [storm.libraryID, "local-rain.mp4", "local-Rain.mp4"]
    var next = plan(record, scan([storm, back]), mirror: true, installed: installed)
    for _ in 0..<3 {
      XCTAssertEqual(next.imports, [])
      XCTAssertFalse(next.record.entries.contains { $0.path == "Rain.mp4" && $0.owned })
      next = plan(next.record, scan([storm, back]), mirror: true, installed: installed)
    }
  }

  /// On the usual case-insensitive library volume, `Rain.mp4` and `rain.mp4` are one folder: a
  /// rename that only changes case and an edit import over it, and nothing is left to remove.
  func testCaseOnlyRenameAndEditRemovesNothing() {
    let before = item("rain.mp4", fileID: 42)
    var record = LinkedFolderRecord(entries: [entry(before)])
    let after = item("Rain.mp4", size: 300, modified: 5, fileID: 42)
    record = plan(record, scan([after]), mirror: true, installed: [before.libraryID]).record
    let settled = plan(record, scan([after]), mirror: true, installed: [before.libraryID])
    var target = after
    target.libraryID = before.libraryID
    XCTAssertEqual(settled.imports, [target])

    var imported = settled.record
    LinkedFolderPlanner.recordImport(
      after, importedID: target.libraryID, owned: true, mirrorsDeletions: true, in: &imported)
    XCTAssertEqual(imported.pendingRemovals, [])
    XCTAssertEqual(LinkedFolderPlanner.dueRemovals(imported, installed: [after.libraryID]), [])
  }

  func testCaseOnlyRenameAndEditTargetsOwnedDirectoryBesideExactSibling() {
    let before = item("rain.mp4", fileID: 42)
    let after = item("Rain.mp4", size: 300, modified: 5, fileID: 42)
    let installed: Set<String> = [before.libraryID, after.libraryID]
    let first = plan(LinkedFolderRecord(entries: [entry(before)]), scan([after]), mirror: true, installed: installed)
    let settled = plan(first.record, scan([after]), mirror: true, installed: installed)
    var ownedTarget = after
    ownedTarget.libraryID = before.libraryID
    XCTAssertEqual(settled.imports, [ownedTarget])
    XCTAssertEqual(settled.removals, [])
  }

  func testDeletedFileKeepsItsWallpaperWithoutMirrorDeletions() {
    let rain = item("rain.mp4")
    let snow = item("snow.mp4")
    let record = LinkedFolderRecord(entries: [entry(rain), entry(snow)])

    let result = plan(record, scan([snow]), mirror: false, installed: [rain.libraryID, snow.libraryID])
    XCTAssertEqual(result.removals, [])
    XCTAssertEqual(result.record.entries.first { $0.path == "rain.mp4" }?.state, .missing)

    let laterOn = plan(result.record, scan([snow]), mirror: true, installed: [rain.libraryID, snow.libraryID])
    XCTAssertEqual(laterOn.removals, [], "turning Mirror deletions on does not remove what was already kept")
  }

  func testDeletedFileLeavesTheLibraryWithMirrorDeletions() {
    let items = (1...5).map { item("clip\($0).mp4") }
    let record = LinkedFolderRecord(entries: items.map { entry($0) })
    let installed = Set(items.map(\.libraryID))

    let result = plan(record, scan(Array(items.dropFirst())), mirror: true, installed: installed)
    XCTAssertEqual(result.removals, [items[0].libraryID])
    XCTAssertEqual(result.held, [])
    XCTAssertEqual(result.record.entries.first { $0.path == items[0].path }?.state, .leaving)

    var removed = result.record
    LinkedFolderPlanner.recordRemoved([items[0].libraryID], in: &removed)
    XCTAssertFalse(removed.entries.contains { $0.path == items[0].path })
  }

  func testOnlyWallpapersTheLinkImportedAreRemovedOrReplaced() {
    let mine = item("mine.mp4")
    let theirs = item("theirs.mp4")
    let record = LinkedFolderRecord(entries: [entry(mine), entry(theirs, owned: false)])
    let installed: Set = [mine.libraryID, theirs.libraryID]

    let removal = plan(record, scan([mine]), mirror: true, installed: installed)
    XCTAssertEqual(removal.removals, [])

    let changed = item("theirs.mp4", size: 999, modified: 9)
    var current = plan(record, scan([mine, changed]), mirror: true, installed: installed)
    current = plan(current.record, scan([mine, changed]), mirror: true, installed: installed)
    XCTAssertEqual(current.imports, [], "an item this link did not import is never copied over")
  }

  func testNewFileNamedLikeAnInstalledWallpaperIsLeftAlone() {
    let handImported = item("rain.mp4")
    let result = plan(LinkedFolderRecord(), scan([handImported]), mirror: true, installed: [handImported.libraryID])
    XCTAssertEqual(result.imports, [])
    XCTAssertEqual(result.record.entries.map(\.owned), [false])

    let gone = plan(result.record, scan([]), mirror: true, installed: [handImported.libraryID])
    XCTAssertEqual(gone.removals, [])
    XCTAssertEqual(gone.held, [])
  }

  func testUnavailableFolderChangesNothing() {
    let items = (1...3).map { item("clip\($0).mp4") }
    let record = LinkedFolderRecord(entries: items.map { entry($0) }, pendingRemovals: ["local-old.mp4"])
    let result = plan(record, .unavailable, mirror: true, installed: Set(items.map(\.libraryID) + ["local-old.mp4"]))
    XCTAssertTrue(result.isUnavailable)
    XCTAssertEqual(result.removals, [])
    XCTAssertEqual(result.imports, [])
    XCTAssertEqual(result.record, record)
  }

  func testEvictedICloudFileIsStillInTheFolder() {
    let rain = item("rain.mp4")
    let record = LinkedFolderRecord(entries: [entry(rain)])
    let result = plan(record, scan([], alsoPresent: ["rain.mp4"]), mirror: true, installed: [rain.libraryID])
    XCTAssertEqual(result.removals, [])
    XCTAssertEqual(result.record.entries, record.entries)
  }

  func testMassRemovalIsHeldUntilConfirmed() {
    let items = (1...30).map { item(String(format: "clip%02d.mp4", $0)) }
    let record = LinkedFolderRecord(entries: items.map { entry($0) })
    let installed = Set(items.map(\.libraryID))

    let held = plan(record, scan(Array(items.prefix(9))), mirror: true, installed: installed)
    XCTAssertEqual(held.removals, [])
    XCTAssertEqual(held.held.count, 21)
    XCTAssertEqual(held.record.entries.count, 30, "held items stay recorded until the user decides")
    XCTAssertEqual(held.record.entries.filter { $0.state == .leaving }, [])

    var confirmed = held.record
    LinkedFolderPlanner.confirmHeld(held.held, in: &confirmed)
    let next = plan(confirmed, scan(Array(items.prefix(9))), mirror: true, installed: installed)
    XCTAssertEqual(Set(next.removals), Set(held.held))
    XCTAssertEqual(next.held, [])
  }

  func testRemovingMoreThanAQuarterIsHeldButASingleFileIsNot() {
    XCTAssertTrue(LinkedFolderPlanner.isMassRemoval(2, of: 4))
    XCTAssertTrue(LinkedFolderPlanner.isMassRemoval(21, of: 1000))
    XCTAssertFalse(LinkedFolderPlanner.isMassRemoval(1, of: 1))
    XCTAssertFalse(LinkedFolderPlanner.isMassRemoval(2, of: 8))
    XCTAssertFalse(LinkedFolderPlanner.isMassRemoval(20, of: 100))
  }

  func testKeptHeldItemsAreNotAskedAboutAgain() {
    let items = (1...4).map { item("clip\($0).mp4") }
    let installed = Set(items.map(\.libraryID))
    let held = plan(LinkedFolderRecord(entries: items.map { entry($0) }), scan([items[0]]), mirror: true, installed: installed)
    XCTAssertEqual(held.held.count, 3)

    var kept = held.record
    LinkedFolderPlanner.keepHeld(held.held, in: &kept)
    let next = plan(kept, scan([items[0]]), mirror: true, installed: installed)
    XCTAssertEqual(next.held, [])
    XCTAssertEqual(next.removals, [])
    XCTAssertEqual(next.record.entries.filter { $0.state == .missing }.count, 3)
  }

  func testFileBackBeforeItsRemovalKeepsItsWallpaper() {
    let rain = item("rain.mp4")
    let record = LinkedFolderRecord(pendingRemovals: [rain.libraryID])
    let result = plan(record, scan([rain]), mirror: true, installed: [rain.libraryID])
    XCTAssertEqual(result.removals, [])
    XCTAssertEqual(result.record.entries.map(\.owned), [true])
  }

  func testFailedImportIsNotRetriedUntilTheFileChanges() {
    let broken = item("broken.mp4")
    var record = LinkedFolderRecord()
    LinkedFolderPlanner.recordImport(broken, importedID: nil, owned: false, mirrorsDeletions: false, in: &record)

    let same = plan(record, scan([broken]))
    XCTAssertEqual(same.imports, [])
    XCTAssertFalse(same.needsRecheck)

    let fixed = item("broken.mp4", size: 200, modified: 2)
    let changed = plan(same.record, scan([fixed]))
    XCTAssertTrue(changed.needsRecheck)
    XCTAssertEqual(plan(changed.record, scan([fixed])).imports, [fixed])
  }

  func testOutcomeReadsTheImportReport() {
    let rain = item("rain.mp4")
    let project = LinkedFolderScan.Item(
      path: "Ocean", libraryID: "Ocean", stamp: .init(size: 1, modified: 1))
    var report = WallpaperImportService.Report()
    report.importedIDs = ["123456"]
    report.recognizedWorkshopIDs = ["Ocean": "123456"]
    report.skipped = ["rain.mp4"]
    XCTAssertEqual(LinkedFolderPlanner.outcome(of: project, in: report), .imported("123456"))
    XCTAssertEqual(LinkedFolderPlanner.outcome(of: rain, in: report), .imported(rain.libraryID))

    let failed = item("bad.mp4")
    report.recordFailure(CocoaError(.fileReadNoPermission), source: failed.path)
    XCTAssertEqual(LinkedFolderPlanner.outcome(of: failed, in: report), .failed)
    report.recordFailure(CocoaError(.fileReadNoPermission), source: "Ocean: Remix")
    XCTAssertEqual(LinkedFolderPlanner.outcome(of: project, in: report), .imported("123456"))
    report.recordFailure(CocoaError(.fileReadNoPermission), source: project.path)
    XCTAssertEqual(LinkedFolderPlanner.outcome(of: project, in: report), .failed)

    var cancelled = WallpaperImportService.Report()
    cancelled.cancelled = true
    XCTAssertEqual(LinkedFolderPlanner.outcome(of: rain, in: cancelled), .notReached)
  }

  // Review of #276: what must never be removed or replaced.

  func testImportThatLandedOnAnInstalledWallpaperIsNotTheLinks() {
    // The import filed a project under its manifest's Workshop id, already installed.
    let copy = LinkedFolderScan.Item(path: "My Copy", libraryID: "My Copy", stamp: .init(size: 1, modified: 1))
    var record = LinkedFolderRecord()
    LinkedFolderPlanner.recordImport(copy, importedID: "123456", owned: false, mirrorsDeletions: true, in: &record)
    XCTAssertEqual(record.entries.map(\.owned), [false])

    let gone = plan(record, scan([]), mirror: true, installed: ["123456"])
    XCTAssertEqual(gone.removals, [])
    XCTAssertEqual(gone.held, [])
  }

  func testNameDifferingOnlyInCaseFromAnInstalledWallpaperIsLeftAlone() {
    let rain = item("rain.mp4")
    let result = plan(LinkedFolderRecord(), scan([rain]), mirror: true, installed: ["local-Rain.mp4"])
    XCTAssertEqual(result.imports, [])
    XCTAssertFalse(result.needsRecheck)
    XCTAssertEqual(result.record.entries.map(\.owned), [false])
  }

  func testRenamedAndChangedOntoAnotherWallpapersIDIsNotImported() {
    let before = item("rain.mp4", fileID: 42)
    let after = item("storm.mp4", size: 300, modified: 5, fileID: 42)
    let installed: Set = [before.libraryID, after.libraryID]
    var current = plan(LinkedFolderRecord(entries: [entry(before)]), scan([after]), mirror: true, installed: installed)
    current = plan(current.record, scan([after]), mirror: true, installed: installed)
    XCTAssertEqual(current.imports, [])
    XCTAssertEqual(current.removals, [])
  }

  func testUnreadableProjectIsNotTakenForDeleted() {
    let project = LinkedFolderScan.Item(path: "Ocean", libraryID: "Ocean", stamp: .init(size: 1, modified: 1))
    let others = (1...4).map { item("clip\($0).mp4") }
    let record = LinkedFolderRecord(entries: ([project] + others).map { entry($0) })
    let installed = Set(([project] + others).map(\.libraryID))

    let result = plan(record, scan(others, alsoPresent: ["Ocean"]), mirror: true, installed: installed)
    XCTAssertEqual(result.removals, [])
    XCTAssertEqual(result.record.entries.first { $0.path == "Ocean" }?.state, .present)
  }

  func testFileBackChangedBeforeItsRemovalIsImportedInstead() {
    let rain = item("rain.mp4")
    var leaving = entry(rain)
    leaving.state = .leaving
    let changed = item("rain.mp4", size: 500, modified: 7)

    let first = plan(LinkedFolderRecord(entries: [leaving]), scan([changed]), mirror: true, installed: [rain.libraryID])
    XCTAssertEqual(first.removals, [])
    XCTAssertEqual(first.record.entries.map(\.state), [.present])
    XCTAssertEqual(plan(first.record, scan([changed]), mirror: true, installed: [rain.libraryID]).imports, [changed])
  }

  func testRenamedFileBackBeforeItsRemovalKeepsItsWallpaper() {
    // rain.mp4 was renamed storm.mp4 (keeping local-rain.mp4), then left, then came back.
    let storm = item("storm.mp4", fileID: 42)
    var leaving = LinkedFolderRecord.Entry(path: "storm.mp4", libraryID: "local-rain.mp4", stamp: storm.stamp, owned: true)
    leaving.state = .leaving
    let result = plan(LinkedFolderRecord(entries: [leaving]), scan([storm]), mirror: true, installed: ["local-rain.mp4"])
    XCTAssertEqual(result.removals, [])
    XCTAssertEqual(result.record.entries.map(\.libraryID), ["local-rain.mp4"])
  }

  func testTurningMirrorDeletionsOffCallsOffDueRemovals() {
    let rain = item("rain.mp4")
    var leaving = entry(rain)
    leaving.state = .leaving
    var record = LinkedFolderRecord(entries: [leaving], pendingRemovals: ["local-old.mp4"])
    LinkedFolderPlanner.stopMirroring(&record)
    XCTAssertEqual(LinkedFolderPlanner.dueRemovals(record, installed: [rain.libraryID, "local-old.mp4"]), [])
    XCTAssertEqual(record.entries.map(\.state), [.missing])
  }

  func testRemovalsQueuedWhileNoPanelWasOpenCountTowardTheGuard() {
    let items = (1...30).map { item(String(format: "clip%02d.mp4", $0)) }
    let gone = Set(items.prefix(21).map(\.path))
    let record = LinkedFolderRecord(entries: items.map {
      var queued = entry($0)
      if gone.contains($0.path) { queued.state = .leaving }  // each decided alone, one look at a time
      return queued
    })
    let result = plan(record, scan(Array(items.dropFirst(21))), mirror: true, installed: Set(items.map(\.libraryID)))
    XCTAssertEqual(result.removals, [])
    XCTAssertEqual(result.held.count, 21)
  }

  func testPendingReplacementAndLaterDepartureWaitForOneConfirmation() {
    let a = item("a.mp4"), b = item("b.mp4"), c = item("c.mp4")
    let replaced = "local-old.mp4"
    let record = LinkedFolderRecord(entries: [entry(a), entry(b), entry(c)], pendingRemovals: [replaced])
    let installed: Set<String> = [a.libraryID, b.libraryID, c.libraryID, replaced]
    let result = plan(record, scan([b, c]), mirror: true, installed: installed)
    XCTAssertEqual(Set(result.held), [a.libraryID, replaced])
    XCTAssertEqual(result.removals, [])

    var confirmed = result.record
    LinkedFolderPlanner.confirmHeld(result.held, in: &confirmed)
    let next = plan(confirmed, scan([b, c]), mirror: true, installed: installed)
    XCTAssertEqual(next.held, [])
    XCTAssertEqual(Set(next.removals), [a.libraryID, replaced])
  }

  func testBlockedReplacementDoesNotHoldAnUnrelatedDeparture() {
    let departed = item("gone.mp4")
    let record = LinkedFolderRecord(entries: [entry(departed)], pendingRemovals: ["710"], importedNames: ["710": "Ocean"])
    let installed: Set<String> = [departed.libraryID, "710"]

    let blocked = plan(record, scan([], alsoPresent: ["Ocean"]), mirror: true, installed: installed)
    XCTAssertEqual(blocked.removals, [departed.libraryID])
    XCTAssertEqual(blocked.held, [])
    XCTAssertEqual(blocked.record.pendingRemovals, ["710"])

    let eligible = plan(blocked.record, scan([]), mirror: true, installed: installed)
    XCTAssertEqual(Set(eligible.held), [departed.libraryID, "710"])
    XCTAssertEqual(eligible.removals, [])
  }

  func testBlockedHeldReplacementKeepsItsHoldWithoutHoldingOtherDepartures() {
    let departed = item("gone.mp4"), staying = item("staying.mp4")
    let record = LinkedFolderRecord(entries: [entry(departed), entry(staying)], heldRemovals: ["710"], importedNames: ["710": "Ocean"])
    let installed: Set<String> = [departed.libraryID, staying.libraryID, "710"]

    let blocked = plan(record, scan([staying], alsoPresent: ["Ocean"]), mirror: true, installed: installed)
    XCTAssertEqual(blocked.held, [])
    XCTAssertEqual(blocked.removals, [departed.libraryID])
    var removed = blocked.record
    LinkedFolderPlanner.recordRemoved([departed.libraryID], in: &removed)

    let remaining: Set<String> = [staying.libraryID, "710"]
    let eligible = plan(removed, scan([staying]), mirror: true, installed: remaining)
    XCTAssertEqual(eligible.held, ["710"])
    XCTAssertEqual(eligible.removals, [])

    var confirmed = eligible.record
    LinkedFolderPlanner.confirmHeld(eligible.held, in: &confirmed)
    let blockedAgain = plan(confirmed, scan([staying], alsoPresent: ["Ocean"]), mirror: true, installed: remaining)
    XCTAssertEqual(blockedAgain.removals, [])
    let clear = plan(blockedAgain.record, scan([]), mirror: true, installed: remaining)
    XCTAssertEqual(clear.held, [])
    XCTAssertEqual(Set(clear.removals), remaining)
  }

  func testImportHoldsEarlierRemovalsWithoutReopeningConfirmedOnes() throws {
    let items = (1...8).map { item("clip\($0).mp4") }
    let old = ["local-old-a.mp4", "local-old-b.mp4"]
    var entries = items.map { entry($0) }
    entries[1].libraryID = old[1]
    let changed = item(items[1].path, size: 300)
    let remaining = [changed] + items.dropFirst(2)
    let installedBefore = Set(entries.map(\.libraryID) + [old[0]])
    let before = plan(LinkedFolderRecord(entries: entries, pending: [changed.path: changed.stamp], pendingRemovals: [old[0]]),
                      scan(remaining), mirror: true, installed: installedBefore)
    XCTAssertEqual(before.imports, [changed])
    XCTAssertEqual(before.held, [], "two of eight can wait for an open panel without a prompt")

    var record = before.record
    LinkedFolderPlanner.recordImport(changed, importedID: changed.libraryID, owned: true, mirrorsDeletions: true,
                                     in: &record)
    let installed = installedBefore.union([changed.libraryID])
    let held = LinkedFolderPlanner.holdMassRemovals(in: &record, scan: .init(folder: folderURL, items: remaining))
    XCTAssertEqual(Set(held), Set([items[0].libraryID] + old))
    XCTAssertEqual(LinkedFolderPlanner.dueRemovals(record, installed: installed), [])

    LinkedFolderPlanner.confirmHeld([old[1]], in: &record)
    record = try JSONDecoder().decode(LinkedFolderRecord.self, from: JSONEncoder().encode(record))
    let again = plan(record, scan(remaining), mirror: true, installed: installed)
    XCTAssertEqual(Set(again.held), [items[0].libraryID, old[0]])
    XCTAssertEqual(again.removals, [old[1]])
    record = again.record
    LinkedFolderPlanner.keepHeld(again.held, in: &record)
    let kept = plan(record, scan(remaining), mirror: true, installed: installed)
    XCTAssertEqual(kept.held, [])
    XCTAssertEqual(kept.removals, [old[1]])
  }

  func testConfirmationDoesNotRemoveAFileThatCameBackWhileHeld() {
    let a = item("a.mp4"), b = item("b.mp4")
    let installed: Set<String> = [a.libraryID, b.libraryID]
    let first = plan(LinkedFolderRecord(entries: [entry(a), entry(b)]), scan([]), mirror: true, installed: installed)
    let back = plan(first.record, scan([], alsoPresent: [a.path]), mirror: true, installed: installed)
    XCTAssertEqual(back.held, [b.libraryID])
    var record = back.record
    LinkedFolderPlanner.confirmHeld(first.held, in: &record)
    XCTAssertEqual(LinkedFolderPlanner.dueRemovals(record, installed: installed), [b.libraryID])
  }
}
