import CryptoKit
import Foundation
import XCTest

@testable import WallpaperMachine

/// What the service stages into the exchange for a committed wallpaper, through whole updates: the
/// content-addressed name of every revision, their reuse and collection, the fields a published
/// scene carries for each kind of project, and which failure a project with several defects reports.
final class LockScreenStagingTests: XCTestCase {
  /// A defect a record has, the record, and the error publishing it reports: nil when it publishes.
  private typealias Row = (defect: String, record: BridgeLockScreenScene, error: String?)
  private var fixture: LockScreenServiceFixture!

  override func setUpWithError() throws {
    fixture = try LockScreenServiceFixture(for: self)
  }

  override func tearDownWithError() throws {
    try fixture?.tearDown()
  }

  /// A project's revision is named for the project's path and the layout of every item in it: the
  /// same tree is recognised without reading a byte, and any change to it is a revision of its own.
  @MainActor
  func testAProjectRevisionIsNamedForItsPathAndTheLayoutOfEveryItem() async throws {
    let nested = fixture.project.appendingPathComponent("sub/deeper", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try Data("nested".utf8).write(to: nested.appendingPathComponent("b.txt"))
    try pinDates(in: fixture.project)
    let scene = try await publishedScene(record())
    let revision = try revision(of: fixture.project)
    XCTAssertEqual(scene.projectPath, revision + "/project.json")
    XCTAssertEqual(scene.assetsPath, revision, "a video reads nothing but its own project")
  }

  /// A clip that a retag makes playable is staged retagged, so its project's revision carries the
  /// retag marker after the path and is never the one staged for the clip as it is.
  @MainActor
  func testARetaggedClipNamesItsProjectRevisionWithTheRetagMarker() async throws {
    _ = try Hev1Fixture.write(name: "clip", into: fixture.project)
    try Data(#"{"type":"video","title":"t","file":"clip.mp4"}"#.utf8).write(
      to: fixture.project.appendingPathComponent("project.json"))
    try pinDates(in: fixture.project)
    let scene = try await publishedScene(record())
    XCTAssertEqual(scene.projectPath, try revision(of: fixture.project, retagged: true) + "/project.json")
  }

  /// A scene stages its shared assets and its saved script storage as revisions of their own, each
  /// named for its own folder's path and layout.
  @MainActor
  func testASceneNamesItsSharedAssetsAndScriptStorageByTheirOwnLayouts() async throws {
    try Data(#"{"type":"scene","title":"t","file":"scene.pkg"}"#.utf8).write(
      to: fixture.project.appendingPathComponent("project.json"))
    let assets = fixture.root.appendingPathComponent("Assets", isDirectory: true)
    try FileManager.default.createDirectory(
      at: assets.appendingPathComponent("materials"), withIntermediateDirectories: true)
    try Data("tex".utf8).write(to: assets.appendingPathComponent("materials/a.tex"))
    let storage = ClientPaths.sceneStorageURL.appendingPathComponent("2001", isDirectory: true)
    try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
    try Data(#"{"version":1,"entries":{}}"#.utf8).write(to: storage.appendingPathComponent("global.json"))
    for folder in [fixture.project, assets, storage] { try pinDates(in: folder) }
    var scene = record()
    scene.assetsPath = assets.path
    let published = try await publishedScene(scene)
    XCTAssertEqual(published.projectPath, try revision(of: fixture.project) + "/project.json")
    XCTAssertEqual(published.assetsPath, try revision(of: assets))
    XCTAssertEqual(published.sceneStoragePath, try revision(of: storage))
  }

  /// A video's image filter is published from a revision of the filter folder, which only the
  /// video's own copy of the shared assets would otherwise hold.
  @MainActor
  func testAVideoFilterIsPublishedFromARevisionOfTheFilterFolder() async throws {
    let filters = fixture.project.appendingPathComponent("materials/lut", isDirectory: true)
    try FileManager.default.createDirectory(at: filters, withIntermediateDirectories: true)
    try Data("TEXV0005".utf8).write(to: filters.appendingPathComponent("amber.tex"))
    try pinDates(in: fixture.project)
    var video = record()
    video.engineOptions = BridgeSnapshotFixtures.engineOptionValues(
      imageFilter: "amber", flipHorizontal: true, playbackRate: 150)
    let published = try await publishedScene(video)
    XCTAssertEqual(published.lutFile, try revision(of: filters) + "/amber.tex")
  }

  /// Managed files are staged as a revision named for what is copied: each property, whether it
  /// names one file, and each file's name and content digest. A web page's imports are staged with
  /// its project as a revision named for the project's revision and the properties that point
  /// outside it, each import under `.mwe-native-assets/<index>`.
  @MainActor
  func testManagedFilesAndAPagesImportsAreNamedForWhatTheyCopy() async throws {
    let web = try webRecord()
    let published = try await publishedScene(web.record)
    let staged = try webRevisions(digest: web.digest)
    XCTAssertEqual(published.projectPath, staged.page + "/project.json")
    XCTAssertEqual(published.assetsPath, staged.page)
    let imported = fixture.exchange.appendingPathComponent(staged.page, isDirectory: true)
      .appendingPathComponent(".mwe-native-assets/0/a b.png", isDirectory: false)
    XCTAssertEqual(published.propertiesJSON, try coverJSON(imported))
    XCTAssertEqual(try Data(contentsOf: imported), Data("cover-bytes".utf8))
  }

  /// Publishing the same selection again copies nothing: every revision it stages exists under its
  /// name already and is used as it is, and no pending tree is left behind.
  @MainActor
  func testRepublishingTheSameSelectionCopiesNothing() async throws {
    let web = try webRecord()
    let responder = fixture.readinessResponder()
    defer { responder.cancel() }
    let service = fixture.makeService(scenes: { [web.record] })
    try await service.start()
    service.setEnabled(true)
    await fixture.waitFor("first publication") { service.isEnabled && !service.isBusy }
    let first = try fixture.publishedConfiguration().revision
    let staged = try revisionFileNumbers()
    service.setEnabled(false)
    await fixture.waitFor("switched off") { !service.isBusy && !service.isEnabled }
    service.setEnabled(true)
    await fixture.waitFor("second publication") { service.isEnabled && !service.isBusy }
    XCTAssertNotEqual(try fixture.publishedConfiguration().revision, first, "the selection is published again")
    XCTAssertEqual(try revisionFileNumbers(), staged, "each revision is the one staged the first time")
    XCTAssertEqual(staged.count, 3, "the project, the managed files and the page with its imports")
    try await service.shutdown()
  }

  /// Collection after a publication removes each complete revision the publication did not stage. It
  /// keeps everything the publication staged, even what the configuration names nowhere (the page's
  /// project before its imports, the managed files the imports were copied from), a pending tree
  /// another publication is still filling, and anything that is not a folder.
  @MainActor
  func testCollectionRemovesOnlyCompleteRevisionsThePublicationDidNotStage() async throws {
    let revisions = fixture.exchange.appendingPathComponent("revisions", isDirectory: true)
    let pending = ".pending-" + UUID().uuidString
    for name in [String(repeating: "a", count: 64), pending] {
      let folder = revisions.appendingPathComponent(name, isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data("stale".utf8).write(to: folder.appendingPathComponent("stale.png"))
    }
    try Data("note".utf8).write(to: revisions.appendingPathComponent("notes"))
    let web = try webRecord()
    var records = [web.record]
    let responder = fixture.readinessResponder()
    defer { responder.cancel() }
    let service = fixture.makeService(scenes: { records })
    try await service.start()
    service.setEnabled(true)
    await fixture.waitFor("the page published") { service.isEnabled && !service.isBusy }
    let staged = try webRevisions(digest: web.digest)
    let kept = ["revisions/" + pending, "revisions/notes"]
    XCTAssertEqual(try revisionEntries(), Set([staged.project, staged.userAssets, staged.page] + kept))

    records = [try videoRecord(in: "Video")]
    service.refresh()
    await fixture.waitFor("the video published") {
      !service.isBusy && (try? self.fixture.publishedConfiguration().scenes.first?.plainVideo) == true
    }
    let video = try revision(of: fixture.root.appendingPathComponent("Video", isDirectory: true))
    XCTAssertEqual(try revisionEntries(), Set([video] + kept), "what the page staged is collected")
    try await service.shutdown()
  }

  /// Every field a published scene carries, for each kind of project, from one record that sets
  /// them all: a scene keeps the position, options, quality, media and audio switches and render
  /// scale, and names its wallpaper for the desktop's layer state; a video keeps the position,
  /// options and border and says it is a plain video with its clip, with media and audio off; a
  /// web page keeps the media and audio switches, render scale and language, and its entry.
  @MainActor
  func testEachKindOfProjectPublishesTheFieldsItUses() async throws {
    let options = BridgeSnapshotFixtures.engineOptionValues(
      imageFilter: "amber", flipHorizontal: true, playbackRate: 150)
    let quality = BridgeSceneQuality(
      msaa: .x4, shadows: .high, volumetrics: .low, reflections: false, postProcessing: .ultra)
    let position = LockScreenFraming(panX: 0.2, panY: 0.8)
    let rows: [(type: String, file: String, fields: (inout LockScreenScene) -> Void)] = [
      ("scene", "scene.pkg", {
        $0.framing = position
        $0.engineOptions = WallpaperEngineOptions(options)
        $0.sceneQuality = SceneQualitySettings(quality)
        $0.mediaIntegrationEnabled = true
        $0.audioResponseEnabled = true
        $0.renderScale = 0.5
        $0.desktopLayerStateWallpaperID = "2001"
      }),
      ("video", "a.mp4", {
        $0.framing = position
        $0.plainVideo = true
        $0.nativeVideoFile = "a.mp4"
        $0.engineOptions = WallpaperEngineOptions(options)
        $0.borderColor = [1, 0, 0.5]
        $0.mediaIntegrationEnabled = false
        $0.audioResponseEnabled = false
      }),
      ("web", "index.html", {
        $0.webEntryFile = "index.html"
        $0.mediaIntegrationEnabled = true
        $0.audioResponseEnabled = true
        $0.renderScale = 0.5
        $0.language = "ja-jp"
      }),
    ]
    try Data("<html></html>".utf8).write(to: fixture.project.appendingPathComponent("index.html"))
    let properties = #"{"speed":{"type":"slider","value":3}}"#
    var everything = record(propertiesJSON: properties)
    everything.title = "Aurora"
    everything.fps = 24
    everything.scalingMode = .match
    everything.scalingFactor = 1.5
    everything.framing = BridgeFraming(panX: 0.2, panY: 0.8)
    everything.paused = true
    everything.engineOptions = options
    everything.sceneQuality = quality
    everything.borderColor = BridgeRgb(red: 1, green: 0, blue: 0.5)
    everything.mediaIntegrationEnabled = true
    everything.audioResponseEnabled = true
    for row in rows {
      try Data(#"{"type":"\#(row.type)","title":"t","file":"\#(row.file)"}"#.utf8).write(
        to: fixture.project.appendingPathComponent("project.json"))
      let published = try await publishedScene(everything, renderScale: 0.5, language: "ja")
      var expected = LockScreenScene(
        displayID: 1, title: "Aurora", projectPath: published.projectPath,
        assetsPath: published.assetsPath, previewPath: nil, fps: 24,
        scalingMode: BridgeScalingMode.match.rendererValue, scalingFactor: 1.5,
        propertiesJSON: properties, paused: true)
      row.fields(&expected)
      XCTAssertEqual(published, expected, row.type)
    }
  }

  /// A project is checked in this order before anything is staged, and the first defect found is
  /// the error: absolute paths, a project file named project.json, a file that reads, JSON, an
  /// object with a type, a type the native provider presents, and for a web page an entry that is a
  /// readable file inside the project. The type is read without regard to case.
  @MainActor
  func testAProjectIsCheckedInOrderAndItsFirstDefectIsTheError() async throws {
    let missing = fixture.root.appendingPathComponent("Missing/project.json")
    try Data("<html></html>".utf8).write(to: fixture.root.appendingPathComponent("escape.html"))
    let entry = String(localized: "The web wallpaper entry must be a readable file inside its project.")
    let rows: [Row] = [
      ("relative paths", record(projectPath: "Project/project.json", assetsPath: "Project"),
        String(localized: "The committed wallpaper contains a non-absolute source path.")),
      ("relative assets", record(projectPath: fixture.project.path + "/project.json", assetsPath: "Project"),
        String(localized: "The committed wallpaper contains a non-absolute source path.")),
      ("a relative path to another file", record(projectPath: "Project/other.json", assetsPath: "Project"),
        String(localized: "The committed wallpaper contains a non-absolute source path.")),
      ("another file name, also missing", record(projectPath: fixture.project.path + "/other.json", assetsPath: "/"),
        String(localized: "The committed wallpaper does not reference project.json.")),
      ("no project file", record(projectPath: missing.path, assetsPath: "/"),
        try failure { try Data(contentsOf: missing) }),
      ("malformed JSON", try wallpaper("Malformed", json: "{"),
        try failure { try JSONSerialization.jsonObject(with: Data("{".utf8)) }),
      ("no type", try wallpaper("Untyped", json: #"{"title":"t"}"#),
        String(localized: "The committed wallpaper does not declare a project type.")),
      ("not an object", try wallpaper("List", json: #"["video"]"#),
        String(localized: "The committed wallpaper does not declare a project type.")),
      ("another type", try wallpaper("Application", json: #"{"type":"application"}"#),
        String(localized: "This wallpaper type cannot be presented by the native wallpaper provider.")),
      ("a page without an entry", try wallpaper("NoEntry", json: #"{"type":"Web"}"#), entry),
      ("an entry outside the project", try wallpaper("Escape", json: #"{"type":"web","file":"../escape.html"}"#), entry),
      ("an entry that is a folder", try wallpaper(
        "Folder", json: #"{"type":"web","file":"pages"}"#, extra: ["pages/index.html": "<html></html>"]), entry),
      ("a type in capitals", try wallpaper("Capitals", json: #"{"type":"VIDEO","file":"a.mp4"}"#), nil),
    ]
    try await assertReported(rows)
  }

  /// Staging fails on the first defect it reaches: the project's checks come before its copy, its
  /// copy before the managed files' list is read, and an unreadable list before the properties are
  /// read, so malformed properties fail nothing on their own.
  @MainActor
  func testStagingReportsTheFirstDefectItReaches() async throws {
    let list = ClientPaths.userAssetsURL.appendingPathComponent("2001", isDirectory: true)
    try FileManager.default.createDirectory(at: list, withIntermediateDirectories: true)
    try Data("not a list".utf8).write(to: list.appendingPathComponent("manifest.json"))
    let unreadable = try failure {
      try ManagedUserAssetStore(root: UserAssetStorage.managedRootURL).manifest(wallpaperId: "2001")
    }
    let linked = try wallpaper("Linked", json: #"{"type":"video","file":"a.mp4"}"#, properties: #"{"cover":"x"}"#)
    try FileManager.default.createSymbolicLink(
      at: fixture.root.appendingPathComponent("Linked/link"), withDestinationURL: fixture.project)
    let path = try enumeratedPath("link", in: fixture.root.appendingPathComponent("Linked", isDirectory: true))
    var unlisted = try wallpaper("Unlisted", json: #"{"type":"video","file":"a.mp4"}"#, properties: "{")
    unlisted.wallpaperId = "2002"
    let rows: [Row] = [
      ("a page without an entry and an unreadable list",
        try wallpaper("NoEntry", json: #"{"type":"web"}"#, properties: #"{"cover":"x"}"#),
        String(localized: "The web wallpaper entry must be a readable file inside its project.")),
      ("a link in the project and an unreadable list", linked,
        String(localized: "Native wallpaper assets cannot contain symbolic links or special files: \(path)")),
      ("an unreadable list and malformed properties",
        try wallpaper("Listed", json: #"{"type":"video","file":"a.mp4"}"#, properties: "{"), unreadable),
      ("malformed properties and no list", unlisted, nil),
    ]
    try await assertReported(rows)
  }

  /// A copy that fails part way leaves no pending tree and stages nothing for the project.
  @MainActor
  func testACopyThatFailsLeavesNoPendingTreeBehind() async throws {
    let secret = fixture.project.appendingPathComponent("zz-secret.bin")
    try Data("secret".utf8).write(to: secret)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: secret.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secret.path) }
    let expected = try failure { try FileHandle(forReadingFrom: secret) }
    let reported = try await publishing(record()).error
    XCTAssertEqual(reported, expected)
    XCTAssertEqual(try revisionEntries(), [], "neither a pending tree nor the project's revision is left")
  }

  /// The fixture's wallpaper on display 1, with `propertiesJSON`.
  private func record(propertiesJSON: String? = nil) -> BridgeLockScreenScene {
    var record = fixture.scene(propertiesJSON: propertiesJSON)
    record.displayId = 1
    return record
  }

  /// The fixture's wallpaper on display 1, reading its project file and assets from these paths.
  private func record(projectPath: String, assetsPath: String) -> BridgeLockScreenScene {
    var record = record()
    record.projectPath = projectPath
    record.assetsPath = assetsPath
    return record
  }

  /// A wallpaper whose project folder `name` holds `json` as its project file beside a clip and
  /// `extra` (relative path: contents), with `properties`.
  private func wallpaper(
    _ name: String, json: String, extra: [String: String] = [:], properties: String? = nil
  ) throws -> BridgeLockScreenScene {
    let folder = fixture.root.appendingPathComponent(name, isDirectory: true)
    for (path, contents) in extra.merging(["project.json": json, "a.mp4": "clip"], uniquingKeysWith: { $1 }) {
      let file = folder.appendingPathComponent(path)
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(contents.utf8).write(to: file)
    }
    var wallpaper = record(propertiesJSON: properties)
    wallpaper.projectPath = folder.appendingPathComponent("project.json").path
    wallpaper.assetsPath = folder.path
    return wallpaper
  }

  /// A plain video in its own project folder `name`, with its dates fixed.
  private func videoRecord(in name: String) throws -> BridgeLockScreenScene {
    let video = try wallpaper(name, json: #"{"type":"video","title":"t","file":"a.mp4"}"#)
    try pinDates(in: fixture.root.appendingPathComponent(name, isDirectory: true))
    return video
  }

  /// A web page whose `cover` property names a managed file, and that file's content digest. Its
  /// project, the managed copy and the page with its imports are three revisions.
  private func webRecord() throws -> (record: BridgeLockScreenScene, digest: String) {
    try Data(#"{"type":"web","title":"t","file":"index.html"}"#.utf8).write(
      to: fixture.project.appendingPathComponent("project.json"))
    try Data("<html></html>".utf8).write(to: fixture.project.appendingPathComponent("index.html"))
    try pinDates(in: fixture.project)
    let stored = try fixture.writeManagedAsset(propertyId: "cover", fileName: "a b.png", bytes: "cover-bytes")
    let record = record(propertiesJSON: #"{"cover":{"type":"file","value":"/old/a b.png"}}"#)
    return (record, stored.deletingLastPathComponent().lastPathComponent)
  }

  /// The names of `webRecord()`'s three revisions: the project; the managed files, named for each
  /// property, whether it names one file, and each file's name and digest; and the page with its
  /// imports, named for the project's revision and the properties pointing at the managed copy.
  private func webRevisions(digest: String) throws -> (project: String, userAssets: String, page: String) {
    let userAssets = "revisions/" + Self.sha256("user-assets\u{0}\u{0}cover\u{0}true\u{0}a b.png\u{0}\(digest)")
    let copy = fixture.exchange.appendingPathComponent(userAssets, isDirectory: true)
      .appendingPathComponent("cover", isDirectory: true).appendingPathComponent("a b.png")
    let project = try revision(of: fixture.project)
    return (project, userAssets, "revisions/" + Self.sha256(project + "\u{0}" + (try coverJSON(copy))))
  }

  /// The web page's properties with `cover` pointing at `file`, encoded as the service encodes them.
  private func coverJSON(_ file: URL) throws -> String {
    let data = try JSONSerialization.data(
      withJSONObject: ["cover": ["type": "file", "value": file.absoluteString]], options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
  }

  /// The revision the service stages a copy of `folder` as: SHA-256 over the folder's path, the
  /// retag marker when a clip in it is retagged, then for each item in path order its relative
  /// path, whether it is a folder, its size and its modification time, each after a NUL.
  private func revision(of folder: URL, retagged: Bool = false) throws -> String {
    let source = folder.standardizedFileURL
    var layout = source.path + (retagged ? "\u{0}hvc1-retag" : "")
    for relative in try FileManager.default.subpathsOfDirectory(atPath: source.path).sorted() {
      let values = try source.appendingPathComponent(relative).resourceValues(
        forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
      let modified = values.contentModificationDate ?? .distantPast
      layout += "\u{0}\(relative)\u{0}\(values.isDirectory == true)\u{0}\(values.fileSize ?? 0)"
        + "\u{0}\(modified.timeIntervalSince1970)"
    }
    return "revisions/" + Self.sha256(layout)
  }

  private static func sha256(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// Gives every item under `folder` a fixed modification time of its own.
  private func pinDates(in folder: URL) throws {
    let items = try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()
    for (index, relative) in items.enumerated() {
      try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))],
        ofItemAtPath: folder.appendingPathComponent(relative).path)
    }
  }

  /// Each entry of the exchange's revisions folder, as the configuration names a revision.
  private func revisionEntries() throws -> Set<String> {
    let revisions = fixture.exchange.appendingPathComponent("revisions", isDirectory: true)
    return Set(try FileManager.default.contentsOfDirectory(atPath: revisions.path).map { "revisions/" + $0 })
  }

  /// Each entry of the exchange's revisions folder with its file number.
  private func revisionFileNumbers() throws -> [String: Int] {
    let revisions = fixture.exchange.appendingPathComponent("revisions", isDirectory: true)
    var numbers: [String: Int] = [:]
    for name in try FileManager.default.contentsOfDirectory(atPath: revisions.path) {
      let attributes = try FileManager.default.attributesOfItem(atPath: revisions.appendingPathComponent(name).path)
      numbers[name] = attributes[.systemFileNumber] as? Int
    }
    return numbers
  }

  /// The path enumeration reports for `name` in `folder`, which the service names in its message.
  private func enumeratedPath(_ name: String, in folder: URL) throws -> String {
    let keys: [URLResourceKey] = [
      .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
    ]
    let items = FileManager.default.enumerator(at: folder.standardizedFileURL, includingPropertiesForKeys: keys)
    return try XCTUnwrap(items?.compactMap { $0 as? URL }.first { $0.lastPathComponent == name }).path
  }

  /// What `work` throws, as the service reports an error it cannot name itself. Work that throws
  /// nothing fails the test, so an error a row expects is never nil.
  private func failure(_ work: () throws -> Any) throws -> String {
    var message: String?
    do {
      _ = try work()
    } catch {
      message = error.localizedDescription
    }
    return try XCTUnwrap(message, "the work an expected error comes from succeeded")
  }

  /// The scene the lock screen publishes for `record`, once the publication settles.
  @MainActor
  private func publishedScene(
    _ record: BridgeLockScreenScene, renderScale: Double = 1, language: String = "en"
  ) async throws -> LockScreenScene {
    let responder = fixture.readinessResponder()
    defer { responder.cancel() }
    let service = fixture.makeService(
      scenes: { [record] }, renderScale: { renderScale }, language: { language })
    try await service.start()
    service.setEnabled(true)
    await fixture.waitFor("the lock screen published") { service.isEnabled && !service.isBusy }
    let published = try XCTUnwrap(fixture.publishedConfiguration().scenes.first)
    try await service.shutdown()
    return published
  }

  /// Publishes each row's record and compares the error the lock screen reports with the row's. A
  /// row that expects none holds a video, and the lock screen must then be switched on with that
  /// record's project published as a plain video: an update that dropped the record reports no
  /// error either.
  @MainActor
  private func assertReported(_ rows: [Row]) async throws {
    let responder = fixture.readinessResponder()
    defer { responder.cancel() }
    for row in rows {
      let outcome = try await publishing(row.record)
      XCTAssertEqual(outcome.error, row.error, row.defect)
      guard row.error == nil else { continue }
      let project = URL(fileURLWithPath: row.record.projectPath).deletingLastPathComponent()
      XCTAssertTrue(outcome.enabled, row.defect)
      XCTAssertEqual(outcome.scenes.map(\.projectPath), [try revision(of: project) + "/project.json"], row.defect)
      XCTAssertEqual(outcome.scenes.map(\.plainVideo), [true], row.defect)
    }
  }

  /// What the lock screen leaves once it has published `record` and settled: the error it reports,
  /// whether it is switched on, and the scenes of the configuration it published.
  @MainActor
  private func publishing(
    _ record: BridgeLockScreenScene
  ) async throws -> (error: String?, enabled: Bool, scenes: [LockScreenScene]) {
    let service = fixture.makeService(scenes: { [record] })
    try await service.start()
    service.setEnabled(true)
    await fixture.waitFor("the lock screen settles") { !service.isBusy }
    let outcome = (
      error: service.errorMessage, enabled: service.isEnabled,
      scenes: (try? fixture.publishedConfiguration().scenes) ?? [])
    try await service.shutdown()
    return outcome
  }
}
