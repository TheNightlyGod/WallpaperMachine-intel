import AppKit
import Observation
import XCTest

@testable import WallpaperMachine

/// The wallpaper carousel's controller over a fixture source: where its focus goes, what applying
/// asks of the app, that it follows the stores only while it is open, and the full picture it reads
/// for the focused card.
@MainActor
final class WallpaperCarouselControllerTests: PanelTestCase {
  typealias Model = WallpaperCarouselModel

  // MARK: Fixtures

  /// Answers the carousel with an observable input and records what it asks for.
  @MainActor
  @Observable
  final class Source: WallpaperCarouselSource {
    var input: Model.Input
    @ObservationIgnored var reads = 0
    var rows: [LibraryRow]?
    @ObservationIgnored var applied: [String] = []
    /// What happened, in order: the overlay closing and the app being asked to apply.
    @ObservationIgnored var log: [String] = []

    init(_ input: Model.Input) { self.input = input }

    func wallpaperCarouselInput(display: String) -> Model.Input {
      reads += 1
      var answer = input
      answer.displayID = display
      return answer
    }

    func wallpaperCarouselOrder(display: String, browsing: Model.Browsing, metrics: LibraryMetricsService?) -> [String] {
      browsing.orderedIDs(in: rows ?? [], favorites: Set(input.library.filter(\.isFavorite).map(\.id)),
                          lastUsed: [:], usage: [:], locale: .current)
    }

    func applyFromWallpaperCarousel(_ wallpaper: String, on display: String) {
      applied.append("\(wallpaper)@\(display)")
      log.append("apply")
    }

    @ObservationIgnored var stillRequests: [String] = []

    func requestWallpaperCarouselStill(for wallpaper: String) {
      stillRequests.append(wallpaper)
    }

    @ObservationIgnored var renderingPauses: [Bool] = []

    func setWallpaperCarouselRenderingPaused(_ paused: Bool) {
      renderingPauses.append(paused)
    }

    @ObservationIgnored var offerAnswers: [Bool] = []

    func answerWallpaperCarouselRenderingOffer(_ allowed: Bool) {
      offerAnswers.append(allowed)
      // As the app does: the question is answered, and a yes starts the rendering.
      input.offer = nil
      if allowed { input.rendering = .init(consent: .allowed, total: 9, done: 0, isRendering: true) }
    }
  }

  static func input(
    _ count: Int = 9, shown: String? = "w3", favorites: Set<String> = [], collections: [Model.Collection] = [],
    previews: [String: URL] = [:]
  ) -> Model.Input {
    Model.Input(
      displayID: "primary", shownWallpaperID: shown,
      library: (1...max(count, 1)).prefix(count).map { index in
        let id = "w\(index)"
        return .init(id: id, title: "Wallpaper \(id)", previewFile: previews[id], isFavorite: favorites.contains(id))
      },
      collections: collections, libraryRevision: 1)
  }

  private func controller(
    _ source: Source, display: String = "primary", images: PanelImagePipeline? = nil, settle: Duration = .zero
  ) -> WallpaperCarouselController {
    let controller = WallpaperCarouselController(
      source: source, display: display, images: images, center: NotificationCenter(), settle: settle,
      dismiss: { [weak source] in source?.log.append("dismiss") })
    addTeardownBlock { @MainActor in
      controller.stop()
      withExtendedLifetime(source) {}
    }
    return controller
  }

