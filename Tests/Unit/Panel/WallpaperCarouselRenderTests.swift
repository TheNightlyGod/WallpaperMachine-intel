import AppKit
import Carbon.HIToolbox
import SwiftUI
import XCTest

@testable import WallpaperMachine

/// The wallpaper carousel drawn offscreen: what VoiceOver finds in it, the outline of a card, and
/// the panel that carries it, which is never put on screen here.
@MainActor
final class WallpaperCarouselRenderTests: PanelTestCase {
  typealias Model = WallpaperCarouselModel
  typealias Source = WallpaperCarouselControllerTests.Source

  private static let screen = CGSize(width: 1440, height: 900)

  private func host(
    _ source: Source, size: CGSize = WallpaperCarouselRenderTests.screen
  ) -> (NSHostingView<WallpaperCarouselRoot>, WallpaperCarouselController) {
    let controller = WallpaperCarouselController(source: source, display: "primary", center: NotificationCenter())
    controller.start()
    addTeardownBlock { @MainActor in
      controller.stop()
      withExtendedLifetime(source) {}
    }
    let hosting = NSHostingView(rootView: WallpaperCarouselRoot(controller: controller))
    hosting.sizingOptions = []
    hosting.frame = NSRect(origin: .zero, size: size)
    hosting.layoutSubtreeIfNeeded()
    return (hosting, controller)
  }

  // MARK: The view

  func testSortAndFilterMenusAreReachableWithoutAnyMatchingCards() throws {
    try pinPanelLanguageToEnglish()
    let source = Source(WallpaperCarouselControllerTests.input(2))
    let (hosting, controller) = host(source)
    controller.setBrowsing(.init(filter: .init(requiredTags: ["Nature"])))
    hosting.layoutSubtreeIfNeeded()
    let elements = AccessibilityElement.everything(in: hosting)
    XCTAssertTrue(elements.contains { $0.text == "No wallpapers match these filters" })
    XCTAssertTrue(elements.contains { $0.identifier == "wallpaper-carousel-filter" })
    XCTAssertTrue(elements.contains { $0.identifier == "wallpaper-carousel-sort" })
  }

  func testVoiceOverFindsTheCardsOnTheDisplayAndTheScopes() throws {
    try pinPanelLanguageToEnglish()
    let nature = Model.Collection(id: "nature", name: "Nature", wallpaperIDs: ["w4"])
    let source = Source(WallpaperCarouselControllerTests.input(30, shown: "w15", favorites: ["w2"], collections: [nature]))
    let (hosting, controller) = host(source)
    let elements = AccessibilityElement.everything(in: hosting)

    let cards = elements.filter { $0.identifier == "wallpaper-carousel-card" }
    let laidOut = Model.layout(count: 30, focus: try XCTUnwrap(controller.focus), in: Self.screen)
    XCTAssertEqual(cards.count, laidOut.count, "one element for each card that is laid out, none for the rest of the library")
    XCTAssertLessThan(cards.count, 30)
    XCTAssertTrue(cards.contains { $0.label == "Wallpaper w15" && $0.value == "Active" },
                  "the card of what the display shows says so")
    XCTAssertTrue(cards.contains { $0.label == "Wallpaper w16" && $0.value.isEmpty })
    XCTAssertTrue(cards.allSatisfy { $0.role == "AXButton" }, String(describing: Set(cards.map(\.role))))

    for name in ["All wallpapers", "Favorites", "Nature"] {
      XCTAssertTrue(elements.contains { $0.role == "AXButton" && $0.text == name }, "the \(name) scope is a button")
    }
  }

  func testOneScopeNeedsNoChipsAndAnEmptyLibrarySaysSo() throws {
    try pinPanelLanguageToEnglish()
    let (plain, _) = host(Source(WallpaperCarouselControllerTests.input(5)))
    let plainElements = AccessibilityElement.everything(in: plain)
    XCTAssertEqual(plainElements.filter { $0.identifier == "wallpaper-carousel-card" }.count, 5)
    XCTAssertFalse(plainElements.contains { $0.text == "All wallpapers" }, "nothing to choose between")

    let (empty, _) = host(Source(WallpaperCarouselControllerTests.input(0, shown: nil)))
    let emptyElements = AccessibilityElement.everything(in: empty)
    XCTAssertFalse(emptyElements.contains { $0.identifier == "wallpaper-carousel-card" })
    XCTAssertTrue(emptyElements.contains { $0.text == "No wallpapers" })
  }

