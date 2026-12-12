import AppKit
import SwiftUI
import XCTest

@testable import WallpaperMachine

@MainActor
final class StatusPanelPreviewTests: PanelTestCase {
  private typealias Source = StatusPanelControllerTests.Source
  private typealias Preview = StatusPanelPreviews.Source

  private func fixture() throws -> (StatusPanelController, Source) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    let wallpapers: [StatusPanelModel.Wallpaper] = try [("hero.GIF", 2), ("recent.gif", 3), ("still.gif", 1)].map { name, frames in
      let file = root.appendingPathComponent(name)
      try Self.gif(frames: frames, brightness: 0.6).write(to: file)
      return .init(id: name, title: name, kind: .scene, previewFile: file, isPlayable: true)
    }
    let display = StatusMenuModel.Display(
      id: "display", title: "Display", wallpaperID: wallpapers[0].id, canPrevious: true, canNext: true,
      recent: [.init(id: wallpapers[1].id, title: wallpapers[1].title)])
    let source = Source(.init(
      menu: .init(playbackIsCurrent: true, hasActiveWallpapers: true, paused: false, displays: [display], canLockScreen: false),
      library: wallpapers))
    let images = PanelImagePipeline(
      libraryThumbnailCache: WorkshopThumbnailCache(
        directory: root.appendingPathComponent("covers"), fetcher: LibraryPreviewFetcher(root: root), keepsAnimation: false),
      libraryRoot: { root })
    let controller = StatusPanelController(source: source, images: images)
    addTeardownBlock { @MainActor in
      controller.stop()
      withExtendedLifetime(source) {}
    }
    return (controller, source)
  }

  private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition(), file: file, line: line)
  }

  func testPreviewUsesTheCurrentFileAndStampAndHonorsVisibilityMotionAndHoverMode() async throws {
    let (controller, source) = try fixture()
    let hero = source.input.library[0]
    let file = try XCTUnwrap(hero.previewFile)
    let placement = UUID()
    func preview(visible: Bool = true, reduced: Bool = false) -> Preview? {
      controller.previewSource(for: hero, isVisible: visible, reduceMotion: reduced, placement: placement)
    }
    XCTAssertNil(preview())
    controller.start()
    XCTAssertNil(preview(), "Never request the original before the cover is stamped")
    await controller.settled()
    let first = try XCTUnwrap(preview())
    XCTAssertEqual(first.file, file)
    XCTAssertEqual(controller.cover(for: hero), .libraryCover(file: file, stamp: first.stamp))
    XCTAssertNil(preview(visible: false))
    XCTAssertNil(preview(reduced: true))

    source.input.playsPreviewsOnHover = true
    try await waitUntil { preview() == nil }
    controller.previews.focusChanged(placement, isFocused: true, byKeyboard: true)
    XCTAssertEqual(preview(), first)
    XCTAssertNil(preview(reduced: true))
    try Self.gif(frames: 4, brightness: 0.4).write(to: file)
    source.input.libraryRevision += 1
    try await waitUntil { preview().map { $0.stamp != first.stamp } == true }
    let next = try XCTUnwrap(preview())
    controller.previews.attach(next)
    try await waitUntil { controller.previews[next] != nil }
    XCTAssertEqual(controller.previews[next].flatMap(WorkshopThumbnailCache.frameCount), 4)
    controller.stop()
    XCTAssertNil(preview())
    XCTAssertNil(controller.previews[next], "Closing releases the bytes even before the view is dismantled")
  }

  func testHoverWinsOverKeyboardFocusEvenBetweenTwoPlacementsOfTheSameWallpaper() async throws {
    let (controller, source) = try fixture()
    source.input.playsPreviewsOnHover = true
    controller.start()
    await controller.settled()
    let hero = source.input.library[0]
    let recent = source.input.library[1]
    let artwork = UUID(), switcher = UUID(), history = UUID()
    func winners() -> [UUID] {
      [(artwork, hero), (switcher, hero), (history, recent)].compactMap { placement, wallpaper in
        controller.previewSource(for: wallpaper, isVisible: true, reduceMotion: false, placement: placement)
          .map { _ in placement }
      }
    }

    controller.previews.focusChanged(artwork, isFocused: true, byKeyboard: true)
    XCTAssertEqual(winners(), [artwork])
    controller.previews.hoverChanged(switcher, isHovering: true)
    XCTAssertEqual(winners(), [switcher])
    controller.previews.focusChanged(history, isFocused: true, byKeyboard: true)
    controller.previews.hoverChanged(artwork, isHovering: false)
    XCTAssertEqual(winners(), [switcher], "A stale exit or another focus change cannot steal hover")
    controller.previews.hoverChanged(switcher, isHovering: false)
    XCTAssertEqual(winners(), [history], "Leaving hover restores the current keyboard focus")
    controller.stop()
    controller.start()
    await controller.settled()
    XCTAssertEqual(winners(), [], "A new opening inherits no pointer or keyboard target")
  }

  func testVisibleCopiesShareOneReadUntilTheLastCopyLeaves() async throws {
    let (controller, source) = try fixture()
    controller.start()
    await controller.settled()
    let hero = try XCTUnwrap(controller.previewSource(
      for: source.input.library[0], isVisible: true, reduceMotion: false, placement: UUID()))
    controller.previews.attach(hero)
    try await waitUntil { controller.previews[hero] != nil }
    try FileManager.default.removeItem(at: hero.file)
    controller.previews.attach(hero)
    controller.previews.detach(hero)
    XCTAssertEqual(controller.previews[hero].flatMap(WorkshopThumbnailCache.frameCount), 2)
    controller.previews.detach(hero)
    XCTAssertNil(controller.previews[hero])
  }

  private func visit(_ source: Preview, in previews: StatusPanelPreviews) async -> Data? {
    previews.attach(source)
    await previews.settled()
    defer { previews.detach(source) }
    return previews[source]
  }

  func testSingleFrameOrOverBudgetSourcesAreNotReadAgainUntilReplacedOrReopened() async {
    var reads = 0
    let previews = StatusPanelPreviews { _ in
      reads += 1
      throw PanelImagePipeline.Failure.notAnimated
    }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("preview.gif", isDirectory: false)
    let original = Preview(file: file, stamp: 1)
    _ = await visit(original, in: previews)
    _ = await visit(original, in: previews)
    XCTAssertEqual(reads, 1, "Scrolling away and back keeps a rejected stamp without its bytes")
    _ = await visit(Preview(file: file, stamp: 2), in: previews)
    XCTAssertEqual(reads, 2, "A new stamp at the same path must be checked")
    previews.stop()
    _ = await visit(original, in: previews)
    XCTAssertEqual(reads, 3, "Closing forgets this opening’s rejected previews")
  }

  func testAReadFailureIsNotRememberedAsAStaticPreview() async {
    var reads = 0
    let previews = StatusPanelPreviews { _ in
      reads += 1
      if reads == 1 { throw PanelImagePipeline.Failure.refused }
      return Data([1, 2])
    }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("preview.gif", isDirectory: false)
    let source = Preview(file: file, stamp: 1)
    let missing = await visit(source, in: previews)
    let retried = await visit(source, in: previews)
    XCTAssertNil(missing)
    XCTAssertEqual(retried, Data([1, 2]))
  }

  func testArtworkSwitcherAndRecentShowTheirAnimationsWhileSingleFramesKeepTheirCover() async throws {
    try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "Reduce Motion is on for this Mac")
    let (controller, source) = try fixture()
    controller.start()
    await controller.settled()
    let host = NSHostingView(rootView: StatusPanelRoot(controller: controller).environment(\.displayScale, 1))
    let window = PreviewTrackingFixture.Window(
      contentRect: .init(x: 0, y: 0, width: 320, height: 1000), styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.close() }
    func players(in view: NSView) -> [AnimatedPreviewView] {
      view.subviews.flatMap { child in
        if let player = child as? AnimatedPreviewView { return [player] }
        return players(in: child)
      }
    }
    let still = try XCTUnwrap(controller.cover(for: source.input.library[2]))
    try await waitUntil {
      host.layoutSubtreeIfNeeded()
      return players(in: host).map(\.preparedFrameCount).sorted() == [2, 2, 3, 3]
        && controller.images.cachedImage(for: still, maxPixelSize: 72) != nil
    }
    let active = players(in: host)
    let advances = PreviewTrackingFixture.frameChanges(in: active) { $0.allSatisfy { $0 >= 2 } }
    XCTAssertTrue(advances.allSatisfy { $0 >= 2 }, "artwork, switcher and history all keep playing during control tracking")
    controller.stop()
    try await waitUntil {
      host.layoutSubtreeIfNeeded()
      return players(in: host).isEmpty && active.allSatisfy { $0.preparedFrameCount == 0 && !$0.isAnimating }
    }
    XCTAssertFalse(window.isVisible)
  }
}