  private func waitUntil(
    _ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
  ) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition() {
      guard ContinuousClock.now < deadline else {
        XCTFail("Timed out waiting until \(what)", file: file, line: line)
        return
      }
      try await Task.sleep(for: .milliseconds(2))
    }
  }

  // MARK: Focus

  func testBrowsingRemembersChoicesAndNeverAppliesAnItemHiddenByFilters() throws {
    let source = Source(Self.input(3, shown: "w2"))
    source.rows = [LibraryRows.row("w1", "Beta"), LibraryRows.row("w2", "Alpha"), LibraryRows.row("w3", "Gamma")]
    let defaults = try TemporaryDefaults.make(for: self).defaults
    let carousel = WallpaperCarouselController(source: source, display: "primary", defaults: defaults)
    carousel.start()
    carousel.setBrowsing(.init(sort: .title))
    XCTAssertEqual(carousel.items.map(\.id), ["w2", "w1", "w3"])
    XCTAssertEqual(carousel.focusedWallpaper?.id, "w2")
    let empty = Model.Browsing(sort: .title, descending: true, filter: .init(excludedTags: ["Video"]))
    carousel.setBrowsing(empty)
    XCTAssertNil(carousel.focus)
    carousel.apply()
    XCTAssertTrue(source.log.isEmpty)
    carousel.stop()

    let reopened = WallpaperCarouselController(source: source, display: "primary", defaults: defaults)
    reopened.start()
    defer { reopened.stop() }
    XCTAssertEqual(reopened.browsing, empty)
    XCTAssertTrue(reopened.items.isEmpty)
    reopened.setBrowsing(.init())
    XCTAssertEqual(reopened.items.map(\.id), ["w1", "w2", "w3"])
    XCTAssertEqual(reopened.focusedWallpaper?.id, "w2")
    XCTAssertNil(defaults.data(forKey: PanelPreferences.carouselBrowsingKey))
  }

  func testItOpensOnWhatTheDisplayShowsAndMovesWithinTheRow() {
    let source = Source(Self.input())
    let carousel = controller(source)
    XCTAssertNil(carousel.focus, "nothing is read before it opens")
    XCTAssertEqual(source.reads, 0)

    carousel.start()
    XCTAssertEqual(carousel.items.map(\.id), (1...9).map { "w\($0)" })
    XCTAssertEqual(carousel.focusedWallpaper?.id, "w3")
    XCTAssertEqual(carousel.shownWallpaperID, "w3")
    XCTAssertEqual(carousel.scopes, [.all])

    carousel.perform(.move(1))
    XCTAssertEqual(carousel.focusedWallpaper?.id, "w4")
    carousel.perform(.move(-Model.pageStep))
    XCTAssertEqual(carousel.focus, 0, "it stops at the first card")
    carousel.perform(.last)
    XCTAssertEqual(carousel.focusedWallpaper?.id, "w9")
    carousel.perform(.move(1))
    XCTAssertEqual(carousel.focus, 8, "and at the last")
    carousel.perform(.first)
    XCTAssertEqual(carousel.focus, 0)
    carousel.scroll(deltaX: 0, deltaY: -1, isPrecise: false)
    XCTAssertEqual(carousel.focus, 1, "a wheel notch is one card")
    XCTAssertTrue(source.applied.isEmpty, "moving applies nothing")
  }

  func testAnEmptyLibraryHasNoFocusAndNothingToApply() {
    let source = Source(Self.input(0, shown: nil))
    let carousel = controller(source)
    carousel.start()
    XCTAssertTrue(carousel.items.isEmpty)
    XCTAssertNil(carousel.focus)
    carousel.perform(.move(1))
    carousel.perform(.last)
    carousel.perform(.apply)
    XCTAssertTrue(source.applied.isEmpty)
    XCTAssertTrue(source.log.isEmpty, "Return on an empty row leaves the overlay open for Escape")
    carousel.perform(.dismiss)
    XCTAssertEqual(source.log, ["dismiss"])
  }

  // MARK: Applying

  func testApplyingClosesTheOverlayThenAsksForTheFocusedWallpaperOnItsDisplay() {
    let source = Source(Self.input())
    let carousel = controller(source, display: "7")
    carousel.start()
    carousel.perform(.move(2))
    carousel.perform(.apply)
    XCTAssertEqual(source.applied, ["w5@7"])
    XCTAssertEqual(source.log, ["dismiss", "apply"], "the overlay is gone before the wallpaper changes under it")
  }

  func testApplyingWhatTheDisplayAlreadyShowsOnlyCloses() {
    let source = Source(Self.input())
    let carousel = controller(source)
    carousel.start()
    carousel.perform(.apply)
    XCTAssertTrue(source.applied.isEmpty, "the display is not reloaded with what it shows")
    XCTAssertEqual(source.log, ["dismiss"])
  }

  func testAClickFocusesACardAndAClickOnTheFocusedCardAppliesIt() {
    let source = Source(Self.input())
    let carousel = controller(source)
    carousel.start()
    carousel.select(6)
    XCTAssertEqual(carousel.focusedWallpaper?.id, "w7")
    XCTAssertTrue(source.log.isEmpty, "the first click only brings the card to the middle")
    carousel.select(6)
    XCTAssertEqual(source.applied, ["w7@primary"])
  }

  func testNothingActsBeforeItOpensOrAfterItCloses() {
    let source = Source(Self.input())
    let carousel = controller(source)
    carousel.perform(.apply)
    carousel.start()
    carousel.stop()
    carousel.perform(.move(1))
    carousel.perform(.apply)
    carousel.setScope(.favorites)
    XCTAssertEqual(carousel.focusedWallpaper?.id, "w3")
    XCTAssertTrue(source.applied.isEmpty)
  }

  // MARK: Scopes

  func testAScopeNarrowsTheRowAndStartsOnWhatTheDisplayShows() {
    let nature = Model.Collection(id: "nature", name: "Nature", wallpaperIDs: ["w3", "w8", "w9"])
    let source = Source(Self.input(favorites: ["w2", "w6"], collections: [nature]))
    let carousel = controller(source)
    carousel.start()
    XCTAssertEqual(carousel.scopes, [.all, .favorites, .collection("nature")])
    XCTAssertEqual(carousel.collectionNames, ["nature": "Nature"])

    carousel.perform(.move(3))
    XCTAssertEqual(carousel.focusedWallpaper?.id, "w6")
    carousel.perform(.scope(1))
    XCTAssertEqual(carousel.scope, .favorites)
    XCTAssertEqual(carousel.items.map(\.id), ["w2", "w6"])
    XCTAssertEqual(carousel.focusedWallpaper?.id, "w6", "the focused wallpaper is a favorite: the focus stays on it")

    carousel.perform(.scope(1))
    XCTAssertEqual(carousel.scope, .collection("nature"))
    XCTAssertEqual(carousel.items.map(\.id), ["w3", "w8", "w9"])
    XCTAssertEqual(carousel.focusedWallpaper?.id, "w3", "w6 is not in the collection: what the display shows")

    carousel.perform(.scope(1))
    XCTAssertEqual(carousel.scope, .all, "the scopes wrap around")
    XCTAssertEqual(carousel.focusedWallpaper?.id, "w3")
    carousel.perform(.scope(-1))
    XCTAssertEqual(carousel.scope, .collection("nature"))

    carousel.setScope(.collection("deleted"))
    XCTAssertEqual(carousel.scope, .collection("nature"), "a scope that is not offered is not taken")
  }

  // MARK: Following the stores

  func testItFollowsTheSourceOnlyWhileItIsOpen() async throws {
    let source = Source(Self.input(favorites: ["w2"]))
    let center = NotificationCenter()
    let carousel = WallpaperCarouselController(source: source, display: "primary", center: center, settle: .zero)
    addTeardownBlock { @MainActor in carousel.stop() }
    carousel.start()
    XCTAssertEqual(source.reads, 1)

    // The display's playlist moved on while the overlay was open.
    source.input.shownWallpaperID = "w5"
    try await waitUntil("the row marks the new wallpaper") { carousel.shownWallpaperID == "w5" }
    XCTAssertEqual(carousel.focusedWallpaper?.id, "w3", "the focus stays where the user left it")

    let reads = source.reads
    center.post(name: PanelPreferences.favoritesDidChangeNotification, object: nil)
    try await waitUntil("a favorites change is read") { source.reads > reads }
    let collectionReads = source.reads
    center.post(name: WallpaperCollectionStore.didChangeNotification, object: nil)
    try await waitUntil("a collection change is read") { source.reads > collectionReads }

    carousel.stop()
    let closed = source.reads
    source.input.shownWallpaperID = "w6"
    center.post(name: PanelPreferences.favoritesDidChangeNotification, object: nil)
    for _ in 0..<20 { await Task.yield() }
    XCTAssertEqual(source.reads, closed, "a closed carousel neither observes the stores nor hears the preferences")
  }

  func testTheFocusKeepsItsPlaceWhenItsWallpaperLeavesTheLibrary() async throws {
    let source = Source(Self.input())
    let carousel = controller(source)
    carousel.start()
    carousel.setScope(.all)
    carousel.setFocus(4)
    XCTAssertEqual(carousel.focusedWallpaper?.id, "w5")
    source.input.library.remove(at: 4)
    try await waitUntil("the row drops the wallpaper") { carousel.items.count == 8 }
    XCTAssertEqual(carousel.focusedWallpaper?.id, "w6", "the card that slid into its place")
  }

  func testAFavoritesScopeThatEmptiesFallsBackToEveryWallpaper() async throws {
    let source = Source(Self.input(favorites: ["w2"]))
    let carousel = controller(source)
    carousel.start()
    carousel.setScope(.favorites)
    XCTAssertEqual(carousel.items.map(\.id), ["w2"])
    source.input.library[1].isFavorite = false
    try await waitUntil("the scope is withdrawn") { carousel.scopes == [.all] }
    XCTAssertEqual(carousel.scope, .all)
    XCTAssertEqual(carousel.items.count, 9)
    XCTAssertEqual(carousel.focusedWallpaper?.id, "w2", "the focus stays on the wallpaper it was on")
  }

  func testADisplayThatCanNoLongerBeSwitchedClosesTheOverlay() async throws {
    let source = Source(Self.input())
    let carousel = controller(source)
    carousel.start()
    XCTAssertTrue(source.log.isEmpty)
    source.input.isAvailable = false
    try await waitUntil("the overlay is asked to close") { source.log == ["dismiss"] }
    XCTAssertTrue(source.applied.isEmpty)
  }

  // MARK: Rendering stills

  func testItShowsTheRenderingOfStillsWhileThereIsSomeAndPassesAPauseOn() async throws {
    let source = Source(Self.input())
    let carousel = controller(source)
    carousel.setRenderingPaused(true)
    XCTAssertTrue(source.renderingPauses.isEmpty, "a carousel that is not open pauses nothing")
    carousel.start()
    XCTAssertNil(carousel.rendering, "nothing is rendered: the row says nothing about it")

    source.input.rendering = .init(consent: .allowed, total: 9, done: 4, isRendering: true)
    try await waitUntil("the progress is shown") { carousel.rendering?.done == 4 }
    carousel.setRenderingPaused(true)
    source.input.rendering?.isPaused = true
    try await waitUntil("the pause is shown") { carousel.rendering?.isPaused == true }
    carousel.setRenderingPaused(false)
    XCTAssertEqual(source.renderingPauses, [true, false])

    source.input.rendering = nil
    try await waitUntil("a finished rendering leaves the row") { carousel.rendering == nil }
  }

  func testTheQuestionAboutSharperPreviewsIsThereFromTheStartAndItsAnswerIsPassedOnOnce() async throws {
    var input = Self.input()
    input.offer = .init(wallpapers: 9, minutes: 1)
    let source = Source(input)
    let carousel = controller(source)
    carousel.answerOffer(true)
    XCTAssertTrue(source.offerAnswers.isEmpty, "a carousel that is not open answers nothing")
    carousel.start()
    XCTAssertEqual(carousel.offer, .init(wallpapers: 9, minutes: 1), "asked as the carousel opens, not after it closes")

    carousel.answerOffer(true)
    XCTAssertEqual(source.offerAnswers, [true])
    XCTAssertTrue(source.log.isEmpty, "answering keeps the carousel open")
    try await waitUntil("the question gives way to the progress") { carousel.offer == nil && carousel.rendering != nil }
    carousel.answerOffer(false)
    XCTAssertEqual(source.offerAnswers, [true], "a question that is gone cannot be answered again")
  }

  func testDecliningTheQuestionAsksNothingMoreAndShowsNoProgress() async throws {
    var input = Self.input()
    input.offer = .init(wallpapers: 9, minutes: 1)
    let source = Source(input)
    let carousel = controller(source)
    carousel.start()
    carousel.answerOffer(false)
    XCTAssertEqual(source.offerAnswers, [false])
    try await waitUntil("the question is gone") { carousel.offer == nil }
    XCTAssertNil(carousel.rendering)
  }

  // MARK: Pictures

  func testOnlyTheSettledFocusKeepsAnAnimationEvenWhenItHasASharpStill() async throws {
    let images = try library(with: ["w1", "w2", "w3"], width: 32, height: 32)
    var files = images.files
    let moving = try PanelTestCase.gif(frames: 3, brightness: 0.3)
    let single = try PanelTestCase.gif(frames: 1, brightness: 0.7)
    for (id, data) in [("w1", moving), ("w2", single)] {
      let file = try XCTUnwrap(files[id]).deletingPathExtension().appendingPathExtension("gif")
      try data.write(to: file)
      files[id] = file
    }
    var input = Self.input(3, shown: "w1", previews: files)
    input.library[0].still = try still(of: "w1", width: 64, height: 64)
    let source = Source(input)
    let carousel = controller(source, images: images.pipeline, settle: .milliseconds(15))
    carousel.setSharpPixels(600)
    carousel.start()
    XCTAssertNil(carousel.animationData)
    carousel.setAnimationsEnabled(true)
    try await waitUntil("the centered card plays its own preview, not its JPEG still") { carousel.animationData == moving }
    carousel.setFocus(1)
    XCTAssertNil(carousel.animationData, "the card moving aside immediately gives up its animation")
    try await waitUntil("a single-frame GIF falls back to the sharp picture") { carousel.sharp?.wallpaperID == "w2" }
    XCTAssertNil(carousel.animationData)
    carousel.setFocus(0)
    carousel.setFocus(2)
    try await waitUntil("the static card is settled") { carousel.sharp?.wallpaperID == "w3" }
    XCTAssertNil(carousel.animationData, "the skipped card cannot deliver a stale animation")
    carousel.setFocus(0)
    try await waitUntil("the focused animation returns") { carousel.animationData != nil }
    carousel.setAnimationsEnabled(false)
    XCTAssertNil(carousel.animationData)
    try await waitUntil("Reduce Motion restores the sharp still") { carousel.sharp?.wallpaperID == "w1" }
    carousel.setAnimationsEnabled(true)
    carousel.stop()
    try await Task.sleep(for: .milliseconds(40))
    XCTAssertNil(carousel.animationData, "closing cancels an unsettled load")
  }

  func testWithAnimatedPreviewsTurnedOffTheFocusedCardKeepsItsSharpStill() async throws {
    let images = try library(with: ["w1", "w2"], width: 32, height: 32)
    var files = images.files
    let moving = try PanelTestCase.gif(frames: 3, brightness: 0.3)
    let file = try XCTUnwrap(files["w1"]).deletingPathExtension().appendingPathExtension("gif")
    try moving.write(to: file)
    files["w1"] = file
    var input = Self.input(2, shown: "w1", previews: files)
    let kept = try still(of: "w1", width: 64, height: 64)
    input.library[0].still = kept
    let source = Source(input)
    let defaults = try TemporaryDefaults.make(for: self).defaults
    func open() -> WallpaperCarouselController {
      let carousel = WallpaperCarouselController(
        source: source, display: "primary", images: images.pipeline, center: NotificationCenter(),
        settle: .milliseconds(15), defaults: defaults)
      addTeardownBlock { @MainActor in carousel.stop() }
      carousel.setSharpPixels(600)
      carousel.setAnimationsEnabled(true)
      carousel.start()
      return carousel
    }

    PanelPreferences.setCarouselAnimatedPreviews(false, in: defaults)
    let carousel = open()
    try await waitUntil("the focused card shows its sharp still") { carousel.sharp?.wallpaperID == "w1" }
    XCTAssertEqual(carousel.sharp?.source, .wallpaperStill(file: kept.file, stamp: kept.stamp))
    try await Task.sleep(for: .milliseconds(60))
    XCTAssertNil(carousel.animationData, "no animated preview is read while the switch is off")
    XCTAssertEqual(carousel.sharp?.wallpaperID, "w1", "nothing covers the sharp still")
    carousel.stop()

    PanelPreferences.setCarouselAnimatedPreviews(nil, in: defaults)
    let reopened = open()
    try await waitUntil("the next opening reads the switch again and animates") { reopened.animationData == moving }
    XCTAssertNil(reopened.sharp, "the animation plays over the cover in place of the sharp still")
  }

  /// The folder the last `library(with:width:height:)` pipeline reads wallpaper stills from.
  private var stills = URL(fileURLWithPath: "/dev/null")

  private func library(with ids: [String], width: Int, height: Int) throws -> (pipeline: PanelImagePipeline, files: [String: URL]) {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(
      "wallpaper-carousel-\(UUID().uuidString)", isDirectory: true)
    let library = home.appendingPathComponent("Library", isDirectory: true)
    let stills = home.appendingPathComponent("Stills", isDirectory: true)
    self.stills = stills
    addTeardownBlock { try? FileManager.default.removeItem(at: home) }
    var files: [String: URL] = [:]
    for id in ids {
      let file = library.appendingPathComponent("\(id)/preview.png")
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try PanelImagePipelineTests.png(width: width, height: height).write(to: file)
      files[id] = file
    }
    let pipeline = PanelImagePipeline(
      thumbnailCache: WorkshopThumbnailCache(directory: home.appendingPathComponent("steam"), fetcher: PreviewFetcher { _ in Data() }),
      pixivThumbnailCache: WorkshopThumbnailCache(directory: home.appendingPathComponent("pixiv"), fetcher: PreviewFetcher { _ in Data() }),
      libraryThumbnailCache: WorkshopThumbnailCache(
        directory: home.appendingPathComponent("covers"), fetcher: LibraryPreviewFetcher(root: library),
        keepsAnimation: false),
      libraryRoot: { library }, stillRoot: { stills })
    return (pipeline, files)
  }

  /// Writes a still of `id` into the pipeline's stills folder, as `WallpaperStillStore` names it.
  private func still(of id: String, width: Int, height: Int, stamp: UInt64 = 1) throws -> WallpaperStillStore.Still {
    try FileManager.default.createDirectory(at: stills, withIntermediateDirectories: true)
    let file = stills.appendingPathComponent(WallpaperStillStore.fileName(for: id))
    try WallpaperStillStore.scaled(try PanelImagePipelineTests.png(width: width, height: height), longSide: width).write(to: file)
    return .init(file: file, stamp: stamp)
  }

  func testCoversAreOfferedOnceTheirStampsAreRead() async throws {
    let (pipeline, files) = try library(with: ["w1", "w2"], width: 320, height: 180)
    let source = Source(Self.input(3, shown: "w1", previews: files))
    let carousel = controller(source, images: pipeline)
    carousel.start()
    XCTAssertNil(carousel.cover(for: carousel.items[0]), "no cover before its stamp is known")
    try await waitUntil("the stamps are read") { carousel.coverStamps.count == 2 }
    let cover = try XCTUnwrap(carousel.cover(for: carousel.items[0]))
    guard case .libraryCover(let file, let stamp) = cover else { return XCTFail("\(cover)") }
    XCTAssertEqual(file, files["w1"])
    XCTAssertEqual(stamp, carousel.coverStamps["w1"])
    XCTAssertNil(carousel.cover(for: carousel.items[2]), "a wallpaper without a preview keeps the placeholder")
  }

  func testTheFocusedCardGetsItsFullPictureOnlyWhenDrawnLargerThanACover() async throws {
    let (pipeline, files) = try library(with: ["w1", "w2"], width: 1600, height: 900)
    let source = Source(Self.input(2, shown: "w1", previews: files))
    let carousel = controller(source, images: pipeline)
    carousel.start()
    carousel.setSharpPixels(WallpaperCarouselController.coverPixels)
    for _ in 0..<50 { await Task.yield() }
    XCTAssertNil(carousel.sharp, "a card no larger than a cover needs nothing sharper")

    carousel.setSharpPixels(1200)
    try await waitUntil("the focused card's preview is read") { carousel.sharp != nil }
    XCTAssertEqual(carousel.sharp?.wallpaperID, "w1")
    XCTAssertEqual(carousel.sharp?.image.pixelSize.width, 1200, "decoded for the size the card is drawn at")

    carousel.perform(.move(1))
    XCTAssertNil(carousel.sharp, "another card never wears the last one's picture")
    try await waitUntil("the next card's preview is read") { carousel.sharp?.wallpaperID == "w2" }

    carousel.stop()
    XCTAssertNil(carousel.sharp, "a closed carousel holds no decoded picture")
  }

  func testAWallpapersStillIsItsCoverAndItsFullPicture() async throws {
    let (pipeline, files) = try library(with: ["w1", "w2"], width: 256, height: 256)
    let source = Source(Self.input(2, shown: "w1", previews: files))
    source.input.library[0].still = try still(of: "w1", width: 1600, height: 900)
    let carousel = controller(source, images: pipeline)
    carousel.start()
    let cover = try XCTUnwrap(carousel.cover(for: carousel.items[0]), "a still needs no stamp of the preview")
    guard case .wallpaperStill(let file, let stamp) = cover else { return XCTFail("\(cover)") }
    XCTAssertEqual(file, source.input.library[0].still?.file)
    XCTAssertEqual(stamp, 1)

    carousel.setSharpPixels(1200)
    try await waitUntil("the still is decoded for the focused card") { carousel.sharp != nil }
    XCTAssertEqual(carousel.sharp?.source, cover, "the still, not the 256 px preview")
    XCTAssertEqual(carousel.sharp?.image.pixelSize.width, 1200)
    XCTAssertTrue(source.stillRequests.isEmpty, "a wallpaper that has a still asks for none")
  }

  func testASmallPreviewIsSmoothedTowardsTheSizeItIsDrawnAt() async throws {
    let (pipeline, files) = try library(with: ["w1"], width: 256, height: 256)
    let source = Source(Self.input(1, shown: "w1", previews: files))
    let carousel = controller(source, images: pipeline)
    carousel.start()
    carousel.setSharpPixels(1200)
    try await waitUntil("the preview is read") { carousel.sharp != nil }
    let side = try XCTUnwrap(carousel.sharp?.image.pixelSize.width)
    XCTAssertEqual(side, 1200, accuracy: 2, "enlarged by the smoother instead of stretched as 256 px by the view")
    XCTAssertTrue(source.stillRequests.isEmpty, "only a wallpaper whose files may hold its picture is asked about")
  }

  func testAVideoWithoutAStillAsksForOneOnceAndTakesItWhenItArrives() async throws {
    let (pipeline, files) = try library(with: ["w1", "w2"], width: 640, height: 360)
    let source = Source(Self.input(2, shown: "w1", previews: files))
    source.input.library[0].mayHoldItsPicture = true
    let carousel = controller(source, images: pipeline)
    carousel.start()
    XCTAssertTrue(source.stillRequests.isEmpty, "nothing is asked for before the focus has rested")
    carousel.setSharpPixels(1200)
    try await waitUntil("the preview is shown meanwhile") { carousel.sharp != nil }
    XCTAssertEqual(source.stillRequests, ["w1"])
    guard case .libraryPreview? = carousel.sharp?.source else { return XCTFail("\(String(describing: carousel.sharp?.source))") }

    // Back on it before any still has arrived: nothing but the request already made holds a second one back.
    carousel.perform(.move(1))
    try await waitUntil("the focus rests on the other wallpaper") { carousel.sharp?.wallpaperID == "w2" }
    carousel.perform(.move(-1))
    try await waitUntil("the focus is back on the video") { carousel.sharp?.wallpaperID == "w1" }
    XCTAssertEqual(source.stillRequests, ["w1"], "asked once in an opening")

    // The frame was kept: the next input offers it, and the card keeps its picture until it is read.
    let kept = try still(of: "w1", width: 1600, height: 900)
    source.input.library[0].still = kept
    try await waitUntil("the still replaces the preview") {
      carousel.sharp?.source == .wallpaperStill(file: kept.file, stamp: kept.stamp)
    }
    XCTAssertEqual(carousel.sharp?.wallpaperID, "w1")
    XCTAssertEqual(source.stillRequests, ["w1"])
  }

  func testAVideoWithNoPreviewOrOnASmallCardStillAsksForItsPicture() async throws {
    let (pipeline, files) = try library(with: ["w2"], width: 640, height: 360)
    let source = Source(Self.input(2, shown: "w1", previews: files))
    source.input.library[0].mayHoldItsPicture = true
    source.input.library[1].mayHoldItsPicture = true
    XCTAssertNil(source.input.library[0].previewFile, "w1 came without a preview picture")
    let carousel = controller(source, images: pipeline)
    carousel.start()
    carousel.setSharpPixels(1200)
    try await waitUntil("the video without a preview is asked for its frame") { source.stillRequests == ["w1"] }

    carousel.setSharpPixels(WallpaperCarouselController.coverPixels)
    carousel.perform(.move(1))
    try await waitUntil("so is one on a card no larger than a cover") { source.stillRequests == ["w1", "w2"] }
    XCTAssertNil(carousel.sharp, "which needs no second picture decoded")
  }

  func testAFocusThatMovesOnBeforeItSettlesReadsNothing() async throws {
    let (pipeline, files) = try library(with: ["w1", "w2"], width: 1600, height: 900)
    let source = Source(Self.input(2, shown: "w1", previews: files))
    let carousel = controller(source, images: pipeline, settle: .seconds(60))
    carousel.start()
    carousel.setSharpPixels(1200)
    carousel.perform(.move(1))
    carousel.perform(.move(-1))
    for _ in 0..<50 { await Task.yield() }
    XCTAssertNil(carousel.sharp)
    XCTAssertNil(pipeline.cachedImage(for: .libraryPreview(file: try XCTUnwrap(files["w1"])), maxPixelSize: 1200),
                 "holding an arrow key decodes no previews on the way")
    XCTAssertTrue(source.stillRequests.isEmpty, "and reads no video")
  }
}
