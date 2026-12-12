import CryptoKit
import Darwin
import Foundation

/// The exchange's `revisions/` folder: the immutable trees the extension reads, each named for what
/// it was staged from, so a source that has not changed is recognised without reading a byte and is
/// never copied again. Copies never follow symlinks out of a project.
///
/// A revision is built in a `.pending-<uuid>` tree and moved into place only once it is complete, so
/// neither the extension nor collection ever sees part of one. The store remembers every revision a
/// publication staged or found staged already, and collection keeps exactly those.
struct LockScreenRevisionStore: Sendable {
  /// One file or folder of a source tree, named by its path relative to the tree.
  struct Item: Equatable, Sendable {
    static let keys: Set<URLResourceKey> = [
      .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
      .fileSizeKey, .contentModificationDateKey,
    ]

    var relative: String
    var directory: Bool
    var size: Int
    var modified: Date

    /// The item enumeration found at `file`, `level` folders below `source`: a regular file or a
    /// folder, never a link or a special file.
    init(_ file: URL, level: Int, in source: URL) throws {
      let values = try file.resourceValues(forKeys: Self.keys)
      guard values.isSymbolicLink != true,
        values.isDirectory == true || values.isRegularFile == true
      else {
        throw LockScreenWallpaperFailure(
          message: String(localized: "Native wallpaper assets cannot contain symbolic links or special files: \(file.path)")
        )
      }
      // Enumeration may resolve an ancestor alias differently from source.path.
      // Depth identifies the relative suffix without copying path-component arrays.
      let path = file.path
      var relativeStart = path.endIndex
      for _ in 0..<level {
        guard let separator = path[..<relativeStart].lastIndex(of: "/") else {
          throw LockScreenWallpaperFailure(
            message: String(localized: "Cannot enumerate wallpaper assets: \(source.path)"))
        }
        relativeStart = separator
      }
      relative = String(path[path.index(after: relativeStart)...])
      directory = values.isDirectory == true
      size = values.fileSize ?? 0
      modified = values.contentModificationDate ?? .distantPast
    }
  }

  /// The exchange directory.
  let exchange: URL
  /// Every revision this publication staged or found staged already.
  private(set) var staged: Set<String> = []
  /// The revision each source folder was staged as, by its standardized path.
  private var snapshots: [String: String] = [:]

  init(exchange: URL) {
    self.exchange = exchange
  }

  /// The revision `relative` in the exchange, staged by `fill` when it is not there yet: `fill` builds
  /// it in a pending tree, which is moved into place once complete and removed when anything fails.
  /// Either way, it is a revision this publication keeps.
  @discardableResult
  mutating func stage(_ relative: String, fill: (URL) throws -> Void) throws -> URL {
    let destination = exchange.appendingPathComponent(relative, isDirectory: true)
    let manager = FileManager.default
    if !manager.fileExists(atPath: destination.path) {
      let revisions = exchange.appendingPathComponent("revisions", isDirectory: true)
      try manager.createDirectory(at: revisions, withIntermediateDirectories: true)
      let pending = revisions.appendingPathComponent(
        ".pending-\(UUID().uuidString)", isDirectory: true)
      try manager.createDirectory(at: pending, withIntermediateDirectories: false)
      defer { try? manager.removeItem(at: pending) }
      try fill(pending)
      try Task.checkCancellation()
      try manager.moveItem(at: pending, to: destination)
    }
    staged.insert(relative)
    return destination
  }

  /// The revision a copy of the folder `source` is staged as, named for the folder's path and the
  /// path, kind, size and modification time of every item in it. A folder staged once is that
  /// revision for the rest of the publication.
  ///
  /// `media` names the clip of a video project. When it is HEVC tagged `hev1` that a retag makes
  /// playable (`HevcSampleEntryRetag`), its copy in the revision is retagged `hvc1`, as the desktop
  /// plays it from a retagged copy: the extension plays the revision, and the file in the library is
  /// never written. Such a revision has a fingerprint of its own, so one staged before is not reused.
  mutating func snapshot(_ source: URL, retagging media: String? = nil) throws -> String {
    let source = source.standardizedFileURL
    if let existing = snapshots[source.path] { return existing }
    let items = try Self.inventory(source)
    var retag: (file: String, plan: HevcSampleEntryRetag.Plan)?
    if let media,
      case let .retag(plan)? = try? HevcSampleEntryRetag.inspect(url: source.appendingPathComponent(media))
    {
      retag = (media, plan)
    }
    let fingerprint = Self.digest(source: source, items: items, retagged: retag != nil)
    let relative = "revisions/\(fingerprint)"
    try stage(relative) { pending in
      try Self.copy(items, from: source, to: pending)
      if let retag {
        do {
          try HevcSampleEntryRetag.apply(retag.plan, to: pending.appendingPathComponent(retag.file))
        } catch {
          // The plan was read from the project's file, so a copy it does not fit is a changed file.
          throw LockScreenWallpaperFailure(
            message:
              String(localized: "Wallpaper assets changed while preparing native playback. Retry after the download or edit finishes.")
          )
        }
      }
      guard Self.digest(source: source, items: try Self.inventory(source), retagged: retag != nil) == fingerprint else {
        throw LockScreenWallpaperFailure(
          message:
            String(localized: "Wallpaper assets changed while preparing native playback. Retry after the download or edit finishes.")
        )
      }
    }
    snapshots[source.path] = relative
    return relative
  }