  func testTheRenderingOfStillsShowsItsProgressAndAPauseButtonOnlyWhileItRuns() throws {
    try pinPanelLanguageToEnglish()
    var input = WallpaperCarouselControllerTests.input(5)
    input.rendering = .init(consent: .allowed, total: 9, done: 4, isRendering: true)
    let (rendering, _) = host(Source(input))
    let elements = AccessibilityElement.everything(in: rendering)
    XCTAssertTrue(elements.contains { $0.text == "Rendering: 4 of 9 wallpapers done." })
    let pause = try XCTUnwrap(elements.first { $0.identifier == "wallpaper-carousel-rendering-pause" })
    XCTAssertEqual(pause.role, "AXButton")
    XCTAssertEqual(pause.label, "Pause")

    input.rendering?.isPaused = true
    let (paused, _) = host(Source(input))
    let pausedElements = AccessibilityElement.everything(in: paused)
    XCTAssertTrue(pausedElements.contains { $0.text == "Paused: 4 of 9 wallpapers done." })
    XCTAssertEqual(pausedElements.first { $0.identifier == "wallpaper-carousel-rendering-pause" }?.label, "Resume")

    let (quiet, _) = host(Source(WallpaperCarouselControllerTests.input(5)))
    XCTAssertFalse(AccessibilityElement.everything(in: quiet).contains { $0.identifier == "wallpaper-carousel-rendering-pause" })
  }

