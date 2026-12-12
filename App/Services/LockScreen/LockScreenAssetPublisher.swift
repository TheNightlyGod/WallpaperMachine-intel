import CryptoKit
import Foundation

/// Stages the committed wallpapers into the exchange and builds the configuration that names them.
///
/// Each kind of project stages what it reads: a scene its project, its shared assets and its saved
/// script storage; a video its project, with the clip retagged when a retag makes it playable, and
/// its image filter; a web page its project with the files its properties import. It runs
/// detached, off the main actor, so everything it holds is a value.
struct LockScreenAssetPublisher {
  /// A published configuration, plus the revisions staged for it: the caller collects the rest.
  struct Prepared: Sendable {
    var configuration: LockScreenConfiguration
    var revisions: LockScreenRevisionStore
  }

  /// The managed user-asset store's root and the folder of scenes' saved script storage.
  private let userAssets: URL
  private let sceneStorage: URL
  private var revisions: LockScreenRevisionStore

  static func prepare(
    inputs: [LockScreenPublishInput], exchange: URL, userAssets: URL, sceneStorage: URL
  ) throws -> Prepared {
    var publisher = LockScreenAssetPublisher(
      userAssets: userAssets, sceneStorage: sceneStorage,
      revisions: LockScreenRevisionStore(exchange: exchange))
    var scenes: [LockScreenContent: [LockScreenScene]] = [:]
    for input in inputs {
      try Task.checkCancellation()
      let project = try LockScreenProject(input: input)
      let scene: LockScreenScene
      switch project.kind {
      case .scene: scene = try publisher.stageScene(input, from: project.folder)
      case .video(let file): scene = try publisher.stageVideo(input, from: project.folder, playing: file)
      case .web(let entry): scene = try publisher.stageWeb(input, from: project.folder, entry: entry)
      }
      scenes[input.content, default: []].append(scene)
    }
    var configuration = LockScreenConfiguration(scenes: scenes[.desktop] ?? [])
    configuration.lockScreenScenes = scenes[.lockScreen]
    configuration.screenSaverScenes = scenes[.screenSaver]
    return Prepared(configuration: configuration, revisions: publisher.revisions)
  }

  /// A scene, with its shared assets, its quality and, when it follows the desktop, the desktop
  /// assignment its layer choices come from.
  private mutating func stageScene(
    _ input: LockScreenPublishInput, from folder: URL
  ) throws -> LockScreenScene {
    let project = try revisions.snapshot(folder)
    let assets = try revisions.snapshot(URL(fileURLWithPath: input.assetsPath, isDirectory: true))
    var scene = Self.scene(
      input, project: project, assets: assets, properties: try publishUserAssets(input, web: false))
    // A scene's saved script storage is copied as it is now; the lock screen never writes it
    // and is not republished when a script writes (plan decision I3).
    let storage = sceneStorage.appendingPathComponent(input.wallpaperID, isDirectory: true)
    if let saved = try? FileManager.default.contentsOfDirectory(atPath: storage.path),
      saved.contains(where: { $0.hasSuffix(".json") })
    {
      scene.sceneStoragePath = try revisions.snapshot(storage)
      scene.sceneStorageScreenKey = SceneStorageKey.screenKey(
        uuid: input.displayUUID, displayID: input.displayID)
    }
    scene.framing = input.framing
    scene.engineOptions = input.engineOptions
    scene.sceneQuality = input.sceneQuality
    scene.mediaIntegrationEnabled = input.mediaIntegrationEnabled
    scene.audioResponseEnabled = input.audioResponseEnabled
    scene.renderScale = LockScreenScene.clampedRenderScale(input.renderScale)
    if input.followsDesktop { scene.desktopLayerStateWallpaperID = input.wallpaperID }
    return scene
  }

  /// A plain video, playing `file` from its project, with its image filter and border.
  private mutating func stageVideo(
    _ input: LockScreenPublishInput, from folder: URL, playing file: String?
  ) throws -> LockScreenScene {
    let project = try revisions.snapshot(folder, retagging: file)
    // Video rendering does not consume shared scene assets.
    var scene = Self.scene(
      input, project: project, assets: project, properties: try publishUserAssets(input, web: false))
    // A video's image filter is published with it: the extension cannot read the shared
    // assets, which only scenes snapshot.
    if let filter = input.engineOptions?.imageFilter, !filter.isEmpty,
      input.engineOptions?.isFilterIdentity == false
    {
      let filters = URL(fileURLWithPath: input.assetsPath, isDirectory: true)
        .appendingPathComponent("materials/lut", isDirectory: true)
      if FileManager.default.fileExists(atPath: filters.appendingPathComponent(filter + ".tex").path) {
        scene.lutFile = try revisions.snapshot(filters) + "/" + filter + ".tex"
      }
    }
    scene.framing = input.framing
    scene.plainVideo = true
    scene.nativeVideoFile = file
    scene.engineOptions = input.engineOptions
    scene.borderColor = input.borderColor
    scene.mediaIntegrationEnabled = false
    scene.audioResponseEnabled = false
    return scene
  }

