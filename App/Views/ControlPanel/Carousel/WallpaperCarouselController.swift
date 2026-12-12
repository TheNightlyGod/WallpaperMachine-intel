import CoreGraphics
import Foundation
import Observation

/// What the wallpaper carousel reads from the app and asks it to do. `AppDelegate` answers over
/// its stores (`AppDelegate+Carousel`); a test answers with fixtures.
@MainActor
protocol WallpaperCarouselSource: AnyObject {
  /// Everything the carousel over `display` shows, read now. The carousel reads it inside
  /// observation tracking, so a change of an observable store it reads brings the next refresh.
  func wallpaperCarouselInput(display: String) -> WallpaperCarouselModel.Input
  func wallpaperCarouselOrder(display: String, browsing: WallpaperCarouselModel.Browsing, metrics: LibraryMetricsService?) -> [String]
  /// Applies `wallpaper` on `display` down the path a menu item takes, so it shares the display's
  /// place in the command queue and a failure shows where a keyboard shortcut's does.
  func applyFromWallpaperCarousel(_ wallpaper: String, on display: String)
  /// Asks for a still of a wallpaper that has none and whose files may hold its picture (a video,
  /// a still image), read from those files in the background. When one is kept, the next input
  /// offers it; a wallpaper without such a picture keeps its preview.
  func requestWallpaperCarouselStill(for wallpaper: String)
  /// Pauses or resumes the background rendering of stills, as Settings does.
  func setWallpaperCarouselRenderingPaused(_ paused: Bool)
  /// The user's answer to the carousel's question whether to render stills at all.
  func answerWallpaperCarouselRenderingOffer(_ allowed: Bool)
}

/// The wallpaper carousel's state and typed actions, for one opening of the overlay.
///
/// Nothing runs before `start()`, which the overlay calls as it opens, and `stop()`, called as it
/// closes, ends all of it: the observation of the stores, the preference notifications, the reads
/// of the covers' stamps and the load of the focused card's full picture. Each opening gets a new
/// controller, so the decoded covers leave with it.
@MainActor
@Observable
final class WallpaperCarouselController {
  typealias Model = WallpaperCarouselModel

  /// The focused card's best picture, decoded for the size it is drawn at: a cover is at most
  /// 512 px, which a wide card on a large display stretches. It is the wallpaper's still when one
  /// was kept, otherwise its preview file, smoothed when that is much smaller than the card.
  struct Sharp {
    let wallpaperID: String
    let source: PanelImageSource
    let image: DecodedPanelImage
  }

  /// A cover's long side in pixels (`PanelImageSource.libraryCover`); a card drawn no larger
  /// needs nothing sharper.
  static let coverPixels = 512

  /// The row, in order.
  private(set) var items: [Model.Wallpaper] = []
  /// The scopes on offer, and the names of the collections among them.
  private(set) var scopes: [Model.Scope] = [.all]
  private(set) var collectionNames: [String: String] = [:]
  private(set) var scope: Model.Scope = .all
  private(set) var browsing: Model.Browsing
  /// The focused card's place in `items`; nil for an empty row.
  private(set) var focus: Int?
  /// What the display shows, which the row marks.
  private(set) var shownWallpaperID: String?
  /// Stamps of the covers, by wallpaper id: a cover is drawn once its stamp is known.
  private(set) var coverStamps: [String: UInt64] = [:]
  private(set) var sharp: Sharp?
  private(set) var animationData: Data?
  /// Background rendering of stills, while it has wallpapers left; nil shows nothing of it.
  private(set) var rendering: WallpaperStillBaker.Status?
  /// The question whether to render stills, until it is answered; nil asks nothing.
  private(set) var offer: Model.RenderingOffer?
  private(set) var isStarted = false

  let displayID: String
  let images: PanelImagePipeline

  /// The preferences and stores that announce a change instead of being observable.
  static let notifications = [
    PanelPreferences.favoritesDidChangeNotification, WallpaperCollectionStore.didChangeNotification,
  ]

