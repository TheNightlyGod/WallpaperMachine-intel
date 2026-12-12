import CoreGraphics
import Foundation
import Observation

/// What the menu bar panel reads from the app and asks it to do. `AppDelegate` answers over its
/// stores (`AppDelegate+StatusPanel`); a test answers with fixtures.
@MainActor
protocol StatusPanelSource: AnyObject {
  /// Everything the panel shows, read now. The panel reads it inside observation tracking, so a
  /// change of an observable store it reads (the bridge store, its command queue, the history)
  /// brings the next refresh.
  func statusPanelInput() -> StatusPanelModel.Input
  /// Carries out a command through the paths the menu bar menu and the control panel use.
  func performStatusPanel(_ command: StatusPanelModel.Command) async throws
  /// The saved volume and mute of an installed wallpaper, and how it is drawn on each display.
  func statusPanelOptions(of wallpaperID: String) async throws -> StatusPanelModel.Options
  /// What measures the app's energy use for the panel's Energy use row, nil where nothing does.
  var statusPanelEnergy: MenuBarEnergyMeter? { get }
}

extension StatusPanelSource {
  var statusPanelEnergy: MenuBarEnergyMeter? { nil }
}

/// The menu bar panel's state and typed actions, for one opening of the panel.
///
/// Nothing runs before `start()`, which the popover calls as it opens, and `stop()`, called as it
/// closes, ends all of it: the observation of the stores, the preference notifications, the reads
/// of the covers' stamps, their animations, an options read still on its way and the energy
/// meter's panel pace. Each opening gets a new controller, so the decoded covers leave with it.
/// Views start the typed actions through
/// `launch`; what failed shows under the panel until an action succeeds.
@MainActor
@Observable
final class StatusPanelController {
  /// What the view draws.
  private(set) var panel = StatusPanelModel.Panel()
  /// The shown wallpaper's own volume and mute; nil until read, and with nothing shown.
  var volume: StatusPanelModel.Volume? {
    panel.wallpaper.flatMap { displayOptions[$0.id]?.volume }
  }
  /// How the shown wallpaper is drawn on the chosen display; nil until read, and with nothing shown.
  var scaling: StatusPanelModel.Scaling? {
    guard let wallpaper = panel.wallpaper, let display = panel.displayID else { return nil }
    return displayOptions[wallpaper.id]?.scaling[display]
  }
  /// Last known sound and scaling settings for the wallpapers currently assigned to displays.
  private var displayOptions: [String: StatusPanelModel.Options] = [:]
  /// Stamps of the covers on show, by wallpaper id: a cover is drawn once its stamp is known.
  private(set) var coverStamps: [String: UInt64] = [:]
  /// Why the last action failed; cleared by the next one that succeeds.
  private(set) var failure: String?
  /// The quick switcher's batch, in order.
  private(set) var stripIDs: [String] = []
  /// The display the panel acts on.
  private(set) var displayID: String?

  let images: PanelImagePipeline
  let previews: StatusPanelPreviews
  private(set) var playsPreviewsOnHover = false
  @ObservationIgnored private(set) lazy var actions = PanelActionCoordinator(
    report: { [weak self] error in self?.failure = error.localizedDescription },
    succeeded: { [weak self] in self?.failure = nil })

  /// The preferences and stores that announce a change instead of being observable.
  static let notifications = [
    PlaybackPreferences.didChangeNotification, SystemConditionState.didChangeNotification,
    PanelPreferences.favoritesDidChangeNotification, PanelPreferences.previewModeDidChangeNotification,
    PlaylistStore.didChangeNotification,
    WallpaperCollectionStore.didChangeNotification,
  ]

