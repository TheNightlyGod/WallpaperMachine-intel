import CryptoKit
import XCTest

@testable import WallpaperMachine

/// The managed files a wallpaper's properties name: which of them travel, what their revision is
/// named for, and where the properties point once they are copied.
final class LockScreenUserAssetsTests: XCTestCase {
  private var root: URL!
  private var store: ManagedUserAssetStore!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "lock-screen-user-assets-tests-" + UUID().uuidString, isDirectory: true)
    store = ManagedUserAssetStore(root: root.appendingPathComponent("Store", isDirectory: true))
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: root)
  }

  /// A property the payload names travels with the files the store still holds, in name order: one
  /// that names a file only when its file is there, one that names a folder always. A property the
  /// payload does not name never travels, and a payload with nothing to bring plans nothing.
  func testThePlanHoldsTheNamedPropertiesThatBringFiles() throws {
    let manifest = try manifest()
    let payload: [String: Any] = ["cover": "x", "gallery": "x", "empty": "x", "gone": "x"]
    let assets = try XCTUnwrap(LockScreenUserAssets(manifest: manifest, referencedBy: payload, in: store))
    XCTAssertEqual(assets.properties.map(\.id), ["cover", "empty", "gallery"])
    XCTAssertEqual(assets.properties.map(\.isFile), [true, false, false])
    XCTAssertEqual(assets.properties.map { $0.files.map(\.name) }, [["a b.png"], [], ["2.png"]])
    XCTAssertNil(try LockScreenUserAssets(manifest: manifest, referencedBy: ["gone": "x"], in: store))
  }

  /// The revision is named for each property, whether it names one file, and each file's name and
  /// content digest: what is copied, never where it is stored or when it changed.
  func testTheRevisionIsNamedForWhatIsCopied() throws {
    let payload: [String: Any] = ["cover": "x", "empty": "x"]
    let assets = try XCTUnwrap(LockScreenUserAssets(manifest: try manifest(), referencedBy: payload, in: store))
    let layout = "user-assets\u{0}\u{0}cover\u{0}true\u{0}a b.png\u{0}digest-a b.png\u{0}empty\u{0}false"
    let digest = SHA256.hash(data: Data(layout.utf8)).map { String(format: "%02x", $0) }.joined()
    XCTAssertEqual(assets.revision, "revisions/" + digest)
  }

  /// Each planned file is copied into its property's folder, and each property then points at its
  /// copy: its one file, or the folder. A web page's decorated property keeps its decoration and
  /// takes the copy's URL as its value; anything the plan does not hold is left as it is.
  func testPropertiesPointAtTheirCopies() throws {
    let payload: [String: Any] = ["cover": "x", "gallery": "x"]
    let assets = try XCTUnwrap(LockScreenUserAssets(manifest: try manifest(), referencedBy: payload, in: store))
    let published = root.appendingPathComponent("Published", isDirectory: true)
    try assets.copy(into: published)
    let cover = published.appendingPathComponent("cover", isDirectory: true).appendingPathComponent("a b.png")
    let gallery = published.appendingPathComponent("gallery", isDirectory: true)
    XCTAssertEqual(try Data(contentsOf: cover), Data("a b.png".utf8))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: gallery.path), ["2.png"])

    var flat: [String: Any] = ["cover": "old", "gallery": "old", "speed": 3]
    assets.point(&flat, at: published, web: false)
    XCTAssertEqual(flat["cover"] as? String, cover.path)
    XCTAssertEqual(flat["gallery"] as? String, gallery.path)
    XCTAssertEqual(flat["speed"] as? Int, 3)

    var decorated: [String: Any] = ["cover": ["type": "file", "value": "old"], "gallery": "plain"]
    assets.point(&decorated, at: published, web: true)
    let property = try XCTUnwrap(decorated["cover"] as? [String: Any])
    XCTAssertEqual(property["value"] as? String, cover.absoluteString)
    XCTAssertEqual(property["type"] as? String, "file")
    XCTAssertEqual(decorated["gallery"] as? String, gallery.path)
  }

  /// Wallpaper 2001's manifest: `cover` names one stored file, `gallery` a folder with one stored and
  /// one missing file, `empty` a folder with none, `gone` a file that is no longer stored, and
  /// `unused` a stored file no payload names.
  private func manifest() throws -> UserAssetManifest {
    var manifest = UserAssetManifest(wallpaperId: "2001")
    manifest.properties = [
      "cover": try property("cover", .file, files: ["a b.png"], stored: ["a b.png"]),
      "gallery": try property("gallery", .directory, files: ["2.png", "1.png"], stored: ["2.png"]),
      "empty": try property("empty", .directory, files: [], stored: []),
      "gone": try property("gone", .file, files: ["g.png"], stored: []),
      "unused": try property("unused", .file, files: ["u.png"], stored: ["u.png"]),
    ]
    return manifest
  }

  /// A property of `kind` recording `files`, of which the store holds those in `stored`, each with its
  /// name as its contents.
  private func property(
    _ id: String, _ kind: ManagedUserAssetProperty.Kind, files: [String], stored: Set<String>
  ) throws -> ManagedUserAssetProperty {
    let assets = files.map { name in
      ManagedUserAsset(
        assetId: "asset-" + name, fileName: name, sourcePath: "/Users/someone/" + name, size: 1,
        modified: Date(timeIntervalSince1970: 1_700_000_000), digest: "digest-" + name)
    }
    for asset in assets where stored.contains(asset.fileName) {
      let url = try store.storedURL(wallpaperId: "2001", propertyId: id, asset: asset)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(asset.fileName.utf8).write(to: url)
    }
    return ManagedUserAssetProperty(kind: kind, sourcePath: "/Users/someone/" + id, assets: assets)
  }
}
