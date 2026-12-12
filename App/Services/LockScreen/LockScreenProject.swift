import Foundation

/// The project a committed wallpaper publishes, checked before anything of it is staged.
///
/// The checks run in a fixed order, and the first that fails is the error the lock screen reports:
/// absolute paths, a project file named `project.json`, a file that reads, JSON, an object that declares
/// a type, a type the native provider presents (read without regard to case) and, for a web page,
/// an entry that is a readable file inside the project.
struct LockScreenProject: Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    case scene
    /// A plain video and its clip: the project's `file` when it names a regular file, not a link,
    /// inside the project folder. Anything else is nil, and the extension holds that video and
    /// reports that the clip is missing.
    case video(file: String?)
    /// A web page and the entry file it names, relative to the project.
    case web(entry: String)
  }

  /// The folder that holds `project.json`.
  let folder: URL
  let kind: Kind

  init(input: LockScreenPublishInput) throws {
    guard input.projectPath.hasPrefix("/"), input.assetsPath.hasPrefix("/") else {
      throw LockScreenWallpaperFailure(
        message: String(localized: "The committed wallpaper contains a non-absolute source path."))
    }
    let project = URL(fileURLWithPath: input.projectPath)
    guard project.lastPathComponent == "project.json" else {
      throw LockScreenWallpaperFailure(
        message: String(localized: "The committed wallpaper does not reference project.json."))
    }
    let folder = project.deletingLastPathComponent()
    let data = try Data(contentsOf: project)
    guard let metadata = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let type = metadata["type"] as? String
    else {
      throw LockScreenWallpaperFailure(
        message: String(localized: "The committed wallpaper does not declare a project type."))
    }
    switch type.lowercased() {
    case "scene": kind = .scene
    case "video": kind = .video(file: Self.nativeVideoMedia(in: folder, metadata: metadata))
    case "web": kind = .web(entry: try Self.webEntry(in: folder, metadata: metadata))
    default:
      throw LockScreenWallpaperFailure(
        message: String(localized: "This wallpaper type cannot be presented by the native wallpaper provider."))
    }
    self.folder = folder
  }

  /// The media file of a video project the extension may open natively: the project's `file`
  /// when it names a regular file, not a link, inside the project folder. Anything else is nil,
  /// and the extension holds that video and reports that the clip is missing.
  private static func nativeVideoMedia(in project: URL, metadata: [String: Any]) -> String? {
    guard let file = metadata["file"] as? String, !file.isEmpty, !file.hasPrefix("/") else {
      return nil
    }
    let parts = file.split(separator: "/", omittingEmptySubsequences: false)
    guard !parts.contains(".."), !parts.contains("."), !parts.contains("") else { return nil }
    let url = project.appendingPathComponent(file)
    guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
      values.isRegularFile == true, values.isSymbolicLink != true
    else { return nil }
    return file
  }

  /// The entry a web project names, when it is a readable regular file inside the project.
  private static func webEntry(in folder: URL, metadata: [String: Any]) throws -> String {
    guard let file = metadata["file"] as? String,
      let entry = WebWallpaperProtocol.canonicalEntryURL(projectURL: folder, entryFile: file),
      FileManager.default.isReadableFile(atPath: entry.path),
      try entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
    else {
      throw LockScreenWallpaperFailure(
        message: String(localized: "The web wallpaper entry must be a readable file inside its project."))
    }
    return file
  }
}
