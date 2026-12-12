import AppKit
import Darwin
import Observation

@MainActor
@Observable
final class LockScreenWallpaperService {
  private(set) var isEnabled = false
  private(set) var isRequested = false
  private(set) var isChangingSettings = false
  var isBusy: Bool { work != nil }
  private(set) var status = String(localized: "Off")
  private(set) var errorMessage: String?
  private(set) var screenSaverRequested = false
  private(set) var screenSaverEnabled = false
  private(set) var screenSaverStatus = String(localized: "Off")
  private(set) var screenSaverError: String?
  private(set) var lockScreenWallpaperID: String?
  private(set) var screenSaverWallpaperID: String?
  private(set) var lockScreenSources = LockScreenModeSources()
  private(set) var screenSaverSources = LockScreenModeSources()
  var anyRequested: Bool { isRequested || screenSaverRequested }

  func desktopLayerStateWallpaperID(for request: LockScreenSceneLayerRequest) -> String? {
    guard (request.content == .lockScreen && isRequested) || (request.content == .screenSaver && screenSaverRequested),
      let published = ledger.published, published.revision == request.revision else { return nil }
    return published.scene(for: request.content, displayID: request.displayID)?.desktopLayerStateWallpaperID
  }
  var canRefreshAutomatically: Bool {
    (isRequested && errorMessage == nil) || (screenSaverRequested && screenSaverError == nil)
  }
  /// Whether the native provider has the desktop picture, or an animated lock screen is on its way
  /// to taking it. Poster sync then stays out of the way; a screen saver chosen on its own and a
  /// lock screen that failed to start and restored its selection leave the picture to the posters.
  var claimsDesktopPicture: Bool {
    ownsDesktopProvider || (isRequested && canRefreshAutomatically && errorMessage == nil)
  }
  /// Whether the choice to write the desktop picture is not the user's to make right now: from the
  /// moment the lock screen is asked for until it has handed the desktop back, even when it failed.
  var locksDesktopPictureChoice: Bool { isRequested || ownsDesktopProvider }
  @ObservationIgnored var beforeActivation: (() async throws -> Void)?
  @ObservationIgnored var afterDeactivation: (() throws -> Void)?
  @ObservationIgnored var onAvailabilityChanged: (() -> Void)?

  private static let preference = "WallpaperMachineAnimateLockScreen"
  private static let screenSaverPreference = "WallpaperMachineUseWallpaperAsScreenSaver"
  private static let lockScreenWallpaperPreference = "WallpaperMachineLockScreenWallpaperID"
  private static let screenSaverWallpaperPreference = "WallpaperMachineScreenSaverWallpaperID"
  nonisolated static let lockScreenSourcesPreference = "WallpaperMachine.lockScreenSources"
  nonisolated static let screenSaverSourcesPreference = "WallpaperMachine.screenSaverSources"
  nonisolated static let screenUnlockedNotification = Notification.Name("com.apple.screenIsUnlocked")
  nonisolated static let screenSaverDidStopNotification = Notification.Name("com.apple.screensaver.didstop")
  /// Settle delay after unlock or screensaver exit before low-priority playlist rotation publishes
  /// to `LockScreenExchange`, keeping unlock animations completely free of I/O or IPC stutter.
  static let defaultRotationSettleDelay: Duration = .seconds(3)
  @ObservationIgnored private let sceneResolver: LockScreenSceneResolver
  @ObservationIgnored private let selection: LockScreenWallpaperSelection
  @ObservationIgnored private let exchange: URL
  @ObservationIgnored private let lockScreenPreferences: LockScreenModePreferences
  @ObservationIgnored private let screenSaverPreferences: LockScreenModePreferences
  @ObservationIgnored private let scheduleMonitor: (@escaping @MainActor () -> Void) -> Timer
  @ObservationIgnored private let displayUUID: (UInt32) -> String?
  @ObservationIgnored private let onlineDisplayIDs: (() -> [UInt32])?
  @ObservationIgnored private let playlistResolver: LockScreenPlaylistResolver?
  @ObservationIgnored private let rotation: LockScreenPlaylistRotation
  @ObservationIgnored private let persistConfiguration: (URL, Data) throws -> Void
  @ObservationIgnored private let notifyConfigurationChanged: () -> Void
  @ObservationIgnored private let prepareExtension: () async throws -> Void
  @ObservationIgnored private let enableExtension: () async throws -> Void
  @ObservationIgnored private let readinessReader: LockScreenReadinessReader
  @ObservationIgnored private let readinessTimeout: TimeInterval
  @ObservationIgnored private var work: Task<Void, Never>?
  @ObservationIgnored private var extensionPreparation: Task<Void, Error>?
  @ObservationIgnored private var copyRecoveryAttempted = false
  /// What the extension said about scenes it holds because Native Metal is the only renderer and could not
  /// draw them (`LockScreenReadiness.held`), by display, for the revision it was read for. The extension
  /// words it in its own language, so it is shown as written. Not a failure: the surface exists and shows
  /// a picture, so the lock screen stays on it and the note rides on the status.
  @ObservationIgnored private var heldNotices: (revision: String, byDisplay: [UInt32: String]) = ("", [:])
  /// The last activation stopped because macOS has the renderer switched off, so a Retry may
  /// switch it on again. Cleared by any other outcome and when nothing is requested any more.
  @ObservationIgnored private var electionRepairOffered = false
  /// A Retry click asked for that repair; the next preparation does it, once.
  @ObservationIgnored private var electionRepairArmed = false
  @ObservationIgnored private var monitor: Timer?
  @ObservationIgnored private var generation: UInt64 = 0
  @ObservationIgnored private var recovered = false
  @ObservationIgnored private var stopping = false
  @ObservationIgnored private(set) var ownsDesktopProvider = false
  @ObservationIgnored private var ledger = LockScreenPublicationLedger()
  @ObservationIgnored private let contentRevision: () -> UInt64
  @ObservationIgnored private let renderScale: @MainActor () -> Double
  @ObservationIgnored private let language: @MainActor () -> String
  @ObservationIgnored private var lockScreenActivationError: String?
  @ObservationIgnored private var lockScreenSourceError: String?
  @ObservationIgnored private var screenSaverSourceError: String?
  @ObservationIgnored private var transientRetry: LockScreenTransientRetry
  @ObservationIgnored private let rendererWatch: LockScreenRendererWatch
  @ObservationIgnored private var rendererFailure: String?
  @ObservationIgnored private let displaysAreAway: () -> Bool