  /// Removes the revision trees this publication did not stage.
  ///
  /// Nothing collected this before, so every asset revision the user ever activated
  /// stayed there for good. Only the revisions this store staged or found are kept,
  /// and only complete fingerprint directories are candidates: a `.pending-` tree
  /// belongs to a publish that is still running.
  func collectGarbage() {
    let manager = FileManager.default
    let revisions = exchange.appendingPathComponent("revisions", isDirectory: true)
    guard let entries = try? manager.contentsOfDirectory(
      at: revisions, includingPropertiesForKeys: [.isDirectoryKey], options: []) else { return }
    let live = Set(staged.map { URL(fileURLWithPath: $0).lastPathComponent })
    for entry in entries {
      let name = entry.lastPathComponent
      guard !name.hasPrefix("."), !live.contains(name) else { continue }
      guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
        continue
      }
      do {
        try manager.removeItem(at: entry)
      } catch {
        AppLog.warn("lock screen: could not remove unused revision \(name): \(error.localizedDescription)")
      }
    }
  }

  /// Every file and folder in `source`, in path order. A source that is not a real folder, or that
  /// holds a link or a special file, is refused.
  static func inventory(_ source: URL) throws -> [Item] {
    let root = try source.resourceValues(forKeys: Item.keys)
    guard root.isDirectory == true, root.isSymbolicLink != true else {
      throw LockScreenWallpaperFailure(
        message: String(localized: "The wallpaper asset source must be a real directory: \(source.path)"))
    }
    var enumerationError: Error?
    guard
      let enumerator = FileManager.default.enumerator(
        at: source, includingPropertiesForKeys: Array(Item.keys),
        errorHandler: { _, error in
          enumerationError = error
          return false
        })
    else {
      throw LockScreenWallpaperFailure(message: String(localized: "Cannot enumerate wallpaper assets: \(source.path)"))
    }
    var result: [Item] = []
    for case let file as URL in enumerator {
      try Task.checkCancellation()
      result.append(try Item(file, level: enumerator.level, in: source))
    }
    if let enumerationError { throw enumerationError }
    return result.sorted { $0.relative < $1.relative }
  }

  /// Copies the tree at `source` to `destination`.
  static func copyTree(_ source: URL, to destination: URL) throws {
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    try copy(inventory(source), from: source, to: destination)
  }

  /// Copies one file. APFS clones isolate writes without duplicating large files; a chunked fallback
  /// keeps cancellation responsive.
  static func copyFile(from source: URL, to destination: URL) throws {
    if clonefile(source.path, destination.path, 0) == 0 { return }
    guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
      throw LockScreenWallpaperFailure(
        message: String(localized: "Cannot create native wallpaper asset: \(destination.path)"))
    }
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    let output = try FileHandle(forWritingTo: destination)
    defer { try? output.close() }
    while true {
      try Task.checkCancellation()
      guard let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty else { break }
      try output.write(contentsOf: chunk)
    }
  }

  private static func copy(_ items: [Item], from source: URL, to destination: URL) throws {
    let manager = FileManager.default
    for item in items {
      try Task.checkCancellation()
      let target = destination.appendingPathComponent(item.relative, isDirectory: item.directory)
      if item.directory {
        try manager.createDirectory(at: target, withIntermediateDirectories: true)
      } else {
        try manager.createDirectory(
          at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try copyFile(from: source.appendingPathComponent(item.relative), to: target)
      }
    }
  }

  private static func digest(source: URL, items: [Item], retagged: Bool = false) -> String {
    var hash = SHA256()
    hash.update(data: Data(source.path.utf8))
    if retagged { hash.update(data: Data("\u{0}hvc1-retag".utf8)) }
    for item in items {
      hash.update(
        data: Data(
          "\u{0}\(item.relative)\u{0}\(item.directory)\u{0}\(item.size)\u{0}\(item.modified.timeIntervalSince1970)"
            .utf8))
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }
}
