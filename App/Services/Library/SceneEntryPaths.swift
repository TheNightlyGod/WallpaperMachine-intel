import Foundation

/// The files a scene's declared entry resolves to. The renderer replaces the entry's extension
/// with `pkg` for the package and with `json` for the scene description, so `scene.json` resolves
/// to `scene.pkg` and `scene.json`, and an entry without an extension such as `main` resolves to
/// `main.pkg` and `main.json`. A manifest without an entry means `scene.json`, as it does there.
///
/// Import, playback preflight, live preview and the compatibility check all read a scene the way
/// the renderer does through this, so a wallpaper one of them accepts is not rejected by another
/// for naming its entry differently from the files it actually ships. They ask for the files in
/// the project's folder (`resolved(for:in:)`), where the project's own manifest is never the
/// scene description.
enum SceneEntryPaths {
  static let defaultEntry = "scene.json"

  /// The entry's package and scene description, relative to the project folder.
  ///
  /// The extension is whatever follows the last dot of the entry's file name, unless that dot
  /// begins the name, and the rest of the entry is kept as written: that is all the renderer's
  /// own extension replacement does. Foundation's path extension refuses a space, a trailing dot
  /// or a text-direction mark and drops a trailing slash, so it names files the renderer never
  /// opens.
  static func resolved(for entry: String) -> (package: String, description: String) {
    let declared = (entry.isEmpty ? defaultEntry : entry).unicodeScalars
    let name = declared[(declared.lastIndex(of: "/").map(declared.index(after:)) ?? declared.startIndex)...]
    var stem = declared[...]
    if let dot = name.lastIndex(of: "."), dot != name.startIndex { stem = declared[..<dot] }
    return (String(stem) + ".pkg", String(stem) + ".json")
  }

  /// The entry's package and scene description in the project's `folder`. There is no description
  /// when it is the project's own manifest: an entry called `project` (`project.exe`,
  /// `project.json`) resolves to `project.json`, the file the project is described in, which the
  /// renderer would read as the scene and load nothing from. Only a package stands for such an
  /// entry.
  static func resolved(for entry: String, in folder: URL) -> (package: String, description: String?) {
    let paths = resolved(for: entry)
    return (paths.package, isManifest(paths.description, in: folder) ? nil : paths.description)
  }

  /// Whether `path` in `folder` is the file the project's manifest is read from. The file system
  /// says so, not the spelling: `Project.json` is that file on a volume that ignores case, and
  /// `project.json` in a folder below never is.
  private static func isManifest(_ path: String, in folder: URL) -> Bool {
    var manifest = stat(), candidate = stat()
    guard stat(folder.appendingPathComponent("project.json").path, &manifest) == 0,
          stat(folder.appendingPathComponent(path).path, &candidate) == 0 else { return false }
    return manifest.st_dev == candidate.st_dev && manifest.st_ino == candidate.st_ino
  }
}
