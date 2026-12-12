import CryptoKit
import Foundation

/// The managed files a committed wallpaper's properties name, staged as one revision of their own.
///
/// The plan is made before anything is copied and is what the revision is named for, so a manifest
/// entry the wallpaper does not reference cannot change the revision, and an unchanged selection is
/// recognised without reading a byte. Only the referenced files travel: the store may hold imports
/// for every wallpaper in the library, and the extension has no business seeing any of them.
struct LockScreenUserAssets: Equatable, Sendable {
  /// A property the wallpaper's payload names, with the stored files it brings in file name order.
  struct Property: Equatable, Sendable {
    var id: String
    /// Whether the property names one file; otherwise it names the folder that holds its files.
    var isFile: Bool
    var files: [File]
  }

  /// One stored file, with the content digest the manifest records for it.
  struct File: Equatable, Sendable {
    var name: String
    var source: URL
    var digest: String
  }

  /// The planned properties, in property order.
  let properties: [Property]

  /// The plan for the properties of `payload` that `manifest` records, each with the files `store`
  /// still holds: a property that names one file is planned when that file is there, and one that
  /// names a folder always is. Nil when nothing is planned.
  init?(
    manifest: UserAssetManifest, referencedBy payload: [String: Any], in store: ManagedUserAssetStore
  ) throws {
    var properties: [Property] = []
    for (id, record) in manifest.properties.sorted(by: { $0.key < $1.key }) where payload[id] != nil {
      let files = try record.assets.sorted(by: { $0.fileName < $1.fileName }).compactMap { asset -> File? in
        let stored = try store.storedURL(wallpaperId: manifest.wallpaperId, propertyId: id, asset: asset)
        guard FileManager.default.fileExists(atPath: stored.path) else { return nil }
        return File(name: asset.fileName, source: stored, digest: asset.digest)
      }
      guard record.kind == .directory || !files.isEmpty else { continue }
      properties.append(Property(id: id, isFile: record.kind == .file, files: files))
    }
    guard !properties.isEmpty else { return nil }
    self.properties = properties
  }

  /// The revision the plan is staged as: SHA-256 over each property, whether it names one file, and
  /// each file's name and content digest. Content digests rather than file metadata: a clone
  /// preserves modification times but a chunked fallback copy does not, and a fingerprint that moved
  /// with the copy would republish the same assets on every status update.
  var revision: String {
    var hash = SHA256()
    hash.update(data: Data("user-assets\u{0}".utf8))
    for property in properties {
      hash.update(data: Data("\u{0}\(property.id)\u{0}\(property.isFile)".utf8))
      for file in property.files {
        hash.update(data: Data("\u{0}\(file.name)\u{0}\(file.digest)".utf8))
      }
    }
    return "revisions/" + hash.finalize().map { String(format: "%02x", $0) }.joined()
  }

  /// Copies each planned file into `folder`, in a folder named for its property.
  func copy(into folder: URL) throws {
    for property in properties {
      let directory = folder.appendingPathComponent(property.id, isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      for file in property.files {
        try Task.checkCancellation()
        try LockScreenRevisionStore.copyFile(from: file.source, to: directory.appendingPathComponent(file.name))
      }
    }
  }

  /// Points each planned property of `payload` at its copy under `published`: a `file` property at
  /// its one file and a `directory` property at the folder, exactly as the renderer already expects on
  /// the desktop side. A web page's decorated property keeps its decoration and takes the copy's URL
  /// as its value.
  func point(_ payload: inout [String: Any], at published: URL, web: Bool) {
    for property in properties {
      let directory = published.appendingPathComponent(property.id, isDirectory: true)
      let target = property.isFile ? directory.appendingPathComponent(property.files[0].name) : directory
      if web, var decorated = payload[property.id] as? [String: Any] {
        decorated["value"] = target.absoluteString
        payload[property.id] = decorated
      } else {
        payload[property.id] = target.path
      }
    }
  }
}
