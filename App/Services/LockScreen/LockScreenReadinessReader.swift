import Foundation

/// Reads what the extension writes back into the exchange: each display's acknowledgement of a
/// revision and the extension's own status. A wait for an activation's first frames polls both.
@MainActor
struct LockScreenReadinessReader {
  /// No first frame came before the wait for it ended.
  struct RendererUnavailable: LocalizedError {
    var errorDescription: String? {
      String(localized: "macOS did not load the lock-screen renderer. The original wallpaper has been restored. Check for another wallpaper app or a conflicting system-wide wallpaper selection.")
    }
  }

  let exchange: URL
  let expectedExtensionBundle: URL
  let runningExtensionBundles: () -> [URL]
  /// How long a wait for first frames lasts.
  let readinessTimeout: TimeInterval

  /// What the extension wrote about `revision` on `displayID` for `content`: the content's own
  /// file, else the older one without a content, and only when it names all three.
  func readiness(
    displayID: UInt32, revision: String, content: LockScreenContent = .desktop
  ) -> LockScreenReadiness? {
    let file = exchange.appendingPathComponent(LockScreenReadiness.fileName(displayID: displayID, content: content))
    let legacy = exchange.appendingPathComponent(LockScreenReadiness.fileName(displayID: displayID))
    guard let data = (try? Data(contentsOf: file)) ?? (try? Data(contentsOf: legacy)),
      let state = try? JSONDecoder().decode(LockScreenReadiness.self, from: data),
      state.revision == revision, state.displayID == displayID,
      state.content == nil || state.content == content
    else { return nil }
    return state
  }

  /// The acknowledgements of `revision` on `displayID`: the desktop's, then the lock screen's.
  func acknowledgements(displayID: UInt32, revision: String) -> [LockScreenReadiness] {
    [LockScreenContent.desktop, .lockScreen].compactMap {
      readiness(displayID: displayID, revision: revision, content: $0)
    }
  }

  /// Throws what failed for `configuration`: the extension's own failure, else the first error a
  /// display reported in an acknowledgement no `retiring` process wrote.
  func checkFailures(_ configuration: LockScreenConfiguration, retiring: Set<Int32>) throws {
    try checkExtensionFailure(configuration)
    for content in [LockScreenContent.desktop, .lockScreen, .screenSaver] {
      for scene in configuration.scenes(for: content) {
        if let state = readiness(displayID: scene.displayID, revision: configuration.revision, content: content),
          !retiring.contains(state.processID ?? 0), let error = state.error
        {
          throw LockScreenWallpaperFailure(message: error)
        }
      }
    }
  }

  /// Waits until `deadline` for every lock-screen display of `configuration` to acknowledge a
  /// frame from a process that is not `retiring`, and returns the notes the displays are held
  /// with. Throws the first failure reported, or after the deadline why no frame came: another
  /// copy of the extension running, else the renderer not loading.
  func awaitFrames(
    _ configuration: LockScreenConfiguration, until deadline: Date, retiring: Set<Int32>
  ) async throws -> [UInt32: String] {
    while Date() < deadline {
      try Task.checkCancellation()
      try checkExtensionFailure(configuration)
      if let noted = try frames(of: configuration, retiring: retiring) { return noted }
      try await Task.sleep(for: .milliseconds(100))
    }
    try Task.checkCancellation()
    try checkExtensionFailure(configuration)
    let expected = expectedExtensionBundle.resolvingSymlinksInPath().standardizedFileURL
    if let other = runningExtensionBundles().first(where: {
      !FileLocation.isSame($0, expected)
    }) {
      AppLog.error(
        "Native extension timeout: running bundle=\(other.path), expected=\(expected.path), "
          + "waited \(waited(until: deadline)) s")
      throw LockScreenWallpaperFailure(
        message: LockScreenExtensionDiagnostics.differentCopyMessage, reason: .differentExtensionCopy)
    }
    AppLog.error("Native lock screen: no first frame acknowledged after \(waited(until: deadline)) s")
    throw RendererUnavailable()
  }

  /// One look at the acknowledgements of `configuration`'s lock-screen displays, those of
  /// `retiring` processes aside: the notes the displays are held with once every display has
  /// acknowledged, nil while one has not. An acknowledgement's error throws.
  func frames(of configuration: LockScreenConfiguration, retiring: Set<Int32>) throws -> [UInt32: String]? {
    var ready = true
    var noted: [UInt32: String] = [:]
    for scene in configuration.scenes(for: .lockScreen) {
      let states = acknowledgements(displayID: scene.displayID, revision: configuration.revision)
        .filter { !retiring.contains($0.processID ?? 0) }
      ready = ready && !states.isEmpty
      for state in states {
        if let error = state.error { throw LockScreenWallpaperFailure(message: error) }
        if let held = state.held { noted[scene.displayID] = held }
      }
    }
    return ready ? noted : nil
  }

  /// Seconds since the wait that ends at `deadline` began, which includes the time an interrupted
  /// wait already spent: a wait ends `readinessTimeout` after it began, whichever refresh resumes it.
  func waited(until deadline: Date) -> String {
    let began = deadline.addingTimeInterval(-readinessTimeout)
    return LockScreenFirstFrameTiming.seconds(.seconds(max(0, Date().timeIntervalSince(began))))
  }

  private func checkExtensionFailure(_ configuration: LockScreenConfiguration) throws {
    guard let data = try? Data(contentsOf: exchange.appendingPathComponent(LockScreenExtensionStatus.fileName)),
      let status = try? JSONDecoder().decode(LockScreenExtensionStatus.self, from: data),
      let failure = LockScreenExtensionDiagnostics.failure(
        status: status, revision: configuration.revision, expectedBundle: expectedExtensionBundle)
    else { return }
    AppLog.error("Native extension: bundle=\(status.bundlePath) configurationVersion=\(status.supportedVersion) error=\(status.error ?? "none")")
    throw failure
  }
}