  convenience init(
    bridge: WallpaperBridge, contentRevision: @escaping () -> UInt64 = { 0 },
    renderScale: @escaping @MainActor () -> Double = { 1.0 },
    language: (@MainActor () -> String)? = nil,
    playlistResolver: LockScreenPlaylistResolver? = nil
  ) {
    let registration = LockScreenExtensionRegistration(processes: .live)
    let manifestCache = SmartPlaylistManifestCache(libraryURL: ClientPaths.libraryURL)
    let resolver = playlistResolver ?? LockScreenPlaylistResolver(
      libraryProvider: {
        try await bridge.librarySnapshot().wallpapers.map {
          LockScreenLibraryEntry(id: $0.id, kind: $0.kind, supported: $0.supported)
        }
      },
      manifestTagsProvider: { ids in
        await manifestCache.refresh(ids: ids)
        var result: [String: [String]] = [:]
        for id in ids {
          if let tags = manifestCache.cachedTags(for: id) { result[id] = tags }
        }
        return result
      })
    self.init(
      prepareExtension: { try await registration.prepare() },
      enableExtension: { try await registration.enableExtension() },
      notifyConfigurationChanged: {
        CFNotificationCenterPostNotification(
          CFNotificationCenterGetDarwinNotifyCenter(),
          CFNotificationName(LockScreenConfiguration.changedNotification as CFString), nil, nil, true)
      },
      scenes: { try await bridge.lockScreenScenes() },
      wallpaperScenes: { try await bridge.nativeWallpaperScenes(wallpaperId: $0) },
      selection: LockScreenWallpaperSelection(folder: ClientPaths.lockScreenURL),
      exchange: LockScreenConfiguration.exchangeDirectory,
      onlineDisplayIDs: LockScreenWallpaperService.onlineDisplays,
      playlistResolver: resolver,
      distributedCenter: DistributedNotificationCenter.default(),
      displaysAreAway: LockScreenWallpaperService.displaysAreAway, contentRevision: contentRevision,
      renderScale: renderScale, language: language)
  }

  init(
    prepareExtension: @escaping () async throws -> Void,
    enableExtension: @escaping () async throws -> Void = {},
    notifyConfigurationChanged: @escaping () -> Void,
    scenes: @escaping () async throws -> [BridgeLockScreenScene],
    wallpaperScenes: @escaping (String) async throws -> [BridgeLockScreenScene] = { _ in
      throw CocoaError(.fileReadNoSuchFile)
    },
    selection: LockScreenWallpaperSelection, exchange: URL,
    defaults: UserDefaults = ClientPreferences.defaults,
    scheduleMonitor: @escaping (@escaping @MainActor () -> Void) -> Timer =
      LockScreenWallpaperService.scheduleMonitorTimer,
    displayUUID: @escaping (UInt32) -> String? = LockScreenWallpaperService.onlineDisplayUUID,
    onlineDisplayIDs: (() -> [UInt32])? = nil,
    playlistResolver: LockScreenPlaylistResolver? = nil,
    distributedCenter: NotificationCenter? = nil,
    rotationSettleDelay: Duration = LockScreenWallpaperService.defaultRotationSettleDelay,
    rotationSleep: @escaping @Sendable (Duration) async throws -> Void = {
      try await Task.sleep(for: $0)
    },
    persistConfiguration: @escaping (URL, Data) throws -> Void = { url, data in
      try data.write(to: url, options: .atomic)
    },
    expectedExtensionBundle: URL = Bundle.main.bundleURL.appendingPathComponent(
      "Contents/Extensions/WallpaperMachineExtension.appex"),
    runningExtensionBundles: @escaping () -> [URL] = LockScreenExtensionDiagnostics.runningExtensionBundles,
    readinessTimeout: TimeInterval = 35,
    watchProcessExit: @escaping (Int32, @escaping @MainActor () -> Void) -> () -> Void =
      LockScreenWallpaperService.watchProcessExit,
    // The app passes `displaysAreAway`; a test's displays are never away unless it says so.
    displaysAreAway: @escaping () -> Bool = { false },
    contentRevision: @escaping () -> UInt64 = { 0 },
    renderScale: @escaping @MainActor () -> Double = { 1.0 },
    language: (@MainActor () -> String)? = nil
  ) {
    sceneResolver = LockScreenSceneResolver(
      desktopScenes: scenes, wallpaperScenes: wallpaperScenes, playlists: playlistResolver,
      displayUUID: displayUUID, onlineDisplayIDs: onlineDisplayIDs)
    self.selection = selection
    self.exchange = exchange
    lockScreenPreferences = LockScreenModePreferences(
      defaults: defaults,
      keys: LockScreenModePreferences.Keys(
        requested: Self.preference, sources: Self.lockScreenSourcesPreference,
        wallpaperID: Self.lockScreenWallpaperPreference))
    screenSaverPreferences = LockScreenModePreferences(
      defaults: defaults,
      keys: LockScreenModePreferences.Keys(
        requested: Self.screenSaverPreference, sources: Self.screenSaverSourcesPreference,
        wallpaperID: Self.screenSaverWallpaperPreference))
    let loadedLock = lockScreenPreferences.sources
    let loadedSaver = screenSaverPreferences.sources
    lockScreenSources = loadedLock
    screenSaverSources = loadedSaver
    lockScreenWallpaperID = loadedLock.allDisplays.wallpaperID
    screenSaverWallpaperID = loadedSaver.allDisplays.wallpaperID
    self.scheduleMonitor = scheduleMonitor
    self.displayUUID = displayUUID
    self.onlineDisplayIDs = onlineDisplayIDs
    self.playlistResolver = playlistResolver
    rotation = LockScreenPlaylistRotation(
      center: distributedCenter, unlocked: Self.screenUnlockedNotification,
      screenSaverStopped: Self.screenSaverDidStopNotification,
      settle: { try await rotationSleep(rotationSettleDelay) })
    self.persistConfiguration = persistConfiguration
    self.notifyConfigurationChanged = notifyConfigurationChanged
    self.prepareExtension = prepareExtension
    self.enableExtension = enableExtension
    let readinessReader = LockScreenReadinessReader(
      exchange: exchange, expectedExtensionBundle: expectedExtensionBundle,
      runningExtensionBundles: runningExtensionBundles, readinessTimeout: readinessTimeout)
    self.readinessReader = readinessReader
    self.readinessTimeout = readinessTimeout
    transientRetry = LockScreenTransientRetry(skips: Self.transientRetrySkips)
    rendererWatch = LockScreenRendererWatch(
      reader: readinessReader,
      limits: LockScreenRendererWatch.Limits(
        losses: Self.rendererRecoveryLimit, releases: Self.rendererReleaseLimit, window: Self.rendererRecoveryWindow),
      watchProcessExit: watchProcessExit,
      takeHostRelease: { Self.takeHostRelease(exchange: exchange, processID: $0) })
    self.displaysAreAway = displaysAreAway
    self.contentRevision = contentRevision
    self.renderScale = renderScale
    self.language = language ?? { AppLanguageStore.shared.effective.generalPropertyLanguage }
    rendererWatch.onExit = { [weak self] in self?.rendererExited($0) }
    rotation.onNotification = { [weak self] in self?.schedulePlaylistRotation(lockScreen: $0) }
  }