  @ObservationIgnored private weak var source: (any WallpaperCarouselSource)?
  @ObservationIgnored private let covers: LibraryCoverStamps
  @ObservationIgnored private let center: NotificationCenter
  @ObservationIgnored private let defaults: UserDefaults?
  @ObservationIgnored private lazy var metrics = LibraryMetricsService.forCurrentLibrary
  @ObservationIgnored private let settle: Duration
  @ObservationIgnored private let dismissOverlay: @MainActor () -> Void
  @ObservationIgnored private var input: Model.Input?
  @ObservationIgnored private var observers: [NSObjectProtocol] = []
  /// Moves with every refresh and with `stop()`, so a change seen by an older observation does
  /// nothing.
  @ObservationIgnored private var generation: UInt64 = 0
  @ObservationIgnored private var orderGeneration: UInt64 = 0
  @ObservationIgnored private var orderedMatches: [String]?
  @ObservationIgnored private var scrolling = Model.ScrollStepper()
  @ObservationIgnored private var sharpPixels = 0
  @ObservationIgnored private var sharpTask: Task<Void, Never>?
  private struct AnimationTarget: Equatable {
    let id: String
    let file: URL
    let revision: UInt64
  }
  @ObservationIgnored private var animationsEnabled = false
  /// Settings › General › Play animated previews in the wallpaper carousel, read as the overlay
  /// opens. Off, the focused card keeps the sharpest still there is of its wallpaper.
  @ObservationIgnored private let playsAnimatedPreviews: Bool
  @ObservationIgnored private var animationTarget: AnimationTarget?
  @ObservationIgnored private var animationTask: Task<Void, Never>?
  /// The videos a still was asked for in this opening, so each is asked for once.
  @ObservationIgnored private var requestedStills = Set<String>()
  /// Made for the first small preview the focus rests on, and let go with the controller.
  @ObservationIgnored private lazy var smoother = PreviewSmoother()

  /// - Parameters:
  ///   - display: The display the overlay is over.
  ///   - settle: How long the focus rests on a card before its full picture is read, so holding
  ///     an arrow key decodes nothing on the way.
  ///   - dismiss: Closes the overlay.
  init(
    source: any WallpaperCarouselSource, display: String,
    images: PanelImagePipeline? = nil, covers: LibraryCoverStamps? = nil,
    center: NotificationCenter = .default, settle: Duration = .milliseconds(220), defaults: UserDefaults? = nil,
    dismiss: @escaping @MainActor () -> Void = {}
  ) {
    self.source = source
    displayID = display
    self.images = images ?? PanelImagePipeline()
    self.covers = covers ?? LibraryCoverStamps()
    self.center = center
    self.settle = settle
    self.defaults = defaults
    playsAnimatedPreviews = defaults.map { PanelPreferences.playsCarouselAnimatedPreviews(in: $0) } ?? true
    browsing = defaults?.data(forKey: PanelPreferences.carouselBrowsingKey)
      .flatMap { try? JSONDecoder().decode(Model.Browsing.self, from: $0) } ?? .init()
    dismissOverlay = dismiss
  }

  // MARK: Lifecycle

