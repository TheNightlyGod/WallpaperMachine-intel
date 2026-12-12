import AppKit
import QuartzCore
import SwiftUI
import XCTest

@testable import WallpaperMachine

@MainActor
final class PanelTransitionTests: PanelTestCase {
  func testTabSelectionMovesOnlyInAVisiblePanelWithoutReduceMotion() {
    XCTAssertNotNil(PanelTabs.selectionAnimation(isVisible: true, reduceMotion: false))
    XCTAssertNil(PanelTabs.selectionAnimation(isVisible: true, reduceMotion: true))
    XCTAssertNil(PanelTabs.selectionAnimation(isVisible: false, reduceMotion: false))
  }

  func testSwitchingTabsKeepsTheirButtonsReachableAndTheirStripTheSameSize() async throws {
    try await withPanel { panel in
      let host = NSHostingView(rootView: PanelTabs().environment(panel.controller))
      let size = host.fittingSize
      host.setFrameSize(size)
      XCTAssertGreaterThan(size.width, 0)
      for page in [SidebarSelection.settings, .workshop, .pixiv, .wallpaper] {
        host.layoutSubtreeIfNeeded()
        let button = try XCTUnwrap(AccessibilityElement(object: host).first(identifier: "tab-\(PanelTabs.identifier(of: page))"))
        _ = button.object.perform(NSSelectorFromString("accessibilityPerformPress"))
        try await panel.waitUntil { panel.controller.shell.selection == page }
        XCTAssertEqual(host.fittingSize, size)
      }
      XCTAssertNil(host.window)
    }
  }

  /// Delivers AppKit's presentation callbacks without ever showing a window.
  private final class OffscreenPopover: NSPopover {
    override func show(relativeTo positioningRect: NSRect, of positioningView: NSView, preferredEdge: NSRectEdge) {
      delegate?.popoverWillShow?(Notification(name: NSPopover.willShowNotification, object: self))
    }

    override func performClose(_ sender: Any?) {
      delegate?.popoverWillClose?(Notification(name: NSPopover.willCloseNotification, object: self))
      delegate?.popoverDidClose?(Notification(name: NSPopover.didCloseNotification, object: self))
    }
  }

  func testMenuBarEntrancePreservesSizingHonorsReduceMotionAndStopsOnClose() throws {
    let source = StatusPanelControllerTests.Source(.init(
      menu: .init(playbackIsCurrent: true, hasActiveWallpapers: false, paused: false, displays: [], canLockScreen: false),
      library: []))
    let button = NSView(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
    for reduced in [false, true] {
      let popover = OffscreenPopover()
      let owner = StatusPanelPopover(source: source, reduceMotion: { reduced }, makePopover: { popover })
      XCTAssertTrue(owner.toggle(from: button))
      let host = try XCTUnwrap(popover.contentViewController as? NSHostingController<StatusPanelRoot>)
      XCTAssertEqual(popover.behavior, .transient)
      XCTAssertEqual(popover.animates, !reduced)
      XCTAssertEqual(host.sizingOptions, [.preferredContentSize])
      XCTAssertEqual(host.view.fittingSize.width, StatusPanelView.width, accuracy: 1)
      let layer = host.view.layer
      let springs = (layer?.animationKeys() ?? []).filter { layer?.animation(forKey: $0) is CASpringAnimation }
      XCTAssertEqual(springs.count, reduced ? 0 : 1)
      XCTAssertTrue(CATransform3DIsIdentity(layer?.transform ?? CATransform3DIdentity))

      owner.close()
      XCTAssertTrue(springs.allSatisfy { layer?.animation(forKey: $0) == nil })
      XCTAssertNil(popover.contentViewController)
      XCTAssertNil(owner.controller)
      XCTAssertFalse(owner.toggle(from: button), "The click that closed the panel must not replay its entrance")
    }
  }
}