  func testTheQuestionAboutSharperPreviewsIsInTheCarouselWithBothAnswers() throws {
    try pinPanelLanguageToEnglish()
    var input = WallpaperCarouselControllerTests.input(5)
    input.offer = .init(wallpapers: 92, minutes: 10)
    let source = Source(input)
    let (hosting, _) = host(source)
    let elements = AccessibilityElement.everything(in: hosting)
    XCTAssertTrue(elements.contains { $0.text == "Render sharper previews for the wallpaper carousel?" })
    XCTAssertTrue(elements.contains { $0.text.contains("draw 92 of your wallpapers") && $0.text.contains("without internet access") && $0.text.contains("about 10 min") },
                  "it says how many wallpapers, about how long, and that web pages stay offline")
    let accept = try XCTUnwrap(elements.first { $0.identifier == "wallpaper-carousel-offer-accept" })
    let decline = try XCTUnwrap(elements.first { $0.identifier == "wallpaper-carousel-offer-decline" })
    XCTAssertEqual([accept.role, decline.role], ["AXButton", "AXButton"])
    XCTAssertEqual([accept.label, decline.label], ["Render Previews", "Not now"])
    XCTAssertFalse(elements.contains { $0.identifier == "wallpaper-carousel-rendering-pause" }, "no progress before the answer")

    // Each button gives its own answer, pressed the way an assistive app presses it.
    for (button, answer) in [(accept, true), (decline, false)] {
      source.offerAnswers = []
      XCTAssertTrue(button.object.responds(to: #selector(NSAccessibilityButton.accessibilityPerformPress)), button.label)
      _ = button.object.perform(#selector(NSAccessibilityButton.accessibilityPerformPress))
      XCTAssertEqual(source.offerAnswers, [answer], button.label)
    }

    let (quiet, _) = host(Source(WallpaperCarouselControllerTests.input(5)))
    XCTAssertFalse(AccessibilityElement.everything(in: quiet).contains { $0.identifier == "wallpaper-carousel-offer-accept" })
  }

  /// Where the elements named by `identifiers` are drawn in a carousel of `size`, which is put
  /// in a window that is never shown so its elements have a place.
  private func frames(
    of identifiers: [String], in input: Model.Input, size: CGSize
  ) async throws -> (whole: CGRect, found: [String: [CGRect]]) {
    let (hosting, _) = host(Source(input), size: size)
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = hosting
    addTeardownBlock { @MainActor in window.contentView = nil }
    window.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(200))
    hosting.layoutSubtreeIfNeeded()
    XCTAssertFalse(window.isVisible, "layout stays offscreen")
    let elements = AccessibilityElement.everything(in: hosting)
    var found: [String: [CGRect]] = [:]
    for identifier in identifiers {
      found[identifier] = elements.filter { $0.identifier == identifier }.map(\.frame).filter { !$0.isEmpty }
    }
    return (window.convertToScreen(hosting.convert(hosting.bounds, to: nil)), found)
  }

  func testTheAnswersToTheQuestionStayOnADisplayTooShortToHoldThemUnderTheRow() async throws {
    try pinPanelLanguageToEnglish()
    var input = WallpaperCarouselControllerTests.input(5)
    input.offer = .init(wallpapers: 92, minutes: 10)
    let answers = ["wallpaper-carousel-offer-accept", "wallpaper-carousel-offer-decline"]
    for size in [Self.screen, CGSize(width: 1280, height: 720), CGSize(width: 1024, height: 640)] {
      let (whole, found) = try await frames(of: answers, in: input, size: size)
      for answer in answers {
        let button = try XCTUnwrap(found[answer]?.first, "\(size): \(answer) is drawn")
        XCTAssertTrue(whole.insetBy(dx: 0, dy: 8).contains(button), "\(size): \(answer) at \(button) is off the edge of \(whole)")
      }
    }
    // Where there is room, the question stands under the row, not over it.
    let (_, found) = try await frames(of: answers + ["wallpaper-carousel-card"], in: input, size: Self.screen)
    let cards = try XCTUnwrap(found["wallpaper-carousel-card"])
    let accept = try XCTUnwrap(found["wallpaper-carousel-offer-accept"]?.first)
    XCTAssertFalse(cards.isEmpty)
    XCTAssertTrue(cards.allSatisfy { $0.minY > accept.maxY }, "every card is above the answers (\(accept))")
  }

  func testACardsOutlineLeansToTheRightAndStaysInsideItsBox() {
    let rect = CGRect(x: 0, y: 0, width: 300, height: 200)
    let slant = Model.Metrics.slant
    let path = WallpaperCarouselSlant(slant: slant, cornerRadius: 12).path(in: rect)
    let bounds = path.boundingRect
    XCTAssertTrue(rect.insetBy(dx: -0.5, dy: -0.5).contains(bounds), "\(bounds)")
    XCTAssertEqual(bounds.height, rect.height, accuracy: 0.5)
    XCTAssertEqual(bounds.width, rect.width, accuracy: 10, "only the rounding keeps its two sharp corners off the box's sides")
    XCTAssertEqual(WallpaperCarouselSlant(slant: slant, cornerRadius: 0).path(in: rect).boundingRect.width, rect.width,
                   accuracy: 0.5, "unrounded, its top right and bottom left corners are the box's")
    let lean = rect.height * slant
    XCTAssertTrue(path.contains(CGPoint(x: rect.midX, y: rect.midY)))
    XCTAssertFalse(path.contains(CGPoint(x: lean / 4, y: 8)), "the top left corner of the box is outside the card")
    XCTAssertTrue(path.contains(CGPoint(x: lean / 4, y: rect.maxY - 8)), "the bottom left corner is inside")
    XCTAssertTrue(path.contains(CGPoint(x: rect.maxX - lean / 4, y: 8)), "the top right corner is inside")
    XCTAssertFalse(path.contains(CGPoint(x: rect.maxX - lean / 4, y: rect.maxY - 8)))

    let narrow = CGRect(x: 0, y: 0, width: 20, height: 200)
    XCTAssertEqual(WallpaperCarouselSlant(slant: slant, cornerRadius: 12).path(in: narrow).boundingRect, narrow,
                   "a box too narrow for its lean stays upright")
  }

  // MARK: The panel

  private func keyDown(_ key: Int, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
    try XCTUnwrap(NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
      characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(key)))
  }

  func testThePanelCoversTheDisplayWithoutActivatingTheApp() {
    let frame = NSRect(x: 100, y: 50, width: 1440, height: 900)
    let panel = WallpaperCarouselPanel.make(frame: frame)
    addTeardownBlock { @MainActor in panel.close() }
    XCTAssertFalse(panel.isVisible, "making the panel does not show it")
    XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel), "the app in front stays in front")
    XCTAssertTrue(panel.styleMask.contains(.borderless))
    XCTAssertTrue(panel.canBecomeKey, "a borderless panel takes the keyboard only when it says it can")
    XCTAssertFalse(panel.canBecomeMain)
    XCTAssertFalse(panel.isOpaque)
    XCTAssertFalse(panel.hasShadow)
    XCTAssertFalse(panel.hidesOnDeactivate, "the app is rarely active while the overlay is open")
    XCTAssertFalse(panel.isReleasedWhenClosed)
    XCTAssertEqual(panel.level, .popUpMenu)
    XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary), "it opens over a full-screen app too")
    XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
  }

  func testThePanelReadsTheCarouselsKeysBeforeAnythingInsideIt() throws {
    let panel = WallpaperCarouselPanel.make(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    addTeardownBlock { @MainActor in panel.close() }
    var actions: [Model.Action] = []
    panel.onAction = { actions.append($0) }

    panel.sendEvent(try keyDown(kVK_RightArrow))
    panel.sendEvent(try keyDown(kVK_LeftArrow, flags: [.option]))
    panel.sendEvent(try keyDown(kVK_RightArrow, flags: [.command]))
    panel.sendEvent(try keyDown(kVK_Tab, flags: [.shift]))
    panel.sendEvent(try keyDown(kVK_Return))
    panel.sendEvent(try keyDown(kVK_Escape))
    XCTAssertEqual(actions, [.move(1), .move(-Model.pageStep), .last, .scope(-1), .apply, .dismiss])

    panel.cancelOperation(nil)
    XCTAssertEqual(actions.last, .dismiss, "VoiceOver's way out closes it too")
    XCTAssertEqual(actions.count, 7)
  }

  func testAClosedOverlayIsNotShownAndClosingItAgainDoesNothing() {
    let source = Source(WallpaperCarouselControllerTests.input())
    let overlay = WallpaperCarouselOverlay(source: source, reduceMotion: { true })
    XCTAssertFalse(overlay.isShown)
    XCTAssertNil(overlay.controller)
    overlay.close()
    XCTAssertFalse(overlay.isShown)
    XCTAssertEqual(source.reads, 0, "an overlay that never opened read nothing")
  }
}