  /// The overlay opens: reads what the row shows and follows it until `stop()`.
  func start() {
    guard !isStarted else { return }
    isStarted = true
    covers.onChange = { [weak self] in self?.coversChanged() }
    for name in Self.notifications {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated {
            if name == PanelPreferences.favoritesDidChangeNotification { self?.readOrder() }
            self?.refresh()
          }
        })
    }
    readOrder()
    refresh()
  }

  /// The overlay closed: nothing the carousel started keeps running.
  func stop() {
    guard isStarted else { return }
    isStarted = false
    generation &+= 1
    orderGeneration &+= 1
    for observer in observers { center.removeObserver(observer) }
    observers = []
    covers.onChange = nil
    sharpTask?.cancel()
    sharpTask = nil
    sharp = nil
    updateAnimation()
    scrolling.reset()
  }

  /// Reads the input again and observes what it read, so the next change of it refreshes again.
  private func refresh() {
    guard isStarted, let source else { return }
    generation &+= 1
    let generation = generation
    let displayID = displayID
    let input = withObservationTracking {
      source.wallpaperCarouselInput(display: displayID)
    } onChange: { [weak self] in
      // Called before the change lands, so the new value is read on the next turn.
      Task { @MainActor [weak self] in
        guard let self, self.generation == generation else { return }
        self.refresh()
      }
    }
    self.input = input
    // A display that was unplugged, disabled or set to mirror another has nothing to switch.
    guard input.isAvailable else {
      dismiss()
      return
    }
    rebuild(keepingPlace: true)
  }

  /// Lays the row out again for the scope. `keepingPlace` holds the focus near where it was when
  /// its wallpaper left the row; a new scope instead starts on what the display shows.
  private func rebuild(keepingPlace: Bool) {
    guard let input else { return }
    readScopes(input)
    let previous = focusedWallpaper?.id
    let row = Model.items(input, scope: scope, orderedMatches: orderedMatches)
    let place = Model.focus(
      in: row, previous: previous, previousIndex: keepingPlace ? focus : nil, shown: input.shownWallpaperID)
    if row != items { items = row }
    if place != focus { focus = place }
    readDisplayAndRendering(input)
    readCovers(input)
    updateAnimation()
    readSharp()
  }

  // What the view reads is written only when it changed, so nothing is drawn again for a refresh
  // that brought nothing new.

  /// The scopes on offer and their names; a scope that is gone gives way to every wallpaper.
  private func readScopes(_ input: Model.Input) {
    let offered = Model.scopes(input)
    if offered != scopes { scopes = offered }
    if !offered.contains(scope) { scope = .all }
    let names = Dictionary(input.collections.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    if names != collectionNames { collectionNames = names }
  }

  /// What the display shows, and what the row says about rendering stills.
  private func readDisplayAndRendering(_ input: Model.Input) {
    if input.shownWallpaperID != shownWallpaperID { shownWallpaperID = input.shownWallpaperID }
    if input.rendering != rendering { rendering = input.rendering }
    if input.offer != offer { offer = input.offer }
  }

  // MARK: What the view draws

  var focusedWallpaper: Model.Wallpaper? {
    focus.flatMap { items.indices.contains($0) ? items[$0] : nil }
  }

  /// What a card of `wallpaper` draws: its still when one was kept, otherwise the cover of its
  /// preview once that cover's stamp has been read; nil draws the placeholder.
  func cover(for wallpaper: Model.Wallpaper) -> PanelImageSource? {
    if let still = wallpaper.still { return .wallpaperStill(file: still.file, stamp: still.stamp) }
    guard let file = wallpaper.previewFile, let stamp = coverStamps[wallpaper.id] else { return nil }
    return .libraryCover(file: file, stamp: stamp)
  }

  /// What the focused card of `wallpaper` is decoded from at its full size.
  private func sharpSource(for wallpaper: Model.Wallpaper) -> PanelImageSource? {
    if let still = wallpaper.still { return .wallpaperStill(file: still.file, stamp: still.stamp) }
    return wallpaper.previewFile.map { .libraryPreview(file: $0) }
  }

  /// The view says how large it draws the focused card, in pixels on its long side.
  func setSharpPixels(_ pixels: Int) {
    guard pixels != sharpPixels else { return }
    sharpPixels = pixels
    if isStarted { readSharp() }
  }

  // MARK: Actions

  /// Carries out a key press (`Model.action(keyCode:command:option:shift:)`).
  func perform(_ action: Model.Action) {
    switch action {
    case .move(let steps): move(by: steps)
    case .first: setFocus(0)
    case .last: setFocus(items.count - 1)
    case .scope(let steps): setScope(Model.scope(after: scope, by: steps, in: scopes))
    case .apply: apply()
    case .dismiss: dismiss()
    }
  }

  func move(by steps: Int) {
    guard let focus else { return }
    setFocus(focus + steps)
  }

  /// Moves the focus to `index`, or to the nearest end of the row.
  func setFocus(_ index: Int) {
    guard isStarted, !items.isEmpty else { return }
    let place = Model.focus(index, movedBy: 0, count: items.count)
    guard place != focus else { return }
    focus = place
    updateAnimation()
    readSharp()
  }

  /// A click on the card at `index`: the focused one is applied, another takes the focus.
  func select(_ index: Int) {
    if index == focus { apply() } else { setFocus(index) }
  }

  /// A scroll over the overlay, as whole cards.
  func scroll(deltaX: CGFloat, deltaY: CGFloat, isPrecise: Bool) {
    let cards = scrolling.cards(deltaX: deltaX, deltaY: deltaY, isPrecise: isPrecise)
    if cards != 0 { move(by: cards) }
  }

  func setScope(_ next: Model.Scope) {
    guard isStarted, next != scope, scopes.contains(next) else { return }
    scope = next
    scrolling.reset()
    rebuild(keepingPlace: false)
  }

  func setBrowsing(_ next: Model.Browsing) {
    guard isStarted, next != browsing else { return }
    browsing = next
    if let defaults {
      if next == Model.Browsing() { defaults.removeObject(forKey: PanelPreferences.carouselBrowsingKey) }
      else if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: PanelPreferences.carouselBrowsingKey) }
    }
    scrolling.reset()
    readOrder()
    rebuild(keepingPlace: true)
  }

  private func readOrder() {
    orderGeneration &+= 1
    guard isStarted, let source, browsing.sort != nil || browsing.filter.hasFilters else {
      orderedMatches = nil
      return
    }
    let generation = orderGeneration
    let browsing = browsing
    orderedMatches = withObservationTracking {
      source.wallpaperCarouselOrder(display: displayID, browsing: browsing, metrics: browsing.needsMetrics ? metrics : nil)
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, self.orderGeneration == generation else { return }
        self.readOrder()
        self.rebuild(keepingPlace: true)
      }
    }
  }

  /// Closes the overlay and applies the focused wallpaper, unless the display shows it already.
  func apply() {
    guard isStarted, let wallpaper = focusedWallpaper else { return }
    let source = source
    let unchanged = wallpaper.id == shownWallpaperID
    dismiss()
    if !unchanged { source?.applyFromWallpaperCarousel(wallpaper.id, on: displayID) }
  }

  func dismiss() {
    dismissOverlay()
  }

  /// Answers the question whether to render stills. The carousel stays open: with a yes,
  /// the progress takes the question's place and the cards sharpen as their stills arrive.
  func answerOffer(_ allowed: Bool) {
    guard isStarted, offer != nil else { return }
    source?.answerWallpaperCarouselRenderingOffer(allowed)
  }

  /// Pauses the background rendering of stills, or lets it go on.
  func setRenderingPaused(_ paused: Bool) {
    guard isStarted else { return }
    source?.setWallpaperCarouselRenderingPaused(paused)
  }

  // MARK: Covers

  /// Asks for the stamp of every cover the row can show, which are read once in the background, so
  /// a card that slides in already has its picture's address.
  private func readCovers(_ input: Model.Input) {
    var files: [String: URL] = [:]
    for wallpaper in input.library {
      if let file = wallpaper.previewFile { files[wallpaper.id] = file }
    }
    let stamps = covers.stamps(for: files, revision: input.libraryRevision)
    if stamps != coverStamps { coverStamps = stamps }
  }

  private func coversChanged() {
    guard isStarted, let input else { return }
    readCovers(input)
  }

  func setAnimationsEnabled(_ enabled: Bool) {
    guard enabled != animationsEnabled else { return }
    animationsEnabled = enabled
    updateAnimation()
    readSharp()
  }

  private func updateAnimation() {
    let wallpaper = focusedWallpaper
    let target: AnimationTarget?
    if isStarted, animationsEnabled, playsAnimatedPreviews, let wallpaper, let file = wallpaper.previewFile,
       LibraryPreviewFetcher.canAnimate(file), let input {
      target = AnimationTarget(id: wallpaper.id, file: file, revision: input.libraryRevision)
    } else {
      target = nil
    }
    guard target != animationTarget else { return }
    animationTask?.cancel()
    animationTask = nil
    animationData = nil
    animationTarget = target
    guard let target, let wallpaper else { return }
    animationTask = Task { [weak self, images, settle] in
      guard (try? await Task.sleep(for: settle)) != nil else { return }
      self?.requestStillIfNeeded(for: wallpaper)
      let data = try? await images.animation(for: .libraryPreview(file: target.file))
      guard !Task.isCancelled, let self, self.animationTarget == target else { return }
      self.animationTask = nil
      self.animationData = data
      if data == nil { self.readSharp() }
    }
  }

  /// Reads the focused card's best picture once the focus has rested on it, when the card is
  /// drawn larger than a cover. A wallpaper whose still arrives while its card is focused keeps
  /// the picture it has until the still is decoded. A picture that cannot be read leaves the cover
  /// as it is.
  private func readSharp() {
    sharpTask?.cancel()
    sharpTask = nil
    let wallpaper = focusedWallpaper
    if sharp?.wallpaperID != wallpaper?.id { sharp = nil }
    guard isStarted, let wallpaper, animationTask == nil, animationData == nil else { return }
    // A card no larger than a cover needs no second picture, and one without a preview or a still
    // has none to read; either can still be given a still from its own files.
    let source = sharpPixels > Self.coverPixels ? sharpSource(for: wallpaper) : nil
    guard source != sharp?.source || needsStill(wallpaper) else { return }
    let pixels = sharpPixels
    sharpTask = Task { [weak self, settle] in
      // Cancelled, or a picture the pipeline refuses or cannot decode: the cover stays.
      guard (try? await Task.sleep(for: settle)) != nil, let self else { return }
      self.requestStillIfNeeded(for: wallpaper)
      guard let source, source != self.sharp?.source,
        let image = try? await self.sharpImage(from: source, pixels: pixels),
        !Task.isCancelled, self.isStarted, self.focusedWallpaper?.id == wallpaper.id
      else { return }
      self.sharp = Sharp(wallpaperID: wallpaper.id, source: source, image: image)
    }
  }

  /// `source` decoded for a card `pixels` on its long side. A preview much smaller than the card
  /// is smoothed, so it is not drawn as blocks.
  private func sharpImage(from source: PanelImageSource, pixels: Int) async throws -> DecodedPanelImage {
    let image = try await images.image(for: source, maxPixelSize: pixels)
    guard case .libraryPreview = source,
      PreviewSmoother.wantsSmoothing(pixels: Int(max(image.pixelSize.width, image.pixelSize.height)), drawn: pixels)
    else { return image }
    let smoother = self.smoother
    let smooth = await Task.detached(priority: .userInitiated) {
      smoother.smoothed(image.cgImage, longSide: pixels).map(DecodedPanelImage.init)
    }.value
    return smooth ?? image
  }

  /// A wallpaper the focus rests on whose files may hold its picture (a video, a still image) is
  /// given that picture as its still, asked for once.
  private func requestStillIfNeeded(for wallpaper: Model.Wallpaper) {
    guard needsStill(wallpaper), requestedStills.insert(wallpaper.id).inserted else { return }
    source?.requestWallpaperCarouselStill(for: wallpaper.id)
  }

  /// `wallpaper` has no still, its files may hold its picture and it was not asked for it yet.
  private func needsStill(_ wallpaper: Model.Wallpaper) -> Bool {
    wallpaper.mayHoldItsPicture && wallpaper.still == nil && !requestedStills.contains(wallpaper.id)
  }
}
