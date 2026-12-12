import Foundation

/// One committed wallpaper as the service publishes it on one display: where its project and
/// shared assets are, and every setting its published scene carries. An update that resolves the
/// same inputs as the one before publishes nothing new.
struct LockScreenPublishInput: Equatable, Sendable {
  var content: LockScreenContent = .desktop
  var followsDesktop: Bool
  var displayID: UInt32
  var displayUUID: String
  var wallpaperID: String
  var title: String
  var projectPath: String
  var assetsPath: String
  var fps: UInt32
  var scalingMode: Int32
  var scalingFactor: Double
  /// Part of the input, so moving a wallpaper on its display republishes a revision.
  var framing: LockScreenFraming
  var propertiesJSON: String?
  var paused: Bool
  /// Wallpaper Engine's options as saved, the scene quality (scenes) and the scheme-colour
  /// border (videos): what the lock screen shows is the saved look.
  var engineOptions: WallpaperEngineOptions? = nil
  var sceneQuality: SceneQualitySettings? = nil
  var borderColor: [Double]? = nil
  var mediaIntegrationEnabled: Bool = false
  var audioResponseEnabled: Bool = false
  var renderScale: Double = 1.0
  var language: String = "en-us"
}

extension LockScreenPublishInput {
  /// The input that publishes the bridge's `record` as `content` on the display `displayUUID`
  /// names: every setting the scene carries, in the units the published scene uses, at the default
  /// render scale and language.
  init(record: BridgeLockScreenScene, content: LockScreenContent, followsDesktop: Bool, displayUUID: String) {
    self.init(
      content: content,
      followsDesktop: followsDesktop,
      displayID: record.displayId,
      displayUUID: displayUUID,
      wallpaperID: record.wallpaperId, title: record.title,
      projectPath: record.projectPath, assetsPath: record.assetsPath, fps: record.fps,
      scalingMode: record.scalingMode.rendererValue, scalingFactor: record.scalingFactor,
      framing: LockScreenFraming(panX: record.framing.panX, panY: record.framing.panY),
      propertiesJSON: record.propertiesJson, paused: record.paused,
      engineOptions: record.engineOptions.map(WallpaperEngineOptions.init),
      sceneQuality: record.sceneQuality.map(SceneQualitySettings.init),
      borderColor: record.borderColor.map { [Double($0.red), Double($0.green), Double($0.blue)] },
      mediaIntegrationEnabled: record.mediaIntegrationEnabled,
      audioResponseEnabled: record.audioResponseEnabled)
  }
}