  @ObservationIgnored private weak var source: (any StatusPanelSource)?
  /// The source's meter, held from `start()` to `stop()`.
  private var energyMeter: MenuBarEnergyMeter?
  @ObservationIgnored private let covers: LibraryCoverStamps
  @ObservationIgnored private let center: NotificationCenter
  @ObservationIgnored private let dismiss: @MainActor () -> Void
  @ObservationIgnored private var dice: Dice
  @ObservationIgnored private var input: StatusPanelModel.Input?
  /// The batch the panel showed the last time it was open, which a first batch avoids.
  @ObservationIgnored private let previousStrip: [String]
  @ObservationIgnored private var stripDisplayID: String?
  /// The pool the batch on show was drawn from, which its caption names until the next draw.
  @ObservationIgnored private var stripSource: StatusPanelModel.StripSource?
  @ObservationIgnored private var observers: [NSObjectProtocol] = []
  /// Moves with every refresh and with `stop()`, so a change seen by an older observation does
  /// nothing.
  @ObservationIgnored private var generation: UInt64 = 0
  @ObservationIgnored private var optionsReads: [String: OptionsRead] = [:]
  @ObservationIgnored private var optionsPrefetchTask: Task<Void, Never>?
  @ObservationIgnored private var optionsPrefetchToken: UInt64 = 0
  @ObservationIgnored private var nextOptionsReadToken: UInt64 = 0
  @ObservationIgnored private var coverDisplayScale: CGFloat
  @ObservationIgnored private var coverPrefetchTask: Task<Void, Never>?
  @ObservationIgnored private var coverPrefetchKey: CoverPrefetchKey?
  @ObservationIgnored private var coverPrefetchToken: UInt64 = 0
  private(set) var isStarted = false

  /// - Parameters:
  ///   - display: The display the panel chose the last time it was open.
  ///   - previousStrip: The batch it showed then.
  ///   - coverDisplayScale: Backing scale of the screen hosting the popover, so prefetched covers
  ///     land in memory at the exact pixel size `PanelImage` asks for.
  ///   - random: What the quick switcher shuffles with; a test passes a seeded one.
  ///   - dismiss: Closes the popover, before an action that opens a window or quits.
  init(
    source: any StatusPanelSource, display: String? = nil, previousStrip: [String] = [],
    coverDisplayScale: CGFloat = 2,
    images: PanelImagePipeline? = nil, covers: LibraryCoverStamps? = nil,
    center: NotificationCenter = .default,
    random: any RandomNumberGenerator = SystemRandomNumberGenerator(),
    dismiss: @escaping @MainActor () -> Void = {}
  ) {
    self.source = source
    displayID = display
    self.previousStrip = previousStrip
    self.coverDisplayScale = max(1, coverDisplayScale)
    let images = images ?? PanelImagePipeline()
    self.images = images
    previews = StatusPanelPreviews(load: images.animation(for:))
    self.covers = covers ?? LibraryCoverStamps()
    self.center = center
    dice = Dice(base: random)
    self.dismiss = dismiss
  }

  // MARK: Lifecycle