  nonisolated private static func onlineDisplays() -> [UInt32] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
    return Array(ids.prefix(Int(count)))
  }

  nonisolated private static func onlineDisplayUUID(_ displayID: UInt32) -> String? {
    guard CGDisplayIsOnline(displayID) != 0,
      let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue()
    else { return nil }
    return CFUUIDCreateString(nil, uuid) as String
  }

  /// The session is locked or switched away from (another user has the screens), or no
  /// display is awake. Core Graphics lists no sleeping display as active, so the bridge names
  /// none while they sleep.
  nonisolated static func displaysAreAway() -> Bool {
    let session = WallpaperPresentationAuthority.SessionState.current()
    if session.locked || !session.onConsole { return true }
    var count: UInt32 = 0
    return CGGetActiveDisplayList(0, nil, &count) == .success && count == 0
  }

  nonisolated static func watchProcessExit(_ pid: Int32, _ exited: @escaping @MainActor () -> Void) -> () -> Void {
    // Fires at once for a process that is already gone.
    let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
    source.setEventHandler { MainActor.assumeIsolated { exited() } }
    source.resume()
    return { source.cancel() }
  }

  /// Always recover before either native or PNG providers are allowed to start.
  func start() async throws {
    defer { updateMonitor() }
    isRequested = lockScreenPreferences.isKeptOn
    screenSaverRequested = screenSaverPreferences.isKeptOn
    rotation.start()
    do {
      try await selection.recover()
      recovered = true
      if isRequested { status = String(localized: "Waiting for committed wallpapers…") }
      if screenSaverRequested {
        screenSaverStatus = String(localized: "Waiting for committed wallpapers…")
      }
    } catch {
      errorMessage = error.localizedDescription
      status = String(localized: "Recovery failed — action required")
      if screenSaverRequested {
        screenSaverError = error.localizedDescription
        screenSaverStatus = status
      }
      throw error
    }
  }

  /// Schedules a debounced, low-priority (`.utility`) rotation of any Saved Playlist bound to
  /// `lockScreen` (or screen saver when `false`). Returns immediately on the calling actor so
  /// unlock / screensaver-dismissal never stalls on `LockScreenExchange` publishing.
  func schedulePlaylistRotation(lockScreen: Bool) {
    guard !stopping else { return }
    let requested = lockScreen ? isRequested : screenSaverRequested
    let sources = lockScreen ? lockScreenSources : screenSaverSources
    guard requested, sources.hasAnyPlaylistChoice else { return }
    rotation.schedule(lockScreen: lockScreen) { [weak self] in
      await self?.performDeferredPlaylistRotation(lockScreen: lockScreen)
    }
  }

  private func performDeferredPlaylistRotation(lockScreen: Bool) async {
    guard !stopping, !Task.isCancelled, lockScreen ? isRequested : screenSaverRequested else { return }
    if lockScreen, displaysAreAway() { return }
    let sources = lockScreen ? lockScreenSources : screenSaverSources
    guard sources.hasAnyPlaylistChoice, let resolver = playlistResolver else { return }
    let scopes = LockScreenPlaylistRotation.scopes(LockScreenPlaylistRotation.Facts(
      sources: sources, content: lockScreen ? .lockScreen : .screenSaver, published: ledger.publishedInputs ?? [],
      online: { [onlineDisplayIDs, displayUUID] in onlineDisplayIDs?().compactMap(displayUUID) ?? [] }))
    var advancedAny = false
    for scope in scopes {
      guard !Task.isCancelled else { return }
      do {
        _ = try await resolver.resolveWallpaperID(
          planID: scope.planID, lockScreen: lockScreen, scope: scope.display ?? "all", advance: true)
        guard !Task.isCancelled else { return }
        advancedAny = true
      } catch {
        let display = scope.display.map { " for display \($0)" } ?? ""
        AppLog.warn("Native wallpaper playlist rotation skipped\(display): \(error.localizedDescription)")
      }
    }
    guard advancedAny, !stopping, !Task.isCancelled else { return }
    ledger.forceRepublish = true
    refresh()
  }

  func setEnabled(_ enabled: Bool) {
    guard !stopping else { return }
    isRequested = enabled
    dropRepairOfferIfNothingIsRequested()
    updateMonitor()
    if !enabled {
      rotation.cancel(lockScreen: true)
      lockScreenPreferences.switchOff()
    }
    onAvailabilityChanged?()
    applySettingsChange(retryingLockScreen: true)
  }

  func setScreenSaverEnabled(_ enabled: Bool) {
    guard !stopping else { return }
    resetExtensionPreparation()
    screenSaverRequested = enabled
    dropRepairOfferIfNothingIsRequested()
    updateMonitor()
    if !enabled {
      rotation.cancel(lockScreen: false)
      screenSaverPreferences.switchOff()
    }
    onAvailabilityChanged?()
    applySettingsChange(retryingLockScreen: false)
  }

  func setWallpaper(_ id: String?, lockScreen: Bool) {
    let choice: LockScreenSourceChoice = id.map { .wallpaper($0) } ?? .sameAsDesktop
    setSource(choice, lockScreen: lockScreen, displayUUID: nil)
  }

  func source(lockScreen: Bool, displayUUID: String? = nil) -> LockScreenSourceChoice {
    let sources = lockScreen ? lockScreenSources : screenSaverSources
    guard let displayUUID else { return sources.allDisplays }
    return sources.effectiveChoice(for: displayUUID)
  }

  func usesPerDisplaySources(lockScreen: Bool) -> Bool {
    lockScreen ? lockScreenSources.usesPerDisplay : screenSaverSources.usesPerDisplay
  }

  func setSource(_ choice: LockScreenSourceChoice, lockScreen: Bool, displayUUID: String? = nil) {
    guard !stopping, choice.isValid else { return }
    var sources = lockScreen ? lockScreenSources : screenSaverSources
    if let displayUUID {
      let existingKey = sources.perDisplay.keys.first {
        $0.caseInsensitiveCompare(displayUUID) == .orderedSame
      } ?? displayUUID
      if sources.perDisplay[existingKey] == choice { return }
      sources.perDisplay[existingKey] = choice
      playlistResolver?.clearSlot(lockScreen: lockScreen, scope: displayUUID)
    } else {
      if sources.allDisplays == choice { return }
      sources.allDisplays = choice
      playlistResolver?.clearSlot(lockScreen: lockScreen, scope: "all")
    }
    commitSources(sources, lockScreen: lockScreen)
  }

  func setUsesPerDisplay(_ enabled: Bool, lockScreen: Bool) {
    guard !stopping else { return }
    var sources = lockScreen ? lockScreenSources : screenSaverSources
    guard sources.usesPerDisplay != enabled else { return }
    sources.usesPerDisplay = enabled
    playlistResolver?.clearSlot(lockScreen: lockScreen, scope: nil)
    commitSources(sources, lockScreen: lockScreen)
  }

  func resetSources(lockScreen: Bool) {
    guard !stopping else { return }
    let empty = LockScreenModeSources()
    playlistResolver?.clearSlot(lockScreen: lockScreen, scope: nil)
    let changed = (lockScreen ? lockScreenSources : screenSaverSources) != empty
    if lockScreen {
      lockScreenSources = empty
      lockScreenWallpaperID = nil
      lockScreenPreferences.removeSources()
    } else {
      screenSaverSources = empty
      screenSaverWallpaperID = nil
      screenSaverPreferences.removeSources()
    }
    guard changed, lockScreen ? isRequested : screenSaverRequested else { return }
    ledger.forceRepublish = true
    applySettingsChange(retryingLockScreen: lockScreen)
  }

  private func commitSources(_ sources: LockScreenModeSources, lockScreen: Bool) {
    if lockScreen {
      lockScreenSources = sources
      lockScreenWallpaperID = sources.allDisplays.wallpaperID
      lockScreenPreferences.store(sources)
    } else {
      screenSaverSources = sources
      screenSaverWallpaperID = sources.allDisplays.wallpaperID
      screenSaverPreferences.store(sources)
    }
    guard lockScreen ? isRequested : screenSaverRequested else { return }
    ledger.forceRepublish = true
    applySettingsChange(retryingLockScreen: lockScreen)
  }

  /// A click on the Retry button of the lock-screen row (`lockScreen`) or the screen-saver
  /// row. Only this asks for the election repair: the app switches the renderer back on for a
  /// click on that button, not for the monitor, a snapshot refresh, a relaunch or a switch.
  func retry(lockScreen: Bool) {
    guard !stopping else { return }
    electionRepairArmed = electionRepairOffered
    applySettingsChange(retryingLockScreen: lockScreen)
  }

  private func applySettingsChange(retryingLockScreen: Bool) {
    isChangingSettings = true
    transientRetry.reset()
    rendererWatch.forgetExits()
    rendererFailure = nil
    if retryingLockScreen {
      resetExtensionPreparation()
      // The committed display mapping must survive a retry for disable during wake.
      if lockScreenActivationError != nil { ledger.lastLockScreenRequested = nil }
      lockScreenActivationError = nil
      errorMessage = nil
      transientRetry.runNow()
    }
    refresh()
  }

  /// The offer belongs to a failure shown in a row; with both modes off no row shows one.
  private func dropRepairOfferIfNothingIsRequested() {
    if !anyRequested { electionRepairOffered = false }
  }

  func refresh() {
    guard !stopping else { return }
    if !isBusy && !canRefreshAutomatically { resetExtensionPreparation() }
    generation &+= 1
    let revision = generation
    let previous = work
    previous?.cancel()
    work = Task { [weak self] in
      await previous?.value
      guard let self, !Task.isCancelled, self.generation == revision else { return }
      await self.update(revision: revision)
      guard self.generation == revision else { return }
      self.work = nil
      self.isChangingSettings = false
      self.electionRepairArmed = false
      self.updateMonitor()
    }
  }

  private func updateMonitor() {
    guard canRefreshAutomatically, recovered, !stopping else {
      monitor?.invalidate()
      monitor = nil
      return
    }
    guard monitor == nil else { return }
    monitor = scheduleMonitor { [weak self] in
      guard let self, self.canRefreshAutomatically, !self.stopping, !self.isBusy
      else { return }
      // A transient failure is retried after a growing number of ticks.
      guard self.transientRetry.tick() else { return }
      // The bridge applies battery policy without opening the control panel.
      self.refresh()
    }
  }

  static let monitorInterval: TimeInterval = 2
  /// Monitor ticks skipped before each retry of a transient failure: 2, 4, 8, 16 and 32 s.
  static let transientRetrySkips = [0, 1, 3, 7, 15]
  /// Renderer exits recovered within `rendererRecoveryWindow` before the next one is a failure.
  static let rendererRecoveryLimit = 3
  static let rendererRecoveryWindow: Duration = .seconds(600)
  /// Exits after macOS closed every connection, recovered within the same window before the
  /// next one counts like any other exit. The marker shows the disconnection, not why the
  /// process then ended, so a renderer that keeps dying in that state still reaches the limit.
  static let rendererReleaseLimit = 10

  static func scheduleMonitorTimer(_ callback: @escaping @MainActor () -> Void) -> Timer {
    let timer = Timer.scheduledTimer(withTimeInterval: monitorInterval, repeats: true) { _ in
      MainActor.assumeIsolated { callback() }
    }
    // The tick only reconciles state that has no notification of its own (a battery
    // pause, a new Space, a choice in System Settings), so a check that slides by a
    // second is harmless and lets the system coalesce it with other wakeups.
    timer.tolerance = monitorInterval / 2
    return timer
  }

  func shutdown(restoringDesktop: () async throws -> Void = {}) async throws {
    stopping = true
    updateMonitor()
    rotation.stop()
    rendererWatch.cancel()
    generation &+= 1
    cancelExtensionPreparation()
    work?.cancel()
    await work?.value
    defer {
      work = nil
      isChangingSettings = false
    }
    do {
      try await restoreNativeSelection()
      ownsDesktopProvider = false
      isEnabled = false
      screenSaverEnabled = false
      onAvailabilityChanged?()
      ledger.lastInputs = nil
      // The native journal can restore a poster. Its owner must then
      // restore the user's original after WallpaperAgent has reloaded.
      try await restoringDesktop()
    } catch {
      stopping = false
      errorMessage = error.localizedDescription
      status = String(localized: "Restoration failed — quit cancelled")
      if screenSaverRequested {
        screenSaverError = error.localizedDescription
        screenSaverStatus = status
      }
      throw error
    }
  }

  private func update(revision: UInt64) async {
    let affectedLockScreen = isRequested || ownsDesktopProvider
    let affectedScreenSaver = screenSaverRequested || screenSaverEnabled
    // Publication can select both modes before the first frame lets the ledger remember the
    // update. Capture a disable before this update replaces the manifest, including during that wait.
    var disablingPublishedMode = ledger.disables(lockScreen: isRequested, screenSaver: screenSaverRequested)
    var currentRetryTarget: LockScreenPublishTarget?
    do {
      guard try await beginUpdate() else { return }
      let resolution = try await sceneResolver.resolve {
        LockScreenSceneResolver.Requests(
          lockScreen: isRequested, screenSaver: screenSaverRequested,
          lockScreenSources: lockScreenSources, screenSaverSources: screenSaverSources)
      }
      try Task.checkCancellation()
      guard generation == revision else { return }
      try await adoptSourceErrors(of: resolution, disablingPublishedMode: &disablingPublishedMode)
      guard let inputs = publishInputs(of: resolution) else { return }
      let target = LockScreenPublishTarget(
        inputs: inputs, contentRevision: contentRevision(),
        lockScreenRequested: isRequested, screenSaverRequested: screenSaverRequested)
      currentRetryTarget = target
      guard try await mustStage(target) else { return }
      let prepared = try await stage(inputs)
      try Task.checkCancellation()
      guard generation == revision, anyRequested else { return }
      let staged = LockScreenPublicationLedger.configuration(LockScreenPublicationLedger.ModeFacts(
        staged: prepared.configuration, lockScreen: isRequested && lockScreenActivationError == nil,
        screenSaver: screenSaverRequested, resolution: resolution))
      guard try await registerExtension(before: staged, revision: revision),
        let committed = try await commit(staged, revisions: prepared.revisions, target: target)
      else { return }
      let configuration = try await confirmLockScreen(
        committed, inputs: inputs, disablingPublishedMode: disablingPublishedMode)
      try Task.checkCancellation()
      guard generation == revision, anyRequested else { return }
      settle(configuration, target: target)
    } catch is CancellationError {
      // A newer request owns the next publication; keep the committed surfaces.
    } catch {
      guard generation == revision,
        let failure = await recover(
          from: error, revision: revision, disablingPublishedMode: disablingPublishedMode, target: currentRetryTarget)
      else { return }
      await fail(with: failure, lockScreen: affectedLockScreen, screenSaver: affectedScreenSaver)
    }
  }

  /// What an update does before it resolves any scene: the selection recovers once, a mode
  /// switched off is given back, and a renderer failure reported since the last update fails this
  /// one. False when no mode is wanted any more, once the system wallpapers are restored.
  private func beginUpdate() async throws -> Bool {
    if !recovered {
      try await selection.recover()
      recovered = true
    }
    // A disable must not wait for a waking display to regain its UUID.
    // Use the last committed mapping to relinquish only the disabled mode.
    try await relinquishModes(lockScreen: isRequested, screenSaver: screenSaverRequested)
    guard (isRequested && lockScreenActivationError == nil) || screenSaverRequested else {
      if isChangingSettings {
        status = String(localized: "Restoring system wallpapers…")
        screenSaverStatus = status
      }
      try await deactivate()
      updateStatuses(LockScreenConfiguration(scenes: []))
      return false
    }
    if let failure = rendererFailure {
      rendererFailure = nil
      throw LockScreenWallpaperFailure(message: failure)
    }
    return true
  }

  /// Takes on the errors `resolution` found for each mode's own wallpaper and gives back a
  /// published mode whose wallpaper failed, as one switched off. Such a mode also counts in
  /// `disablingPublishedMode`.
  private func adoptSourceErrors(
    of resolution: LockScreenSceneResolution, disablingPublishedMode: inout Bool
  ) async throws {
    lockScreenSourceError = resolution.lockScreenError
    screenSaverSourceError = resolution.screenSaverError
    disablingPublishedMode = disablingPublishedMode || ledger.disables(
      lockScreen: resolution.lockScreenError == nil, screenSaver: resolution.screenSaverError == nil)
    try await relinquishModes(
      lockScreen: isRequested && resolution.lockScreenError == nil,
      screenSaver: screenSaverRequested && resolution.screenSaverError == nil)
  }

  /// The inputs to publish for `resolution`, sorted, or nil while the last complete mapping has to
  /// stay: a display that showed a scene left while the displays are away, or a display has no
  /// UUID yet.
  private func publishInputs(of resolution: LockScreenSceneResolution) -> [LockScreenPublishInput]? {
    // A display that sleeps or drops off while the Mac is locked or dark is not removed:
    // that would hand its lock screen back to macOS just before the user wakes it. Asked
    // only when a display left: the session's state is a window-server round trip, and
    // the monitor's steady ticks find every display still named.
    let held = LockScreenPublicationLedger.heldDisplays(LockScreenPublicationLedger.TopologyFacts(
      shown: ledger.shownDisplays, publishedInputs: ledger.publishedInputs, resolution: resolution,
      displaysAreAway: displaysAreAway))
    guard held.isEmpty else {
      AppLog.debug(
        "Native wallpaper topology held: display(s) \(held) left while the Mac is locked or its displays sleep")
      return nil
    }
    let currentRenderScale = LockScreenScene.clampedRenderScale(renderScale())
    let currentLanguage = WebWallpaperProtocol.generalLanguage(forTag: language())
    var inputs: [LockScreenPublishInput] = []
    for (content, record) in resolution.scenes {
      guard let uuid = displayUUID(record.displayId) else {
        // Keep the last complete mapping while Core Graphics settles during wake.
        if showsLockScreenProgress, errorMessage == nil {
          status = String(localized: "Waiting for committed wallpapers…")
        }
        if showsScreenSaverProgress, screenSaverError == nil {
          screenSaverStatus = String(localized: "Waiting for committed wallpapers…")
        }
        AppLog.debug("Native wallpaper topology pending: display \(record.displayId) is not online")
        return nil
      }
      let followsDesktop = content == .desktop
        || (content == .lockScreen ? lockScreenSources : screenSaverSources)
          .effectiveChoice(for: uuid) == .sameAsDesktop
      var input = LockScreenPublishInput(
        record: record, content: content, followsDesktop: followsDesktop, displayUUID: uuid)
      input.renderScale = currentRenderScale
      input.language = currentLanguage
      inputs.append(input)
    }
    inputs.sort { ($0.content.rawValue, $0.displayID) < ($1.content.rawValue, $1.displayID) }
    return inputs
  }

  /// Whether `target` has to be staged. Not while the transient retry defers it, not when the
  /// published configuration already shows it, which is applied again, and not when there is
  /// nothing to show, once the system wallpapers are restored.
  private func mustStage(_ target: LockScreenPublishTarget) async throws -> Bool {
    if transientRetry.defers(target) { return false }
    if let published = ledger.steadyPublication(for: target) {
      try readinessReader.checkFailures(published, retiring: rendererWatch.retiring)
      // New Spaces and choices made in System Settings change only the system store.
      // The selection takes over the former and reports the latter, rereading the
      // store only after something wrote it.
      try await applySelection(published, inputs: target.inputs)
      updateStatuses(published)
      return false
    }
    guard !target.inputs.isEmpty else {
      try await deactivate()
      updateStatuses(LockScreenConfiguration(scenes: []))
      return false
    }
    return true
  }

  private var showsLockScreenProgress: Bool {
    isRequested && (isChangingSettings || (!isEnabled && errorMessage == nil))
  }
  private var showsScreenSaverProgress: Bool {
    screenSaverRequested && (isChangingSettings || (!screenSaverEnabled && screenSaverError == nil))
  }

  /// Stages `inputs` off the main actor at utility priority; cancelling the update cancels it.
  private func stage(_ inputs: [LockScreenPublishInput]) async throws -> LockScreenAssetPublisher.Prepared {
    try selection.checkCompatibility()
    if showsLockScreenProgress { status = String(localized: "Preparing committed wallpapers…") }
    if showsScreenSaverProgress { screenSaverStatus = String(localized: "Preparing committed wallpapers…") }
    let root = exchange
    let userAssets = UserAssetStorage.managedRootURL
    let sceneStorage = ClientPaths.sceneStorageURL
    let staging = Task.detached(priority: .utility) {
      try LockScreenAssetPublisher.prepare(
        inputs: inputs, exchange: root, userAssets: userAssets, sceneStorage: sceneStorage)
    }
    return try await withTaskCancellationHandler {
      try await staging.value
    } onCancel: {
      staging.cancel()
    }
  }

  /// Registers the extension before `configuration` turns on a mode it does not show yet. False
  /// when a newer request, or no request at all, owns the update once that is done.
  private func registerExtension(before configuration: LockScreenConfiguration, revision: UInt64) async throws -> Bool {
    guard ledger.activatesMode(configuration) else { return true }
    if showsLockScreenProgress { status = String(localized: "Checking the system wallpaper renderer…") }
    if showsScreenSaverProgress { screenSaverStatus = String(localized: "Checking the system wallpaper renderer…") }
    // A snapshot refresh cancels its waiter, not the shared registration work.
    // Keep the result until publication so the next waiter cannot restart it.
    if extensionPreparation == nil {
      let repairElection = electionRepairArmed
      extensionPreparation = Task {
        if repairElection {
          try await enableExtension()
          electionRepairArmed = false
        }
        try await prepareExtension()
      }
    }
    try await extensionPreparation?.value
    try Task.checkCancellation()
    guard generation == revision, anyRequested else { return false }
    return true
  }

  /// Publishes `configuration` unless the published configuration shows the same scenes in the
  /// same modes, which is applied again instead. Nil when that one's first frame has arrived and
  /// the update is complete; otherwise the configuration now published.
  private func commit(
    _ configuration: LockScreenConfiguration, revisions: LockScreenRevisionStore, target: LockScreenPublishTarget
  ) async throws -> LockScreenConfiguration? {
    if let published = ledger.samePublication(as: configuration) {
      try readinessReader.checkFailures(published, retiring: rendererWatch.retiring)
      try await applySelection(published, inputs: target.inputs)
      guard ledger.isAwaitingFirstFrame(of: published) else {
        ledger.remember(LockScreenPublishTarget(
          inputs: target.inputs, contentRevision: target.contentRevision, lockScreenRequested: isRequested,
          screenSaverRequested: screenSaverRequested))
        updateStatuses(published)
        return nil
      }
      // A refresh interrupted the wait for this activation's first frame. It is still not
      // confirmed, so wait on for the same revision rather than claim it or publish again.
      return published
    }
    if configuration.lockScreenEnabled, !ownsDesktopProvider {
      try await beforeActivation?()
      try Task.checkCancellation()
      ownsDesktopProvider = true
    }
    // Publishing notifies the old renderer before WallpaperAgent's reload ends it. Remember
    // those processes before the notification can replace their readiness files.
    rendererWatch.retire(ledger.published)
    try publish(configuration)
    ledger.unconfirmed = configuration.lockScreenEnabled ? (configuration.revision, nil) : nil
    extensionPreparation = nil
    revisions.collectGarbage()
    try await applySelection(
      configuration, inputs: target.inputs,
      recovering: !configuration.lockScreenEnabled && ownsDesktopProvider)
    if !configuration.lockScreenEnabled, ownsDesktopProvider {
      ownsDesktopProvider = false
      try afterDeactivation?()
    }
    return configuration
  }

  /// Waits for the lock screen's first frame of `configuration` and returns what is published
  /// then: `configuration`, or the screen saver alone when the renderer stays unavailable.
  private func confirmLockScreen(
    _ configuration: LockScreenConfiguration, inputs: [LockScreenPublishInput], disablingPublishedMode: Bool
  ) async throws -> LockScreenConfiguration {
    // Idle-only selections need not be acquired until macOS starts the saver.
    // Report selection, not rendered readiness; lock-screen activation still
    // waits for its desktop-backed surfaces to produce real pixels.
    guard configuration.lockScreenEnabled else { return configuration }
    var configuration = configuration
    if showsLockScreenProgress { status = String(localized: "Waiting for the system wallpaper renderer…") }
    do {
      try await awaitReadiness(configuration)
    } catch let error as LockScreenReadinessReader.RendererUnavailable
      where configuration.screenSaverEnabled
        && !mayRetryTransient(error, disablingPublishedMode: disablingPublishedMode)
    {
      // Idle selection is valid without an acquired surface. A missing
      // Desktop acknowledgement must not take that independent choice down.
      configuration.revision = UUID().uuidString
      configuration.lockScreenEnabled = false
      configuration.removeDisabledSources()
      try publish(configuration)
      try await applySelection(configuration, inputs: inputs, recovering: true)
      ownsDesktopProvider = false
      rendererWatch.cancel()
      try afterDeactivation?()
      lockScreenActivationError = error.localizedDescription
      AppLog.error("Native lock screen: \(error.localizedDescription)")
    }
    return configuration
  }

  /// Records what a completed update was for, with the requests as they are now, and clears what a
  /// successful publication settles.
  private func settle(_ configuration: LockScreenConfiguration, target: LockScreenPublishTarget) {
    ledger.remember(LockScreenPublishTarget(
      inputs: target.inputs, contentRevision: target.contentRevision, lockScreenRequested: isRequested,
      screenSaverRequested: screenSaverRequested))
    updateStatuses(configuration)
    copyRecoveryAttempted = false
    electionRepairOffered = false
    ledger.forceRepublish = false
    transientRetry.reset()
    if !configuration.lockScreenEnabled {
      rendererWatch.cancel()
      rendererWatch.forgetRetiring()
    }
  }

  /// What a failed update does next: it retries once without the desktop, repairs the extension
  /// copy and retries once, or keeps the committed selection for a later attempt. Returns the
  /// failure when none of these applies, for the update to give up on, and nil otherwise.
  private func recover(
    from error: Error, revision: UInt64, disablingPublishedMode: Bool, target: LockScreenPublishTarget?
  ) async -> Error? {
    if (error as? LockScreenWallpaperFailure)?.reason == .desktopOriginalUnavailable,
      screenSaverRequested, ledger.published?.lockScreenEnabled == true,
      ledger.published?.screenSaverEnabled == true
    {
      // Failure to recover Desktop says nothing about Idle. Retry this update
      // once without Desktop, retaining the lock-screen error until an explicit retry.
      lockScreenActivationError = error.localizedDescription
      AppLog.error("Native lock screen: \(error.localizedDescription)")
      await update(revision: revision)
      return nil
    }
    var failure = error
    if (error as? LockScreenWallpaperFailure)?.reason == .differentExtensionCopy,
      !copyRecoveryAttempted
    {
      // Discovery can race a new Debug build, or macOS can retain the old process.
      // Restore first, then let a fresh activation repair registration and reselect once.
      do {
        copyRecoveryAttempted = true
        AppLog.info("Native extension copy changed; repairing registration and retrying activation once")
        try await deactivate()
        try Task.checkCancellation()
        await update(revision: revision)
        return nil
      } catch is CancellationError {
        return nil
      } catch { failure = error }
    }
    guard mayRetryTransient(failure, disablingPublishedMode: disablingPublishedMode) else { return failure }
    // The committed selection stays: the lock screen keeps what it shows while a later
    // attempt publishes again, instead of falling back to macOS's wallpaper.
    transientRetry.fail(target)
    ledger.forceRepublish = true
    // The attempt covered every requested mode, so earlier errors are stale; left set, they
    // would stop the monitor that runs the next attempt.
    errorMessage = isRequested ? lockScreenActivationError : nil
    screenSaverError = nil
    AppLog.error(
      "Native wallpaper: \(failure.localizedDescription) Keeping the committed selection; "
        + "attempt \(transientRetry.failures) of \(Self.transientRetrySkips.count)")
    return nil
  }

  /// Gives a failed update up: restores the system wallpapers and reports `failure` to the modes
  /// the update affected when it began.
  private func fail(with failure: Error, lockScreen: Bool, screenSaver: Bool) async {
    transientRetry.reset()
    lockScreenActivationError = nil
    electionRepairOffered = (failure as? LockScreenWallpaperFailure)?.reason == .extensionTurnedOff
    var message = failure.localizedDescription
    do { try await deactivate() } catch {
      message += " " + String(localized: "Restoration also failed: \(error.localizedDescription)")
    }
    if lockScreen || !screenSaver {
      errorMessage = message
      status = String(localized: "Not enabled — action required")
    }
    if screenSaver {
      screenSaverError = message
      screenSaverStatus = String(localized: "Not enabled — action required")
    }
    AppLog.error("Native wallpaper: \(message)")
  }

  private func applySelection(
    _ configuration: LockScreenConfiguration, inputs: [LockScreenPublishInput],
    recovering: Bool = false
  ) async throws {
    ledger.publishedInputs = inputs
    let desktopIDs = Set(configuration.scenes(for: .lockScreen).map(\.displayID))
    let saverIDs = Set(configuration.scenes(for: .screenSaver).map(\.displayID))
    let saverDisplays = Set(inputs.lazy.filter { saverIDs.contains($0.displayID) }.map(\.displayUUID))
    try await selection.synchronize(
      desktopDisplays: Set(inputs.lazy.filter { desktopIDs.contains($0.displayID) }.map(\.displayUUID)),
      screenSaverDisplays: saverDisplays,
      revision: configuration.revision,
      recovering: recovering)
    if screenSaverRequested && !saverDisplays.isEmpty {
      screenSaverPreferences.keepOn()
    }
    try Task.checkCancellation()
  }

  private func relinquishModes(lockScreen: Bool, screenSaver: Bool) async throws {
    guard ledger.disables(lockScreen: lockScreen, screenSaver: screenSaver), var committed = ledger.published,
      let publishedInputs = ledger.publishedInputs
    else { return }
    committed.revision = UUID().uuidString
    committed.lockScreenEnabled = committed.lockScreenEnabled && lockScreen
    committed.screenSaverEnabled = committed.screenSaverEnabled && screenSaver
    committed.removeDisabledSources()
    try publish(committed)
    if !committed.lockScreenEnabled {
      ledger.unconfirmed = nil
    } else if let pending = ledger.unconfirmed {
      ledger.unconfirmed = (committed.revision, pending.deadline)
    }
    try await applySelection(
      committed, inputs: publishedInputs,
      recovering: !committed.lockScreenEnabled || !committed.screenSaverEnabled)
    if !committed.lockScreenEnabled {
      rendererWatch.cancel()
      if ownsDesktopProvider {
        ownsDesktopProvider = false
        try afterDeactivation?()
      }
    }
    updateStatuses(committed)
  }

  private func updateStatuses(_ configuration: LockScreenConfiguration) {
    let lockScreenError = isRequested ? (lockScreenSourceError ?? lockScreenActivationError) : nil
    let saverError = screenSaverRequested ? screenSaverSourceError : nil
    let lockScreen = LockScreenModeStatus.LockScreenFacts(
      requested: isRequested, published: configuration.lockScreenEnabled,
      displays: configuration.scenes(for: .lockScreen).count,
      awaitingFirstFrame: ledger.isAwaitingFirstFrame(of: configuration), failed: lockScreenError != nil)
    let screenSaver = LockScreenModeStatus.ScreenSaverFacts(
      requested: screenSaverRequested, published: configuration.screenSaverEnabled,
      displays: configuration.scenes(for: .screenSaver).count, failed: saverError != nil)
    isEnabled = lockScreen.enabled
    screenSaverEnabled = screenSaver.enabled
    onAvailabilityChanged?()
    if isEnabled { lockScreenPreferences.keepOn() }
    errorMessage = lockScreenError
    status = Self.statusLine(LockScreenModeStatus.lockScreen(lockScreen))
    if isEnabled, errorMessage == nil, let held = heldNotice(for: configuration) {
      status += " — " + held
    }
    screenSaverError = saverError
    screenSaverStatus = Self.statusLine(
      LockScreenModeStatus.screenSaver(screenSaver, followsDesktop: { screenSaverSources.alwaysFollowsDesktop }))
  }

  /// The words a mode's row shows for `status`, as the panel has always shown them.
  private static func statusLine(_ status: LockScreenModeStatus) -> String {
    switch status {
    case .off: String(localized: "Off")
    case .actionRequired: String(localized: "Not enabled — action required")
    case .enabled(let displays): String(localized: "Enabled for \(displays) display(s)")
    case .waitingForRenderer: String(localized: "Waiting for the system wallpaper renderer…")
    case .waitingForWallpaper: String(localized: "Waiting for an applied wallpaper on a connected display")
    case .selected(let displays): String(localized: "Selected for \(displays) display(s) — starts when macOS is idle")
    case .noCompatibleDisplay: String(localized: "No compatible display available.")
    }
  }

  /// The first note a display of `configuration` is held with, in display order, when the extension wrote one.
  private func heldNotice(for configuration: LockScreenConfiguration) -> String? {
    guard heldNotices.revision == configuration.revision else { return nil }
    let notices = heldNotices.byDisplay
    return configuration.scenes(for: .lockScreen).lazy.compactMap { notices[$0.displayID] }.first
  }

  /// Hand the desktop back only after restoring the native selection. A failed
  /// restore can leave our extension selected; the picture API's stand-in for
  /// it must never be journaled by the poster provider as the user's original.
  private func deactivate() async throws {
    cancelExtensionPreparation()
    rendererWatch.cancel()
    rendererWatch.forgetRetiring()
    ledger.forceRepublish = false
    isEnabled = false
    screenSaverEnabled = false
    onAvailabilityChanged?()
    ledger.lastInputs = nil
    try await restoreNativeSelection()
    if ownsDesktopProvider {
      ownsDesktopProvider = false
      try afterDeactivation?()
    }
  }

  private func resetExtensionPreparation() {
    cancelExtensionPreparation()
    copyRecoveryAttempted = false
  }

  private func cancelExtensionPreparation() {
    extensionPreparation?.cancel()
    extensionPreparation = nil
  }

  /// Whether `error` may keep the committed selection and be tried again
  /// (`LockScreenTransientRetry.mayRetry`).
  private func mayRetryTransient(_ error: Error, disablingPublishedMode: Bool) -> Bool {
    LockScreenTransientRetry.mayRetry(LockScreenTransientRetry.Facts(
      failure: LockScreenTransientRetry.Failure(error), disablingPublishedMode: disablingPublishedMode,
      exhausted: transientRetry.exhausted, recovered: recovered,
      publishesAMode: ledger.published?.lockScreenEnabled == true || ledger.published?.screenSaverEnabled == true,
      committed: ledger.lastInputs != nil,
      lockScreen: LockScreenTransientRetry.Request(now: isRequested, last: ledger.lastLockScreenRequested),
      screenSaver: LockScreenTransientRetry.Request(now: screenSaverRequested, last: ledger.lastScreenSaverRequested)))
  }

  private func rendererExited(_ pid: Int32) {
    guard !stopping, isEnabled, let published = ledger.published, published.lockScreenEnabled else { return }
    switch rendererWatch.outcome(ofExit: pid, committed: published) {
    case .replaced:
      return
    case .released:
      // macOS closed its connections first, which it does while the Mac is unlocked. That is
      // not the renderer failing, so it does not count towards restoring the system wallpaper.
      AppLog.info(
        "Native lock screen: macOS ended the renderer process \(pid) after closing its connections; "
          + "publishing again so macOS reloads it")
      ledger.forceRepublish = true
    case .lost:
      AppLog.info("Native lock screen: the renderer process \(pid) exited; publishing again so macOS reloads it")
      ledger.forceRepublish = true
    case .failed:
      AppLog.error(
        "Native lock screen: the renderer process \(pid) exited after \(Self.rendererRecoveryLimit) "
          + "recoveries in \(Self.rendererRecoveryWindow); restoring the system wallpaper")
      rendererFailure = String(localized: "The lock-screen renderer stopped repeatedly. The original wallpaper has been restored.")
    }
    // A running update leaves either for the monitor's next tick.
    if !isBusy { refresh() }
  }

  /// Whether the ended process `processID` had left a host release marker. Removes it, and any
  /// marker of another process that is gone, since only a watched process's is ever read.
  static func takeHostRelease(exchange: URL, processID: Int32) -> Bool {
    let manager = FileManager.default
    let own = LockScreenHostRelease.fileName(processID: processID)
    let released = manager.fileExists(atPath: exchange.appendingPathComponent(own).path)
    let names = (try? manager.contentsOfDirectory(atPath: exchange.path)) ?? []
    for name in names where name.hasPrefix(LockScreenHostRelease.prefix) {
      let pid = Int32(name.dropFirst(LockScreenHostRelease.prefix.count))
      guard name == own || pid.map({ kill($0, 0) != 0 && errno == ESRCH }) ?? true else { continue }
      try? manager.removeItem(at: exchange.appendingPathComponent(name))
    }
    return released
  }

  /// Waits for every lock-screen display to report a frame of `configuration`. Cancelled, the
  /// wait stays owed and keeps its deadline, so refreshes can neither skip nor postpone it.
  private func awaitReadiness(_ configuration: LockScreenConfiguration) async throws {
    let deadline = ledger.unconfirmed.flatMap { $0.revision == configuration.revision ? $0.deadline : nil }
      ?? Date().addingTimeInterval(readinessTimeout)
    ledger.unconfirmed = (configuration.revision, deadline)
    do {
      let noted = try await readinessReader.awaitFrames(
        configuration, until: deadline, retiring: rendererWatch.retiring)
      heldNotices = (configuration.revision, noted)
      ledger.unconfirmed = nil
      rendererWatch.arm(configuration)
      rendererWatch.forgetRetiring()
      AppLog.info(
        "Native lock screen: first frame acknowledged after \(readinessReader.waited(until: deadline)) s "
          + "(waited from selection reload)")
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      ledger.unconfirmed = nil
      throw error
    }
  }

  private func restoreNativeSelection() async throws {
    var manifestError: Error?
    do { try clearManifest() } catch { manifestError = error }
    // A full disk or inaccessible exchange directory must never prevent restoring the
    // user's native selections. Preserve both errors when recovery also fails.
    do {
      if !recovered {
        try await selection.recover()
        recovered = true
      } else {
        try await selection.synchronize(
          desktopDisplays: [], screenSaverDisplays: [], recovering: true)
      }
    } catch {
      if let manifestError {
        throw LockScreenWallpaperFailure(
          message:
            "\(manifestError.localizedDescription) Native restoration: \(error.localizedDescription)"
        )
      }
      throw error
    }
    if let manifestError { throw manifestError }
  }

  private func clearManifest() throws {
    // Do not create the exchange directory merely because the feature is off.
    guard
      FileManager.default.fileExists(
        atPath: exchange.appendingPathComponent(LockScreenConfiguration.fileName).path)
    else {
      ledger.published = nil
      ledger.publishedInputs = nil
      ledger.unconfirmed = nil
      return
    }
    try publish(LockScreenConfiguration(scenes: []))
    ledger.publishedInputs = nil
    ledger.unconfirmed = nil
  }

  private func publish(_ configuration: LockScreenConfiguration) throws {
    guard configuration != ledger.published else { return }
    try FileManager.default.createDirectory(at: exchange, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try persistConfiguration(
      exchange.appendingPathComponent(LockScreenConfiguration.fileName), encoder.encode(configuration))
    try encoder.encode(LockScreenExtensionRequest(revision: configuration.revision)).write(
      to: exchange.appendingPathComponent(LockScreenExtensionRequest.fileName), options: .atomic)
    ledger.published = configuration
    notifyConfigurationChanged()
  }
}
