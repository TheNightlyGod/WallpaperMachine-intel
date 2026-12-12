import XCTest

@testable import WallpaperMachine

/// The exchange's revisions: each staged whole or not at all, named for the layout of the folder it
/// copies, and collected unless the publication staged it.
final class LockScreenRevisionStoreTests: XCTestCase {
  private var root: URL!
  private var exchange: URL { root.appendingPathComponent("Exchange", isDirectory: true) }
  private var revisions: URL { exchange.appendingPathComponent("revisions", isDirectory: true) }
  private var folder: URL { root.appendingPathComponent("Project", isDirectory: true) }

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "lock-screen-revision-store-tests-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(
      at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: exchange, withIntermediateDirectories: true)
    try Data("a".utf8).write(to: folder.appendingPathComponent("sub/a.txt"))
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: root)
  }

  /// A revision that is not there is filled once, in a pending tree moved into place; one that is
  /// there is used as it is. The publication keeps it either way.
  func testARevisionIsFilledOnlyWhenItIsMissing() throws {
    var store = LockScreenRevisionStore(exchange: exchange)
    var fills = 0
    for _ in 0..<2 {
      let staged = try store.stage("revisions/a") { pending in
        fills += 1
        try Data("a".utf8).write(to: pending.appendingPathComponent("a.txt"))
      }
      XCTAssertEqual(try Data(contentsOf: staged.appendingPathComponent("a.txt")), Data("a".utf8))
    }
    XCTAssertEqual(fills, 1)
    XCTAssertEqual(store.staged, ["revisions/a"])
    XCTAssertEqual(try entries(), ["a"])
  }

  /// A fill that fails leaves neither the revision nor its pending tree, and the publication does
  /// not keep it.
  func testAFillThatFailsLeavesNothingBehind() throws {
    var store = LockScreenRevisionStore(exchange: exchange)
    XCTAssertThrowsError(
      try store.stage("revisions/a") { pending in
        try Data("a".utf8).write(to: pending.appendingPathComponent("a.txt"))
        throw CocoaError(.fileWriteUnknown)
      })
    XCTAssertEqual(store.staged, [])
    XCTAssertEqual(try entries(), [])
  }

  /// A folder's revision is a copy named for the folder's layout, so a later publication of a
  /// changed folder names another revision; within one publication the folder stays the revision
  /// it was staged as.
  func testASnapshotIsNamedForTheLayoutOfItsFolder() throws {
    var first = LockScreenRevisionStore(exchange: exchange)
    let staged = try first.snapshot(folder)
    try Data("ab".utf8).write(to: folder.appendingPathComponent("sub/a.txt"))
    XCTAssertEqual(try first.snapshot(folder), staged)
    var second = LockScreenRevisionStore(exchange: exchange)
    let changed = try second.snapshot(folder)
    XCTAssertNotEqual(changed, staged)
    XCTAssertEqual(
      try Data(contentsOf: exchange.appendingPathComponent(staged + "/sub/a.txt")), Data("a".utf8))
    XCTAssertEqual(
      try Data(contentsOf: exchange.appendingPathComponent(changed + "/sub/a.txt")), Data("ab".utf8))
  }

  /// A folder holding a link, or a source that is itself a link, stages nothing.
  func testAFolderWithALinkIsRefused() throws {
    let link = root.appendingPathComponent("Link", isDirectory: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
    try FileManager.default.createSymbolicLink(
      at: folder.appendingPathComponent("sub/escape"), withDestinationURL: root)
    var store = LockScreenRevisionStore(exchange: exchange)
    XCTAssertThrowsError(try store.snapshot(link))
    XCTAssertThrowsError(try store.snapshot(folder))
    XCTAssertEqual(store.staged, [])
    XCTAssertEqual(try entries(), [])
  }

  /// Collection removes every complete revision the publication did not stage, and keeps the ones it
  /// staged or found, a pending tree another publication is still filling, and anything that is not
  /// a folder.
  func testCollectionKeepsWhatThePublicationStaged() throws {
    for name in ["found", "stale", ".pending-1"] {
      try FileManager.default.createDirectory(
        at: revisions.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    try Data("note".utf8).write(to: revisions.appendingPathComponent("notes"))
    var store = LockScreenRevisionStore(exchange: exchange)
    try store.stage("revisions/found") { _ in XCTFail("the revision is there") }
    try store.stage("revisions/new") { _ in }
    store.collectGarbage()
    XCTAssertEqual(try entries(), [".pending-1", "found", "new", "notes"])
  }

  /// The names in the revisions folder, sorted; none when it was never made.
  private func entries() throws -> [String] {
    guard FileManager.default.fileExists(atPath: revisions.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(atPath: revisions.path).sorted()
  }
}