  /// The popover opens: reads what the panel shows and follows it until `stop()`.
  func start() {
    guard !isStarted else { return }
    isStarted = true
    covers.onChange = { [weak self] in self?.coversChanged() }
    energyMeter = source?.statusPanelEnergy
    energyMeter?.setPanelOpen(true)
    for name in Self.notifications {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.refresh() }
        })
    }
    refresh()
  }

  /// The popover closed: nothing the panel started keeps running.
  func stop() {
    guard isStarted else { return }
    isStarted = false
    previews.stop()
    generation &+= 1
    for observer in observers { center.removeObserver(observer) }
    observers = []
    covers.onChange = nil
    optionsPrefetchTask?.cancel()
    optionsPrefetchTask = nil
    optionsPrefetchToken &+= 1
    for read in optionsReads.values { read.task.cancel() }
    optionsReads = [:]
    coverPrefetchTask?.cancel()
    coverPrefetchTask = nil
    coverPrefetchKey = nil
    coverPrefetchToken &+= 1
    energyMeter?.setPanelOpen(false)
    energyMeter = nil
  }

  /// Whether the panel has an Energy use row; unlike `energy`, it does not change with each reading.
  var hasEnergy: Bool { energyMeter != nil }

  /// What the Energy use row shows, nil without a meter. Reading it inside a view follows the
  /// meter, so only that row redraws with each reading.
  var energy: EnergyReadout? {
    guard let energyMeter else { return nil }
    return EnergyReadout(
      reading: energyMeter.reading, comparison: nil, batteryCapacityWattHours: energyMeter.batteryCapacity)
  }

  /// Reads the input again and observes what it read, so the next change of it refreshes again.
  private func refresh() {
    guard isStarted, let source else { return }
    generation &+= 1
    let generation = generation
    let input = withObservationTracking {
      source.statusPanelInput()
    } onChange: { [weak self] in
      // Called before the change lands, so the new value is read on the next turn.
      Task { @MainActor [weak self] in
        guard let self, self.generation == generation else { return }
        self.refresh()
      }
    }
    for id in displayOptions.keys where !input.menu.displays.contains(where: { $0.wallpaperID == id }) {
      displayOptions.removeValue(forKey: id)
    }
    self.input = input
    if playsPreviewsOnHover != input.playsPreviewsOnHover { playsPreviewsOnHover = input.playsPreviewsOnHover }
    let chosen = StatusPanelModel.display(displayID, in: input)?.id
    if chosen != displayID { displayID = chosen }
    if stripIDs.isEmpty || stripDisplayID != chosen {
      drawStrip(avoiding: stripIDs.isEmpty ? previousStrip : stripIDs)
    }
    rebuild()
  }

  private func rebuild() {
    guard let input else { return }
    let next = StatusPanelModel.make(input, display: displayID, strip: stripIDs, drawnFrom: stripSource)
    if next != panel { panel = next }
    readCovers(revision: input.libraryRevision)
    readOptions(revision: input.snapshotRevision)
  }

  private func drawStrip(avoiding previous: [String]) {
    guard let input else { return }
    let batch = StatusPanelModel.drawStrip(input, display: displayID, avoiding: Set(previous), using: &dice)
    stripIDs = batch.ids
    stripSource = batch.source
    stripDisplayID = displayID
  }

  // MARK: Covers and sound

  /// Updates the display scale used to prefetch cover thumbnails for other displays.
  func setCoverDisplayScale(_ scale: CGFloat) {
    let clamped = max(1, scale)
    guard clamped != coverDisplayScale else { return }
    coverDisplayScale = clamped
    if isStarted { prefetchOtherDisplayCovers() }
  }

  /// The cover of `wallpaper` once its stamp has been read; nil draws the placeholder.
  func cover(for wallpaper: StatusPanelModel.Wallpaper) -> PanelImageSource? {
    guard let file = wallpaper.previewFile, let stamp = coverStamps[wallpaper.id] else { return nil }
    return .libraryCover(file: file, stamp: stamp)
  }

  func previewSource(
    for wallpaper: StatusPanelModel.Wallpaper?, isVisible: Bool, reduceMotion: Bool, placement: UUID
  ) -> StatusPanelPreviews.Source? {
    guard isStarted, isVisible, !reduceMotion, !playsPreviewsOnHover || previews.isTargeted(placement),
      let wallpaper, let file = wallpaper.previewFile, LibraryPreviewFetcher.canAnimate(file),
      let stamp = coverStamps[wallpaper.id]
    else { return nil }
    return .init(file: file, stamp: stamp)
  }

  /// Distinct installed wallpapers currently assigned to displays, selected display first.
  private func displayWallpapers(in input: StatusPanelModel.Input) -> [StatusPanelModel.Wallpaper] {
    let installed = Dictionary(input.library.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var ordered: [StatusPanelModel.Wallpaper] = []
    var seen = Set<String>()
    if let selected = panel.wallpaper, seen.insert(selected.id).inserted {
      ordered.append(selected)
    }
    for display in input.menu.displays {
      guard let id = display.wallpaperID, let wallpaper = installed[id],
        seen.insert(id).inserted
      else { continue }
      ordered.append(wallpaper)
    }
    return ordered
  }

  /// Asks for the stamps of the covers on show and on other displays, which are read in the
  /// background, then prefetches the other displays' decoded cover thumbnails so switching displays
  /// renders without a placeholder frame.
  private func readCovers(revision: UInt64) {
    var files: [String: URL] = [:]
    let assigned = input.map { displayWallpapers(in: $0) } ?? [panel.wallpaper].compactMap({ $0 })
    for wallpaper in assigned + panel.strip + panel.recent {
      if let file = wallpaper.previewFile { files[wallpaper.id] = file }
    }
    let stamps = covers.stamps(for: files, revision: revision)
    if stamps != coverStamps { coverStamps = stamps }
    prefetchOtherDisplayCovers()
  }

  private func coversChanged() {
    guard isStarted else { return }
    if covers.stamps != coverStamps { coverStamps = covers.stamps }
    prefetchOtherDisplayCovers()
  }

  private struct CoverPrefetchKey: Equatable {
    var selected: PanelImageSource?
    var others: [PanelImageSource]
    var pixels: Int
  }

  private func prefetchOtherDisplayCovers() {
    guard isStarted, let input else { return }
    let assigned = displayWallpapers(in: input)
    let selectedSource = panel.wallpaper.flatMap(cover(for:))
    let otherSources = assigned
      .filter { $0.id != panel.wallpaper?.id }
      .compactMap(cover(for:))
      .filter { $0 != selectedSource }
    let pixels = max(16, Int((StatusPanelView.coverPointSize * coverDisplayScale).rounded(.up)))
    let missing = otherSources.filter { images.cachedImage(for: $0, maxPixelSize: pixels) == nil }
    guard !missing.isEmpty else {
      coverPrefetchTask?.cancel()
      coverPrefetchTask = nil
      coverPrefetchKey = nil
      return
    }
    let key = CoverPrefetchKey(selected: selectedSource, others: missing, pixels: pixels)
    guard coverPrefetchKey != key else { return }
    coverPrefetchTask?.cancel()
    coverPrefetchKey = key
    coverPrefetchToken &+= 1
    let token = coverPrefetchToken
    coverPrefetchTask = Task(priority: .utility) { [weak self] in
      guard let self, !Task.isCancelled, self.isStarted else { return }
      // Let the selected display's cover decode first so other displays never compete with it.
      if let selectedSource, self.images.cachedImage(for: selectedSource, maxPixelSize: pixels) == nil {
        _ = try? await self.images.image(for: selectedSource, maxPixelSize: pixels)
      }
      for source in missing {
        guard !Task.isCancelled, self.isStarted, self.coverPrefetchToken == token else { return }
        if self.images.cachedImage(for: source, maxPixelSize: pixels) == nil {
          _ = try? await self.images.image(for: source, maxPixelSize: pixels)
        }
      }
    }
  }

  private struct OptionsRead {
    var revision: UInt64
    var token: UInt64
    var task: Task<Void, Never>
  }

  /// Reads the selected display's wallpaper options (its sound and scaling) first, then prefetches
  /// the distinct wallpapers shown on other displays for the same snapshot revision. Switching
  /// displays reuses any read already completed or in flight for that revision.
  private func readOptions(revision: UInt64) {
    guard let input else { return }
    let activeIDs = displayWallpapers(in: input).map(\.id)
    let activeSet = Set(activeIDs)
    for (id, read) in optionsReads where !activeSet.contains(id) || read.revision != revision {
      read.task.cancel()
      optionsReads.removeValue(forKey: id)
    }
    optionsPrefetchTask?.cancel()
    optionsPrefetchTask = nil
    optionsPrefetchToken &+= 1

    let selectedID = panel.wallpaper?.id
    let selectedTask = selectedID.map { startOrReuseOptionsRead(for: $0, revision: revision) }
    let others = activeIDs.filter { $0 != selectedID && optionsReads[$0]?.revision != revision }
    guard !others.isEmpty else { return }

    let token = optionsPrefetchToken
    optionsPrefetchTask = Task { [weak self] in
      await selectedTask?.value
      guard let self, !Task.isCancelled, self.isStarted,
        self.optionsPrefetchToken == token, self.input?.snapshotRevision == revision
      else { return }
      for id in others {
        guard !Task.isCancelled, self.isStarted,
          self.optionsPrefetchToken == token, self.input?.snapshotRevision == revision
        else { return }
        if self.optionsReads[id]?.revision == revision { continue }
        let task = self.startOrReuseOptionsRead(for: id, revision: revision)
        await task.value
      }
    }
  }

  private func startOrReuseOptionsRead(for id: String, revision: UInt64) -> Task<Void, Never> {
    if let existing = optionsReads[id], existing.revision == revision {
      return existing.task
    }
    optionsReads[id]?.task.cancel()
    nextOptionsReadToken &+= 1
    let token = nextOptionsReadToken
    let task = Task { [weak self] in
      guard !Task.isCancelled, let source = self?.source else { return }
      let read = try? await source.statusPanelOptions(of: id)
      guard let self, !Task.isCancelled, self.isStarted, self.optionsReads[id]?.token == token,
        let read, read != self.displayOptions[id]
      else { return }
      self.displayOptions[id] = read
    }
    optionsReads[id] = OptionsRead(revision: revision, token: token, task: task)
    return task
  }

  /// Completes after the shown wallpaper's read has applied or discarded its result.
  var optionsReadTask: Task<Void, Never>? {
    panel.wallpaper.flatMap { optionsReads[$0.id]?.task }
  }

  /// Resolves once the cover stamps, prefetched covers and options asked for so far have been read,
  /// so a test never sleeps for them.
  func settled() async {
    while true {
      await covers.settled()
      let optionsPrefetch = optionsPrefetchTask
      let optionsPrefetchToken = optionsPrefetchToken
      let readTokens = Set(optionsReads.values.map(\.token))
      let reads = optionsReads.values.map(\.task)
      let coverPrefetch = coverPrefetchTask
      let coverToken = coverPrefetchToken
      await optionsPrefetch?.value
      for task in reads { await task.value }
      await coverPrefetch?.value
      if self.optionsPrefetchToken == optionsPrefetchToken,
        Set(optionsReads.values.map(\.token)) == readTokens,
        self.coverPrefetchToken == coverToken
      {
        break
      }
    }
  }

  // MARK: Starting actions

  @discardableResult
  func launch(
    _ key: String, policy: PanelActionCoordinator.Policy = .dropDuplicates,
    operation: @escaping @MainActor () async throws -> Void
  ) -> Task<Void, Never> {
    actions.launch(key, policy: policy, operation: operation)
  }

  func isBusy(_ key: String) -> Bool { actions.isBusy(key) }

  /// The key of one of the panel's controls, for the display it acts on.
  func key(_ action: String, id: String? = nil) -> String {
    PanelActionCoordinator.key("statusPanel." + action, id: id, displayID: displayID)
  }

  // MARK: Navigation

  /// Makes `id` the display the panel acts on; the quick switcher draws a batch for it.
  func chooseDisplay(_ id: String) {
    guard id != displayID, panel.displays.contains(where: { $0.id == id }) else { return }
    displayID = id
    refresh()
  }

  /// Another batch in the quick switcher, keeping out the one on show while there are enough others.
  func showOtherWallpapers() {
    drawStrip(avoiding: stripIDs)
    rebuild()
  }

  // MARK: Actions

  /// The commands the menu gives the display's own items, for the display on show.
  func previous() async throws { try await send(.menu(.previous(display: try chosenDisplay()))) }
  func next() async throws { try await send(.menu(.next(display: try chosenDisplay()))) }
  func randomWallpaper() async throws { try await send(.menu(.random(display: try chosenDisplay()))) }
  func apply(_ wallpaperID: String) async throws {
    try await send(.menu(.apply(wallpaper: wallpaperID, display: try chosenDisplay())))
  }

  func controlPlaylist(_ action: PlaylistPlaybackAction, on display: String) async throws {
    try await send(.playlist(action, display: display))
  }

  /// Play/Pause acts on every display, as the menu's does.
  func togglePlayback() async throws { try await send(.menu(.playPause)) }
  func setWallpapersMuted(_ muted: Bool) async throws { try await send(.setWallpapersMuted(muted)) }

  func toggleFavorite() async throws {
    try await send(.toggleFavorite(wallpaper: try shownWallpaper()))
  }

  /// The shown wallpaper's own volume, from 0 to 1.
  func setVolume(_ fraction: Double, for wallpaperID: String) async throws {
    try await send(.setVolume(wallpaper: wallpaperID, volume: fraction))
    // DraggableSlider hands control back to the model when this action returns.
    displayOptions[wallpaperID]?.volume.volume = fraction
    readOptionsAgain(of: wallpaperID)
  }

  func setMuted(_ muted: Bool) async throws {
    try await send(.setMuted(wallpaper: try shownWallpaper(), muted: muted))
  }

  /// How `wallpaperID` is scaled on `displayID`, saved at once. The view names both as it shows
  /// them, so a choice made just before the display picker moves still lands where it was made.
  func setScalingMode(_ mode: BridgeScalingMode, for wallpaperID: String, on displayID: String) async throws {
    try await send(.setScalingMode(wallpaper: wallpaperID, display: displayID, mode: mode))
    displayOptions[wallpaperID]?.scaling[displayID]?.mode = mode
    readOptionsAgain(of: wallpaperID)
  }

  /// `wallpaperID`'s scale factor on `displayID`, applied at once (`ScaleSlider` turns the Scale
  /// percentage slider's thumb into it).
  func setScalingFactor(_ factor: Double, for wallpaperID: String, on displayID: String) async throws {
    try await send(.setScalingFactor(
      wallpaper: wallpaperID, display: displayID, factor: try PanelValueRules.scalingFactor(factor)))
    // The slider hands control back to the model when this action returns.
    displayOptions[wallpaperID]?.scaling[displayID]?.factor = factor
    readOptionsAgain(of: wallpaperID)
  }

  /// The panel changed `wallpaperID`'s options: a read already in flight may have sampled them
  /// before the write, so they are read again while a display shows it.
  private func readOptionsAgain(of wallpaperID: String) {
    guard isStarted, let input,
      input.menu.displays.contains(where: { $0.wallpaperID == wallpaperID })
    else { return }
    optionsReads[wallpaperID]?.task.cancel()
    optionsReads.removeValue(forKey: wallpaperID)
    readOptions(revision: input.snapshotRevision)
  }

  /// The control panel, with the display on show as its target.
  @discardableResult
  func openControlPanel() -> Task<Void, Never> {
    dismissThen(panel.displayID.map { .menu(.openInPanel(display: $0)) } ?? .menu(.openControlPanel))
  }

  /// Opens the control panel with the display on show as its target and its wallpaper selected in
  /// the inspector. Does nothing when the display has no installed wallpaper.
  @discardableResult
  func openWallpaperInInspector() -> Task<Void, Never>? {
    guard let wallpaper = panel.wallpaper?.id, let display = panel.displayID else { return nil }
    return dismissThen(.openWallpaperInInspector(wallpaper: wallpaper, display: display))
  }

  @discardableResult
  func openSettings() -> Task<Void, Never> { dismissThen(.openSettings) }

  @discardableResult
  func openUpdates() -> Task<Void, Never>? {
    guard panel.update?.canCheck == true else { return nil }
    return dismissThen(.openUpdates)
  }

  @discardableResult
  func quit() -> Task<Void, Never> { dismissThen(.quit) }

  private func send(_ command: StatusPanelModel.Command) async throws {
    guard let source else { throw CancellationError() }
    try await source.performStatusPanel(command)
  }

  /// Closes the panel, then acts on the next turn: a window that opens or a quit that asks must not
  /// meet a popover that is still closing.
  private func dismissThen(_ command: StatusPanelModel.Command) -> Task<Void, Never> {
    let source = source
    dismiss()
    return Task { @MainActor in
      do { try await source?.performStatusPanel(command) } catch {
        AppLog.warn("menu bar panel: \(String(describing: command)) failed: \(error.localizedDescription)")
      }
    }
  }

  private func chosenDisplay() throws -> String {
    guard let displayID = panel.displayID else { throw AutomationError.notReady }
    return displayID
  }

  private func shownWallpaper() throws -> String {
    guard let id = panel.wallpaper?.id else {
      throw WallpaperActionError(message: L("This wallpaper is no longer installed. Refresh your library."))
    }
    return id
  }
}

/// A random source of any kind behind one concrete type, so the batch draw can take it `inout`.
private struct Dice: RandomNumberGenerator {
  var base: any RandomNumberGenerator
  mutating func next() -> UInt64 { base.next() }
}
