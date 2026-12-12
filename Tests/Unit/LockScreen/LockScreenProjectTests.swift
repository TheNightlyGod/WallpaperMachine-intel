import XCTest

@testable import WallpaperMachine

/// What a committed wallpaper's project is, read from its `project.json`.
final class LockScreenProjectTests: XCTestCase {
  private var root: URL!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "lock-screen-project-tests-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: root)
  }

  /// The kind is the project's type read without regard to case. A video plays its `file` only when
  /// that names a regular file inside the project, and a page keeps the entry it names.
  func testAProjectIsKnownByItsTypeAndWhatItPlays() throws {
    let rows: [(name: String, json: String, kind: LockScreenProject.Kind)] = [
      ("a scene", #"{"type":"Scene","file":"scene.pkg"}"#, .scene),
      ("a video", #"{"type":"video","file":"a.mp4"}"#, .video(file: "a.mp4")),
      ("a clip in a folder", #"{"type":"VIDEO","file":"clips/b.mp4"}"#, .video(file: "clips/b.mp4")),
      ("a missing clip", #"{"type":"video","file":"missing.mp4"}"#, .video(file: nil)),
      ("no clip", #"{"type":"video"}"#, .video(file: nil)),
      ("an empty name", #"{"type":"video","file":""}"#, .video(file: nil)),
      ("an absolute path", #"{"type":"video","file":"/a.mp4"}"#, .video(file: nil)),
      ("a path that leaves", #"{"type":"video","file":"../a.mp4"}"#, .video(file: nil)),
      ("a dot", #"{"type":"video","file":"./a.mp4"}"#, .video(file: nil)),
      ("an empty component", #"{"type":"video","file":"clips//b.mp4"}"#, .video(file: nil)),
      ("a folder", #"{"type":"video","file":"clips"}"#, .video(file: nil)),
      ("a link", #"{"type":"video","file":"link.mp4"}"#, .video(file: nil)),
      ("a page", #"{"type":"Web","file":"index.html"}"#, .web(entry: "index.html")),
    ]
    for (index, row) in rows.enumerated() {
      let folder = try project(named: "\(index)", json: row.json)
      let project = try LockScreenProject(input: input(in: folder))
      XCTAssertEqual(project.kind, row.kind, row.name)
      XCTAssertEqual(project.folder.path, folder.path, row.name)
    }
  }

  /// A project folder holding `json` as its project file beside a clip, a clip in a folder, a page and
  /// a link to the clip.
  private func project(named name: String, json: String) throws -> URL {
    let folder = root.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(
      at: folder.appendingPathComponent("clips"), withIntermediateDirectories: true)
    for (path, contents) in ["project.json": json, "a.mp4": "clip", "clips/b.mp4": "clip", "index.html": "<html></html>"] {
      try Data(contents.utf8).write(to: folder.appendingPathComponent(path))
    }
    try FileManager.default.createSymbolicLink(
      at: folder.appendingPathComponent("link.mp4"), withDestinationURL: folder.appendingPathComponent("a.mp4"))
    return folder
  }

  /// A wallpaper on display 1 whose project and assets are `folder`.
  private func input(in folder: URL) -> LockScreenPublishInput {
    LockScreenPublishInput(
      followsDesktop: false, displayID: 1, displayUUID: "one", wallpaperID: "2001", title: "t",
      projectPath: folder.appendingPathComponent("project.json").path, assetsPath: folder.path,
      fps: 30, scalingMode: 3, scalingFactor: 1, framing: .centered, propertiesJSON: nil, paused: false)
  }
}
