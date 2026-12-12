import AppKit
import SwiftUI

/// The wallpaper carousel's window: `WallpaperCarouselView` over the whole of one display, above
/// every other window, until a wallpaper is applied or the overlay is dismissed.
///
/// Each opening builds the controller, the panel and the hosting view afresh and starts the
/// controller; the close stops it and lets all three go, so nothing the carousel needs runs or
/// stays in memory while it is closed. Opening it does not activate the app: the panel takes the
/// keyboard as a non-activating panel does, and gives it back to the app in front when it closes.
/// It closes when it stops being the key window, when the displays change and when the Space does.
@MainActor
final class WallpaperCarouselOverlay: NSObject, NSWindowDelegate {
  private weak var source: (any WallpaperCarouselSource)?
  private let reduceMotion: @MainActor () -> Bool
  private var panel: WallpaperCarouselPanel?
  private(set) var controller: WallpaperCarouselController?
  private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

  /// How long the overlay takes to fade in and out.
  private static let fade: TimeInterval = 0.16

  init(
    source: any WallpaperCarouselSource,
    reduceMotion: @escaping @MainActor () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
  ) {
    self.source = source
    self.reduceMotion = reduceMotion
  }

  var isShown: Bool { panel != nil }

  /// Opens the carousel for `display` over `screen`, in place of one that is open.
  func show(display: String, on screen: NSScreen) {
    close(animated: false)
    guard let source else { return }
    let controller = WallpaperCarouselController(
      source: source, display: display, defaults: ClientPreferences.defaults, dismiss: { [weak self] in self?.close() })
    let panel = WallpaperCarouselPanel.make(frame: screen.frame)
    panel.onAction = { [weak controller] in controller?.perform($0) }
    panel.onScroll = { [weak controller] deltaX, deltaY, isPrecise in
      controller?.scroll(deltaX: deltaX, deltaY: deltaY, isPrecise: isPrecise)
    }
    let hosting = NSHostingView(rootView: WallpaperCarouselRoot(controller: controller))
    hosting.sizingOptions = []
    panel.contentView = hosting
    panel.delegate = self
    self.panel = panel
    self.controller = controller
    controller.start()
    // A display that cannot be switched any more closes the carousel as it starts.
    guard self.panel === panel else { return }
    observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification)
    observe(NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification)
    panel.setFrame(screen.frame, display: false)
    let animates = !reduceMotion()
    panel.alphaValue = animates ? 0 : 1
    panel.makeKeyAndOrderFront(nil)
    if animates {
      NSAnimationContext.runAnimationGroup { context in
        context.duration = Self.fade
        panel.animator().alphaValue = 1
      }
    }
  }

  func close() {
    close(animated: true)
  }

  private func close(animated: Bool) {
    guard let panel else { return }
    self.panel = nil
    for observer in observers { observer.center.removeObserver(observer.token) }
    observers = []
    controller?.stop()
    controller = nil
    panel.delegate = nil
    panel.onAction = nil
    panel.onScroll = nil
    guard animated, !reduceMotion(), panel.isVisible else {
      Self.retire(panel)
      return
    }
    // Clicks go to what is under the overlay as soon as it starts to leave.
    panel.ignoresMouseEvents = true
    NSAnimationContext.runAnimationGroup({ context in
      context.duration = Self.fade
      panel.animator().alphaValue = 0
    }, completionHandler: {
      MainActor.assumeIsolated { Self.retire(panel) }
    })
  }

  /// Takes a closed overlay's panel off the screen and lets go of its views.
  private static func retire(_ panel: NSPanel) {
    panel.orderOut(nil)
    panel.contentView = nil
  }

  private func observe(_ center: NotificationCenter, _ name: Notification.Name) {
    let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.close() }
    }
    observers.append((center, token))
  }

  func windowDidResignKey(_ notification: Notification) {
    close()
  }
}

/// The overlay's panel: borderless, clear and non-activating, so it takes the keyboard without
/// bringing the app to the front. It reads the carousel's keys and the scroll wheel before
/// anything inside it, so they work wherever the keyboard focus is.
final class WallpaperCarouselPanel: NSPanel {
  var onAction: (@MainActor (WallpaperCarouselModel.Action) -> Void)?
  var onScroll: (@MainActor (_ deltaX: CGFloat, _ deltaY: CGFloat, _ isPrecise: Bool) -> Void)?

  static func make(frame: NSRect) -> WallpaperCarouselPanel {
    let panel = WallpaperCarouselPanel(
      contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    // Over the menu bar and the Dock, which the dimming covers like the rest of the display.
    panel.level = .popUpMenu
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    panel.isMovable = false
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.animationBehavior = .none
    return panel
  }

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }

  override func sendEvent(_ event: NSEvent) {
    switch event.type {
    case .keyDown:
      let flags = event.modifierFlags
      if let action = WallpaperCarouselModel.action(
        keyCode: event.keyCode, command: flags.contains(.command), option: flags.contains(.option),
        shift: flags.contains(.shift))
      {
        onAction?(action)
        return
      }
    case .scrollWheel:
      onScroll?(event.scrollingDeltaX, event.scrollingDeltaY, event.hasPreciseScrollingDeltas)
      return
    default:
      break
    }
    super.sendEvent(event)
  }

  /// Escape, and VoiceOver's own way out, close the overlay even where no key-down arrives.
  override func cancelOperation(_ sender: Any?) {
    onAction?(.dismiss)
  }
}
