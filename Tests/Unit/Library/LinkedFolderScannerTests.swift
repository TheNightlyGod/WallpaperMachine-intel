import Foundation
import XCTest

@testable import WallpaperMachine

/// `LinkedFolderScanner` on a folder in the temporary directory.
final class LinkedFolderScannerTests: XCTestCase {
  private var folder: URL!

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "linked-folder-scanner-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let folder {
      if let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) {
        for name in names {
          try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent(name).path)
        }
      }
      try? FileManager.default.removeItem(at: folder)
    }
  }

  private func project(_ name: String, manifest: String = "{}", files: [String: Int] = [:]) throws -> URL {
    let url = folder.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try Data(manifest.utf8).write(to: url.appendingPathComponent("project.json"))
    for (file, size) in files { try Data(count: size).write(to: url.appendingPathComponent(file)) }
    return url
  }

  private func contents() throws -> LinkedFolderScan.Contents {
    guard case .contents(let contents) = LinkedFolderScanner.scanNow(at: folder) else {
      XCTFail("the folder could not be scanned")
      throw CocoaError(.fileReadUnknown)
    }
    return contents
  }

  private func bookmarkedFolder(at url: URL) throws -> LinkedFolder {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    let root = try XCTUnwrap(LinkedFolderSourceIdentity.read(url))
    return LinkedFolder(path: url.path, bookmark: try url.bookmarkData(), sourceRoot: root)
  }

  private func ownedRecord() throws -> LinkedFolderRecord {
    LinkedFolderRecord(entries: try contents().items.map {
      .init(path: $0.path, libraryID: $0.libraryID, stamp: $0.stamp, owned: true)
    })
  }

  private func look(_ record: inout LinkedFolderRecord, installed: Set<String>) throws -> LinkedFolderPlanner.Plan {
    let plan = LinkedFolderPlanner.plan(record: record, scan: .contents(try contents()), mirrorsDeletions: true, installed: installed)
    record = plan.record
    return plan
  }

  func testWorkshopCopyIsFiledUnderItsManifestsID() throws {
    _ = try project("My copy", manifest: #"{"workshopid": "123456"}"#)
    XCTAssertEqual(try contents().items.map(\.libraryID), ["123456"])
  }

  func testSwappingTwoFilesNamesChangesAProjectsStamp() throws {
    let url = try project("Day", files: ["day.png": 10, "night.png": 20])
    let before = try XCTUnwrap(LinkedFolderScanner.projectStamp(url))
    let files = FileManager.default
    try files.moveItem(at: url.appendingPathComponent("day.png"), to: url.appendingPathComponent("swap"))
    try files.moveItem(at: url.appendingPathComponent("night.png"), to: url.appendingPathComponent("day.png"))
    try files.moveItem(at: url.appendingPathComponent("swap"), to: url.appendingPathComponent("night.png"))
    let after = try XCTUnwrap(LinkedFolderScanner.projectStamp(url))
    XCTAssertEqual(before.size, after.size)
    XCTAssertEqual(before.modified, after.modified)
    XCTAssertNotEqual(before, after)
  }

  func testUnreadableProjectIsStillPresent() throws {
    let url = try project("Ocean")
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
    let contents = try contents()
    XCTAssertEqual(contents.items, [])
    XCTAssertTrue(contents.present.contains("Ocean"))
  }

  func testEvictedNestedAssetKeepsTheCompleteInstalledProject() throws {
    let url = try project("Ocean")
    let nested = url.appendingPathComponent("assets")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let asset = nested.appendingPathComponent("ocean.png")
    try Data([1]).write(to: asset)
    let before = try contents()
    let item = try XCTUnwrap(before.items.first)
    var record = LinkedFolderRecord(entries: [.init(path: item.path, libraryID: item.libraryID, stamp: item.stamp,
                                                    owned: true)])
    try FileManager.default.moveItem(at: asset, to: nested.appendingPathComponent(".ocean.png.icloud"))
    for _ in 0..<2 {
      let scan = try contents()
      XCTAssertEqual(scan.items, [])
      XCTAssertTrue(scan.present.contains("Ocean"))
      let plan = LinkedFolderPlanner.plan(record: record, scan: .contents(scan), mirrorsDeletions: true, installed: ["Ocean"])
      XCTAssertEqual(plan.imports, [])
      XCTAssertEqual(plan.removals, [])
      record = plan.record
    }
    try FileManager.default.moveItem(at: nested.appendingPathComponent(".ocean.png.icloud"), to: asset)
    XCTAssertEqual(try contents().items.map(\.libraryID), ["Ocean"])
  }

  func testExternalVolumeTrashIsUnavailableEvenWhenReadable() throws {
    let trashed = folder.appendingPathComponent(".Trashes/501/Ocean")
    try FileManager.default.createDirectory(at: trashed, withIntermediateDirectories: true)
    XCTAssertEqual(LinkedFolderScanner.scanNow(at: trashed), .unavailable)
  }

  func testUnresolvableBookmarkNeverFallsBackToReadablePath() async throws {
    let root = try XCTUnwrap(LinkedFolderSourceIdentity.read(folder))
    let link = LinkedFolder(path: folder.path, bookmark: Data([1, 2, 3]), sourceRoot: root)
    let scan = await LinkedFolderScanner().scan(link)
    XCTAssertEqual(scan, .unavailable)
  }

  func testParentRenamedDuringEnumerationRetriesAtTheBookmarkedFolder() async throws {
    let files = FileManager.default
    let parent = folder.appendingPathComponent("Sources")
    let renamed = folder.appendingPathComponent("Renamed")
    let link = try bookmarkedFolder(at: parent.appendingPathComponent("Wallpapers"))
    let moved = renamed.appendingPathComponent("Wallpapers")
    let interrupted = LinkedFolderScanner.scanNow(link) { path in
      let names = try files.contentsOfDirectory(atPath: path)
      try files.moveItem(at: parent, to: renamed)
      try Data([1]).write(to: moved.appendingPathComponent("new.mp4"))
      return names
    }
    XCTAssertEqual(interrupted, .changedDuringScan)
    guard case .contents(let contents) = await LinkedFolderScanner().scan(link) else { return XCTFail("moved folder not found on retry") }
    XCTAssertEqual(contents.folder.resolvingSymlinksInPath().path, moved.resolvingSymlinksInPath().path)
    XCTAssertEqual(contents.sourceRoot, link.sourceRoot)
    XCTAssertEqual(contents.items.map(\.path), ["new.mp4"])
  }

  func testBookmarkMovedIntoTrashDuringEnumerationIsUnavailable() throws {
    let files = FileManager.default
    let link = try bookmarkedFolder(at: folder.appendingPathComponent("Selected"))
    let trash = folder.appendingPathComponent(".Trashes/501")
    let trashed = trash.appendingPathComponent("Selected")
    try files.createDirectory(at: trash, withIntermediateDirectories: true)
    let scan = LinkedFolderScanner.scanNow(link) { path in
      let names = try files.contentsOfDirectory(atPath: path)
      try files.moveItem(at: link.url, to: trashed)
      return names
    }
    XCTAssertEqual(LinkedFolderSourceIdentity.read(trashed), link.sourceRoot)
    XCTAssertEqual(scan, .unavailable)
  }

  func testRootDeletedDuringEnumerationIsUnavailable() throws {
    let files = FileManager.default
    let link = try bookmarkedFolder(at: folder.appendingPathComponent("Selected"))
    let scan = LinkedFolderScanner.scanNow(link) { path in
      let names = try files.contentsOfDirectory(atPath: path)
      try files.removeItem(at: link.url)
      return names
    }
    XCTAssertFalse(files.fileExists(atPath: link.path))
    XCTAssertEqual(scan, .unavailable)
  }

  func testRootReplacedDuringEnumerationIsUnavailable() throws {
    let files = FileManager.default
    let link = try bookmarkedFolder(at: folder.appendingPathComponent("Selected"))
    let replacement = folder.appendingPathComponent("Replacement")
    try files.createDirectory(at: replacement, withIntermediateDirectories: true)
    let replacementRoot = try XCTUnwrap(LinkedFolderSourceIdentity.read(replacement))
    let scan = LinkedFolderScanner.scanNow(link) { path in
      let names = try files.contentsOfDirectory(atPath: path)
      try files.removeItem(at: link.url)
      try files.moveItem(at: replacement, to: link.url)
      return names
    }
    XCTAssertEqual(LinkedFolderSourceIdentity.read(link.url), replacementRoot)
    XCTAssertEqual(scan, .unavailable)
  }

  func testRootReceiptFollowsOriginalButRejectsAReplacementEvenWithAResolvingBookmark() async throws {
    let files = FileManager.default
    let source = folder.appendingPathComponent("source")
    let moved = folder.appendingPathComponent("moved")
    try files.createDirectory(at: source, withIntermediateDirectories: true)
    let receipt = try XCTUnwrap(LinkedFolderSourceIdentity.read(source))
    var link = LinkedFolder(path: source.path, bookmark: try source.bookmarkData(), sourceRoot: receipt, mirrorsDeletions: true)
    link.record.pendingRemovals = ["previous"]
    let scanner = LinkedFolderScanner()
    guard case .contents(let before) = await scanner.scan(link) else { return XCTFail("original was not found") }
    let removal = LinkedFolderRemoval(link: link, scan: before)
    XCTAssertTrue(removal.sourceStillAllowsTrash("previous"))

    try files.moveItem(at: source, to: moved)
    guard case .contents(let renamed) = await scanner.scan(link) else { return XCTFail("original bookmark lost the renamed directory") }
    XCTAssertEqual(renamed.sourceRoot, receipt)
    try files.createDirectory(at: source, withIntermediateDirectories: false)
    XCTAssertFalse(removal.sourceStillAllowsTrash("previous"))
    link.bookmark = try source.bookmarkData()
    let wrongBookmark = await scanner.scan(link)
    XCTAssertEqual(wrongBookmark, .unavailable)
    link.bookmark = nil
    let wrongPath = await scanner.scan(link)
    XCTAssertEqual(wrongPath, .unavailable)
    guard case .contents(let replacement) = LinkedFolderScanner.scanNow(at: source) else { return XCTFail("replacement is readable") }
    XCTAssertFalse(LinkedFolderRemoval(link: link, scan: replacement).sourceStillAllowsTrash("previous"))
  }

  func testLegacyLinkDoesNotUseItsPathBookmarkOrOldInodeToAdoptARoot() async throws {
    let json: [String: Any] = [
      "id": UUID().uuidString, "path": folder.path, "bookmark": try folder.bookmarkData().base64EncodedString(), "mirrorsDeletions": true,
      "record": ["entries": [["path": "a.mp4", "libraryID": "local-a.mp4", "stamp": ["size": 1, "modified": 2],
                              "fileID": 42, "owned": true, "state": "leaving"]],
                 "pending": [:], "failed": [:], "pendingRemovals": ["old"], "heldRemovals": []]
    ]
    let link = try JSONDecoder().decode(LinkedFolder.self, from: JSONSerialization.data(withJSONObject: json))
    let scan = await LinkedFolderScanner().scan(link)
    XCTAssertEqual(scan, .unavailable)
    let plan = LinkedFolderPlanner.plan(record: link.record, scan: scan, mirrorsDeletions: true, installed: ["local-a.mp4", "old"])
    XCTAssertEqual(plan.record, link.record)
    XCTAssertEqual(plan.removals, [])
    XCTAssertFalse(LinkedFolderRemoval(link: link, scan: try contents()).sourceStillAllowsTrash("old"))
  }

  func testTrackedFileMovingOntoDeletedFilesNameKeepsItsOwnCopyAcrossScans() throws {
    let a = folder.appendingPathComponent("a.mp4"), b = folder.appendingPathComponent("b.mp4")
    try Data([1]).write(to: a)
    try Data([2]).write(to: b)
    let first = try contents()
    var link = LinkedFolder(path: folder.path, sourceRoot: first.sourceRoot, mirrorsDeletions: true)
    let installed = Set(first.items.map(\.libraryID))
    for item in first.items {
      LinkedFolderPlanner.recordImport(item, importedID: item.libraryID, owned: true, mirrorsDeletions: true,
                                       in: &link.record)
    }
    try FileManager.default.removeItem(at: a)
    try FileManager.default.moveItem(at: b, to: a)
    for _ in 0..<3 {
      let scan = try contents()
      let plan = LinkedFolderPlanner.plan(record: link.record, scan: .contents(scan), mirrorsDeletions: true, installed: installed)
      XCTAssertEqual(plan.record.entries.map(\.path), ["a.mp4"])
      XCTAssertEqual(plan.record.entries.map(\.libraryID), ["local-b.mp4"])
      XCTAssertEqual(plan.record.entries.map(\.owned), [true])
      XCTAssertEqual(plan.imports, [])
      XCTAssertEqual(plan.removals, [])
      link.record = plan.record
      let removal = LinkedFolderRemoval(link: link, scan: scan)
      XCTAssertFalse(removal.sourceStillAllowsTrash("local-a.mp4"))
      XCTAssertFalse(removal.sourceStillAllowsTrash("local-b.mp4"))
    }
  }

  func testUnreadableReturningProjectProtectsItsQueuedWorkshopCopyAcrossRestart() throws {
    let original = try project("Original title", manifest: #"{"workshopid":"710"}"#)
    let first = try contents()
    var link = LinkedFolder(path: folder.path, sourceRoot: first.sourceRoot, mirrorsDeletions: true)
    let item = try XCTUnwrap(first.items.first)
    LinkedFolderPlanner.recordImport(item, importedID: item.libraryID, owned: true, mirrorsDeletions: true, in: &link.record)
    let moved = folder.appendingPathComponent("New title")
    try FileManager.default.moveItem(at: original, to: moved)
    _ = try look(&link.record, installed: ["710"])
    try Data(#"{"workshopid":"920"}"#.utf8).write(to: moved.appendingPathComponent("project.json"))
    _ = try look(&link.record, installed: ["710"])
    let next = try XCTUnwrap(look(&link.record, installed: ["710"]).imports.first)
    LinkedFolderPlanner.recordImport(next, importedID: next.libraryID, owned: true, mirrorsDeletions: true, in: &link.record)
    link = try JSONDecoder().decode(LinkedFolder.self, from: JSONEncoder().encode(link))
    let installed: Set<String> = ["710", "920"]
    _ = try project("Unrelated unfinished project")
    try Data().write(to: folder.appendingPathComponent("Unrelated unfinished project/.asset.icloud"))
    XCTAssertEqual(try look(&link.record, installed: installed).removals, ["710"])
    let beforeReturn = LinkedFolderRemoval(link: link, scan: try contents())
    XCTAssertTrue(beforeReturn.sourceStillAllowsTrash("710"))

    try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
    XCTAssertFalse(beforeReturn.sourceStillAllowsTrash("710"))
    for _ in 0..<2 {
      XCTAssertEqual(try look(&link.record, installed: installed).removals, [])
      XCTAssertFalse(LinkedFolderRemoval(link: link, scan: try contents()).sourceStillAllowsTrash("710"))
    }
    try Data(#"{"workshopid":"#.utf8).write(to: original.appendingPathComponent("project.json"))
    XCTAssertEqual(try look(&link.record, installed: installed).removals, [])
    XCTAssertFalse(LinkedFolderRemoval(link: link, scan: try contents()).sourceStillAllowsTrash("710"))
    try Data(#"{"workshopid":"710"}"#.utf8).write(to: original.appendingPathComponent("project.json"))
    try Data().write(to: original.appendingPathComponent(".asset.icloud"))
    XCTAssertEqual(try look(&link.record, installed: installed).removals, [])
    try FileManager.default.removeItem(at: original.appendingPathComponent(".asset.icloud"))
    XCTAssertEqual(try look(&link.record, installed: installed).removals, [])
    XCTAssertEqual(link.record.entries.first { $0.path == "Original title" && $0.owned }?.libraryID, "710")
  }

  func testLegacyQueuedReplacementWaitsWhenAProjectCannotBeIdentified() throws {
    let incomplete = folder.appendingPathComponent("Unknown title")
    var link = LinkedFolder(path: folder.path, sourceRoot: try contents().sourceRoot, mirrorsDeletions: true)
    link.record.pendingRemovals = ["710"]
    try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: false)
    XCTAssertEqual(try look(&link.record, installed: ["710"]).removals, [])
    XCTAssertFalse(LinkedFolderRemoval(link: link, scan: try contents()).sourceStillAllowsTrash("710"))
    try FileManager.default.removeItem(at: incomplete)
    XCTAssertEqual(try look(&link.record, installed: ["710"]).removals, ["710"])
  }

  func testEqualSizeAndDateAtomicReplacementsMustSettleIndividually() throws {
    let file = folder.appendingPathComponent("rain.mp4")
    let date = Date(timeIntervalSince1970: 1_600_000_000)
    func replace(_ byte: UInt8) throws -> LinkedFolderScan.Item {
      try Data([byte]).write(to: file, options: .atomic)
      try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
      return try XCTUnwrap(contents().items.first)
    }
    let original = try replace(1)
    var record = LinkedFolderRecord()
    LinkedFolderPlanner.recordImport(original, importedID: original.libraryID, owned: true, mirrorsDeletions: true, in: &record)
    func look() throws -> LinkedFolderPlanner.Plan {
      let plan = LinkedFolderPlanner.plan(record: record, scan: .contents(try contents()), mirrorsDeletions: true, installed: [original.libraryID])
      record = plan.record
      XCTAssertEqual(plan.removals, [])
      return plan
    }
    XCTAssertFalse(try look().needsRecheck)
    for byte: UInt8 in [2, 3] {
      let replacement = try replace(byte)
      XCTAssertEqual(replacement.stamp.size, original.stamp.size)
      XCTAssertEqual(replacement.stamp.modified, original.stamp.modified)
      let changing = try look()
      XCTAssertEqual(changing.imports, [])
      XCTAssertTrue(changing.needsRecheck)
    }
    let settled = try XCTUnwrap(look().imports.first)
    LinkedFolderPlanner.recordImport(settled, importedID: settled.libraryID, owned: true, mirrorsDeletions: true, in: &record)
    XCTAssertFalse(try look().needsRecheck)
    XCTAssertEqual(try look().imports, [])
  }

  func testUnidentifiedRenamedPlaceholderDefersDepartureUntilTheOriginalIsIdentifiable() throws {
    let old = folder.appendingPathComponent("before.mp4"), renamed = folder.appendingPathComponent("after.mp4")
    let placeholder = folder.appendingPathComponent(".after.mp4.icloud")
    try Data([7]).write(to: old)
    let item = try XCTUnwrap(contents().items.first)
    var record = LinkedFolderRecord(entries: [.init(path: item.path, libraryID: item.libraryID, stamp: item.stamp, owned: true)])
    try FileManager.default.moveItem(at: old, to: placeholder)
    for _ in 0..<2 {
      let plan = LinkedFolderPlanner.plan(record: record, scan: .contents(try contents()), mirrorsDeletions: true, installed: [item.libraryID])
      XCTAssertEqual(plan.record.entries.map(\.state), [.present])
      XCTAssertEqual(plan.removals, [])
      record = plan.record
    }
    try FileManager.default.moveItem(at: placeholder, to: renamed)
    let plan = LinkedFolderPlanner.plan(record: record, scan: .contents(try contents()), mirrorsDeletions: true, installed: [item.libraryID])
    XCTAssertEqual(plan.record.entries.map(\.path), ["after.mp4"])
    XCTAssertEqual(plan.record.entries.map(\.libraryID), [item.libraryID])
    XCTAssertEqual(plan.removals, [])
  }

  func testEvictedSiblingDoesNotBlockSettlingAnotherTrackedFile() throws {
    let edited = folder.appendingPathComponent("edit.mp4"), moved = folder.appendingPathComponent("before.mp4")
    try Data([1]).write(to: edited)
    try Data([2]).write(to: moved)
    var record = try ownedRecord()
    let installed = Set(record.entries.map(\.libraryID))
    let placeholder = folder.appendingPathComponent(".before.mp4.icloud")
    try FileManager.default.moveItem(at: moved, to: placeholder)
    XCTAssertEqual(try look(&record, installed: installed).imports, [])
    record = try JSONDecoder().decode(LinkedFolderRecord.self, from: JSONEncoder().encode(record))
    try Data([3]).write(to: edited, options: .atomic)

    let changing = try look(&record, installed: installed)
    XCTAssertEqual(changing.imports, [])
    XCTAssertTrue(changing.needsRecheck)
    let settled = try look(&record, installed: installed)
    XCTAssertEqual(settled.imports.map(\.path), ["edit.mp4"])
    XCTAssertEqual(record.entries.first { $0.path == "before.mp4" }?.state, .present)
    XCTAssertEqual(settled.removals, [])
    for item in settled.imports {
      LinkedFolderPlanner.recordImport(item, importedID: item.libraryID, owned: true, mirrorsDeletions: true, in: &record)
    }
    try FileManager.default.moveItem(at: placeholder, to: folder.appendingPathComponent("after.mp4"))
    let hydrated = try look(&record, installed: installed)
    XCTAssertEqual(hydrated.removals, [])
    XCTAssertEqual(hydrated.imports, [])
    XCTAssertEqual(record.entries.first { $0.path == "after.mp4" && $0.owned }?.libraryID, "local-before.mp4")
  }

  func testUnaccountedPlaceholderMayBeTheOriginalOfAReusedPath() throws {
    let source = folder.appendingPathComponent("before.mp4")
    let sibling = folder.appendingPathComponent("after.mp4")
    try Data([1]).write(to: source)
    try Data([3]).write(to: sibling)
    var record = try ownedRecord()
    let original = record
    let placeholder = folder.appendingPathComponent(".after.mp4.icloud")
    let installed = Set(record.entries.map(\.libraryID))
    try FileManager.default.removeItem(at: sibling)
    try FileManager.default.moveItem(at: source, to: placeholder)
    try Data([2]).write(to: source)
    for _ in 0..<2 {
      let ambiguous = try look(&record, installed: installed)
      XCTAssertEqual(ambiguous.imports, [])
      XCTAssertEqual(ambiguous.removals, [])
      XCTAssertEqual(record.entries, original.entries)
    }
    try FileManager.default.moveItem(at: placeholder, to: sibling)
    let resolved = try look(&record, installed: installed)
    XCTAssertEqual(resolved.imports, [])
    XCTAssertEqual(resolved.removals, [])
    XCTAssertEqual(record.entries.first { $0.path == "after.mp4" && $0.owned }?.libraryID, "local-before.mp4")
    XCTAssertEqual(record.entries.first { $0.path == "before.mp4" }?.owned, false)
  }

  func testChangedPlaceholderNoLongerRulesOutAnAmbiguousRename() throws {
    let source = folder.appendingPathComponent("rain.mp4")
    let placeholder = folder.appendingPathComponent(".sun.mp4.icloud")
    try Data([1]).write(to: source)
    try Data([2]).write(to: placeholder)
    var record = try ownedRecord()
    let installed = Set(record.entries.map(\.libraryID))
    _ = try look(&record, installed: installed)
    try Data([3]).write(to: source, options: .atomic)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: placeholder.path)
    for _ in 0..<2 {
      let ambiguous = try look(&record, installed: installed)
      XCTAssertEqual(ambiguous.imports, [])
      XCTAssertEqual(ambiguous.removals, [])
    }
    try FileManager.default.removeItem(at: placeholder)
    XCTAssertTrue(try look(&record, installed: installed).needsRecheck)
    XCTAssertEqual(try look(&record, installed: installed).imports.map(\.path), ["rain.mp4"])
  }

  func testDeletingExcludedBackupMirrorsOnlyTheActualDeparture() throws {
    let original = folder.appendingPathComponent("rain.mp4")
    let backup = folder.appendingPathComponent("rain.bak")
    try Data([1]).write(to: original)
    var record = try ownedRecord()
    let installed = Set(record.entries.map(\.libraryID))
    try FileManager.default.moveItem(at: original, to: backup)
    XCTAssertEqual(try look(&record, installed: installed).removals, [])
    try FileManager.default.removeItem(at: backup)
    let kept = LinkedFolderPlanner.plan(record: record, scan: .contents(try contents()), mirrorsDeletions: false, installed: installed)
    XCTAssertEqual(LinkedFolderPlanner.plan(record: kept.record, scan: .contents(try contents()), mirrorsDeletions: true, installed: installed).removals, [])
    XCTAssertEqual(try look(&record, installed: installed).removals, ["local-rain.mp4"])
  }

  func testHiddenAndUnsupportedBackupsCannotClaimVisibleReplacements() throws {
    let files = FileManager.default
    let visible = ["rain.mp4", "snow.mp4"].map { folder.appendingPathComponent($0) }
    let backups = [".rain.mp4", "snow.bak"].map { folder.appendingPathComponent($0) }
    for source in visible { try Data([1]).write(to: source) }
    var record = try ownedRecord()
    let installed = Set(record.entries.map(\.libraryID))
    for (source, backup) in zip(visible, backups) { try files.moveItem(at: source, to: backup) }
    try Data([2]).write(to: visible[0])
    let first = try look(&record, installed: installed)
    XCTAssertEqual(first.imports, [])
    XCTAssertEqual(first.removals, [])

    try Data([3]).write(to: visible[1])
    for source in visible {
      let settled = try look(&record, installed: installed)
      XCTAssertEqual(settled.imports.map(\.path), [source.lastPathComponent])
      XCTAssertEqual(settled.removals, [])
      for item in settled.imports {
        XCTAssertEqual(record.entries.first { $0.path == item.path && $0.owned }?.libraryID, item.libraryID)
        LinkedFolderPlanner.recordImport(item, importedID: item.libraryID, owned: true, mirrorsDeletions: true, in: &record)
      }
    }
    for backup in backups { try files.removeItem(at: backup) }
    let final = try look(&record, installed: installed)
    XCTAssertEqual(final.removals, [])
    XCTAssertEqual(final.imports, [])
    XCTAssertEqual(record.entries.filter(\.owned).map(\.path), visible.map(\.lastPathComponent))
  }

  func testIdentifiableUnreadableRenamedProjectWinsOverItsReusedName() throws {
    let original = try project("Ocean")
    var record = try ownedRecord()
    let renamed = folder.appendingPathComponent("Night")
    try FileManager.default.moveItem(at: original, to: renamed)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: renamed.path)
    _ = try project("Ocean")

    for _ in 0..<2 {
      let plan = try look(&record, installed: ["Ocean"])
      XCTAssertEqual(plan.imports, [])
      XCTAssertEqual(plan.removals, [])
      XCTAssertEqual(record.entries.filter(\.owned).map(\.path), ["Night"])
      XCTAssertEqual(record.entries.first { $0.path == "Ocean" }?.owned, false)
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: renamed.path)
    let readable = try look(&record, installed: ["Ocean"])
    XCTAssertEqual(readable.imports, [])
    XCTAssertEqual(readable.removals, [])
    XCTAssertEqual(record.entries.first { $0.path == "Night" && $0.owned }?.libraryID, "Ocean")
  }
}