  /// A web page opening `entry`, in its interface language. It fills its window, so it has no
  /// position to carry.
  private mutating func stageWeb(
    _ input: LockScreenPublishInput, from folder: URL, entry: String
  ) throws -> LockScreenScene {
    let page = try revisions.snapshot(folder)
    let properties = try publishUserAssets(input, web: true)
    let (project, imported) = try isolateImports(of: page, properties: properties)
    var scene = Self.scene(input, project: project, assets: project, properties: imported)
    scene.webEntryFile = entry
    scene.mediaIntegrationEnabled = input.mediaIntegrationEnabled
    scene.audioResponseEnabled = input.audioResponseEnabled
    scene.renderScale = LockScreenScene.clampedRenderScale(input.renderScale)
    scene.language = input.language
    return scene
  }

  /// What every kind of project publishes: the project in the revision `project`, the shared assets
  /// it reads in `assets` and its properties.
  private static func scene(
    _ input: LockScreenPublishInput, project: String, assets: String, properties: String?
  ) -> LockScreenScene {
    LockScreenScene(
      displayID: input.displayID, title: input.title,
      projectPath: project + "/project.json", assetsPath: assets, previewPath: nil,
      fps: input.fps, scalingMode: input.scalingMode, scalingFactor: input.scalingFactor,
      propertiesJSON: properties, paused: input.paused)
  }

  /// Copies the managed user assets this wallpaper actually references into the
  /// exchange directory and rewrites the property values to point at the copy.
  ///
  /// The copy goes through the same fingerprint-and-atomic-move path as the project
  /// payload, so an unchanged selection is recognised and nothing is copied again on
  /// the next status update.
  ///
  /// Returns the property payload the extension should receive, unchanged when the
  /// wallpaper references no managed asset.
  private mutating func publishUserAssets(
    _ input: LockScreenPublishInput, web: Bool
  ) throws -> String? {
    guard let json = input.propertiesJSON, !input.wallpaperID.isEmpty else {
      return input.propertiesJSON
    }
    let store = ManagedUserAssetStore(root: userAssets)
    let manifest = try store.manifest(wallpaperId: input.wallpaperID)
    guard !manifest.properties.isEmpty,
      let data = json.data(using: .utf8),
      var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let assets = try LockScreenUserAssets(manifest: manifest, referencedBy: root, in: store)
    else { return input.propertiesJSON }
    let published = try revisions.stage(assets.revision, fill: assets.copy(into:))
    assets.point(&root, at: published, web: web)
    guard let encoded = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    else { return input.propertiesJSON }
    return String(data: encoded, encoding: .utf8)
  }

  /// WebKit's read grant covers exactly this project and its referenced imports,
  /// never another display's revision or private renderer assets. Every property that points at
  /// another revision is copied into a revision of the page under `.mwe-native-assets/<index>`,
  /// named for the page's revision and its properties, and points there instead.
  private mutating func isolateImports(
    of page: String, properties: String?
  ) throws -> (String, String?) {
    guard let properties,
      var values = try JSONSerialization.jsonObject(with: Data(properties.utf8)) as? [String: [String: Any]]
    else { return (page, properties) }
    let exchange = revisions.exchange
    let project = exchange.appendingPathComponent(page, isDirectory: true)
    let imports = values.keys.sorted().compactMap { key -> (key: String, source: URL, directory: Bool)? in
      guard let property = values[key], let type = property["type"] as? String,
        type == "file" || type == "directory", let value = property["value"] as? String,
        let url = URL(string: value), url.isFileURL,
        url.path.hasPrefix(exchange.path + "/revisions/"),
        !url.path.hasPrefix(project.path + "/")
      else { return nil }
      return (key, url, type == "directory")
    }
    guard !imports.isEmpty else { return (page, properties) }
    let paths = imports.indices.map { index in
      ".mwe-native-assets/\(index)" + (imports[index].directory ? "" : "/" + imports[index].source.lastPathComponent)
    }
    let hash = SHA256.hash(data: Data((page + "\u{0}" + properties).utf8))
      .map { String(format: "%02x", $0) }.joined()
    let relative = "revisions/" + hash
    let destination = try revisions.stage(relative) { pending in
      try LockScreenRevisionStore.copyTree(project, to: pending)
      for (imported, path) in zip(imports, paths) {
        let target = pending.appendingPathComponent(path, isDirectory: imported.directory)
        if imported.directory {
          try LockScreenRevisionStore.copyTree(imported.source, to: target)
        } else {
          try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
          try LockScreenRevisionStore.copyFile(from: imported.source, to: target)
        }
      }
    }
    for (imported, path) in zip(imports, paths) {
      values[imported.key]?["value"] =
        destination.appendingPathComponent(path, isDirectory: imported.directory).absoluteString
    }
    let data = try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
    return (relative, String(decoding: data, as: UTF8.self))
  }
}
